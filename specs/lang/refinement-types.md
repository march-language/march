---
layout: docs
title: Refinement Types
nav_order: 5.5
permalink: /docs/refinement-types/
---

> Part of the March Language Reference; see [specs/lang/index.md](https://github.com/march-language/march/blob/main/specs/lang/index.md).

# Refinement Types

A **refinement type** attaches a logical predicate to an ordinary type:
`{Int | _ >= 0}` is "an `Int` that is non-negative". Write one on a parameter
and every call must satisfy it; write one on a return type and every return
path must satisfy it. The compiler discharges the predicates with the Z3 SMT
solver at compile time, so out-of-bounds indices, negative sizes, division by
zero and broken invariants become compile errors instead of runtime panics.
Nothing is checked at runtime: a refined type compiles to exactly its base type.

The checker reports a violation **only when it can demonstrate one**, and then
names the concrete input that fails. If it cannot prove a value is wrong, it
stays silent. That is the design's central bargain: no false positives on
correct code, at the price that silence does not mean "proved". The page's
tooling sections show how to tell the two apart, and `cap verified` turns
silence into an error for a module that wants a guarantee.

> **The solver.** Refinements are proved by the z3 SMT solver, pinned to the
> version in `z3.version` (4.16.0). Every release archive ships it at
> `libexec/z3`, so a fresh install needs nothing else. March looks for z3 in
> `MARCH_Z3`, then next to the running `march`, then on `PATH`. If none can be
> used, the build still succeeds, the predicates type-check as their base type,
> and a program with refinements of its own gets one
> [`solver_unavailable`]({{ site.baseurl }}/docs/errors/solver_unavailable/)
> warning saying why; another z3 version is used, with a
> [`solver_version_mismatch`]({{ site.baseurl }}/docs/errors/solver_version_mismatch/)
> warning.
>
> Each query runs under a fixed resource limit (z3's `rlimit`, a count of solver
> steps), not a time limit, so a verdict does not depend on how busy the machine
> is, and the same on every platform. A project with a known-hard proof can raise
> it with `march --refine-rlimit N` or `[refine] rlimit = N` in `forge.toml`.

## On this page

**Start here**

- [When to use refinements](#when-to-use-refinements)
- [How it fits with the rest of March](#how-it-fits-with-the-rest-of-march)
- [The Problem They Solve](#the-problem-they-solve)
- [Syntax](#syntax)
  - [Refinement aliases: naming a refinement, with value parameters](#refinement-aliases-naming-a-refinement-with-value-parameters)
  - [A message for each half of a contract](#a-message-for-each-half-of-a-contract)
  - [Refinements inside containers, callbacks and folds](#refinements-inside-containers-callbacks-and-folds)
- [How Checking Works: Definite Failure](#how-checking-works-definite-failure)
- [Counterexamples: the failing input, in source terms](#counterexamples-the-failing-input-in-source-terms)
- [Path Sensitivity: Guards Establish Facts](#path-sensitivity-guards-establish-facts)
- [A Parameter's Own Contract Is a Fact Inside Its Body](#a-parameters-own-contract-is-a-fact-inside-its-body)
- [Postconditions](#postconditions) and [how they flow to call sites](#postconditions-flow-to-call-sites)
- [Where Refinements Resolve](#where-refinements-resolve)
- [Practical Rules](#practical-rules)

**Refining each kind of value**

- [Measures: Refining over Data Structures](#measures-refining-over-data-structures)
  - [Reflection: your functions in predicates](#reflection-your-functions-in-predicates)
  - [Lemmas: proving what one unfolding cannot](#lemmas-proving-what-one-unfolding-cannot)
- [String Refinements](#string-refinements)
- [Set Refinements](#set-refinements)
- [Bool Refinements](#bool-refinements)
- [Float Refinements](#float-refinements)
- [Constructor Tags: Refining over ADT Variants](#constructor-tags-refining-over-adt-variants)
- [Element Refinements: Refining What a Container Holds](#element-refinements-refining-what-a-container-holds)
  - [Relational element refinements](#relational-element-refinements): a relation between sibling slots
  - [Abstract refinements](#abstract-refinements-filter-keeps-what-its-predicate-says): `filter` keeps what its predicate says
    - [Two arguments](#two-arguments-a-relation-between-sibling-slots): `k -> v -> Bool[p]`, `Map(k[p], v[p])`
  - [Folds: an accumulator invariant](#folds-an-accumulator-invariant)
    - [An annotated accumulator](#an-annotated-accumulator)

**Finding out what was actually checked**

- [Counting the obligations: `--refine-report`](#counting-the-obligations---refine-report)
- [Termination: `--termination-report`](#termination---termination-report)
- [Which functions are reflected: `--reflect-report`](#which-functions-are-reflected---reflect-report)
- [Getting a contract proposed for you: `forge refine`](#getting-a-contract-proposed-for-you-forge-refine)
  - [Module-wide inference: `march --refine-infer` and `forge refine --infer`](#module-wide-inference-march---refine-infer-and-forge-refine---infer)
- [Coverage audit: does the checker even look at this refinement?](#coverage-audit-does-the-checker-even-look-at-this-refinement)
- [Promoting a skip: a demonstrated precondition failure](#promoting-a-skip-a-demonstrated-precondition-failure)
- [The `--no-measure-axioms` Flag](#the---no-measure-axioms-flag)

**Strict modes**

- [`cap verified`: turning silence into an error](#cap-verified-turning-silence-into-an-error)
- [`cap no_panic`: Divisions That Can't Panic](#cap-no_panic--divisions-that-cant-panic)
- [`cap total`: requiring termination](#requiring-termination-cap-total)

**Limits and status**

- [Limitations](#limitations)
  - [Open gaps in element and abstract refinements](#open-gaps-in-element-and-abstract-refinements)
- [Conformance status](#conformance-status)
- [See also](#see-also)

## When to use refinements

Use a refinement where a bad value is a **real bug the caller can avoid**: an
index into a list, a chunk size, an unguarded divisor, a non-empty input a
function cannot do without, a return value a caller will rely on. One contract
at the function boundary replaces a runtime check in the body and a comment in
the docs, and the compiler enforces it at every call.

| You want to | Reach for |
|---|---|
| Reject a bad argument at the call site | A refined parameter: `i : {Int \| _ >= 0 && _ < len(xs)}` |
| Promise something about a result | A refined return type: `: {Int | _ >= 0}` |
| Name a refinement once and reuse it, `Vec(Int, n)` for a list of length `n` | A [refinement alias](#refinement-aliases-naming-a-refinement-with-value-parameters): `type Vec(a, n : Int) = {List(a) \| len(_) == n}` |
| Give a broken contract a message in the caller's terms | [`else "…"` on a conjunct](#a-message-for-each-half-of-a-contract) |
| Talk about a list's length, a record's fields, or your own data | A [measure](#measures-refining-over-data-structures) |
| Call your own pure function inside a predicate | [Reflection](#reflection-your-functions-in-predicates): `if is_small(n) do need_small(n) …` |
| Prove a fact that needs induction | A [`@[lemma]`](#lemmas-proving-what-one-unfolding-cannot), whose theorem is a fact after each call |
| Say which elements a collection holds | [Set](#set-refinements) and [element](#element-refinements-refining-what-a-container-holds) refinements |
| Relate one slot to another ("every value is bigger than its key") | A [relational element refinement](#relational-element-refinements) |
| Keep what a `filter` callback decided in its result | An [abstract refinement](#abstract-refinements-filter-keeps-what-its-predicate-says), with [one argument or two](#two-arguments-a-relation-between-sibling-slots) |
| State what a fold's accumulator keeps true | A [fold invariant](#folds-an-accumulator-invariant), or an [annotated accumulator](#an-annotated-accumulator) |
| Say which constructor an ADT value is | A [constructor tag](#constructor-tags-refining-over-adt-variants) |
| Make unproven contracts an error, not silence | [`cap verified`](#cap-verified-turning-silence-into-an-error) |
| Prove no division in a module can panic | [`cap no_panic`](#cap-no_panic--divisions-that-cant-panic) |
| Prove every function in a module terminates | [`--termination-report`](#termination---termination-report) and [`cap total`](#requiring-termination-cap-total) |
| Have contracts proposed for an existing module | [`march --refine-infer` and `forge refine --infer`](#module-wide-inference-march---refine-infer-and-forge-refine---infer) |
| Find out whether a contract is checked at all | [`--refine-report`](#counting-the-obligations---refine-report) and the [coverage audit](#coverage-audit-does-the-checker-even-look-at-this-refinement) |

Do not refine every `Int`. Many March APIs clamp defensively and have no real
precondition; a contract there adds obligations without preventing a bug. And
do not use a refinement for a fact about *where a value came from* ("this
string was sanitized"): that is an opaque type's job, see
[Capabilities]({{ site.baseurl }}/docs/capabilities/).

## How it fits with the rest of March

| Concept | Where refinements meet it | Chapter |
|---|---|---|
| **Type system** | A refined type is its base type to the type checker; refinement checking is a separate pass after inference, at call sites and return paths. | [Type System](type-system.md) |
| **Pattern matching** | `if` and `match … when` guards become facts the solver can use on the branch they dominate. | [Pattern Matching](pattern-matching.md) |
| **Capabilities** | `cap verified` and `cap no_panic` are behavioral caps that change what the checker does with an unproven obligation. | [Capabilities]({{ site.baseurl }}/docs/capabilities/) |
| **Standard library** | Stdlib functions such as `List.head`, `List.nth` and `Option.unwrap` carry refinement contracts, so a user call site is checked against them. | [Standard Library](standard-library.md) |
| **Linear types** | The other compile-time safety layer: linearity tracks *use*, refinements track *value*. | [Linear Types](linear-types.md) |
| **Safety by construction** | Refinements are one of three orthogonal layers, beside capabilities and typestate. | [Safety by Construction](safety-by-construction.md) |
| **Lemmas** | A `@[lemma]` proves what one unfolding cannot (induction); a proved lemma's theorem is a fact after each call. | [Lemmas]({{ site.baseurl }}/docs/lemmas/) |
| **Tooling** | `forge refine` proposes a contract; `--refine-report` and `--refine-audit` say what was proved, skipped, or never looked at. | [Tooling](https://github.com/march-language/march/blob/main/docs/tooling.md) |

---

## The Problem They Solve

```march
fn at(xs : List(Int), i : Int) : Int do
  -- if i is out of range this panics at runtime
  List.nth(xs, i)
end

at([10, 20, 30], 5)   -- boom, eventually, at runtime
```

A refinement moves the contract into the type, where the compiler checks it:

```march
fn at(xs : List(Int), i : {Int | _ >= 0 && _ < len(xs)}) : Int do
  List.nth(xs, i)
end

at([10, 20, 30], 5)   -- compile error: 5 is not < len([10,20,30]) = 3
at([10, 20, 30], 1)   -- ok
```

---

## Syntax

A refinement is written `{ BaseType | predicate }`. The placeholder `_` stands
for the value being refined:

```march
{Int | _ >= 0}              -- a non-negative Int
{Int | _ > 0}              -- a positive Int
{Int | _ != 0}             -- a non-zero Int (safe divisor)
{Int | _ >= 0 && _ < 100}  -- a bounded Int
```

You can name the value instead of using `_`:

```march
{v : Int | v >= 0 && v < 100}
```

Refinements appear anywhere a type does, **parameters** (preconditions) and
**return types** (postconditions):

```march
-- precondition: callers must pass a positive size
fn chunks(xs : List(a), size : {Int | _ > 0}) : List(List(a)) do ... end

-- postcondition: this function promises a non-negative result
fn count(xs : List(a)) : {Int | _ >= 0} do List.length(xs) end
```

The supported predicate fragment is **`Int`/`Bool` arithmetic**: `+ - *`, the
connectives `&& || not`, integer/bool literals, **measures**, ADT
**constructor tags** (both below), and the **set vocabulary** over a
collection's elements (`elts`, `keys`, `member`, `union`, `inter`, `diff`,
`subset`, `singleton`, `empty`; see [Set Refinements](#set-refinements)). `String` values are supported to the
narrower extent described in [String Refinements](#string-refinements): `len`
and `==`/`!=` against literals. `Bool` values take the boolean operators against
`true`/`false` ([Bool Refinements](#bool-refinements)); `Float` values take
comparisons against float literals, discharged through Z3's bit-precise IEEE-754
theory rather than reals ([Float Refinements](#float-refinements)).

## Bounded quantifiers

Logical predicates can quantify over a half-open integer range or collection
membership:

```march
{List(Int) | forall i in 0..len(_), nth(_, i) >= 0}
{List(Int) | exists x in elts(_), x == 7}
```

Write `forall i in lo..hi, P` or `exists i in lo..hi, P`. The range contains
integers satisfying `lo <= i && i < hi`. Empty and reversed ranges make a
universal predicate true and an existential predicate false. Negative bounds
are legal. `elts(xs)` and `keys(m)` bound a variable by membership in the
collection's elements or map keys. Current collection-domain support targets
`Int` and `Bool` elements; unsupported element sorts must remain unverified.

Binders are lexical. Bounds use the outer scope, and the new name is in scope
in the predicate body and its scoped proof block, if present. Quantifiers may
nest. The comma starts the quantifier's body. Parenthesize a quantified predicate
when combining it with another predicate using `&&` or `||`. `forall` and `exists`
are contextual in binder syntax. Ordinary calls such as `forall(...)` remain
identifier uses. Unbounded forms are unsupported. Quantifiers are allowed in
refinements and proof assertions.

`nth(xs, i)` is a logical list-indexing operation at the list's element sort.
Every reached access must satisfy `0 <= i && i < len(xs)`. Boolean
short-circuit guards can establish that condition. For **both** `forall` and
`exists`, definedness is required for every domain member, even when a single
valid existential witness would suffice for truth. For example,
`exists i in 0..2, nth([7], i) == 7` cannot prove: index one is invalid.
Negating the predicate does not remove this obligation.
Like `len` and the set vocabulary, `nth` is reserved inside predicates: a
module's own unqualified `nth` is not consulted there, so write a differently
named helper (or `List.nth` in ordinary code) for any other indexing meaning.

A sorted-list predicate can compare adjacent positions:

```march
{List(Int) | forall i in 0..len(_) - 1, nth(_, i) <= nth(_, i + 1)}
```

Use `assert (forall value in domain, claim) by do … end` to prove a bounded
universal claim with hints.

```march
fn checked_counts(xs : List(Int))
  : {Unit | forall v in elts(xs), List.occurrences(List.sort(xs), v) == List.occurrences(xs, v)} do
  assert (forall v in elts(xs), List.occurrences(List.sort(xs), v) == List.occurrences(xs, v)) by do
    List.sort_preserves_occurrences(xs, v)
  end
end
```

The checker first proves the domain is defined. It introduces one fresh,
arbitrary value, assumes membership in that domain, and checks the claim
at every exit of the proof body. In `forall i in i..i+1, P(i)`, the bounds refer
to the outer `i` and the claim and hints refer to the arbitrary `i`. A successful
proof exports the quantified fact to the enclosing scope. The arbitrary value
and the facts learned about it are local to the proof block.

The function above uses the quantified fact to establish a return contract
about its input. In a lemma, the same postcondition becomes a fact callers can
use after invoking the lemma.

An ordinary function call can also supply a bounded universal postcondition
about its inputs. After checking the call's preconditions, the checker can use
that fact after a standalone call or a `let`, and in the precondition of an
enclosing call. This rule applies to variable and literal arguments.

Use `by witness = expression` to supply a particular value for a bounded
existential assertion.

```march
assert (exists i in 0..3, i * i == 4) by witness = 2
```

The checker verifies membership and the claim at the supplied value. The
witness expression uses the enclosing scope. The predicate must be defined
throughout the domain. A successful proof exports the existential fact.

Without an explicit witness, the checker tries at most 32 well-sorted terms
from the obligation and proof facts. Each candidate must establish membership
and the body. A previously proved existential fact can be reused directly.

Quantified reasoning retains the usual warning-by-default policy and strict
`cap verified` checks. Solver limits and unsupported formulas never supply
proved facts. Bounded quantification does not make Z3 complete for quantified
arithmetic or recursive list properties.

A predicate can use `if` as a value or as the entire condition. For example,
`{Unit | len(Option.to_list(opt)) == (if Option.is_some(opt) do 1 else 0 end)}`
specifies the exact list length for either constructor. Both arms must be
expressions the checker can translate. Only the selected arm must be defined,
so `{Int | if d == 0 do _ == 0 else _ / d == 0 end}` safely handles zero.

Multiplication by a literal keeps a query in linear arithmetic, where the
solver is complete and fast. A product of two non-constant terms is accepted
too — `v * v > 0` is exactly `v != 0` over the integers, and refusing it only
turned a decidable predicate into a skip — but the solver is *incomplete*
there, so a non-linear goal it cannot settle is reported as the skip reason
`nonlinear-goal` rather than as a violation. The same holds for a call-site
ARGUMENT: `need_pos(y * y + 1)` against `{Int | _ > 0}` reflects the product
as a subject and proves.

Integer division (`/`, `%`) is in the fragment with March's own semantics:
both **truncate toward zero**, and the remainder takes the dividend's sign
(`-7 / 2` is `-3`, `-7 % 2` is `-1`, `7 / -2` is `-3`). The solver's `div`/`mod`
are Euclidean (`-7 / 2` would be `-4` there), so the checker does not use them
directly: `a / d` is encoded as "`a >= 0` ? `div(a, d)` : `-div(-a, d)`" and
`a % d` likewise, which is exact for either sign of either operand. When the
dividend is known to be non-negative (a non-negative literal, a `len(...)` or
another non-negative measure, a sum or product of such terms, or a variable,
field, or measure that a conjunct of the same `&&` chain bounds below by 0) the
two agree and the plain `div`/`mod` is used, which keeps the query simpler.

```march
fn half(n : {Int | _ >= 0 && _ / 2 < 10}) : Int do n end
fn mid(xs : List(Int), i : {Int | _ >= 0 && _ < len(xs) / 2}) : Int do i end
fn f(n : {Int | _ / 2 == -3}) : Int do n end     -- f(-7) proves; f(-5) is a violation
fn g(d : Int, n : {Int | d != 0 && _ / d > 0}) : Int do n end
```

A literal divisor keeps the query linear. A **variable divisor** (or any other
non-literal one) is non-linear, so an undecided goal is the skip reason
`nonlinear-goal` as for `*`. It also has a side condition: dividing by zero
panics at run time, so a predicate is never *true* at a zero divisor. The
checker conjoins "every divisor it reaches is non-zero" to the predicate,
following `&&`/`||` short-circuiting exactly as March evaluates it:
`d != 0 && _ / d > 0` is defined everywhere, `_ / d > 0 && d != 0` is not (the
division runs first). So `g(0, 5)` above is a violation, and a call that
cannot rule out a zero divisor is not proved. A counterexample whose only
failure is a zero divisor is not confirmed by running the code (the predicate
panics rather than returning `false`), so it is reported as not verified
rather than as a violation.

That side condition needs a Boolean predicate to attach to, so it applies
where the predicate (or path guard) is a comparison or a `&&`/`||`/`not` of
comparisons, or an `if` with two such Boolean branches (including Boolean
literals). A division in a bare
`Int`-valued position, such as a call's argument `f(n / d)`, is translated only
when its divisor is a non-zero literal or is syntactically positive
(`len(xs) + 1`).

### Refinement aliases: naming a refinement, with value parameters

A `type` declaration whose right-hand side is a refinement type names that refinement. Its
parameters can be types, as usual, or **values**, written with their sort:

```march
type Pos = {Int | _ > 0}
type Vec(a, n : Int) = {List(a) | len(_) == n}
type Matrix(r : Int, c : Int) = {List(Vec(Int, c)) | len(_) == r}

fn dot(n : Int, xs : Vec(Int, n), ys : Vec(Int, n)) : Int do … end
fn push(n : Int, x : Int, xs : Vec(Int, n)) : Vec(Int, n + 1) do Cons(x, xs) end
```

Each use is replaced by the refinement it names, with its arguments substituted: `Vec(Int, n)`
is exactly `{List(Int) | len(_) == n}`, the contract you would have written. Nothing new reaches
the solver. This gives most of what length-indexed vectors give in a dependently typed language,
without dependent type checking: the length lives in a refinement, and the checker proves it.

- A **value argument** is a number, a name in scope (usually an earlier parameter), or `+` / `*` of
  those: `Vec(Int, 3)`, `Vec(Int, n)`, `Vec(Int, n + 1)`.
- A **value parameter** may appear only in the predicate, or as a value argument of another alias
  (`Matrix`'s `c`). Using one as a type (`{List(n) | …}`), passing a type for it, or passing a
  value for a type parameter is [`alias_kind_mismatch`]({{ site.baseurl }}/docs/errors/alias_kind_mismatch/).
  Only a refinement alias takes value parameters.
- An alias works wherever a refinement does: parameters, results, element types (`List(Pos)`),
  record fields, `let` annotations and actor messages. A refinement of an alias,
  `{Vec(Int, 3) | len(_) > 5}`, is both.
- A violation names the alias as written at the use, not its expansion:

```
refinement violation: expected Vec(Int, n) [refinement_violated]
argument `ys` of `dot` does not satisfy precondition `len(_) == n`
note: `[4, 5]` can never satisfy `len(ys) == n`; pass a value that does
```

A conjunct the alias's author gave its own [`else` message](#a-message-for-each-half-of-a-contract)
keeps it. The full example, with a `Matrix` whose every row is checked, is
`test/refine/aliases/vec.march`.

### A message for each half of a contract

A predicate's `&&` conjuncts can each carry a message, written after the
conjunct with `else`. When a call breaks that conjunct, the message leads the
diagnostic, in the caller's terms rather than the checker's notation:

```march
fn nth(xs : List(a), n : {Int | _ >= 0 else "index must not be negative"
                             && _ < len(xs) else "index must be less than the list's length"}) : a do
  ...
end
```

```
refinement violation: index must not be negative [refinement_violated]
argument `n` of `List.nth` does not satisfy `_ >= 0`
```

The line under the message names the conjunct the call breaks, alone. When
the checker cannot prove a call either way, the hint that already names the
missing conjunct carries its message too: `` `_ >= 0` established here;
`_ < len(xs)` not: index must be less than the list's length ``.

- `else` binds tighter than `&&`: in `_ >= 0 && _ < 10 else "…"` the message
  belongs to `_ < 10` only.
- A message is optional per conjunct. A conjunct without one, or a call that
  breaks only the conjunction and no single conjunct, is reported exactly as
  a refinement without messages is.
- A message is plain text. It attaches only to the top-level `&&` conjuncts,
  not inside an `||` or a nested expression. It changes no verdict: the
  checker proves and refutes exactly what it would without it.
- The standard library's two-sided bounds carry messages: `List.nth`,
  `Array.get`/`set`, the `Simd` lane accessors, `DateTime.fixed_zone` and
  `fixed_zone_hm`, `Random.bernoulli`, and `Stats.percentile`/`quantile`.

### Refinements inside containers, callbacks and folds

A refinement may also sit inside a type argument, on a callback, or on a
fold's accumulator. Each form has its own section further down:

| Form | Meaning | Section |
|---|---|---|
| `List({Int \| _ > 0})` | every element is positive | [Element refinements](#element-refinements-refining-what-a-container-holds) |
| `Assoc({x : k \| true}, {y : v \| y > x})` | every value is bigger than its key: one slot mentions the other | [Relational element refinements](#relational-element-refinements) |
| `pred : a -> Bool[p]` returning `List(a[p])` | every element of the result passed `pred` | [Abstract refinements](#abstract-refinements-filter-keeps-what-its-predicate-says) |
| `keep : k -> v -> Bool[p]` returning `Map(k[p], v[p])` | every key and value of the result passed `keep` together | [Two arguments](#two-arguments-a-relation-between-sibling-slots) |
| `fn (acc : {Int \| _ > 0}, x) -> …` passed to a fold | the accumulator stays positive: checked at the start and at every step, then a fact about the result | [An annotated accumulator](#an-annotated-accumulator) |
| `@[assume]` on a function whose return refines its elements | the element fact is assumed, not proved, and counted as `trusted` | [`Map.filter` carries it, assumed](#two-arguments-a-relation-between-sibling-slots) |

```march
type Assoc(k, v) = ANil | ACons(k, v, Assoc(k, v))

fn need_pos(k : {Int | _ > 0}) : Int do k end
fn sum_pos(_xs : List({Int | _ > 0})) : Int do 0 end
fn need_arel(_a : Assoc({x : Int | true}, {y : Int | y > x})) : Int do 0 end
fn need_vals(_m : Map(String, {Int | _ > 0})) : Int do 0 end

fn rel_ok() : Int do need_arel(ACons(1, 2, ANil)) end     -- proved
fn rel_bad() : Int do need_arel(ACons(5, 2, ANil)) end    -- violation: the entry (5, 2)

fn kept(ys : List(Int)) : Int do
  sum_pos(List.filter(ys, fn y -> y > 0))                  -- proved
end

fn vals(m : Map(String, Int)) : Int do
  need_vals(Map.filter(m, fn _k -> fn v -> v > 0, Map.str_cmp))   -- proved (assumed entry fact)
end

fn counted(ys : List(Int)) : Int do
  let s = List.fold_left(ys, 1, fn (acc : {Int | _ > 0}, _x) -> acc + 1)
  need_pos(s)                                              -- proved: the annotation holds
end
```

### Refined session payloads

A protocol step may refine its payload. The sender is obliged at the send, like a
call argument, and the receiver gets the refinement as a fact about the value it
binds. This holds for `Chan.send` / `Chan.recv` and for `MPST.send` / `MPST.recv`.
It is the session twin of an actor message's refined parameter, which is obliged
where the message is built.

```march
type Client = Client
type Server = Server

protocol Ping do
  Client -> Server : {Int | _ > 0}
end

fn need_pos(k : {Int | _ > 0}) : Int do k end

fn client(c : Chan(Client, Ping)) : Unit do
  Chan.close(Chan.send(c, 0))      -- violation: `0 > 0` is never true
end

fn server(c : Chan(Server, Ping)) : Int do
  let (v, c2) = Chan.recv(c)
  Chan.close(c2)
  need_pos(v)                      -- proved: the protocol promises `v > 0`
end
```

The state comes from the channel's type, step by step, so a refinement on a later
step is checked at the send that reaches it. Nothing checks a payload at run time:
a peer outside the checked program is trusted (run-time monitors are a separate
item, `specs/todos/2026-11-06-protocol-runtime-monitors.md`).

---

## How Checking Works: Definite Failure

March reports a refinement violation **only when it can demonstrate one**.
This "definite-failure" stance is the heart of the design:

- The value **always** satisfies the predicate → **pass**, silently.
- The predicate is **demonstrably violated** → **compile error** with a
  counterexample. There are two routes to a demonstration: the solver proves
  the predicate can never hold, or the checker finds a concrete input, *runs
  it*, and watches the contract fail (see
  [Counterexamples](#counterexamples-the-failing-input-in-source-terms)).
- Neither is established (the value is unknown, the solver is unsure, and no
  failing input was found) → **skipped**, silently.

```march
fn take_pos(n : {Int | _ >= 0}) : Int do n end

take_pos(-3)                     -- error: -3 can never be >= 0
take_pos(5)                      -- pass

fn f(k : Int) : Int do
  take_pos(k)                    -- skipped: k is unknown, might be >= 0
end
```

The consequence: **no false positives, by design, but incomplete.** The
checker never flags correct code, and never blocks a build over something it
can't disprove. It also won't *prove* everything you might hope; facts it can't
establish are conservatively let through. This trade is intentional: a
refinement checker that cries wolf is one developers turn off.

---

## Counterexamples: the failing input, in source terms

A refutation is only useful if you can act on it. When March reports a
violation it names a **concrete input**, and — for a function body — the value
that input actually produced:

```march
fn bump_progress(pct : {Int | _ >= 0 && _ <= 100}) : {Int | _ <= 100} do
  pct + 1
end
```

```
`bump_progress` does not satisfy its return type constraint on all code paths.

The return type requires:

    _ <= 100

but bump_progress(100) returns 101.

3 |   fn bump_progress(pct : {Int | _ >= 0 && _ <= 100}) : {Int | _ <= 100} do
      ^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^

    Every branch must produce a return value satisfying `_ <= 100`.
```

`bump_progress(100)` is not a solver artifact and not a random probe: it is
the *one* input that breaks this function, and it sits exactly on the
boundary — the case a reviewer skims past and a test suite forgets. The
checker decoded the solver's model into a real March value, **called
`bump_progress(100)` through the interpreter**, and observed `101` come back
and fail the predicate. Everything it prints, it ran.

Off-by-one errors are where this pays off most, because the counterexample
*is* the edge case:

```march
fn next_slot(i : {Int | _ >= 0 && _ < 16}) : {Int | _ < 16} do
  i + 1
end
```

```
but next_slot(15) returns 16.
```

### Why execution, and not just the model

A verification condition is an *approximation* of your program: predicates the
checker cannot translate to SMT (a call it cannot see inside, symbolic float
arithmetic) are dropped from the query rather than guessed at. That keeps the
checker sound when it *proves* things, but it means a raw "here is a failing
input" model can describe a state your program never reaches:

```march
fn magnitude(x : Int) : Int do if x < 0 do 0 - x else x end end

fn always_one(x : Int) : {Int | _ >= 0} do
  if magnitude(x) >= 0 do 1 else x end     -- the else branch is unreachable
end
```

`magnitude` carries no contract, so the guard says nothing the solver can use
and it is dropped; the solver then happily "refutes" the contract through the
`else` branch. Printing that model would
be a false positive on correct code — the exact failure mode this design
exists to avoid. Running the candidate returns `1`, the predicate holds, the
model is discarded, and **the checker stays silent.**

The rule is therefore simple, and worth trusting: **every counterexample you
see was executed and observed to fail.** Candidates that cannot be executed —
a function needing real I/O, one that diverges, a value the checker cannot
construct — are not reported at all; the obligation stays skipped, exactly as
before.

### Witnesses respect your other contracts

A counterexample is only fair if the function actually promised to handle it.
Witness inputs must satisfy the parameters' own refinements:

```march
fn scale(x : {Int | _ > 0}, y : {Int | _ > 0}) : {Int | _ > 100} do
  x * y
end
```

```
but scale(1, 1) returns 1.
```

`scale(0, 0)` would be a simpler refutation, but `0` is excluded by
`{Int | _ > 0}`, so it is never blamed.

Witnesses are also **shrunk** to the smallest failing input rather than
whatever the solver happened to pick, and that is often the most informative
number in the diagnostic — it is the *threshold* at which the contract starts
failing:

```march
fn backoff_ms(attempt : {Int | _ >= 0}) : {Int | _ <= 30000} do
  attempt * 1000
end
```

```
but backoff_ms(31) returns 31000.
```

Every attempt count from 31 up violates the cap; the report names the first
one, so the fix (clamp at 30) reads straight off the diagnostic. Shrinking is
deterministic, so the same program reports the same counterexample every time
— which is also what lets tests pin the exact text.

Note that `x * y` never reaches the solver at all. When a contract falls
outside the checkable fragment, March probes a small battery of inputs through
the same execute-and-check pipeline; a confirmed failure is reported, and
finding nothing leaves the obligation skipped. So a contract that is
unprovable *and* true — `{Int | _ > 0}` over `x * x + 1` — stays silent rather
than being guessed at in either direction.

### Structured values print in source syntax

Records, lists and constructors are rendered the way you would write them, so
a counterexample can be pasted straight into a test:

```march
type Config = { port : Int, workers : Int }

fn with_port(cfg : Config, p : Int) : {v : Config | v.port >= 1024} do
  { port: p, workers: cfg.workers }
end
```

```
but with_port({ port: 0, workers: 0 }, 0) returns { port: 0, workers: 0 }.
```

At a **call site**, the example names the caller's own variables:

```march
fn median(xs : {List(Int) | len(_) > 0}) : Int do 0 end

fn report(samples : {List(Int) | len(_) == 0}) : Int do
  median(samples)
end
```

```
refinement violation: argument `xs` of `median` does not satisfy precondition
`len(_) > 0` (e.g. samples = [])
```

`samples = []` is the value itself; the pre-2026-08-30 rendering was
`len(samples) = 0`, a fact *about* the value that you then had to work
backwards from.

### Where counterexamples appear

| Site | What the diagnostic adds |
|---|---|
| Return contract | ``but bump_progress(100) returns 101.`` |
| Call-site precondition | ``(e.g. samples = [])`` |
| `cap no_panic` division | ``(e.g. count = 0)`` |

Counterexamples come from the two sites that emit diagnostics: the
**definition** (return contracts over `Int`/`Bool`/`Float`/records) and the
**call site** (preconditions of any checkable type, `List` and `String`
included). A return refinement over a collection takes the Tier 2 structural
induction path instead (see [Limitations](#limitations)). It reports a
contract it can show never holds only once the interpreter reproduces the
failure, and then with the failing call (`but f([]) returns [].`); a contract
it can neither prove nor refute is a recorded skip, which `cap verified` makes
an error.

---

## Path Sensitivity: Guards Establish Facts

A guard you write becomes an assumption the solver can use. The then-branch
learns the condition; the else-branch learns its negation:

```march
fn get(xs : List(Int), i : Int) : Int do
  if i >= 0 && i < List.length(xs) do
    at(xs, i)          -- ok: the guard proves BOTH halves of the precondition
  else
    0
  end
end
```

(`len` is a measure name usable only inside a `{...}` refinement predicate,
not a callable in ordinary code (verified live, 2026-07-22); use
`List.length` in a plain guard expression like the one above.)

### `List.length` is an alias of the `len` measure

The guard above is a real proof, not a skip. The checker treats the
**qualified** `List.length` as an alias of the `len` measure, so
`i < List.length(xs)` establishes exactly the fact `i < len(xs)` that `at`'s
precondition asks for. Verified 2026-07-28: `--refine-report` on that program
reports `1 proved, 0 violated, 0 trusted, 0 skipped` for user code.

Until 2026-07-28 the two were unconnected symbols and the guarded call was
silent because it was *skipped*, not because it was verified. That is fixed; the
corpus brackets it from both sides (`accept/t118`, `reject/t117`), because an
accept-only witness exits 0 either way and so cannot tell a working guard from a
contract that checks no property.

**The alias also applies to an argument and a `let`** (since 2026-10-26), not
only to a guard. `need_nn(List.length(xs))` is checked as `need_nn` of
`len(xs)`, so it proves, and `need_pos(List.length(xs))` proves exactly when
`xs` is known non-empty (`xs : {List(Int) | len(_) > 0}`, a guard, a literal);
otherwise it is a skip. Arithmetic over it reflects too
(`List.length(xs) + 1`). `let n = List.length(xs)` records `n == len(xs)`, so

```march
let n = List.length(xs)
if i >= 0 && i < n do List.nth(xs, i) else 0 end   -- proved
```

and rebinding `xs` or `n` before the use retires the fact.

The alias is intentionally narrow, because attaching `len`'s meaning to the wrong
function would manufacture false positives:

- **Only the qualified `List.length`.** A bare `length` is left as-is.
- **Only while it is the standard library's own.** The stdlib is identified by
  the source files the compiler actually loaded, so it works the same from a
  repo checkout, an installed `share/march`, or a `MARCH_STDLIB` pointing
  anywhere.
- **Withdrawn for the whole compilation unit** if anything in it could make that
  spelling denote a different function: a program defining its own
  `List.length`, a vendored or forked `List` arriving through `MARCH_LIB_PATH`,
  or rebinding `List` via `alias`/`use`. In those cases the obligation goes back
  to unprovable-and-skipped, which is the pre-alias behaviour.

  **The gate is unit-global, and the unit is bigger than the file you are
  editing.** `bin/main.ml` prepends the entire standard library to every
  compilation, and `MARCH_LIB_PATH` adds every `.march` file in every dependency
  directory. One real competitor anywhere in that set disables the alias for
  the whole program, including in files that never mention it. This is a real
  coverage cost, accepted intentionally: deciding whether a competitor could
  actually win at a given call site needs a resolver this pass does not have,
  and the errors are asymmetric: over-withdrawing loses a proof (silence),
  under-withdrawing puts a wrong fact in the assumption set and reports correct
  code, which is the cardinal sin.

- **A glob import RESOLVES its target instead of assuming the worst** (since
  2026-07-29). `import Foo` / `use Foo.*` withdraws the alias only if `Foo`
  actually provides a competing member, decided by walking the compilation
  unit's own module structure (a `use` inside the target is followed
  transitively, under a fuel bound); an unresolvable path, or exhausted fuel,
  still withdraws. Before this, the mere presence of a glob was enough; and
  since `stdlib/system.march` includes a single `import Process` and the stdlib
  is prepended to everything, the alias was withdrawn for **every March program
  yet compiled**. The feature was inert in production and the suite stayed
  green, because a skipped obligation exits 0 exactly as a proved one does; only
  a REJECT witness (`reject/t117`) and the `--refine-report` proof *floor* can
  see the difference.

- **A selector-less `use X.List` RESOLVES its target too** (since 2026-07-31).
  The `UseSingle` form used to withdraw purely syntactically on its last path
  segment, while the glob forms already looked. Measured cost (obligation
  ledger, `MARCH_LIB_PATH` fixture): one nested `use Extras.Deep.List` in a
  dependency module (with a target that had **no `length` member at all**, so it
  could not make `List.length` denote anything non-stdlib at any call site)
  flipped an entry program's obligation from `1 proved` to `1 skipped
  (alias-withdrawn)`, program-wide. Now the use's target is resolved (from
  every module scope of the unit, **all** matches; which resolution the real
  resolver would pick is exactly the question this pass cannot answer) and the
  alias is withdrawn only if some match provides a member with the aliased
  name, where "provides" is fail-closed: direct members in every form the
  member gate counts, plus the target's own use-forms (`use Y.{length}`
  re-exports count; an unenumerable glob inside the target counts; an
  unresolvable path counts). Soundness does not rest on resolver semantics:
  rebinding `List` to a module that verifiably provides no member named `length`
  cannot make `List.length` resolve to a non-stdlib function anywhere. A
  target that provides it via a direct member decl is a `mod List` containing
  that member, which the member-definition gate withdraws independently, so
  this narrowing by itself stands guard over the re-export and unresolvable
  shapes. `alias … as List` and `import X.{List}` still withdraw
  unconditionally: no measured cost has implicated them, and each narrowing
  in this gate must pay its own way.

- **A `use`/`alias` competes only when it is the *program's*** (since
  2026-07-29). The rebinding side now ignores declarations with a span in a
  standard-library source file, exactly as the member-definition side always
  has: an `import` inside `mod System` binds names in System's own body, not
  in the module being checked. This is conjoined with the resolution rule
  above, not substituted for it: a glob withdraws only when it is the
  program's own **and** its target verifiably provides a competitor. Both are
  over-approximations of "really competes", so their intersection still
  contains every real competitor; neither weakens the other's test.

The same treatment applies to strings; see
[String Refinements](#string-refinements).

`match` arm guards (`when`) work the same way. An `assert(p)` acts as an
**assume**: it injects `p` as a fact for the code that follows:

```march
fn g(i : Int) : Int do
  assert(i >= 0)
  take_pos(i)          -- ok: the assert established i >= 0
end
```

Use `assert` as the escape hatch for facts the checker can't derive on its own
(it's the place a hand-proved lemma lives).

A guard may also read a **record field** (`if c.port >= 1 do serve(c)`); see
[Refining a record over its fields](#refining-a-record-over-its-fields).

### A qualified spelling in a predicate now works (narrow desugar slice)

The alias above applies in a **guard**: ordinary code the desugarer rewrites.
Until 2026-08-03 it did **not** hold inside a **predicate**, the `{T | … }`
itself:

```march
fn inner(xs : {List(Int) | List.length(_) > 0}) : Int do …   -- used to enforce NOTHING
fn inner(xs : {List(Int) | len(_) > 0}) : Int do …           -- always enforced the contract
```

Refinement predicates were never run through the expression desugarer, so
`List.length` stayed a field-access chain rather than the dotted variable the
alias keys on, and the obligation the contract looked like it generated was
simply skipped, silent by default. From 2026-07-30 this shape **warned**
instead of compiling silently, naming the spelling found and the bare `len`
that works; that warning was intentionally sized to fix the *silence*, not the
capability gap (see `specs/progress/2026-07-30-refine-qualified-spelling-in-predicate-warns.md`).

As of 2026-08-03, `Desugar.desugar_ty` (`lib/desugar/desugar.ml`) closes the
capability gap for the specific case that motivated the warning: a **narrow**
slice that flattens a module-path call head (`List.length(_)`) found inside a
`TyRefine` predicate into the dotted form the alias keys on: the *same*
flattening `Desugar.desugar_expr`'s own `EField` arm already applies to an
ordinary call head, and no more. No pipe desugaring, no multi-head-fn
desugaring, no other expression-desugarer infrastructure runs over the predicate.
It is wired into every site a surface `ty` can carry a `TyRefine`: fn
param/return types, `let`-binding annotations (a top-level `let` and a
block-level `let` alike: the `DLet` decl arm and the `ELet` expr arm both
call it), `EAnnot`, and record/variant field types.

When the alias is live (no competing `List.length` in scope, the ordinary
case), the qualified spelling now means exactly what `len` means: `inner([])`
above is rejected as a real precondition violation, and the warning
correctly stops firing (no shape left to warn about). When a unit has
[withdrawn the alias](#listlength-is-an-alias-of-the-len-measure) by defining
its own competing `List.length`, the qualified spelling still enforces
no contract (correctly, since the alias truly does not apply there), and the
warning still fires, still recommending `len`:

```
`List.length` is a qualified call inside a refinement predicate. This
spelling is never reflected here, so the refinement enforces nothing. Use the
bare spelling `len` instead.
```

(The withdrawn case is reached through a different `warn_predicate_expr` arm
than the live case (the flattened spelling arrives as a plain dotted `EVar`
either way, but only fails `known_predicate_fn` when the alias is down), and
both arms share one `warn_qualified_call` fix-suggestion builder specifically so the
message doesn't degrade to the generic "not a measure" wording in the
withdrawn case.)

The same applies to the other qualified measures: `String.byte_size` inside a
predicate now means `len` under the same conditions.

Two limits remain, both intentional and unaffected by this change: the narrow
slice only touches an `EField` chain that bottoms out at a bare,
zero-arg, uppercase module `ECon`, exactly mirroring what `Desugar.desugar_expr`
itself flattens for an ordinary call head:

- A record **field** call (`{Cfg | c.cb(1) > 0}`) still enforces no contract and
  is still not reported as a qualified call; treating it as one would offer
  the field name as a false "bare spelling."
- A receiver that is itself a call (`f(x).g(y)`) is still not rendered as a
  path and stays silent.

Measurement behind this: a stdlib-wide `--refine-report` sweep (all 112
modules, before-the-fix binary vs. post-fix binary, file-copy revert, no
`git stash`) came back **an exact binary match**, because no stdlib predicate uses a
qualified spelling. The instrument was confirmed non-vacuous on the motivating
repro instead: before the fix, `{List(Int) | List.length(_) > 0}` records
`0 proved, 0 violated, 1 skipped`; post-fix, the same program against an
empty-list call records `0 proved, 1 violated, 0 skipped`: the obligation
went from silently skipped to truly checked. See
`specs/progress/2026-08-03-refine-desugar-predicate-qualified-spelling.md`
for the full writeup, including why the task's originally-scoped anchor site
(`Desugar.respan_ty`'s `TyRefine` arm) turned out to be dead code for this
path: it is reachable only through derive-expansion span uniquification, not
through ordinary function-signature desugaring, which is why the fix lives in
a new `Desugar.desugar_ty` instead.

### A refinement in an interface signature enforces no contract

The predicate above is at least *reached* by the checker. A refinement written
in an **`interface` method signature** is not reached at all:

```march
interface Runner(a) do
  fn run : a -> {Int | _ > 0} -> Int    -- enforces NOTHING
end
```

No code in `lib/refinecheck` reads a method declaration's type: the pass's
`interface` arm descends only into a method's **default body**, and the other
walks that visit an interface read method *names* only. Nor does the front end
carry the predicate anywhere: when the desugarer injects a default method into
an `impl`, it synthesises that function with no return annotation and with
parameters taken from the default lambda, which carry no annotations either. So
the predicate obliges no call site **and** lets no body assume anything: a
*missing* check rather than an unsound one, but a silent one, and the contract
reads exactly like a working one.

Since 2026-07-30 this **warns**, naming the method and the spelling that works:

```
the interface signature of `run` carries a refinement, which enforces nothing:
an interface method signature is never read by the refinement checker, so no
call site is obliged by this predicate and no body may assume it. Write the
refinement on the corresponding `impl` method's own signature instead — …
```

The fix is the `impl` method's own signature, and it is given for **both
positions** because they are enforced under different conditions:

```march
interface Bumper(a) do
  fn bump : a -> Int -> Int              -- leave the signature unrefined
end

impl Bumper(Box) do
  fn bump(_b : Box, n : {Int | _ > 0}) : Int do n end   -- enforced here
end
```

- A refinement on the `impl` method's **return type** is always checked: the
  postcondition check runs on every method body unconditionally.
- A refinement on a **parameter** is enforced only when the method name is
  **unambiguous**: exactly one `impl` defines it and no top-level `fn` shares
  the name. Otherwise a call resolved by name cannot tell which contract
  applies, so the contract is adopted in no place and the body is traversed with the
  parameter refinements stripped. (The full adoption rule is under
  [`@[trusted]`: a scoped, conspicuous escape hatch](#trusted-a-scoped-conspicuous-escape-hatch),
  in the "What 'traversed' does and does not buy you" note.)

The typechecker accepts a refined `impl` parameter against a plain type in the
interface, so following this advice needs no change to the interface; and the
resulting contract really is enforced: `bump(Box(1), 0 - 5)` is a refinement
error.

Outside `cap verified` this is a warning rather than an error on purpose: the
shape compiles today, and the bug being fixed is the *silence*. Making an
interface signature actually enforce (obliging every call dispatched through
the interface and checking it against every `impl`) is a much larger change
and stays open in `specs/todos/`. Witnessed by `accept/t137` (its exit code
is the point: it pins that the program stays exit 0 outside `cap verified`)
and by `test_refinecheck.ml`'s `interface-signature-refinement` suite, which
pins the warning text, the return-position case, and a false-positive control
that a refinement on an `impl` method is *not* reported as inert.

**Under `cap verified` this is an error.** Decided 2026-08-03
(`specs/progress/2026-08-03-cap-verified-interface-signature-decision.md`):
`cap verified`'s escalation infrastructure otherwise fires only on undischarged
*obligations*, and an inert interface signature raises none, so this is new
infrastructure rather than a flipped flag. But the mode's whole promise is "if it
compiles, it is proved," and every other inert-refinement shape this project
has found (the qualified-spelling case above, `sig`/`extern` signatures below)
already warns specifically because silence was assessed as the greater harm. An inert
`interface` signature under `cap verified` is exactly the shape the
capability exists to catch:

```march
mod P do
  cap verified
  interface Runner(a) do
    fn run : a -> {Int | _ > 0} -> Int    -- ERROR under cap verified
  end
  fn main() : Int do 0 end
end
```

exits 1 with the same message, promoted to an error. Outside `cap verified`
the fixture above is unaffected and still exits 0 with a warning, pinned by
the paired tests in `test_refinecheck.ml`'s `interface-signature-refinement`
suite.

### The same applies to a `sig` or an `extern` signature

Two further declaration forms carry a type the checker never reads, and both
were silent until 2026-07-31:

```march
sig Store do
  fn put : Int -> {Int | _ > 0}          -- enforces NOTHING
end

extern "c" : Cap(IO.Foreign) do
  fn take(n : {Int | _ > 0}) : Int = "take"   -- enforces NOTHING
end
```

Both now **warn**, and the two messages say intentionally different things,
because the reasons are not the same and one fix would be wrong advice for
the other position:

- A **`sig`** refinement is only *unread*. A `sig` is an ascription: it
  constrains what a module exports, not what any particular function body does,
  so there is no function definition for the predicate to attach to and no call
  site that consults it. The fix is the module's **own `fn` definition**,
  where a parameter refinement obliges callers and a return refinement is
  checked against the body.
- An **`extern`** refinement cannot be honoured *in principle*. The callee is
  foreign C: there is no March body to discharge a claim about the value it
  returns, and *assuming* such a claim would be **unsound** rather than only
  missing. So the fix is not "move it somewhere it gets checked"; it is a
  March **wrapper** that includes the *parameter* refinement (where call sites
  really are obliged), with the foreign *result* checked at run time rather
  than taken on faith from its type.

Both an extern's parameters and its return type are inspected; they are
separate positions and a check covering only one would stay silent on the
other.

As above, these are warnings and not errors on purpose: the shapes compile
today and the bug is the silence. Making a `sig` ascription or an FFI
boundary actually *enforce* a refinement is a much larger question and stays
open. Witnessed by `accept/t140` (its exit code is the point, pinning that
all three shapes stay exit 0) and by `test_refinecheck.ml`'s
`sig-extern-refinement` suite, which pins both message texts, the
return-position extern case, and unrefined-signature controls for each form.

---

## A Parameter's Own Contract Is a Fact Inside Its Body

A **guard** and a **declared contract** are two different ways to establish the
same fact, and it matters which one you have. The section above is about the
guard: a runtime test you write (`if List.length(ys) > 0 do …`) becomes an
assumption for the branch it dominates. This section is about the other one: a
parameter with a *declared type* that includes a refinement is a promise the caller
already had to keep, and since 2026-07-29 that promise is an assumption inside
the function's own body. So contracts **compose** across a call boundary: a
function that requires a property can pass its own parameter on to another
function requiring the same property, with no guard at either site:

```march
fn inner(xs : {List(Int) | len(_) > 0}) : Int do 0 end
fn outer(ys : {List(Int) | len(_) > 0}) : Int do inner(ys) end
fn main() : Int do outer([1]) end
```

Both call sites are **proved**: `--refine-report` on that program reports
`2 proved, 0 violated, 0 trusted, 0 skipped` for user code (verified 2026-07-29). Before
this, `outer([1])` proved on the literal while `inner(ys)` was silently
*skipped*, so the practical upper limit was that a non-empty contract could not be
threaded any further than one hop. The stdlib's own contracts now compose the
same way, which is what makes them usable rather than decorative:

```march
mod Y do
  cap verified
  fn head_of(xs : {List(Int) | len(_) > 0}) : Int do
    List.head(xs)          -- proved from `head_of`'s own contract; no guard
  end
  fn main() : Int do head_of([1, 2]) end
end
```

That program exits 0 under `cap verified` (`2 proved, 0 violated, 0 trusted, 0 skipped`).

**Every refined form composes.** All verified 2026-07-29 at
`2 proved, 0 violated, 0 trusted, 0 skipped`: `Int` (`{Int | _ > 0}`), `Float`, `Bool`,
`String` (`{String | len(_) > 0}`), a record field
(`{v : Config | v.port >= 1}`), the built-in list `len`, a user `@[measure]`
over an ADT (`{Tree(Int) | size(_) > 0}`), and a **constructor tag**
(`{Option(Int) | is_Some(_)}`). The tag form composes only for the constructor
the caller actually promised: a caller declaring `is_None(_)` does not
discharge a callee wanting `is_Some(_)`; that call stays skipped. See
[Limitations](#limitations).

**Only the caller's own promise is loaded, and only what it actually entails.**
A *weaker* declared contract does not launder a stronger requirement: with
`outer(ys : {List(Int) | len(_) >= 0})` (true of every list), the same
`inner(ys)` is **skipped**, not proved and not reported
(`1 proved, 1 skipped`). This is the definite-failure stance holding, and it is
the false positive that matters most in this area, so the corpus brackets the
feature from both sides: `accept/t128` shows the composition, and
`reject/t129` shows the weak contract failing to launder while a real
violation on the same shape is still caught.

**The fact is retired the moment the name is rebound.** The promise belongs to
the parameter, not to the spelling, so shadowing it drops the assumption rather
than leaking it onto a different value:

```march
fn outer(ys : {List(Int) | len(_) > 0}) : Int do
  let ys = List.tail(ys)   -- this call IS proved from ys's own contract
  inner(ys)                -- skipped: the new `ys` promises nothing
end
```

A `match`-arm binder of the same name (`Cons(_, ys) -> inner(ys)`) retires it
identically. Both leave the call **skipped**, never falsely proved and never
falsely reported.

**A local `let` carries a fact forward only for an `Int` value of a simple
shape.** `let n = e` records `n == e` when `e` is an integer literal, a variable
the typechecker says is `Int`, `+`/`-` over those, `*` with one literal factor,
or an `if` whose arms are all of those (recorded as a case split on the guard).
A call's proved return refinement reaches its `let`-bound result as well. So

```march
let u = 5
let v = u
take_pos(v)      -- proved
```

Any other type carries nothing: `let u = [1, 2]` then `inner(u)` against
`{List(Int) | len(_) > 0}` is skipped, and so is `let b = true` against a
`Bool` refinement. Pass the value directly, or restate the fact with `assert`.

---

## Postconditions

A refined return type is checked on **every return path** of the function,
under the path/scope reaching it:

```march
fn clamp_low(n : Int) : {Int | _ >= 0} do
  if n < 0 do 0 else n end        -- both branches satisfy _ >= 0  ✓
end

fn bad(n : Int) : {Int | _ >= 0} do
  if n < 0 do n else 0 end        -- error: the n < 0 branch returns a negative
end
```

A postcondition is checked the same way a precondition is: a **compile
error** when it is demonstrably violated (the solver proves it can never hold,
or a [counterexample](#counterexamples-the-failing-input-in-source-terms) is
run and observed to fail), silent **proof** when it always holds, and a silent
**skip** when the checker can't decide either way. It also counts toward
[`--refine-report`](#counting-the-obligations---refine-report) (tagged
`postcondition` rather than `precondition` in the report's `by kind` line)
and, inside a `cap verified` module, an undischarged postcondition is a
compile error exactly like an undischarged precondition:

```march
mod Checked do
  cap verified

  fn cube(z : Int) : Int do z * z * z end

  fn mk(z : Int) : {Int | _ > 0} do
    cube(z) * 0 + 1 + cube(z) - cube(z)   -- error under cap verified: the
  end                                     -- return expression is unreflectable
end
```

Without `cap verified` the same `mk` compiles: its obligation is skipped
(`unreflectable-subject`), not reported.

`@[trusted]` rescues a postcondition the same way it rescues a precondition;
see [`@[trusted]`](#trusted-a-scoped-conspicuous-escape-hatch) below.

**What doesn't carry through:** proving a *plain* postcondition (as above) is
different from proving a **relational** one that relates a measure across an
operation (`size(insert(t, x)) == size(t) + 1`), which needs the checker to
supply an induction hypothesis at each structurally-recursive call. That
narrower, more powerful case is covered in [Limitations](#limitations), under
"Structural induction (Tier 2)".

---

## Postconditions Flow to Call Sites

A function's declared return refinement is a fact its callers can use. Both the
direct and the `let`-bound form are checked:

```march
fn neg() : {Int | _ < 0} do 0 - 1 end
fn takepos(n : {Int | _ >= 0}) : Int do n end

takepos(neg())          -- error: `neg` returns a negative, `takepos` needs >= 0

let c = neg()
takepos(c)              -- error: same, through the binding
```

Resolution follows the same rules as everything else: direct named calls,
across modules, through `alias` and `use`.

**Relational postconditions propagate too, by substitution.** A predicate that
mentions a parameter (`{Int | _ < n}`, `{Int | _ < len(xs)}`) is *relational*.
At a call site the call's arguments are substituted for the callee's parameters,
which restates the contract entirely in the caller's own terms:

```march
fn below(n : Int) : {Int | _ < n} do n - 1 end
fn takepos(k : {Int | _ >= 0}) : Int do k end

takepos(below(0))       -- error: `_ < n` instantiates to `_ < 0`, never >= 0
takepos(below(10))      -- fine: `_ < 10` can still be >= 0
```

Parameters are matched to arguments **positionally**, and substitution is
**simultaneous**: with `fn f(n : Int, m : Int) : {Int | _ < n + m}` called as
`f(m, 1)`, the result is `_ < m + 1` (the caller's `m`), never `_ < 1 + 1`.

Propagation is **skipped** (silently, and with no loss of soundness) whenever
the instantiation cannot be made exactly:

- the predicate mentions a name that is neither the refinement binder nor one of
  the callee's parameters;
- a parameter the predicate mentions has no corresponding argument (an arity
  mismatch, or an omitted defaulted argument);
- the predicate uses syntax the checker does not reflect;
- the callee has a *pattern* parameter, which is rewritten before this pass runs
  and so no longer includes the parameter names the predicate refers to.

A partially substituted predicate is never used: mixing the callee's and the
caller's namespaces is exactly how a false positive would arise here, so the
checker abandons the whole instantiation rather than guess at part of it.

The instantiated contract brings the caller's own facts about the names it
now mentions with it, so a relational return composes with the caller's
refinements:

```march
fn inc(x : Int) : {Int | _ > x} do x + 1 end
fn need_pos(k : {Int | _ > 0}) : Int do k end

fn go(n : {Int | _ >= 0}) : Int do need_pos(inc(n)) end   -- proved: inc(n) > n >= 0
```

A named return binder (`{r : Int | r > x}`) is renamed apart before the
arguments go in, so a caller variable that happens to be called `r` stays
the caller's `r`. An argument the checker cannot reflect (a call to a
function, say) drops the instantiated fact, and the obligation is skipped
rather than proved.

**A return whose tail is a call uses the callee's return too.** The function's
own postcondition is checked with the tail call standing for a value that
satisfies the callee's proved (or `@[assume]`d) return, instantiated at the
call's arguments, exactly as a call site's argument is:

```march
fn a(x : {Int | _ > 0}) : {Int | _ > 0} do x + 1 end
fn b(x : {Int | _ > 0}) : {Int | _ > 0} do a(x) end      -- proved from a's return
fn c(x : {Int | _ > 0}) : {Int | _ > 0} do b(x) end      -- and so on, in any order
```

A function never uses its own unproved return this way: a self-recursive tail
(`f(n - 1)`), or two functions that return each other's calls, stay skipped
(`unreflectable-subject`). A `let` bound to the call and then returned is
read the same way (since 2026-10-26), also through a chain of them and inside a
larger tail:

```march
fn b(x : {Int | _ > 0}) : {Int | _ > 0} do
  let r = a(x)
  r                     -- proved from a's return (`r + 1` too)
end
```

The binding is forgotten when its name, or a name its call mentions, is bound
again before the return (a later `let`, a `match` arm's pattern), so the call
is read at the arguments it really had.

**Only *proven* postconditions propagate.** A declared return refinement
becomes an assumption at call sites only when the definition side actually
*proved* it: every return path of every clause discharged as verified. A
postcondition the checker can neither prove nor refute stays perfectly legal at
the definition (rejecting it would flag correct-but-unprovable code), it simply
does not travel: callers learn no fact from it.

This is not a stylistic preference, it is what keeps the no-false-positives
promise. A propagated fact is *added* to the assumptions a call-site query
proves against, so a false assumption makes a violation easier to "prove": a
stale `{Int | _ < 0}` on a function that in fact returns `6` would flag the
perfectly correct call `takepos(score(5))`. Only facts that are true may be
assumed. The cost is incompleteness (a postcondition with a body opaque to
the solver buys its callers no facts), which is the safe direction and the trade
this checker makes everywhere else.

---

## Where Refinements Resolve

Refinement checking follows the same name resolution as the type checker:
**direct named calls**, across modules, through **`alias`** and **`use`**:

```march
mod App do
  use Lib.{take_pos}          -- imported name resolves to Lib.take_pos
  alias Lib.Inner as I        -- alias resolves to Lib.Inner.*

  fn run() : Int do
    take_pos(-1)              -- error: resolved + checked against Lib's precondition
    I.helper(-1)             -- error: alias-qualified call checked too
  end
end
```

A bare call binds to the nearest enclosing module that defines it (with
shadowing), so a local helper is never confused with a same-named function
elsewhere. Resolution is scope-aware about imports: at each enclosing scope the
checker consults that scope's own definition and then that *same* scope's
`use`-imports before falling outward. So a `use` written **inside** a nested
module beats an enclosing module's own definition of the same name, matching
how the call really dispatches, while an enclosing module's `use` still loses
to a nested module's *own* definition: an import never reaches in and
overrides a local one.

```march
mod Outer do
  fn take_pos(n : {Int | n >= 0}) : Int do n end   -- Outer's own contract

  mod Inner do
    use Lib.{take_pos}                              -- Lib's take_pos, unrefined

    fn go() : Int do
      take_pos(-1)   -- resolves to Lib.take_pos, NOT Outer's: no error
    end
  end
end
```

Checking this call against the enclosing `Outer.take_pos` instead would be a
false positive on correct code, since `Inner.go` never actually calls it. (This
was a live false positive until 2026-07-31; see item 6 in
[Open holes](#open-holes-stated-as-of-2026-07-29).)

---

## Practical Rules

1. **Refine the contract, not the convenience.** Add `{Int | _ > 0}` where a
   non-positive value is a real bug (a chunk size, an unguarded divisor), not
   to every `Int`. Many March APIs already clamp defensively and have no real
   precondition.
2. **Guard, then call.** A precondition you can't satisfy with a literal is
   discharged by an `if`/`when` guard right before the call.
3. **Reach for `assert` as your lemma.** When you *know* a fact the checker
   can't derive, `assert(p)` makes it available, and documents the assumption.
4. **Annotate measures you'll reason about.** A `@[measure]` only earns its
   keep if a predicate mentions it; keep them total, exhaustive, and structural
   so they pass the gate.

---

## Measures: Refining over Data Structures

A predicate can call your own functions. The checker knows what such a call
means because it **reflects** the function: it reads the function's body and
uses it as the function's meaning in the logic. The built-in `len` is one such
function over lists:

```march
fn at(xs : List(Int), i : {Int | _ >= 0 && _ < len(xs)}) : Int do ... end
```

### Reflection: your functions in predicates

A function is reflected automatically when all of these hold. There is nothing
to annotate.

- It **terminates**, with a structural certificate: every recursive call is on
  a part of the value it matched on. (A function that terminates only by a
  numeric measure is not reflected yet.)
- It has **no effects**: no printing, no actors, no `dbg`.
- No `/` or `%` except by a non-zero literal, and no typed hole. A `panic`,
  `todo` or runtime `assert` does not stop reflection: the function is then
  reflected only [where it does not panic](#functions-that-can-panic).
- Every `match` in it **covers every case**, guarded arms included.
- It calls only reflected functions, constructors, the arithmetic,
  comparison and Boolean operators, the Int bit operations and `hash`.
- It takes no function as a parameter and makes no lambda, except as described
  under [Functions that take functions](#functions-that-take-functions) below.
  An interface constraint (`when Hash(k)`) is not a value and does not count.
- Its parameters and result are `Int`, `Bool`, `Float`, `String`, data types
  (lists, options, your own types), records, tuples or type variables, and it
  does not return `Unit`.
- It is not marked `@[opaque]`, `@[assume]` or `@[trusted]`, and its name is not
  one predicates already give a meaning (`len`, the set words, `is_<Ctor>`).

The standard library is reflected under the same rules.

Here `is_small` is reflected, so the path fact `is_small(n)` tells the checker
`n < 10`:

```march
fn is_small(n : Int) : Bool do n < 10 end

fn need_small(n : {Int | _ < 10}) : Int do n end

fn f(n : Int) : Int do
  if is_small(n) do need_small(n) else 0 end   -- proved
end
```

A reflected call may appear in a predicate, as an argument, or as the value of
a `let`:

```march
fn inc(n : Int) : Int do n + 1 end

fn idx(i : {Int | _ < inc(3)}) : Int do i end
fn need(x : {Int | _ == 2}) : Int do x end

idx(3)            -- proved
idx(4)            -- rejected: 4 < inc(3) is false
need(inc(1))      -- proved
let r = inc(1)
need(r)           -- proved
```

Functions with several parameters, and functions that return a list or a
`Bool`, are reflected like any other.

**Floats, strings, records and tuples.**
- **A `Float`** is a value the checker knows nothing about. Each float
  operation (`+.`, `<`, `==` and the rest) is an unknown function of its
  arguments. So `fn cls(f : Float, n : Int) : Int do if f < 0.0 do n else n end end`
  gives `cls(f, 2) == 2`, but `hk(0.5) == 1` for
  `fn hk(f : Float) : Int do if f < 1.0 do 1 else 2 end end` is not proved. Nothing
  is ever concluded from what a float comparison returns, so NaN and `-0.0` cannot
  mislead it.
- **A `String`** is known only by its length in bytes (`len`, `string_byte_length`).
  Each string literal in a body is one value with that length, different from
  every other literal, and the same value as that literal in a predicate. With
  `fn tag(n : Int) : String do if n > 0 do "a" else "b" end end`, both
  `tag(1) == "a"` and `tag(1) != tag(0)` are proved.
  Two things more are known: the order of two strings
  ([String order](#string-order-inside-a-reflected-function)) and four facts about
  `string_starts_with` ([below](#string_starts_with-inside-a-reflected-function)).
  Ten other string builtins are read as
  [unknown functions of their arguments](#other-string-builtins-unknown-functions-of-their-arguments).
- **A record** is its declared type: `p.x`, `{ x: n, y: m }`, `{ p with x: n }`
  and a `{ x, y }` pattern in a `match` or a `let` all translate. Records are
  matched to their declared type by their field names, so a function over a
  record is reflected only when exactly one declared record has those fields,
  with those types, and that record takes no type parameters. A `String` or
  `Float` field holds a string or float value as described above, in a record
  or a variant (`type N = { a : Int, s : String }`,
  `type Tag = Named(String, Int)`), so `un(mk(x)) == x` and `label(mk(x)) == "v2"`
  are proved for `fn mk(x : Int) : N do { a: x, s: "v2" } end`.
- **A tuple** works the same way: `(a, b)` builds one, and a `(a, b)` pattern in a
  `match` or a `let` takes one apart. A tuple or record literal may be passed to
  a reflected function in a predicate: `sw((5, 2)) == 3`, `px({ x: 1, y: 2 }) == 3`.

A variable of record type can be used in a predicate:
- a lemma's theorem can read its record parameter's fields: `px(p) == p.x + p.y`;
- a precondition can name another parameter's field: `n : {Int | _ > p.x}`;
- a record passed where the callee refines a record (`{Pt | _ == a}`, `{Pt | _.x > 0}`)
  is checked, and so is a reflected call that returns one (`need_x(bump(p))`);
- a return type can relate the result to a record parameter: `{Int | _ == p.x}`,
  `{Pt | _.x == p.y}`.

A record literal in a predicate needs no parameter to say its type when exactly
one declared record has those field names: `swp({ x: n, y: 1 }) == { x: 1, y: n }`.
When two records share the field names, the literal is not translated and the
obligation is skipped.

A variable of tuple type cannot be used in a predicate yet. So a lemma that takes
a tuple parameter, such as `swap(swap(t)) == t`, is not proved.

**Steps the facts decide, up to the fuel.** The checker uses each reflected
call's definition at the arguments it sees. When that produces another call,
the checker expands it too, but only if which branch it takes is already
**decided**, and only a limited number of steps deep. A branch is decided
when its argument is a constructor (or is known to equal one, from a `match`
arm, an earlier step or a fact in scope), or when its condition is a literal
comparison. So `len(cat([1], [2])) == 2` is proved:
- one step gives `Cons(1, cat(Nil, [2]))`;
- the inner `cat(Nil, [2])` is decided (its first argument is `Nil`), so it
  expands to `[2]`.

A branch whose condition calls another reflected function is decided by taking
that call's step first. With `fn pos(n : Int) : Bool do n > 0 end` and
`fn sgn(n : Int) : Int do if pos(n) do 1 else 0 end end`, a step through
`sgn(x)` where `x > 0` is known goes through `pos(x)`.

`len(cat(xs, ys)) == 2` with `xs` unknown is not proved: no step after the
first is decided. When a needed step is not taken, the obligation is reported
as unverified with the reason `reflect-fuel`.

**Fuel** is how many steps deep a chain through one function goes. The default
is 2: the call itself, and one decided step after it. `@[reflect(fuel: N)]` on a
function sets it from 1 to 8. A long literal list through `cat` needs a higher
fuel. `@[reflect(fuel: 1)]` turns a function back to one step. `@[reflect]`
also asserts that the function is reflected, and is the error
`invalid_reflect` if it is not. A query never takes more than 32 steps in
all; past that, the reason is `reflect-budget`.

**A call outside the function's domain says nothing.** When a reflected
function has refined parameters, its definition is used only where the
arguments satisfy them. For `fn pos(n : {Int | _ >= 0}) : Int do n end`, the
checker knows `pos(1) == 1` but nothing about `pos(0 - 1)`.

#### Functions that can panic

A function that can stop the program is reflected too: one that calls `panic`,
`todo`, `unreachable` or `exit`, or has a runtime `assert`. The checker knows
its value only on the paths that return. On a path that stops, the call has
**no definition at all**: nothing can be proved about its value there.

```march
fn pos(x : Int) : Int do
  if x < 0 do panic("negative") else x + 1 end
end

@[lemma]
fn pos_value(x : {Int | _ >= 0}) : {Unit | pos(x) == x + 1} do () end   -- proved

@[lemma]
fn pos_any(x : Int) : {Unit | pos(x) == x + 1} do () end                -- not proved
```

`pos_value` proves because its hypothesis `x >= 0` rules the `panic` out.
`pos_any` does not: for a negative `x` the checker has no equation for
`pos(x)`. Not `pos(0 - 1) == 0`, nor any other fact about that value, is
provable. A hypothesis is a refined parameter, as above, or the left side of
an `||` in the theorem (`x < 0 || pos(x) == x + 1`).

The rules:

- **A path that stops has no equation.** A `panic(..)` tail, and a `let` whose
  right-hand side panics, end the path. What a `panic` is given (its message)
  is not looked at, so it may call anything that has no effect.
- **A runtime `assert c` guards what follows it.** The rest of the block is
  known only where `c` holds.
- **A call of a function that can panic guards the path it is on.** If `f`
  calls `g` and `g` can panic, an equation of `f` whose path evaluates `g(a)`
  holds only where `g(a)` returns. The checker works out that condition from
  `g`'s own paths. When it cannot, because `g` is recursive and `g(a)` is not
  answered by `g`'s non-recursive paths, the path of `f` has no equation.
- **The exception is a path whose result is the call itself**, like the
  recursive arm of `List.nth`: `nth(Cons(h, t), n) == nth(t, n - 1)` for
  `n != 0`. It needs no condition. Where `nth(t, n - 1)` panics, so does the
  call on the left, and the equation only relates two values that no program
  ever sees. No value can be derived from it until a path that returns is
  reached.
- **A proof may not call such a function as a program would.** Inside a lemma
  (and an `assert ... by` block), a function that can panic may appear in an
  `assert`'s predicate and in the theorem, where it is a term of the logic. A
  call anywhere else (`let y = head(xs)`, a call in an `if` condition, an
  argument of another lemma) is `invalid_lemma` (L2): the checker would give
  the result the callee's declared contract, and that contract says nothing
  where the callee panics.
- **`@[measure]` stays total.** A measure that can panic, or that calls a
  function that can, is `invalid_measure`.
- **Not yet with a `Float` in the signature.** A function that can panic and
  takes or returns a `Float` (also inside a list, tuple or record) is not
  reflected, as before (`R4:calls panic`). The solver does not answer some
  queries about a `Float` function that is defined on only part of its
  inputs. `Stats.min_val` and `Stats.max_val` are such functions.

`--reflect-report` marks these functions `unfold, where it does not panic`.

Every equation the checker uses is therefore true of the function as it runs,
and the function's real values are a model of all of them. That is the
soundness argument: a proof never rests on a path that panics.

What this does **not** change: a function's declared return contract is still
checked only on the paths that return (a `panic` tail meets any contract), and
a call in ordinary program code still gets that contract for its result,
because code after the call runs only if the call returned.

When a proof goes through a second function, the checker unfolds the inner
call only if the facts in scope decide its branch **as written**. The
hypothesis `x >= 0` does not literally decide the test `x < 0`, so state the
inner fact first:

```march
fn plus(x : Int) : Int do pos(x) + 1 end

@[lemma]
fn plus_value(x : {Int | _ >= 0}) : {Unit | plus(x) == x + 2} do
  assert pos(x) == x + 1
end
```

The standard library's checked accessors are reflected this way. `List.head`,
`tail`, `nth`, `last`, `minimum_int` and `maximum_int` each have a law tying
them to their `Option` twin or to each other under the accessor's own
contract (`List.head_opt_is_head`, `tail_opt_is_tail`, `nth_opt_is_nth`,
`last_is_nth`, `head_opt_reverse_is_last`, `minimum_maximum_head`), and
`Queue.peek_front_is_head`, `Queue.peek_back_is_last` and
`Deque.peek_front_is_head` state the peeks of a non-empty queue with them.
Inside `list.march` itself a bare `nth` in a predicate is the checker's
built-in `nth`; `List.nth` names the function.

`MARCH_REFLECT_PARTIAL=0` turns all of this off: a function that can panic is
then not reflected, as before (`R4:calls panic`).

**Equality in a predicate is structural.** `a == b` in a predicate means "the
same value", for every type. A type with a hand-written `Eq` (one that, say,
compares only some fields) still gets structural equality in a predicate, and
the checker warns about it (`predicate_eq_structural`). Inside a reflected
body, `==` is the program's own `==`: structural for `Int`, `Bool`, `String`
and types whose `Eq` is derived all the way down, and an unknown function
otherwise (a hand-written `Eq`, anything holding a `Float`, a type variable).
An `Eq` that prints, panics or loops stops the function from being reflected.

**`Int` is mathematical.** The checker reasons about `Int` as the unbounded
integers. At run time `Int` is 63 bits, and `+`, `-`, `*` and negation stop the
program with a panic when the result does not fit. So the program never holds a
value the checker's arithmetic disagrees with: a fact such as `inc(n) > n` holds
wherever the program gets past the call, and at the largest `Int` the call panics
instead of returning. That is why a reflected function may overflow and still be
reflected: an overflow is a panic, never a wrong value.

The one operator that still wraps is `/` on the smallest `Int` by `-1`, which
returns the smallest `Int`. The checker reads `/` that way too:
`x / -1` is `-x`, except at the smallest `Int`, where it is the smallest `Int`. So
from `x < 0` the checker does not conclude `x / -1 > 0`.

The checker does not prove that no overflow happens. A module that must not
panic says `cap no_panic`, and then every `+`, `-`, `*` and negation has to be
proved in range ([Capabilities]({{ site.baseurl }}/docs/capabilities/)).

**Seeing what is reflected.** `march --check --reflect-report file.march`
prints one row per function: `reflected`, or the first rule that blocks it.
When a predicate calls a function that exists but is not reflected, the
warning names the reason:

```
`rev` is not reflected, so this refinement is not checked: it calls println (line 14). [refinement_unchecked]
```

`--refine-report-sites=all` marks a proof that used a definition with the
functions it used, for example `uses: is_small`.

**Opting out.** `@[opaque]` keeps a function's body out of the logic, so
callers see only its declared contract. Use it when a body is expected to
change and callers' proofs should not depend on it, or when unfolding it slows
checking. `@[opaque]` on a function that would not be reflected anyway draws
an `attribute_no_effect` warning.

A return proof can use an opaque call's proved return refinement to project
an `Int`, `Bool`, or record field, including a field of a nested record. The
projection can be direct or read a let-bound call. This applies to single-clause
module functions with explicitly typed, unrefined parameters.

**A parameter refinement may call a reflected function.** The function is then
reflected too, and its definition is used where the call in its refinement
holds:

```march
fn is_small(n : Int) : Bool do n < 10 end
fn f(n : {Int | is_small(_)}) : Int do n + 1 end
fn need_eq(a : Int, b : {Int | _ == a}) : Int do b end

fn g(n : Int) : Int do
  if is_small(n) do need_eq(n + 1, f(n)) else 0 end   -- proved
end
```

#### Functions that take functions

A function such as `List.filter` or `List.map` takes a function as an argument,
so it has no single definition. Each **call** of it with a lambda, or with the
name of a reflected function, does: the checker puts the lambda's body in place
of the parameter and gets a definition for that one call. So a function that
filters or maps with a lambda is reflected:

```march
fn pos(xs : List(Int)) : List(Int) do List.filter(xs, fn x -> x > 0) end
fn need_eq(a : List(Int), b : {List(Int) | _ == a}) : Int do 0 end

need_eq(Cons(1, Nil), List.filter(Cons(1, Nil), fn x -> x > 0))   -- proved
need_eq(Cons(2, Nil), List.map(Cons(1, Nil), fn x -> x + 1))       -- proved
```

A lambda may read the caller's variables. They become extra arguments of that
call's definition, so `above(xs, 3)` and `above(xs, 7)` are kept apart:

```march
fn above(xs : List(Int), k : Int) : List(Int) do List.filter(xs, fn x -> x > k) end
```

The function taking the function (call it `g`, with function parameter `p`) is
used this way when:
- every use of `p` in `g`'s body is a call `p(...)`, or passes `p` on in the same
  position of `g`'s own recursive call (`filter(t, pred)`);
- nothing in `g`'s body is named `p` again, and `g` makes no lambda itself;
- `p`'s parameter types carry no refinement (`p : {Int | _ > 0} -> Bool` is not
  used this way; an abstract refinement `a -> Bool[p]` is fine);
- `g` passes every other rule above, and is not part of a group of mutually
  recursive functions.

The argument at each such call must be:
- a lambda with the right number of parameters, none of them refined, whose
  body has no effect, cannot fail, makes no lambda, divides only by non-zero
  literals, and calls only reflected functions;
- or the name of a reflected top-level function.

A lambda bound by `let`, a local `fn`, a function parameter, or a function
returned by a call (`List.filter(xs, make_pred(3))`) is not used: its
definition is not fixed where the call is written. Recursion through a lambda
is the caller's: in `fn bad(n) = hd(List.map([n], fn x -> bad(x) + 1))` the
lambda's call of `bad` is `bad` calling itself, which does not terminate, so
`bad` is not reflected.

A predicate cannot call `g` itself (it cannot hold a lambda). `--reflect-report`
lists `g` as `specialised`, with the number of calls that got a definition. A
[lemma that takes a function]({{ site.baseurl }}/docs/lemmas/#lemmas-over-functions) can name
`g`: there `g` has one definition, for whatever pure function it is given. The
fuel of those calls is `g`'s: `@[reflect(fuel: N)]` on `g` is accepted.

**A body is part of its callers' proofs.** When a caller's proof uses a
reflected function's definition, an edit to that body can change the proof.
Nothing stale survives such an edit:

- Each reflected function has a **logic hash**: a hash of its source text, of
  whether it is reflected, and of how `==` reads at each type its body
  compares. A line inserted above the function does not change it; a body
  edit, losing reflectability, or switching a type from `derive Eq` to a
  hand-written `impl Eq` does. The solver cache key of every proof that used
  the definition names this hash, so a cached answer never outlives the body.
- `march --emit-llvm --dump-impl-hashes` writes a fourth column, the logic
  hash, or `-` for a function that is not reflected.
- **Hot code reload refuses a patch that changes a reflected function's
  body when a proof used that body**, even when its type is unchanged:
  `the body of f is part of its callers' proofs; redeploy, or mark it @[opaque]`.
  "Used" means some proof of the build unfolded the body to discharge a
  caller's refinement. A reflected function no proof unfolded can be
  hot-patched like any other function. Deploy a refused change with a
  restart, or mark the function `@[opaque]` so its body keys no caller's proof.
  Without the running build's manifest, forge cannot tell a dropped
  proof-used body from a type change, and warns instead of refusing.
- In the editor, with `MARCH_LSP_REFINE=1`, the language server shows
  refinement diagnostics for saved files. Saving `util.march` re-checks every
  open file whose proofs used a definition from it that changed, or that calls
  (directly or through other functions) a function whose refinement contract or
  reflectability changed, or whose contract names a function (`_ < size()`)
  whose body changed, without an edit to that file.

**Checking the checker: `--reflection-parity`.** `forge test
--reflection-parity` (or `march --check --reflect-parity file.march`) runs each
reflected function both ways on generated inputs: by its logic definition and
by the interpreter. Each call of a function that takes functions is checked
too, as the call itself (`List.filter[m.march:3:4]`), with its lambda's
captured variables among the inputs. The inputs include `0`, `1`, `-1`, the largest and smallest
`Int` and their neighbours. Any disagreement, or a reflected function that
panics on an input in its domain, fails the run: that is a compiler bug.
For a [function that can panic](#functions-that-can-panic) the rule is the
same where its definition gives a value: the program must return that value.
Where the definition has no case, the program may panic, and that input is not
compared.
A function whose arithmetic overflows at the boundary is reported `overflow?`:
the interpreter stopped with an overflow there, so that input has no value to
compare (above). A `ghost fn` that the interpreter cannot finish on an input
(a model that recurses once per unit of an `Int`, tried at the largest `Int`)
is not compared on that input: ghost code never runs, so its running time is
not a fault. The same in a function the program runs still fails the run. A reflected function the
net cannot run by its definition (a `Float` comparison, a parameter type with
no generator) is listed `not-compared` with the reason. A file whose ordinary
check fails is reported as a check failure, not a parity failure. A run that
compared no input at all prints `parity: NOTHING COMPARED`, and `forge test
--reflection-parity` fails on it. Example output:

```
parity  m.march  area  agree      100 inputs
parity  m.march  inc   overflow?  attempt to add with overflow at (4611686018427387903); 100 inputs compared
```

### `@[measure]`: insisting on reflection

`@[measure]` says "this function must be reflected". If it is not, the
compiler reports `invalid_measure` and names the first reason. So a later edit
that adds a `println` to a measure is an error, not a quiet loss of every proof
that used it:

```march
type Tree(a) = Leaf | Node(Tree(a), a, Tree(a))

@[measure]
fn size(t : Tree(a)) : Int do
  match t do
    Leaf          -> 0
    Node(l, x, r) -> 1 + size(l) + size(r)
  end
end

fn get(t : Tree(a), i : {Int | _ >= 0 && _ < size(t)}) : a do ... end
```

A measure of one data-type parameter with an `Int` or set result, like `size`,
is also given its recursion equations as quantified axioms, as before. The
solver then reasons about it **by structure** to any depth: it computes
`size(Node(Leaf, x, Leaf)) = 1`, so an out-of-bounds index into a literal tree
is caught, and `size(t) >= 0` is known for any `t`. Such measures may call
other measures and be mutually recursive (a `Tree`/`Forest` pair), and the
built-in `List` is modelled too. Any other `@[measure]` (several parameters, a
`Bool` or list result) is reflected like an ordinary function, one step at a
time. `@[opaque]` together with `@[measure]` is the error `reflect_conflict`.

### Lemmas: proving what one unfolding cannot

The checker expands only steps the facts decide. That is enough for
`cat(Nil, ys) == ys` or `cat([1], [2]) == [1, 2]`, but not for
`cat(xs, Nil) == xs` with `xs` unknown, which is true for every list and needs
induction to show. A **lemma** is how you supply that proof.

This section is the reference summary. [Lemmas]({{ site.baseurl }}/docs/lemmas/) is the
full guide: writing proofs step by step, reading `lemma_unproved`, fuel, and what
`forge test`, `forge doc`, `forge search --law` and the editor do with lemmas.

A lemma is a function marked `@[lemma]`. Its result type is `{Unit | P}`: `P`
is the theorem, and the body is the proof. The proof uses only what March
already has:
- `match` and `if` to split cases;
- a call of the lemma itself on a smaller value (the induction hypothesis);
- calls of other lemmas;
- `assert` for an intermediate step.

```march
fn cat(xs : List(a), ys : List(a)) : List(a) do
  match xs do
    Nil -> ys
    Cons(h, t) -> Cons(h, cat(t, ys))
  end
end

@[lemma]
fn cat_nil(xs : List(a)) : {Unit | cat(xs, Nil) == xs} do
  match xs do
    Nil -> ()
    Cons(_, t) -> cat_nil(t)
  end
end

fn need_eq(a : List(Int), b : {List(Int) | _ == a}) : Int do 0 end

fn f(xs : List(Int)) : Int do
  cat_nil(xs)
  need_eq(xs, cat(xs, Nil))   -- proved: the lemma's theorem holds here
end
```

**How a lemma is checked.** The theorem must hold at every place the body
returns, given what is known there: the branch taken, earlier lemma calls, and
earlier `assert`s. The recursive call `cat_nil(t)` gives `cat(t, Nil) == t` as
the induction hypothesis. The checker accepts it only when the recursion
provably terminates (here it is structural, on the tail) and the recursive
call meets the lemma's own preconditions. A lemma that proves is **admitted**.
A lemma that does not draws `lemma_unproved` (an error under `cap verified`),
and gives its callers nothing. A lemma whose theorem is false is an error,
`refinement_violated`, with an input that shows it: the checker runs the
theorem on the solver's counterexample, and reports it only when the theorem
really is false there.

```march
@[lemma]
fn nn(n : Int) : {Unit | n + n >= n} do
  ()
end
-- error: the lemma `nn` is false: its theorem `n + n >= n` does not hold at n = -1
```

**Calling a lemma.** A call on its own line, or as `let _ = l(...)`, adds the
theorem, instantiated at the call's arguments, as a fact for the rest of that
block, including the function's own refined `Int` result. A call elsewhere that
always runs first (a named `let`, a nested block, an earlier argument, an `if`
condition) gives the same fact; see [Lemmas]({{ site.baseurl }}/docs/lemmas/#a-call-gives-the-caller-a-fact).
The fact stays inside the branch the call is in. If the lemma's
parameters carry refinements, they are its hypotheses: each call has to prove
them, and a call that can't gives no fact (`lemma_unproved_call`).

**A function's own `Int` result sees the facts before it.** When the result
type is a refined `Int` and the usual return check leaves it unproved, the
checker walks the body and checks the result at each place it returns, as it
checks a call's precondition there: with the lemma calls, `assert`s and `let`s
before it, and a reflected call as the result unfolded.

```march
fn grow(n : {Int | _ >= 0}) : {Int | _ >= n} do
  twice_grows(n)     -- a proved lemma {Unit | twice(n) >= n}
  twice(n)           -- proved
end
```

A contract proved this way is a fact at the function's callers, as any proved
postcondition is. The walk needs one clause, and no binder in the body that
reuses a parameter's name. Other refined result types (`List`, `Bool`,
records) don't use these facts yet.

**`assert` in a lemma is a proof step.** Outside lemmas, `assert` is checked
at run time, and the checker assumes it afterwards. Inside a lemma nothing
runs, so an `assert` is checked statically, and it is assumed afterwards **only
if it was proved**. A step that can't be proved is reported, and the rest of
the proof goes on without it. `assert false` proves nothing.

Here is `rev(rev(xs)) == xs`. With the default fuel, its decided steps (such as
`rev(Cons(h, Nil)) == Cons(h, Nil)`) are taken automatically, so the five
`assert`s below are optional. They are kept to show the steps, and they are
what a proof needs at `@[reflect(fuel: 1)]`:

```march
fn rev(xs : List(a)) : List(a) do
  match xs do
    Nil -> Nil
    Cons(h, t) -> cat(rev(t), Cons(h, Nil))
  end
end

@[lemma]
fn cat_assoc(xs : List(a), ys : List(a), zs : List(a)) : {Unit | cat(cat(xs, ys), zs) == cat(xs, cat(ys, zs))} do
  match xs do
    Nil -> ()
    Cons(_, t) -> cat_assoc(t, ys, zs)
  end
end

@[lemma]
fn rev_cat(xs : List(a), ys : List(a)) : {Unit | rev(cat(xs, ys)) == cat(rev(ys), rev(xs))} do
  match xs do
    Nil ->
      cat_nil(rev(ys))
    Cons(h, t) ->
      rev_cat(t, ys)
      cat_assoc(rev(ys), rev(t), Cons(h, Nil))
  end
end

@[lemma]
fn rev_rev(xs : List(a)) : {Unit | rev(rev(xs)) == xs} do
  match xs do
    Nil -> ()
    Cons(h, t) ->
      rev_rev(t)
      rev_cat(rev(t), Cons(h, Nil))
      assert rev(Nil) == Nil
      assert cat(Nil, Cons(h, Nil)) == Cons(h, Nil)
      assert rev(Cons(h, Nil)) == Cons(h, Nil)
      assert cat(Nil, t) == t
      assert cat(Cons(h, Nil), t) == Cons(h, t)
  end
end
```

Each `assert` is a step that needs a second unfolding. At the default fuel the
checker takes those steps itself; at `@[reflect(fuel: 1)]` on `rev` and `cat`,
`rev_rev` without them is `lemma_unproved`.

**Lemmas never run.** Before the program is built, interpreted or run in the
REPL, the compiler removes every lemma call and every lemma body. This does not
depend on whether the lemma was proved, or on whether z3 is installed. A
program behaves exactly as it would with its lemmas deleted. Because a call's
arguments are removed with it, each argument must be a **pure term**: a
variable, a literal, a constructor, or a call of a reflected function.
Anything else, such as a call that prints, is the error
`lemma_argument_impure`. Bind such a value to a name first.

**Lemmas the standard library ships.** `List` comes with lemmas about its own
functions. Call them like any lemma, qualified: `List.len_append(a, b)`. They
are already proved, so a check does not prove them again (see below).

| Lemma | Theorem |
|---|---|
| `List.append_nil(xs)` | `append(xs, Nil) == xs` |
| `List.append_assoc(xs, ys, zs)` | `append(append(xs, ys), zs) == append(xs, append(ys, zs))` |
| `List.len_append(xs, ys)` | `len(append(xs, ys)) == len(xs) + len(ys)` |
| `List.reverse_append(xs, ys)` | `reverse(append(xs, ys)) == append(reverse(ys), reverse(xs))` |
| `List.reverse_reverse(xs)` | `reverse(reverse(xs)) == xs` |
| `List.len_reverse(xs)` | `len(reverse(xs)) == len(xs)` |
| `List.len_take(xs, n)`, for `0 <= n <= len(xs)` | `len(take(xs, n)) == n` |
| `List.len_drop(xs, n)`, for `0 <= n <= len(xs)` | `len(drop(xs, n)) == len(xs) - n` |
| `List.take_drop(xs, n)` | `append(take(xs, n), drop(xs, n)) == xs` |
| `List.take_append(xs, ys)` | `take(append(xs, ys), len(xs)) == xs` |
| `List.drop_append(xs, ys)` | `drop(append(xs, ys), len(xs)) == ys` |
| `List.nth_opt_append(xs, ys, i)`, for `0 <= i < len(xs)` | `nth_opt(append(xs, ys), i) == nth_opt(xs, i)` |
| `List.sum_int_append(xs, ys)` | `sum_int(append(xs, ys)) == sum_int(xs) + sum_int(ys)` |
| `List.sum_int_reverse(xs)` | `sum_int(reverse(xs)) == sum_int(xs)` |
| `List.product_int_append(xs, ys)` | `product_int(append(xs, ys)) == product_int(xs) * product_int(ys)` |
| `List.product_int_reverse(xs)` | `product_int(reverse(xs)) == product_int(xs)` |
| `List.drop_drop(xs, m, n)`, for `m >= 0`, `n >= 0` | `drop(drop(xs, m), n) == drop(xs, m + n)` |
| `List.take_take(xs, m, n)`, for `0 <= n <= m` | `take(take(xs, m), n) == take(xs, n)` |
| `List.drop_take(xs, m, n)`, for `m >= 0`, `n >= 0` | `drop(take(xs, m + n), m) == take(drop(xs, m), n)` |
| `List.take_cons(x, xs, n)`, for `n > 0` | `take(Cons(x, xs), n) == Cons(x, take(xs, n - 1))` |
| `List.take_nil(n)` | `take(Nil, n) == Nil` |
| `List.take_beyond(xs, n)`, for `n >= len(xs)` | `take(xs, n) == xs` |
| `List.drop_beyond(xs, n)`, for `n >= len(xs)` | `drop(xs, n) == Nil` |
| `List.nth_opt_drop(xs, n, i)`, for `n >= 0`, `i >= 0` | `nth_opt(drop(xs, n), i) == nth_opt(xs, n + i)` |
| `List.nth_opt_take(xs, n, i)`, for `0 <= i < n <= len(xs)` | `nth_opt(take(xs, n), i) == nth_opt(xs, i)` |
| `List.nth_opt_reverse(xs, i, j)`, for `0 <= i < len(xs)`, `j == len(xs) - 1 - i` | `nth_opt(reverse(xs), i) == nth_opt(xs, j)` |
| `List.len_sort(xs)` | `len(sort(xs)) == len(xs)` |
| `List.sort_sorted(xs)`, for `nondecreasing(xs)` | `sort(xs) == xs` |
| `List.sort_idempotent(xs)` | `sort(sort(xs)) == sort(xs)` |
| `List.sort_reverse(xs)` | `sort(reverse(xs)) == sort(xs)` |
| `List.sort_append_comm(xs, ys)` | `sort(append(xs, ys)) == sort(append(ys, xs))` |
| `List.sort_append_sort(xs, ys)` | `sort(append(sort(xs), ys)) == sort(append(xs, ys))` |
| `List.sum_int_sort(xs)` | `sum_int(sort(xs)) == sum_int(xs)` |
| `List.multiset_reverse(xs)` | `multiset(reverse(xs)) == multiset(xs)` |
| `List.occurrences_append(xs, ys, v)` | `occurrences(append(xs, ys), v) == occurrences(xs, v) + occurrences(ys, v)` |
| `List.occurrences_reverse(xs, v)` | `occurrences(reverse(xs), v) == occurrences(xs, v)` |

```march
fn need3(xs : {List(Int) | len(_) == 3}) : Int do 0 end

fn f(a : {List(Int) | len(_) == 1}, b : {List(Int) | len(_) == 2}) : Int do
  List.len_append(a, b)
  need3(List.append(a, b))   -- proved
end
```

`Math.min_int`, `Math.max_int` and `Math.clamp_int` have proved result types:
`{Int | _ <= a && _ <= b && (_ == a || _ == b)}` for `min_int` (and dually for `max_int`),
and `{Int | high < low || (_ >= low && _ <= high)}` for `clamp_int`, so a call with
`low <= high` is known to be in range. The condition is in the result, not a precondition,
so no existing call gains an obligation.

`List.length(xs)` has the proved result type `{Int | _ == len(xs)}`.

`List.filter`'s result also has a proved length contract,
`len(_) <= len(xs)`, alongside the existing one about its elements.

**The stdlib's lemmas are proved once.** `stdlib/lemmas.verified` records each
shipped lemma that proved, with a digest of the text of every file its
theorem and proof reach. While a lemma's line still matches, the checker
admits it without proving it again, so a program does not pay for the
stdlib's proofs on every check. An edit to any file a lemma reaches changes
its digest, and the lemma is proved again. `scripts/gen-lemma-manifest.sh`
regenerates the file, and a test fails when it is stale.

**What a lemma may be** (`invalid_lemma` otherwise):
- its result type is `{Unit | P}`;
- its body has no effects, no failure path and no `match` that might not
  match, and never binds a parameter's name again (a `let` or a pattern): the
  theorem is about the parameters as passed in;
- it calls only reflected functions, other lemmas, constructors, and builtins
  the logic knows;
- if it is recursive, its recursion provably terminates;
- it is never used as a value, and carries no `@[opaque]`, `@[measure]`,
  `@[trusted]`, `@[assume]` or `@[diverges]`.

The logic's `Int` is mathematical (D8): a lemma such as
`{Unit | inc(n) > n}` proves, although at the maximum `Int` the program's `inc`
overflows. Overflow obligations come in a later phase.

**Lemmas in `forge test`.** Every `forge test` also tests the lemmas of each
project source file that has one (`march --check --lemma-test FILE` does the
same for one file). Each lemma's theorem is evaluated on generated inputs:
boundary `Int`s, then 100 random draws from a fixed seed (20261031, printed in
the report). An input outside a refined parameter is skipped. The report has
one `lemma-test` line per lemma:

- an **unproved** lemma becomes a property test. A false theorem is a
  `COUNTEREXAMPLE` with the input, and the run fails. Otherwise the line says
  `tested, not proved: N inputs`.
- an **admitted** lemma is checked again in the interpreter and in a small
  compiled program. The checker proved it, so if it is false in either, the
  compiler or runtime has a bug: `FALSE` or `COMPILED-FALSE`, and the run
  fails.
- an `Int` overflow is reported as `overflow?`, not as a counterexample (the
  logic's `Int` has no bounds). A lemma whose parameter type has no generator
  (a `String`, a `Float`, a record) is `not-tested`.

The tests are separate programs. Your build still removes every lemma.

**Laws in the docs and in search.** `forge doc` lists, under each function,
the lemmas whose theorem calls it, under the heading "Laws", with the theorem
as written. `forge search --law TEXT` finds lemmas whose theorem contains TEXT
(case and spaces ignored) or calls a function named TEXT, and a plain name
search for a function also finds the lemmas about it. TEXT can also be a
shape: in `forge search --law "f(f(x)) == x"` the one-letter `f` stands for
any function and `x` for any term, so it finds `reverse(reverse(xs)) == xs`
whatever the functions are called.

**Rewrites in the editor.** When a proved lemma's theorem is an equation,
`lhs == rhs`, the editor offers to rewrite an expression of the shape `lhs`
into `rhs`, and names the lemma. With `cat_nil` proved, the cursor on
`cat(Cons(1, zs), Nil)` offers "Rewrite to `Cons(1, zs)`". The lemmas can be in
the open file, a project file it uses, or the stdlib (those the stdlib's
`lemmas.verified` lists); a lemma from another module has that module's
functions qualified in the rewrite (`List.append(..)`). Only proved lemmas
are offered, and only left to right.

**Lemma calls proposed for you.** At a call the hint says may need more
unfolding, `--refine-infer` looks for a lemma call that closes it, among your
lemmas and the standard library's, and checks each candidate by checking the
program again with the call in it. It proposes the call with its arguments
(`List.reverse_reverse(xs)`), which `--refine-infer-apply` writes above the
statement. When none closes it, it prints the lemma that would, with the
theorem the call needs, for you to prove. See
[Which lemma to call]({{ site.baseurl }}/docs/lemmas/#which-lemma-to-call---refine-infer).

**Lemmas as a contract for changes.** A lemma states a law the code must keep,
and the checker re-proves it on every build. To make a broken law fail the
build, put the lemmas in a `cap verified` module, where `lemma_unproved` is an
error, not a warning:

```march
mod ListLaws do
  cap verified
  -- cat and rev as above
  @[lemma]
  fn cat_nil(xs : List(a)) : {Unit | cat(xs, Nil) == xs} do
    match xs do
      Nil -> ()
      Cons(_, t) -> cat_nil(t)
    end
  end
end
```

A change to `cat` that breaks `cat(xs, Nil) == xs` now stops the build, and
`forge test` prints an input that shows it. This is useful when someone else,
for example a coding agent, changes the code: the lemmas say what must still
hold, and the build checks it.

### Constant functions as bounds

A bound does not have to be a literal. A **zero-argument function whose body is
a compile-time constant** may be called inside a predicate, and it is checked
exactly as if its value had been written in place:

```march
fn size_x() : Int do 128 end
fn size_y() : Int do 2 * size_x() end

fn index(x : {Int | 0 <= _ && _ < size_x()},
         y : {Int | 0 <= _ && _ < size_y()}) : Int do x + size_x() * y end

index(5, 255)     -- proved
index(128, 0)     -- rejected: 128 < size_x() is false
```

This is what lets a program name a dimension once (`World.size()`) and keep
static bounds checking on everything indexed by it, instead of freezing the
literal into every refinement and every guard. A qualified spelling
(`_ < 16 * World.size()`) works the same way.

"Constant" means the body folds without running anything: `Int`/`Bool`
literals, `+ - *` and `negate`, `&& || not`, and calls to other constant
functions. `/` and `%` are deliberately excluded (a fold that disagreed with
the runtime's truncation would assert a false fact). A zero-argument function
whose body does not fold, say one that calls a function with parameters,
draws a warning at the predicate naming the reason, and the refinement is not
checked. No annotation is involved; in particular `@[measure]` is **not** the
remedy: a measure is a function of the value it measures, and annotating a
constant with it is a compile error (see the gate below).

Folding applies wherever the checker reflects an expression, so a call
`takepos(neg_one())` with `fn neg_one() : Int do 0 - 1 end` is a definite
violation rather than an unverified one. If a function binds a local of the
same name (`let size_x = fn -> 7`), folding is suspended inside that function
and the call is treated as opaque.

### Refining a collection over its own length

The measure may also range over the refined value **itself**, which is how a
non-empty-collection precondition is written:

```march
fn head(xs : {List(a) | len(_) > 0}) : a do ... end
```

All three spellings of the refined value mean the same thing here and are
checked identically: the anonymous `_`, a named binder, and the parameter's own
name:

```march
fn head(xs : {List(a)     | len(_)  > 0}) : a do ... end
fn head(xs : {v : List(a) | len(v)  > 0}) : a do ... end
fn head(xs : {List(a)     | len(xs) > 0}) : a do ... end
```

A call with a literal empty list is a definite failure and is reported;
`head([1, 2])` is silent; and a `List` with contents the checker cannot see
stays **unknown**, so it is skipped rather than guessed:

```march
head([])            -- reported: `len(_) > 0` cannot hold
head([1, 2])        -- silent
fn f(ys : List(Int)) : Int do head(ys) end   -- skipped: length unknown
```

**A `let`-bound list of known length keeps its length** (since 2026-10-26).
`let t = [1, 2, 3]` records `len(t) == 3`, the same fact a parameter
`t : {List(Int) | len(_) == 3}` carries, so `head(t)` and `Stats.mean(t)` are
checked exactly as `head([1, 2, 3])` is. This covers any constructor chain
ending in `Nil`: a literal, `[]`, `Cons(1, Nil)`, and a nested literal, which
counts its outer cells. Rebinding `t`, by a `let` or a `match` arm, retires
the fact:

```march
let t = [1, 2, 3]
head(t)             -- proved
let t = []
head(t)             -- reported: `len(_) > 0` cannot hold
```

**`Cons(h, t)` is one longer than `t`** (since 2026-10-26). `len`'s own
defining equations, `len(Nil) == 0` and `len(Cons(h, t)) == len(t) + 1`, are
used wherever a constructor meets a length demand: at a call argument
(`head(Cons(x, t))` proves for any `t`), at a `let` (`let ys = Cons(x, t)`
records `len(ys) == len(t) + 1`), and in a `Cons(h, t) ->` arm on a variable
`xs`, which knows `len(xs) == len(t) + 1`. The last is what proves
`List.nth`'s own recursive call `nth(t, n - 1)` from `n < len(xs)`. The tail's
own facts compose (`t : {List(Int) | len(_) == 1}` gives `Cons(x, t)` length
2). A self-rebinding `let t = Cons(x, t)` records nothing, and rebinding `t`
later retires the fact.

Thirteen stdlib functions that panic on an empty argument carry this contract:
`List.head`/`tail`/`last`/`minimum_int`/`maximum_int`, the `prelude` `head`/`tail`,
`Stats.mean`/`min_val`/`max_val`, `Gen.element`/`one_of`, and `Random.choice`. Each
is derived from that function's own panic message, so the contract is never
stronger than the check the code already performs, and the `panic` remains as the
runtime safety net for the arguments the checker skips.

**The whole `Stats` surface states its non-empty precondition** (2026-09-22).
Beyond `mean`/`min_val`/`max_val`, every `Stats` function that needs a
non-empty list declares `{List(Float) | len(_) > 0}` on it: `percentile`,
`median`, `quantile`, `quantile_default`, `quantiles`, `iqr`, `iqr_default`,
`five_number_summary`, `variance`, `std_dev` and `mode` (`covariance`,
`correlation` and `linear_regression` require `len(_) >= 2`). Before this,
`median`, `quantile_default`, `iqr`, `iqr_default` and `std_dev` forwarded to a
contracted callee without restating the contract, so the checker had nothing to
carry to *their* callers: `Stats.median([])` compiled and panicked at run time.
It is now a compile error, and a caller that cannot establish non-emptiness gets
the propagation warning described under
[Promoting a skip](#promoting-a-skip-a-demonstrated-precondition-failure) below (an error under
`cap verified`). The migration path is `--refine-suggest`:

```
$ march --check --refine-suggest summarize app.march
summarize (app.march:3)
    xs : List(Float)  ->  xs : {List(Float) | len(_) > 0}
  discharges all 1 unproven obligation(s)
```

Either restate the proposed refinement upward (the caller's own callers then
carry it), or guard the call with `match xs do Nil -> … _ -> Stats.median(xs)
end`, which the checker proves. `Stats.sum`, `count`, `variance_pop`,
`std_dev_pop` and the `*_safe` variants still accept any list.

`List.nth` is the fourteenth, and the only one with a contract that is
**cross-parameter** rather than over the refined value itself (2026-08-04):

```march
fn nth(xs : List(a), n : {Int | _ >= 0 && _ < len(xs)}) : a do ... end
```

`List.nth([1, 2, 3], 7)` and `List.nth([1, 2, 3], -1)` are reported; an index the
checker cannot bound (the overwhelmingly common case) stays **skipped and
silent**, exactly as `head(ys)` does for an unknown list. That is not a
concession, it is the point: a blast-radius sweep taken before the contract
shipped (all 112 stdlib modules <!-- doc-lint:ignore-count: historical snapshot at the
time this sweep ran (2026-08-04), not a claim about today's stdlib size -->
plus the `forgepm`, `bastion`, `conduit` and
`depot` projects) produced **zero** new violations and only new skips. Witnesses
`accept/t141`, `reject/t142`. That silence is conditional on being outside
`cap verified`, though: inside a `cap verified` module the same unbindable
index is an undischarged precondition, and therefore a hard error, not a skip
(see [`cap verified`: turning silence into an
error](#cap-verified-turning-silence-into-an-error)).

`Array.get` / `set` / `pop` carry the same cross-parameter treatment
(2026-09-14): `idx : {Int | _ >= 0 && _ < pvec_length(v)}`, and
`pop(v : {PVec(a) | pvec_length(_) > 0})`. `pvec_length` is a private
single-arm `@[measure]` reading `PVec`'s count field (private so it cannot
collide with a user `@[measure] fn length`); `Array.length(v)` in a guard is
aliased to it, gated like `List.length` → `len` on the call really naming the
stdlib member. Because the three moved from `cap no_panic`'s syntactic ban
list to its proof-checked set, a guarded call is now accepted there and an
unguarded one is still an error. Swept first over 1171 files (stdlib,
`test/native`, `test/stdlib`, eighteen ecosystem projects): zero new
violations, zero exit-code changes, only new skips at computed indices.
Progress: `specs/progress/2026-09-13-array-bounds-contracts.md`.

Length postconditions followed (2026-09-15): `empty() : {PVec(a) |
pvec_length(_) == 0}` (proved: a bare constructor application), and under
`@[assume]` `push` (`== pvec_length(v) + 1`), `set` and `map`
(`== pvec_length(v)`) and `from_list` (`== len(xs)`). Neither `set`'s nor
`push`'s body proves (`unreflectable-subject`: the tail/trie `if` and
`push_leaf`'s tuple); `map` and `from_list` recurse through local helpers.
Each assumed one has a runtime witness at the representation's boundary
sizes (0, 1, 31–33, 63–65, 1023–1025, 1057) in `test/stdlib/test_array.march`.
The facts compose one call deep: a relation over a parameter or a guarded
value reaches a `let`-bound result, but `push(push(empty(), 1), 2)` through
two `let`s does not, since the checker does not chain a let-bound call's
postcondition into the next call's. Diagnostics render `pvec_length(x)` as
`Array.length(x)` (`Refine_encode.display_measures`, message text only; the
ledger keeps the raw predicate). Progress:
`specs/progress/2026-09-15-array-contract-followups.md`.

An ordinary `List.length(ys) > 0` guard **does** discharge this obligation, so
the contract bites on a list you validated at runtime and not only on literals:

```march
fn first_or(ys : List(Int), d : Int) : Int do
  if List.length(ys) > 0 do head(ys) else d end   -- proved
end

fn broken(ys : List(Int)) : Int do
  if List.length(ys) == 0 do head(ys) else 0 end  -- reported: len(_) > 0 cannot hold
end
```

Verified 2026-07-28 (`accept/t118`, `reject/t117`). See
[`List.length` is an alias of the `len` measure](#listlength-is-an-alias-of-the-len-measure)
for the exact conditions under which the alias applies, and for when it is
withdrawn, in which case the obligation returns to being skipped.

A runtime **guard** is not the only way to discharge this. If the *enclosing
function* already declares the same contract on the parameter, no guard is
needed at all: the promise composes into the call. That is a different
mechanism from the guard above; see [A Parameter's Own Contract Is a Fact
Inside Its Body](#a-parameters-own-contract-is-a-fact-inside-its-body).

### Refining a record over its fields

A refinement may also range over a **record** type, with the predicate reading
its fields. This works on **both** sides of a signature, as a postcondition on
the return type, and as a precondition on a parameter:

```march
type Config = { port : Int, retries : Int }

-- precondition: callers must pass a config with a usable port
fn serve(c : {v : Config | v.port >= 1 && v.retries >= 0}) : Int do c.port end

-- postcondition: this function promises a valid config
fn defaults() : {v : Config | v.port >= 1} do { port: 8080, retries: 3 } end
```

At a call site the argument is checked against the field predicate:

```march
serve({ port: 8080, retries: 3 })   -- fine
serve({ port: 0, retries: 3 })      -- error: `v.port >= 1` can never hold
serve({ retries: 0, port: 0 })      -- same error; field order doesn't matter
```

What counts as a **fact** about a record argument:

- **A record literal.** Its field values are known, so the predicate is decided
  against them. Fields may be written in any order; they are matched to the
  declaration by name, not position.
- **A variable holding a record-refined parameter or local.** Its own
  refinement travels with it, so a call forwards:

  ```march
  fn fwd(c : {v : Config | v.port >= 1}) : Int do serve(c) end   -- fine
  ```

  Forwarding obeys the same definite-failure rule as everything else: a
  *weaker* incoming refinement (`v.port >= 0`) neither proves nor contradicts
  the callee's, so it is **skipped**, not reported. Only a *contradictory* one
  (`v.port <= 0`) is an error.

- **A guard on a field.** A field comparison in an enclosing `if`, `when` or
  `assert` is a path condition like any other, so it reaches the call:

  ```march
  fn f(c : Config) : Int do
    if c.port >= 1 do serve(c)          -- fine: the guard discharges it
    else 0 end
  end

  fn g(c : Config) : Int do
    if c.port <= 0 do serve(c)          -- error: the guard makes it definite
    else 0 end
  end
  ```

  The variable does not need a refinement of its own: a plainly-typed
  `c : Config` works, because an unrefined record variable is modelled as an
  unconstrained value and it is the *guard* that determines it. With no guard
  no fact is known and the call is skipped, exactly as before.

  Field facts obey the same rebinding rule as tag facts and scalar facts: a
  fact is recorded against a *name*, so a `let`, a `let?`, a lambda parameter
  or a `match` binder that rebinds that name retires it.

**An anonymous record parameter may refine its fields directly.** The two
signatures below say the same thing, and both are checked the same way: the
body assumes the fields' refinements, and each caller must establish them.

```march
fn serve(c : { port : {Int | _ >= 1}, retries : Int }) : Int do c.port end
fn serve2(c : {v : Config | v.port >= 1}) : Int do c.port end

serve({ port: 0, retries: 3 })      -- error: `_.port >= 1` can never hold
```

A field's refinement may name a sibling field (`{ lo : Int, hi : {Int | _ > lo} }`
is `hi > lo`). A refinement nested below a field's top level (`xs : List({Int | _ > 0})`)
isn't lifted this way.

Everything else about a record is **skipped**:

- an **unrefined record variable with no guard on the field**: no fact is
  known about its fields;
- a record literal with an **unknown field value** (`{ port: p }` for a
  parameter `p`): no fact is known about that field, so a predicate over it
  is neither proven nor refuted.

An **unreflectable field does not sink its siblings.** A field with a type
outside the reflected fragment (a `String`, a function, a nested record bound
to anything but a literal), or a **list field holding concrete elements**
(`history: Cons(1, Nil)`; the built-in `List` is generic, so the checker models
its element type as an opaque sort an `Int` cannot be placed in), is replaced by
an unconstrained stand-in of the right shape. The rest of the record is checked
normally:

```march
type Config = { port : Int, name : String }

serve({ port: 0, name: n })    -- error: `port` is still checked
```

No conclusion may be made *about* the stand-in, in either direction: a predicate
over that field is skipped, whether it happens to hold or not:

```march
type State = { count : Int, history : List(Int) }
fn take(s : {v : State | len(v.history) == v.count}) : Int do s.count end

take({ count: 5, history: Cons(1, Nil) })   -- silent, though `len` is really 1
```

An **empty** list (`history: Nil`) has no elements and reflects exactly, which is
what the `len(v.history) == v.count` examples above rely on.

The stand-in applies to a **call site** only. On the return side an
unreflectable field still skips the whole record: postcondition checking treats a
counterexample over a concrete record as definite, and a counterexample free to
pick the stand-in's value would not be one.

Records also compose with measures: `{v : State | len(v.history) == v.count}`
reasons about a `List` field by structure, exactly as `len` does elsewhere.

---

## String Refinements

`len` also measures a **String**, so an emptiness contract is expressible and
checkable:

```march
fn slug(s : {String | len(_) > 0}) : String do ... end
fn code(s : {String | len(_) <= 3}) : String do ... end

fn main() do
  slug("")        -- rejected: len("") is 0, so the predicate can never hold
  slug("hello")   -- fine
  code("abcd")    -- rejected: len("abcd") is 4
end
```

Equality against a **string literal** works too, so the contract can be written
the other way round:

```march
fn slug(s : {String | _ != ""}) : String do ... end
```

`len` is **overloaded**: the same name measures a list and a String. Which one
applies is decided by the *declared* base type of the value being measured, never
guessed from context, so `{Int | _ < len(xs)}` over a `List` and
`{String | len(_) > 0}` over a `String` coexist without ambiguity. If the checker
cannot tell, it skips the obligation rather than assume.

`len` counts **bytes**. For non-ASCII text a character is several bytes:
`len("é")` is 2, not 1. March *does* have a codepoint-length primitive
(`String.codepoint_count`, which returns 1 for `"é"`), and it is intentionally not
what `len` denotes. (An earlier revision of this page claimed no such primitive
existed. It does; reasoning from that claim is how a codepoint count nearly got
equated with a byte count.)

### A byte-length guard discharges a String `len` obligation

Just as `List.length` aliases `len` for lists, the **byte-valued** string-length
spellings alias `len` for strings (`String.byte_size` and the
`string_byte_length` builtin):

```march
fn label(t : String) : String do
  if String.byte_size(t) > 0 do slug(t) else "?" end   -- proved
end
```

Verified 2026-07-28: `--refine-report` on that program reports `1 proved,
0 violated, 0 trusted, 0 skipped` for user code. The contradictory `String.byte_size(t) == 0`
form is reported as a violation.

Only byte-valued spellings are aliased, because `len` is a byte count:

- `String.codepoint_count` and its legacy alias `grapheme_count` count
  codepoints, not bytes, and are left as-is.
- `string_length` is **also** a byte length (it lowers to
  `march_string_byte_length`, and `string_length("é")` is 2) but it is
  intentionally *not* aliased. The abstention is about the NAME, not the current
  semantics: `string_length` reads like a character count, and if it were later
  corrected to one, an alias written today would silently become unsound. The
  unambiguous `String.byte_size` states what it means and is the spelling to use
  in a guard.

The same withdrawal rules as the list alias apply: a program that defines its own
`String.byte_size` (unless it *is* the standard library's) (in any declaration
form: a `fn`, a module-level `let`, an `extern` block, an interface or impl
method) rebinds `String` via `alias`/`use`, or binds the name
`string_byte_length` itself (as a declaration,
an import, a `let`, a lambda or `fn` parameter, or a match binder) loses the
alias for the whole **compilation unit** (prepended stdlib and every
`MARCH_LIB_PATH` dependency included), and the obligation returns to being
skipped. A glob import (and, since 2026-07-31, a selector-less `use X.String`)
withdraws only if its resolved target really provides the
competitor; see
[`List.length` is an alias of the `len` measure](#listlength-is-an-alias-of-the-len-measure).

### A `== ""` guard establishes a length

```march
if s == "" do 0 else nonempty(s) end
```

The else-branch discharges `nonempty`'s `{String | len(_) > 0}`. `Str` is an
opaque sort and `$strlen` is otherwise constrained only by non-negativity, so
this does not come for free: each declared string constant carries the ground
implication `s != "" -> len(s) > 0`, which is true of byte length (the empty
string is the only string of length 0) and needs no string theory. It is a
ground implication per constant rather than a quantified axiom on purpose —
quantified axioms are what once turned every stdlib `Array` bounds check into
a 1.5 s `unknown`.

The then-branch proves nothing: the fact is conditional on `s != ""`, so a
call guarded the wrong way round stays skipped, as it should.

### String order inside a reflected function

`<`, `<=`, `>` and `>=` on two strings are understood when they appear in the body of a
[reflected function](#reflection-your-functions-in-predicates). A function that orders records by a string field is then
reflectable, and its order laws are provable:

```march
fn later(b : String, a : String) : Bool do b >= a end

@[lemma]
fn later_total(a : String, b : String) : {Unit | later(a, b) || later(b, a)} do () end
```

The logic gives each string an integer key and compares the keys. The key is uninterpreted, so
the solver knows only what is true of every byte-wise order: the order is transitive and
irreflexive, two different strings are never level (so it is total), the string literals in
the query are in their byte order, and no string is below `""`. Nothing ties the order to
`len` or to `++`. A statement such as "no string lies between `"a"` and `"b"`" is not provable,
and it is false.

A comparison written directly in a predicate or as the condition of an `if` in a lemma body is
not read yet (`{String | _ <= low}` is skipped). Put it in a small function and call that.

### `string_starts_with` inside a reflected function

`string_starts_with(s, p)` is understood when it appears in the body of a
[reflected function](#reflection-your-functions-in-predicates). A function that tests a prefix
is then reflectable, and laws about it are provable:

```march
fn under_any(name : String, prefixes : List(String)) : Bool do
  match prefixes do
  Nil -> false
  Cons(p, rest) -> string_starts_with(name, p) || under_any(name, rest)
  end
end

fn starts(a : String, b : String) : Bool do string_starts_with(a, b) end

-- A name under a prefix that is itself under one of the list is under the list.
@[lemma]
fn under_any_step(n : String, p : String, ps : List(String))
  : {Unit | !starts(n, p) || !under_any(p, ps) || under_any(n, ps)} do
  match ps do
  Nil -> ()
  Cons(_, rest) -> under_any_step(n, p, rest)
  end
end
```

The logic does not know what a string contains. "Starts with" is an unknown relation between
two strings, and the solver is told four facts about it. Nothing else is assumed.

| Fact | In symbols |
|---|---|
| A string starts with itself. | `starts(a, a)` |
| Every string starts with the empty string. | `starts(a, "")` |
| The relation is transitive. | `starts(a, b)` and `starts(b, c)` give `starts(a, c)` |
| A prefix is no longer than the string. | `starts(a, b)` gives `len(b) <= len(a)` |

Each fact is true of all three implementations: the native runtime compares the first
`len(p)` bytes after checking `len(s) >= len(p)`, the interpreter does the same on its byte
strings, and the JavaScript runtime calls `startsWith` on UTF-16 code units, where a prefix in
code units never encodes to more bytes than the whole string.

What is not provable, because the checker is told nothing that would give it:

- anything about a literal's content: `starts(a, "/")` is unknown, and so is
  `string_starts_with("/srv", "/")`;
- that a prefix of the same length is the same string;
- any link to `++` (`starts(a ++ b, a)` is not proved).

Statements that are false stay unproved: "if `a` starts with `b` then `b` starts with `a`",
"a prefix is equal to the string", "of any two strings one starts with the other", "two
prefixes of one string are prefixes of each other".

The facts are stated for the applications that appear in the question, not as general rules.
Transitivity is stated for each two applications whose middle strings may be equal. In a
question with more than 24 applications it is stated only where the two middle strings are
written the same way, which keeps the question small. A proof that chains more steps than
the checker follows on its own can call a transitivity lemma of its own, as any lemma.

A call written directly in a predicate is not read yet (`{Unit | string_starts_with(a, a)}` is
skipped). Put it in a small function, as `starts` above, and call that.

### A `match` on string literals inside a reflected function

A `match` whose arms are string literals is read as the chain of `==` tests it runs:

```march
fn parent(k : String) : String do
  match k do
  "IO.FileRead" -> "IO.FileSystem"
  "IO.FileSystem" -> "IO"
  _ -> ""
  end
end

@[lemma]
fn chain_ends(k : String) : {Unit | parent(parent(parent(k))) == ""} do () end
```

Before, such a function was listed as reflected by `--reflect-report`, but every predicate
that called it was skipped. A string literal nested inside a constructor pattern
(`Cons("", rest) -> ..`) is still not read; match the constructor first and compare with `==`.

### Int builtins: remainders, shifts and bit operations

`int_mod`, `int_div`, `int_abs`, `int_not`, `int_and`, `int_or`, `int_xor`, `int_shl`,
`int_shr` and `int_popcount` have a meaning in a reflected function body and in a predicate.
A function that calls one is no longer kept out of the logic for it.

```march
fn mask32(x : Int) : Int do int_and(x, 65536 * 65536 - 1) end
fn pick(raw : Int, lo : Int, hi : {Int | _ >= lo}) : Int do lo + int_mod(raw, hi - lo + 1) end

@[lemma]
fn mask_range(x : Int) : {Unit | mask32(x) >= 0 && mask32(x) < 4294967296} do () end

@[lemma]
fn pick_range(raw : {Int | _ >= 0}, lo : Int, hi : {Int | _ >= lo})
  : {Unit | pick(raw, lo, hi) >= lo && pick(raw, lo, hi) <= hi} do () end
```

Each builtin is read as the operation the program runs on a 63-bit two's-complement `Int`.
Some are exact and some are only bounded:

| Builtin | What the checker knows |
|---|---|
| `int_mod(a, b)`, `int_div(a, b)` | Exactly `a % b` and `a / b`. The divisor must be shown non-zero, as for the operators. |
| `int_abs(a)` | Exact, including the one wrap: `int_abs` of the smallest `Int` is the smallest `Int`. So `int_abs(n) >= 0` is not provable for every `n`, and it is false. |
| `int_not(a)` | Exactly `-a - 1`. |
| `int_and(a, m)` with `m` a constant `2^k - 1` | Exactly `a` modulo `2^k`, never negative, for a negative `a` too. The constant may be written as arithmetic (`65536 * 65536 - 1`). |
| `int_and(a, b)` otherwise | Bounds only: between 0 and a non-negative operand; negative and at most each operand when both are negative; the same in either order; `int_and(a, a) == a`. |
| `int_or(a, b)`, `int_xor(a, b)` | Defined from `int_and`: `a + b - (a & b)` and `a + b - 2 * (a & b)`. Exact when the `int_and` is. |
| `int_shr(a, n)` with `n` a constant in 0..61 | Exactly `a` divided by `2^n`, rounded down (so `int_shr(-7, 3) == -1`). |
| `int_shl(a, n)` with `n` a constant in 0..61 | Exactly `a * 2^n` when that fits in 63 bits. Nothing is known when it does not fit. |
| a shift by an amount that is not a constant | `int_shr` of a non-negative value stays between 0 and that value; of a negative value it stays negative and not below it. Nothing else. |
| `int_popcount(a)` | Between 0 and 63, and 0 only for 0. |

"Bounds only" means the solver may not prove a true fact about bits, never that it proves a
false one. `int_and(a, b) == b` for two unknown non-negative values is not provable, and it
is false. To prove a fact that needs the bits themselves, mask with a constant.

A shift by an unknown amount, `int_and` of two unknown values and `int_popcount` also get one
**halving step** each. Halving a value (`int_shr(x, 1)`) moves every bit down by one, so a
lemma can do induction on a bit position: prove the law for bit 0, and for bit `i` from the
law for bit `i - 1` of the halved value.

| Operation | The step the checker knows |
|---|---|
| `int_and(x, m)` | `2 * int_and(int_shr(x, 1), int_shr(m, 1))`, plus 1 when `x` and `m` are both odd. Also `int_and(x, -1) == x`. |
| `int_shr(x, n)`, `n` in 1..61 | `int_shr(int_shr(x, 1), n - 1)` |
| `int_shl(1, n)`, `n` in 1..61 | `2 * int_shl(1, n - 1)`; and `int_shl(1, n) >= 1` for `n` in 0..61 |
| `int_popcount(x)`, `x >= 0` | `int_popcount(int_shr(x, 1))` plus the low bit of `x` |

```march
fn bit_set(bitmap : Int, idx : Int) : Int do int_or(bitmap, int_shl(1, idx)) end
fn bit_has(bitmap : Int, idx : Int) : Bool do int_and(int_shr(bitmap, idx), 1) == 1 end

@[lemma]
fn has_after_set(b : Int, i : {Int | _ >= 0 && _ < 32}) : {Unit | bit_has(bit_set(b, i), i)} do
  if i == 0 do () else has_after_set(int_shr(b, 1), i - 1) end
end
```

The step is given once per application, not repeated: a law about bit `i` for an unknown `i`
needs the recursive call. There is no step for `int_popcount` of a negative value (halving
keeps the sign bit, so the count does not drop) and none for `int_shl` of a value other than
`1`. `stdlib/hamt.march` proves its bitmap laws this way.

A record value is still a limit here. A function that builds a record whose field names
another record type also declares (`Random.Rng` and `Gen.GenRng` both have `s0` to `s3`)
is not reflected, whatever it computes. State such a law on a helper that returns the `Int`.

### `hash`: a function of its argument, and nothing more

`hash(x)` has a meaning in a reflected function body: an unknown function of `x`. The checker
knows that the same value has the same hash, and nothing else about it.

```march
fn h(x : a) : Int when Hash(a) do hash(x) end

@[lemma]
fn same(x : a, y : a) : {Unit | x != y || h(x) == h(y)} do () end        -- proved

@[lemma]
fn injective(x : Int, y : Int) : {Unit | h(x) != h(y) || x == y} do () end   -- not proved

@[lemma]
fn not_negative(x : Int) : {Unit | h(x) >= 0} do () end                  -- not proved
```

Not known: the range of a hash, any relation between the hashes of two different values, how
a container's hash is built from its parts, and what a program's own `impl Hash` computes
(`h(P(n))` stays unknown even when `impl Hash(P)` is in the same file). A claim about a
particular value, such as `h(x) == x`, is refuted by running it.

This is sound because `hash` is a function of the value in every runtime: the interpreter, a
compiled program and `--target js` each compute it from the value alone (the JS target
computes a different number for a large hash; it is still one number per value), and a
hand-written `impl Hash` cannot have an effect, since the `Hash` interface is bounded by
`needs ()` (the error `cap_bound`).

This is what `Map`'s lookup laws rest on: they hold for any key type, because they need only
that a key has one hash. Call `hash` in a function and state the law about that function; a
direct `hash(x)` in a predicate is not translated.

### A byte of a string: `string_byte_at`

`string_byte_at(s, i)` has a meaning in a reflected function body, so a function that walks a
string byte by byte is no longer kept out of the logic for it. The checker knows three things
about each call, and they are what every runtime does (compiled, interpreted, JavaScript):

- the result is between -1 and 255;
- it is 0 or more when `0 <= i < len(s)`;
- it is -1 otherwise.

It knows nothing about *which* byte a string holds, not even for a literal: equal strings and
equal indices give equal bytes, and that is all.

```march
-- The bytes of `s` from index `i` on, as a list a lemma can reason about.
@[decreases(len(s) - i)]
ghost fn bytes_from(s : String, i : Int) : List(Int) do
  if i < 0 || i >= string_byte_length(s) do Nil
  else Cons(string_byte_at(s, i), bytes_from(s, i + 1)) end
end

fn byte(s : String, i : Int) : Int do string_byte_at(s, i) end

@[lemma]
fn one_step(s : String, i : {Int | _ >= 0})
  : {Unit | byte(s, i) < 0 || bytes_from(s, i) == Cons(byte(s, i), bytes_from(s, i + 1))} do () end
```

A walk that counts an index up to the length needs `@[decreases(len(s) - i)]`: the metric
search does not find it. The three facts reach lemmas and predicates, not the termination
check, so a walk that stops at the first -1 must still compare its index with the length. Written directly in a predicate or as a lemma's argument,
`string_byte_at` is not read yet (the obligation is skipped); call it through a small
function, as `byte` above. `stdlib/html.march` proves `Html.escape` this way.

### Other string builtins: unknown functions of their arguments

Ten more string builtins may be called in a reflected function body:

`string_split`, `string_join`, `string_slice`, `string_index_of`, `string_last_index_of`,
`string_contains`, `string_ends_with`, `string_to_lowercase`, `string_reverse`, `string_to_int`.

The checker knows **one thing** about each: it is a function of its arguments. Two calls with
equal arguments give equal results. It is told nothing else: not a length, not that a split
joins back, not that a slice lies inside its string, not that `string_contains(s, s)` holds.

```march
fn segments(p : String) : List(String) do string_split(p, "/") end
fn lower(s : String) : String do string_to_lowercase(s) end

@[lemma]
fn same_path_same_segments(a : String, b : String) : {Unit | a != b || segments(a) == segments(b)} do () end
```

`same_path_same_segments` is proved. `string_join(segments(p), "/") == p` is not, and neither is
`lower(lower(s)) == lower(s)`, although both are true: nothing the checker is told gives them.

That is enough for a law that does not depend on what the builtin computes. `stdlib/authority.march`
decides whether one host scope covers another by comparing the two parsed patterns. The
parser calls `string_split`, `string_slice` and `string_to_lowercase`. The law "a scope inside
another admits no target the other refuses" holds for whatever the parser returns, as long as
the same text parses to the same pattern on both sides.

It is sound because each of these reads its arguments and nothing else, in every runtime (the
native C runtime, the interpreter and the JavaScript runtime): no locale, no environment, no
clock. `string_to_lowercase` maps the 26 ASCII letters natively and in the interpreter, and uses
JavaScript's `toLowerCase()` (which ECMAScript defines without the locale) on the JS target. The
three are not the same function on non-ASCII text; each is a function, and the checker never
compares two runtimes. `lib/refinecheck/reflect_state.ml` (`str_fn_ops`) has the list and the
reason for each entry.

A builtin that is **not** a function of its arguments is never given this reading. `cap_realpath`
reads the filesystem, so two calls with the same path need not agree, and a function that calls
it is not reflected. `stdlib/authority.march` therefore has a specification of its check
(`admits_spec`) that resolves paths first and then calls a decision function that takes the
resolved strings as plain arguments. Its laws are about that decision, for any strings. The walk
a check runs resolves each scope as it reaches it, so the laws are not proved about it; a test
holds it equal to the specification.

Three limits:

- Written directly in a predicate or as a lemma's argument, such a call is not read yet (the
  obligation is skipped). Put it in a small function, as `segments` above, and call that.
- A law that needs a fact about the result (a length, a byte) cannot be proved this way. State
  it on bytes with `string_byte_at`, or restructure the code so that the law no longer needs the
  fact. `Authority` compares paths as directory prefixes (`/a/b` as `/a/b/`) so that "a path
  inside a scope" is `string_starts_with`, whose four facts are known.
- A function that returns a tuple, or a `Result` of one, is best given a declared type
  instead. The checker does not unfold a helper that takes a tuple when it cannot see the
  tuple's value.

### What String refinements do *not* do

The encoding models `String` as an **opaque sort** with `len` as an uninterpreted
function, intentionally outside any SMT string theory, so queries stay decidable
and cheap. The consequence worth spelling out clearly:

- **No suffix, contains, concatenation, or regex reasoning.** Only `len`,
  `==`/`!=` against literals, the order comparisons, `string_starts_with` and `string_byte_at`
  described above are understood, and the builtins of the section before this one are unknown
  functions. Any other string operation in a predicate makes the obligation unreflectable,
  and unreflectable means skipped. A law about what a string *contains* is stated on its
  bytes (`bytes_from` above), one `string_byte_at` at a time.

### The measure soundness gate

A `@[measure]` is a *promise* that the function is a **total, terminating, pure**
mathematical function: the solver trusts it, so a broken one would let it
"prove" anything. March enforces the promise as a **hard compile error**. The
rule is the reflection rule above, and it follows calls: a measure that calls a
function that prints, panics or loops is rejected, naming that function. In
particular a `@[measure]` is rejected if it:

- has an **effect** (`spawn`, `send`, `dbg`, `assert`), directly or through a
  function it calls,
- can **diverge or abort** (`panic`, `todo`, `exit`), directly or through a
  function it calls,
- is **non-total**: a non-exhaustive `match`, or a `/` / `%` that could divide
  by zero,
- is **not recursive over the structure**: a recursive call with an argument that isn't a
  component of the matched parameter. This covers the measure's whole call cycle, not only its
  calls to itself: two measures calling each other must form a cycle with a
  [structural certificate](#the-structural-certificate), or both are rejected,
- takes **no parameters**. A zero-argument constant needs no annotation (see
  [Constant functions as bounds](#constant-functions-as-bounds)).

A measure that is sound but outside what the encoding can model (see
limitations) isn't an error: it simply falls back to weaker, symbolic
reasoning. "Weaker" can mean *no reasoning at all*: a measure with a value that is a
scalar constructor field discharges neither a predicate nor its negation, and
that case is not always warned about. See [Limitations](#limitations).

---

## Set Refinements

A predicate can talk about **which elements** a collection holds, not only how
many. The vocabulary is Liquid Haskell's, in March spelling
(`specs/2026-09-13-set-refinements-design.md`):

| Predicate | Meaning |
| --- | --- |
| `elts(xs)` | the set of elements of a `List` |
| `keys(m)` | the set of keys of a `Map` |
| `member(x, s)` | `x` is in `s` |
| `union(a, b)`, `inter(a, b)`, `diff(a, b)` | the usual set operations |
| `subset(a, b)` | every element of `a` is in `b` |
| `singleton(x)`, `empty` | the one-element set, the empty set |
| `a == b`, `a != b` | extensional set equality |
| `card(s)` | the number of elements of `s` |

Like `len`, these names mean something **only inside a `{...}` predicate**; a
function or variable of the same name in ordinary code is unaffected. `empty`
is the empty set only in a **set position**: an operand of `union`, `inter`,
`diff` or `subset`, the second argument of `member`, or a side of `==`/`!=`
whose other side is a set (`elts(_) == empty`). Anywhere else it is an ordinary
name, so a parameter or local called `empty` keeps its meaning. Sets are encoded as
Z3 arrays from the element sort to `Bool`, so every set query is
quantifier-free and decidable: `Int` and `String` elements are concrete (a
string literal compares by literal distinctness, as elsewhere), any other
element type is opaque.

```march
fn need2(xs : {List(Int) | member(2, elts(_))}) : Int do 0 end
fn ok() : Int do need2([1, 2, 3]) end      -- proved
fn bad() : Int do need2([1, 3]) end        -- refinement violation

-- relational: a contract may relate a return to a parameter
fn keep(xs : List(Int)) : {List(Int) | elts(_) == elts(xs)} do xs end

-- and compose through a call, a `let`, or a parameter's own promise
fn mk() : {List(Int) | member(2, elts(_))} do [2, 5] end
fn use_it() : Int do
  let ys = mk()
  need2(ys)                                -- proved from `mk`'s contract
end
```

The definite-failure stance is unchanged: `fn lose(xs : List(Int)) :
{List(Int) | elts(_) == elts(xs)} do [7] end` is **skipped**, not reported,
because `xs` may well be `[7]`.

A set holds **one element type**. A set predicate whose operands have known,
different element types is an error at the predicate:

```march
fn f(xs : {List(Int) | member("a", elts(_))}) : Int do 0 end
-- error: this set predicate mixes element types: the element type of
-- `elts(_)` is `Int` but the type of `"a"` is `String`.
```

Element types are read from declared types, so an unannotated value or a type
variable is never reported.

### The stdlib `Set` and `Map` carry assumed contracts

`Set(a)` and `Map(k, v)` are hash tries. Six of `Set`'s contracts are **proved**
against the trie: `empty`, `singleton`, `insert`, `union`, `to_list` and
`from_list` (see [proving `Set` against its trie](#proving-set-against-its-trie)).
They trust one law, `cmp_eq`: the comparator is a strict total order that agrees
with `==`. The rest are stated rather than proved: the other public `Set`
operations (`remove`, `intersection`, `difference`, `contains`, `is_subset`,
`is_empty`, `size`, `eq`) and the key-affecting `Map` operations (`empty`, `singleton`,
`insert`, `remove`, `get`, `contains_key`, `is_empty`, `keys`, `map_values`,
`filter`, `merge`) declare their effect on `elts`/`keys` under `@[assume]`.
`Map.filter` also assumes an entry fact, `Map(k[p], v[p])`: every entry of its
result satisfies `pred` (see [two-argument abstract
refinements](#abstract-refinements-filter-keeps-what-its-predicate-says)).
The element facts of `Map`'s other functions are not assumed; they are checked
by parametricity (see [`Map`'s own functions](#maps-own-functions)).

```march
@[assume]
fn insert(s, elem, cmp) : {Set(a) | elts(_) == union(elts(s), singleton(elem))} do … end
@[assume]
fn get(m, key, cmp) : {Option(v) | is_Some(_) == member(key, keys(m))} do … end
```

`@[assume]` is the counterpart of Liquid Haskell's `assume`: the return
refinement propagates to every call site **without a proof** and the body is
not checked against it. It differs from `@[trusted]`, which only accepts a
*skip* inside `cap verified` and never propagates. Each assumed contract is
counted in `--refine-report` under `trusted`, and each one in the stdlib has a
runtime property witness in `test/stdlib/test_set.march` /
`test/stdlib/test_map.march`, because the contracts hold only when the
comparator `cmp` is a strict total order consistent with `==` on the element
type. That trust boundary is the price of an opaque implementation.

With those contracts, membership flows through the API and through guards:

```march
fn need_x(s : Set(Int), x : {Int | member(_, elts(s))}) : Int do 0 end

fn ok(x : Int) : Int do
  let s = Set.insert(Set.empty(), x, int_cmp)
  need_x(s, x)                                       -- proved
end
fn guarded(s : Set(Int), x : Int) : Int do
  if Set.contains(s, x, int_cmp) do need_x(s, x) else 0 end   -- proved
end
fn wrong_branch(s : Set(Int), x : Int) : Int do
  if Set.contains(s, x, int_cmp) do 0 else need_x(s, x) end   -- violation
end
fn need_some(o : {Option(String) | is_Some(_)}) : Int do 0 end
fn lookup(m : Map(Int, String)) : Int do
  need_some(Map.get(Map.insert(m, 7, "x", int_cmp), 7, int_cmp))   -- proved
end
```

A guard that *is* a call with a Bool contract, or a Bool local bound to one
(`let present = Set.contains(…)` then `if present`), establishes the contract
on its branch and its negation on the other.

### Proved list contracts

A function that recurses over a list parameter can have its `elts` and `len`
contract **proved** rather than assumed: the checker unfolds `len` and `elts`
over the matched list's `Cons` cells and assumes the contract for the
recursive call on its tail. A proved contract reaches call sites like any
other. The stdlib's `List.reverse`, `List.append`, `List.filter` and
`List.dedup` carry such contracts, proved from their bodies as written:

```march
fn reverse(xs : List(a)) : {List(a) | elts(_) == elts(xs)} do
  fn go(lst : List(a), acc : List(a)) : {List(a) | elts(_) == union(elts(lst), elts(acc))} do
    match lst do
    Nil        -> acc
    Cons(h, t) -> go(t, Cons(h, acc))
    end
  end
  go(xs, Nil)
end

fn no_two(zs : {List(Int) | !member(2, elts(_))}) : Int do 0 end
fn bad(ys : {List(Int) | member(2, elts(_))}) : Int do no_two(List.reverse(ys)) end
-- refinement violation
```

The pieces that make this work: a local `fn` like `go` is proved first and
its contract used by the body around it; a call to another function uses that
function's proved contract; and a parameter refinement is an invariant the
body may assume (`dedup`'s helper takes `acc : {List(a) | member(prev,
elts(_))}`). A contract is used only once it is proved, whatever the
declaration order, so two functions cannot prove each other's claims. A
contract that is not proved is still not reported unless it can never hold,
and it does not reach call sites. `List.map` has no such contract: the
elements of an arbitrary callback's image have no set expression.

### Proving `Set` against its trie

A `Set(a)` is `HamtSet(count, root)`, where a trie node is empty, a leaf, a
collision bucket (a `List` of elements sharing a hash), or a branch holding a
`List` of child nodes. Its contents are two measures that call each other across
the node type and its child list, plus one over the wrapper:

```march
@[measure]
ghost pfn sentry_elts(n : SEntry(a)) : Set(a) do
  match n do
  SEmpty -> empty
  SLeaf(_, x) -> singleton(x)
  SBranch(_, cs) -> sentries_elts(cs)
  SCollision(_, xs) -> elts(xs)
  end
end

@[measure]
ghost pfn sentries_elts(cs : List(SEntry(a))) : Set(a) do … end

@[measure]
@[abstraction(elts)]
ghost pfn set_elts(s : Set(a)) : Set(a) do
  match s do
  HamtSet(_, node) -> sentry_elts(node)
  end
end
```

The measures are `ghost`: they exist only for the proofs, and `elts` in a
measure body has no runtime counterpart, so a set-valued measure that a
compiled program carries should be a `ghost pfn` (never compiled).

**`@[abstraction(elts)]`** says what the built-in `elts` means for the
module's own datatype: inside the module that declares it, `elts(s)` of a
`Set` is `set_elts(s)`, so `insert`'s public contract
`elts(_) == union(elts(s), singleton(elem))` is checked against the trie.
Outside the module `elts` stays opaque, and a caller proves only through the
contracts, exactly as before. The measure must be axiomatised (a total,
structurally recursive `@[measure]`), take one parameter of a datatype of its
own module, and name `elts` or `keys`.

The insert path is written so each step is a contract the checker proves: the
child insert walks the child list once (`insert_child`, mutually recursive
with `node_insert` across the two types), a collision that meets a new hash is
placed beside the new leaf under a fresh branch (`branch_nodes`, which
terminates by `@[decreases(7 - lvl)]`), and the out-of-range child index
panics, a path that never returns. The rules that make this work:

- a **list match arm** states the scrutinee's elements: a `Nil` arm gives
  `elts(xs) == empty`, a `Cons(h, t)` arm `elts(xs) == union(singleton(h), elts(t))`;
- **`if f(args) do`** reads `f`'s `Bool` contract in both branches, as
  `let b = f(args)` then `if b do` always did;
- a **constructor result in an `if` branch** (`Cons(x, xs)`) reflects for an
  `elts` contract whatever its tail is;
- a **`panic(..)`, `todo(..)`, `unreachable(..)` or `exit(..)` tail** satisfies
  any return contract: it never returns a value (an aborting call is the panic
  surface's business, not the contract's);
- a call to the **other function of a certified mutual cycle** carries its
  induction hypothesis, in a constructor field or a list element alike.

A function only gets an induction hypothesis when everything it calls is
certified to terminate. `insert` counts its elements with `node_mem`, a
first-order walk shaped like the insert pair, because `node_contains` recurses
through a closure and through `list_nth_safe`'s result, which the checker cannot
certify; `union`'s walk calls `insert`, so it inherits that requirement.

### `SortedSet` is proved, not assumed

`SortedSet` is an AVL tree the checker can see into, so its tree operations
carry contracts **proved** from their bodies against a set-valued measure over
the tree, `sorted_set_elts`: building a node, both rotations, rebalancing, insertion
(`sorted_set_elts(_) == union(sorted_set_elts(t), singleton(x))`), deleting the minimum,
and flattening to a list. One fact is assumed, the comparator law, stated once
as `compare_by(cmp, x, k) : {Int | (_ == 0) == (x == k)}`; every comparison in
the tree goes through it. What needs the search-tree ordering invariant
(exact membership, exact deletion) is a quantified property and stays
unclaimed. A differential property test checks `SortedSet` against the hash-trie
`Set` on random operation sequences.

### Cardinality

`card(s)` is the number of elements of a set, predicate-only like the rest of
the vocabulary. It has no quantified axiom. Instead, a query that mentions
`card` gets facts about every set term it contains, each a theorem of finite
sets: a count is non-negative, `empty` has 0 elements and `singleton(x)` has
1, adding or removing one element changes the count by at most one depending
on membership, a union is no smaller than either side and no larger than
both together, a subset is no larger than its superset, a set with a member
is non-empty, and a list's element set is no larger than the list. Equal sets
have equal counts automatically.

`Set.size` and `Map.size` carry assumed contracts, `{Int | _ == card(elts(s))}`
and `{Int | _ == card(keys(m))}`, with runtime witnesses in the stdlib tests:

```march
fn need1(n : {Int | _ == 1}) : Int do 0 end
fn need2(n : {Int | _ == 2}) : Int do 0 end
fn one(x : Int) : Int do need1(Set.size(Set.insert(Set.empty(), x, lt))) end      -- proved
fn two(x : Int) : Int do need2(Set.size(Set.insert(Set.empty(), x, lt))) end      -- violation

fn need_same(a : Int, b : {Int | _ == a}) : Int do 0 end
fn present(s : Set(Int), x : Int) : Int do
  if Set.contains(s, x, lt) do need_same(Set.size(s), Set.size(Set.insert(s, x, lt))) else 0 end
end                                                                               -- proved
```

### Set-valued measures

A user `@[measure]` may return a set, under the same structural gate as an
`Int` measure. Its body uses the set vocabulary, which is bound for that body
only and takes precedence over a function of the same name in scope, plus
`elts` over a list field. Such a measure is logic, and calling it in
expression position is an error:

```march
type Expr = Var(Int) | Lam(Int, Expr) | App(Expr, Expr)

@[measure]
fn free_vars(e : Expr) : Set(Int) do
  match e do
    Var(x)    -> singleton(x)
    Lam(x, b) -> diff(free_vars(b), singleton(x))
    App(f, a) -> union(free_vars(f), free_vars(a))
  end
end

fn closed(e : {Expr | free_vars(_) == empty}) : Int do 0 end
fn ok() : Int do closed(Lam(1, Var(1))) end          -- proved
fn bad() : Int do closed(Lam(1, Var(2))) end         -- violation
fn need_sub(f : Expr, a : Expr,
            e : {Expr | subset(free_vars(_), union(free_vars(f), free_vars(a)))}) : Int do 0 end
fn sym(f : Expr, a : Expr) : Int do need_sub(f, a, App(f, a)) end   -- proved by the axioms alone
```

`Int` and `Bool` payloads are concrete, including the payload of a parametric
type at a concrete instance: a measure declared over `Tree(Int)` or
`Expr(Int)` reads its `Int` payloads, and a measure declared over `Tree(a)`
applies at `Tree(Int)` too.

```march
type Tree(a) = Leaf | Node(Tree(a), a, Tree(a))

@[measure]
fn sum(t : Tree(Int)) : Int do
  match t do
    Leaf -> 0
    Node(l, x, r) -> sum(l) + x + sum(r)
  end
end

fn need_pos(t : {Tree(Int) | sum(_) > 0}) : Int do 0 end
fn ok() : Int do need_pos(Node(Leaf, 5, Leaf)) end    -- proved
fn bad() : Int do need_pos(Node(Leaf, 0, Leaf)) end   -- violation
```

A `String` or type-variable payload is opaque, so a set measure over strings
reasons symbolically but not about particular literals. A refuted set contract
renders its model as a set literal: `Set.insert() can return {4}`,
`elts(s) = {1}`.

### What sets do not do

- **Cardinality knows only what the query's own set terms imply.** `card` has
  no general axiom; each query gets the finite-set facts about the set terms
  it contains (see "Cardinality" above). A property that needs a quantifier,
  such as "this list has no duplicates" (`card(elts(xs)) == len(xs)` after
  `List.dedup`), is outside those facts. To express a permutation, use
  [multiset equality](#multiset-refinements), which tracks each element's
  multiplicity. Callers can use each conjunct of a proved return contract
  separately.
- **List structure is followed only inside a proof by recursion.** A
  contract on a function that recurses over a list (see "Proved list
  contracts" above) is proved through its `Cons` cells. Everywhere else `elts`
  folds a list built from constructors whose tail is a literal or a name
  (`Cons(h, acc)`) and otherwise stands for one opaque set per variable.
- **Mixed element types are an error only when both are declared.**
  `member(3, elts(_))` against a `List(String)` is reported at the predicate
  (see above). A clash the declared types cannot show, such as an unannotated
  operand or a type variable instantiated differently at a call, is a sort
  conflict and is skipped, never reported. A clash that only a *fact* brings in
  (a guard, a parameter's promise) drops that fact instead, so the call is
  still checked without it.
- **The vocabulary names are reserved in predicates, and only there.** Inside
  `{...}`, `elts`, `keys`, `member`, `union`, `inter`, `diff`, `subset`,
  `singleton` and `empty` always mean the set operations; a `@[measure]` may
  not take one of those names, and a predicate that applies one in a non-set
  shape (`member(xs, 3)`) draws the unrecognised-predicate warning. In
  ordinary code, including an `if` guard, they are just names: a module's own
  `fn keys(r)` or `fn member(xs, x)` is treated like any other function.
- **A rebound name loses its set promise**, exactly as it loses a `len` one.

---

## Multiset refinements

`multiset(xs)` converts a list to a proof-only multiset of its elements.
`multiset_count(bag, x)` gives the multiplicity of `x`, including zero for
an absent element. `multiset_add(bag, x)` adds one copy of `x`, and
`multiset_sum(a, b)` adds the counts of the two multisets. Equality compares
the count at every element. The elements use their logical identity in the
checker, independent of a runtime comparator.

`List.multiset_cons` and `List.multiset_append` relate list construction to
multiset addition. For integer lists, `List.multiset_count_matches_occurrences`
relates a multiset lookup to `List.occurrences`. A strict caller can use the
whole-multiset sorting theorem directly.

```march
mod SortClient do
  cap verified

  fn check(xs : List(Int)) : Unit do
    assert multiset(List.sort(xs)) == multiset(xs) by List.sort_preserves_multiset(xs)
  end
end
```

These operations belong in refinements and erased proof assertions. The
input to `multiset` is a materialized list. For a sequence producer, pass
the list produced by `Seq.to_list`.

---

## Bool Refinements

A `Bool` parameter or return can carry a predicate over the ordinary boolean
operators (`==`, `!=`, `&&`, `||`, `not`) against the literals `true` and
`false`:

```march
fn commit(confirmed : {Bool | _ == true}) : Int do ... end

fn main() do
  commit(false)   -- rejected: `_ == true` can never hold at `false`
  commit(true)    -- fine
end
```

The predicate must use an **operator form**. The bare-binder spelling
`{Bool | not _}` does not parse; write `{Bool | _ == false}`.

A `Bool` postcondition propagates to call sites under the same rule as every
other postcondition, only if the definition side **proved** it:

```march
fn always_false() : {Bool | _ == false} do false end
fn v() : Int do commit(always_false()) end   -- rejected
```

An unknown `Bool` (a parameter, a value the checker cannot settle) is
**skipped**, and a guard establishes the fact you would expect:
`if k do commit(k) else 0 end` passes.

---

## Float Refinements

A `Float` parameter or return can carry a **comparison** predicate (`>=`, `>`,
`<=`, `<`, `==`, `!=`) against float literals or another float value:

```march
fn sqrtish(x : {Float | _ >= 0.0}) : Float do ... end
fn ratio(n : Float, d : {Float | _ != 0.0}) : Float do n /. d end

fn main() do
  sqrtish(0.0 -. 1.0)   -- rejected: -1.0 is not >= 0.0
  sqrtish(4.0)          -- fine
  ratio(1.0, 0.0)       -- rejected: the divisor contract can never hold at 0.0
end
```

March spells float comparison with the *ordinary* operators, the same ones
integers use; which meaning applies is decided by the **declared** base type of
the refinement, never guessed. `0.0 -. 1.0` and friends are constant-folded, so
the negative literal March has no direct spelling for is still recognised.

### Why the FloatingPoint theory, and not reals

The predicates are discharged through Z3's **bit-precise IEEE-754
FloatingPoint** theory: the sort is `Float64`, comparisons are `fp.geq` /
`fp.gt` / `fp.leq` / `fp.lt`, equality is `fp.eq`, and a literal is
`((_ to_fp 11 53) RNE 1.0)`.

Modelling floats as mathematical **reals** would be unsound *in the
false-positive direction*: the one failure this checker must never have.
Consider

```
not (x >= 0.0) && not (x <= 0.0)
```

Over reals, trichotomy makes this **unsatisfiable**. The checker reports a
violation exactly when it proves a predicate can never hold, so a reals encoding
would flag this perfectly ordinary contract on *any* argument. Over floats it is
**satisfiable**, witnessed by `NaN`, which compares false against everything;
so the checker correctly stays silent. Do not "simplify" the encoding to `Real`.

`==` is `fp.eq`, **not** SMT-LIB `=`. `=` on `Float64` is *bitwise* identity,
under which `-0.0` differs from `0.0`; `{Float | _ != 0.0}` would then accept a
negative zero, which is just as bad a divisor as a positive one. Under `fp.eq`,
`-0.0 == 0.0` is true (so a negative-zero argument **is** reported) and `NaN`
equals no value, itself included.

### NaN, infinities and finite values: `is_nan`, `is_infinite`, `is_finite`

Three predicate words test a Float's IEEE class, the way `len` measures a list:

| Word | Holds when |
|---|---|
| `is_nan(x)` | `x` is NaN |
| `is_infinite(x)` | `x` is `+inf` or `-inf` |
| `is_finite(x)` | `x` is neither NaN nor an infinity |

```march
fn need_num(x : {Float | !is_nan(_)}) : Float do x end
fn need_fin(x : {Float | is_finite(_)}) : Float do x end

fn ok(y : {Float | _ >= 0.0 && _ <= 10.0}) : Float do need_fin(y) end   -- proved: a bounded value is finite
```

The program builtins `float_is_nan(x)` and `float_is_infinite(x)` mean the same thing in a
predicate and in a function body, so a function that guards on them reflects (see
[Float operations in a function body](#float-operations-in-a-function-body)).

Most laws about Floats need one of these as a hypothesis. `min(a, b) <= a` is false when `a`
is NaN, because every comparison with NaN is false; with `a : {Float | !is_nan(_)}` it holds.
The standard library states its own this way: `Math.min_float`, `Math.max_float` and
`Math.clamp_float` carry return types that hold unless an argument is NaN, and `Math` has
proved lemmas such as `abs_nonneg` (`is_nan(x) || abs(x) >= 0.0`) and `sqrt_neg_nan`.

### Float operations in a function body

A return contract can reason directly about `float_abs` and `math_sqrt`.
The checker uses the IEEE absolute value and round-to-nearest-even square
root when the call resolves to the builtin. A callback with the same name
gets no such guarantee.

```march
fn magnitude(x : Float) : {Float | is_nan(x) || _ >= 0.0} do float_abs(x) end
fn root(x : {Float | _ >= 0.0}) : {Float | _ >= 0.0} do math_sqrt(x) end
```

A negative input to `math_sqrt` produces NaN. To accept every input, the
return contract can instead say `{Float | is_nan(_) || _ >= 0.0}`.

A reflected function's Float operations mean exactly what the running program computes:
`+.`, `-.`, `*.` and `/.` are IEEE-754 binary64 with round-to-nearest-even, unary minus is
negation, and `<`, `<=`, `>`, `>=` are IEEE comparisons, false whenever either side is NaN.
The compiled code, the interpreter and the JavaScript target all compute these the same way,
and the compiler emits no fast-math flags on them, so a proof about the definition is a proof
about the program. So a lemma can prove facts that depend on a Float operation's value:

```march
fn min_f(a : Float, b : Float) : Float do if a < b do a else b end end
fn twice(f : Float) : Float do f +. f end

@[lemma]
fn min_le(a : {Float | !is_nan(_)}, b : {Float | !is_nan(_)})
  : {Unit | min_f(a, b) <= a && min_f(a, b) <= b} do () end        -- proved

@[lemma]
fn twice_small(f : {Float | _ >= 0.0 && _ <= 0.25}) : {Unit | twice(f) <= 0.5} do () end   -- proved
```

Before 2026-11-15 these operations were opaque symbols, and neither lemma could be proved.
`==` and `!=` between Floats in a function body are still the opaque program equality, so a
theorem that turns on whether two computed Floats are equal does not prove; compare with
`<=` both ways instead. A query that expands Float operations is bit-precise and costs the
solver more than integer reasoning does, so it gets the main resource limit, not the smaller
one other function-body expansions get.

### What Float refinements do *not* do

- **Arithmetic in a predicate is skipped, not guessed.** `{Float | _ +. 1.0 >
  0.0}` mentions the binder under `+.`, which would need Z3's rounding-mode
  surface to model. The whole predicate becomes unreflectable and the obligation
  is silently skipped, including for an argument that clearly violates it.
  Arithmetic over float **literals only** (`0.0 -. 1.0`) is different: it is
  folded to a constant before reflection and is fully checked.
- **A `Float` inside a record or constructor is only a value.** Reflection and
  lemmas carry it through (`unf(mkf(x)) == x`), but a record literal holding a
  float is not built in a call-site query: the field stays an unknown value
  there, so only the record's other fields are checked.
- **NaN is reported only when it is certain.** A theorem false only at NaN (`abs(x) >= 0.0`
  for an unrestricted `x`) is reported not proved rather than false: the checker reports a
  violation only for a counterexample it can confirm. Add `!is_nan(_)` to the parameter.
- **A literal with no exact plain-decimal form is skipped.** SMT-LIB decimals
  admit neither exponent notation nor infinities, so a magnitude that cannot be
  written out exactly is not reflected at all.

---

## Constructor Tags: Refining over ADT Variants

Every constructor of every ADT (your own types, and the built-in `Option`,
`Result` and `List`) implicitly gains an `is_<Ctor>` **tester** the checker
understands inside a predicate. No declaration is needed; `type Shape = Circle(Int)
| Square(Int)` gives you `is_Circle` and `is_Square` for free.

```march
-- a contract that says "this Option is definitely populated"
fn unwrap(o : {Option(Int) | is_Some(_)}) : Int do ... end

unwrap(Some(1))   -- fine
unwrap(None)      -- error: `None` can never satisfy `is_Some(_)`
```

This is what backs the standard library's `Option.unwrap`/`expect` and
`Result.unwrap`/`unwrap_err`/`expect` (`stdlib/option.march`,
`stdlib/result.march`), so `Option.unwrap(None)` and
`Result.unwrap(Err("boom"))` are compile errors rather than runtime panics.

The name is **exact-case**: `is_Some` is the tester for the constructor `Some`;
`is_some` is not a tester at all (it happens to be the lowercase stdlib helper
`Option.is_some`), so a misspelling draws the unrecognized-predicate warning
rather than silently meaning something else:

```
`is_some` is not a measure or known predicate, so this refinement is not
checked. Annotate the function `@[measure]`, or use a supported predicate.
```

A lemma can test the result of a reflected call directly.

```march
@[lemma]
fn division_present(a : Int, b : Int)
  : {Unit | is_Some(Math.checked_div(a, b)) == (b != 0)} do
  ()
end
```

If a reflected function returns a type parameter, the arguments must determine
the result datatype. For example, `is_Ok(Option.unwrap_or(None, Ok(x)))`
can use the fallback's `Result` type. A tester alone cannot establish that an
unconstrained value has that type.

Two other sources of tag facts are constructor literals and match arms.

**A constructor literal at the call site**, as above: the argument's tag is
known exactly, so the tester determines the answer.

**A `match` arm**, which is where the realistic bug lives. Entering an arm
narrows the scrutinee's tag for everything inside it:

```march
fn f(x : Option(Int)) : Int do
  match x do
    None    -> unwrap(x)   -- error: inside this arm, `x` is definitely `None`
    Some(v) -> unwrap(x)   -- fine: inside this arm, `x` is definitely `Some`
  end
end
```

A scalar return contract can test the tag of a generic variant parameter.
The checker uses the tag established by each match arm to verify the returned value.

```march
fn has_value(opt : Option(a)) : {Bool | _ == is_Some(opt)} do
  match opt do
    Some(_) -> true
    None -> false
  end
end
```

Later arms also learn what the earlier ones ruled out. Reaching an arm means
every arm above it failed to match, so for each of those with a failure decided
purely by the tag, the scrutinee is known *not* to carry it:

```march
fn mean_safe(xs : List(Float)) : Result(Float, String) do
  match xs do
  Nil -> Err("empty")
  _   -> Ok(mean(xs))   -- `mean` needs len > 0; the `_` arm has it
  end
end
```

For a **list**, a tag test is a statement about length (`is_Nil(xs)` means
`len(xs) = 0` and `is_Cons(xs)` means `len(xs) > 0`), so the exclusion above
discharges a `len`-bearing precondition directly. This is what makes the
safe-wrapper idiom check out; before 2026-08-03 it could not, and every such
function was left with permanently unprovable debt.

An earlier arm licenses **no fact** if it includes a guard or a refutable
sub-pattern, because either can fail with the tag still matching:
`Cons(0, _)` does not match `Cons(1, [])`, which is nonetheless a `Cons`, and
`Nil when flag` fails whenever `flag` is false. So

```march
match xs do
Nil -> Err(…)
Cons(_, Nil) -> Err("need at least 2")
_ -> Ok(std_dev(xs))     -- knows only len > 0, NOT len > 1
end
```

still abstains on a `len > 1` requirement, which is the accurate answer.

The same idea generalizes to a user `@[measure]`, not just the built-in `len`.
An excluded constructor's tester over the scrutinee (a free variable) does not
by itself reach a quantified recursion-equation axiom: those trigger only on
a *constructed* term (`size(Cons(h, t))`), never on `((_ is Nil) xs)`. So
`build_measure_preamble` also emits a base-case linking axiom for every
constructor with an arm body that is a literal, tying the tester directly to the
measure's value: `(_ is Nil) x => size(x) = 0`. A nullary base case needs no
axiom of its own (it is already a ground fact); this covers a base case where the
constructor takes fields but the body is still a plain literal, e.g.
`Cons(_, _) -> 0`.

Narrowing is intentionally conservative, and where it stops is where the checker
goes quiet rather than guessing:

- **The scrutinee must be a bare variable.** `match mk() do …` matches an
  expression with no stable name to attach a fact to, so no narrowing happens
  and calls inside the arms are skipped. Bind it to a `let` first if you want
  the fact.
- **A rebinding pattern binder ends it.** Matching `y` with `Some(x) ->` states
  no fact about `x` (that `x` is a fresh binder for the payload, not the
  scrutinee), so no fact is recorded against the name it shadows.
- **An `as` pattern is not narrowed.** `None as z ->` binds the whole scrutinee
  under a second name, but the arm's head is a `PatAs`, not a bare constructor
  pattern, so no tag fact is recorded, for `z` or for the scrutinee. Write
  `None ->` if you want the narrowing.
- **A constructor name two types declare is resolved by type.** If two ADTs
  both declare a constructor `Row` (or a type of yours declares `Some`, like the
  built-in `Option`), each keeps its own fields, and a `Row(…)` or `is_Row(x)`
  means the constructor of the type the checker knows that value has (the
  scrutinee's, the parameter's, the expression's). When that type does not
  pin one datatype (it is unknown, or its own name is declared in two modules)
  the fact is skipped, never guessed.
- **Rebinding the name retires the fact.** A narrowing is recorded against a
  *name*, so any construct that rebinds that name inside the arm (a `let`, a
  `let?`, a lambda parameter, an inner `match` binder) discards it. In

  ```march
  match x do
    None ->
      let x = Some(1)
      unwrap(x)     -- fine: this `x` is a different value
    Some(v) -> v
  end
  ```

  the fact `is_None(x)` does not survive the `let`. The same rule applies to
  scalar facts from an `if` guard.

As everywhere else, these are checked under the definite-failure stance: an
`Option` with a tag that isn't known is simply not an error.

---

## Element Refinements: Refining What a Container Holds

A refinement may sit inside a type argument, where it constrains every element
the container holds:

```march
fn sum_pos(xs : List({Int | _ > 0})) : Int do
  match xs do
    Nil -> 0
    Cons(h, t) -> need_pos(h) + sum_pos(t)   -- h is known > 0; t is still List({Int | _ > 0})
  end
end

sum_pos([1, 2, 3])     -- proved
sum_pos([1, -2, 3])    -- refinement violation, pointing at -2
```

This works for `List`, `Option`, `Result`, and every user variant type
(`Tree({Int | _ > 0})`), and nests one level deeper (`List(List({Int | p}))`).

**Where a container value owes the element obligation:** at a call argument, a
function's return (every tail, with the facts of the block's `let`s in scope),
an annotated `let`, and a record field or variant constructor argument (a
literal, a `{ r with … }` update, or `W(xs)`), whether or not any other field
carries a refinement of its own, and an actor message's argument
(`Push(xs)` for `on Push(xs : List({Int | _ > 0}))`), which the handler body
then assumes. A literal is checked element by
element. A value whose element refinement is known must *imply* the expected one
(`List({Int | _ > 1})` passes where `List({Int | _ > 0})` is expected; the
reverse is reported with a witness element). A value's element refinement is
known when it is:

- a parameter, or a proved annotated `let`;
- a call to a function whose declared container return
  (`: List({Int | _ > 0})`) was **proved** at its definition (every tail);
- a call through a callback parameter typed `… -> List({Int | p})`, which every
  caller was obliged to meet;
- a call to a polymorphic function, as described next.

Anything else is a recorded skip. Every element a `match` takes out of such a
value carries the fact, whether the scrutinee is a variable or a call
(`match List.head_opt(xs) do Some(h) -> …`).

**An element refinement that names a parameter** means that parameter, at the
call. `fn need_lt(xs : List({Int | _ < n}), n : Int)` called as
`need_lt(ys, 10)` demands `_ < 10` of every element of `ys`, whatever the
caller happens to call `n`; a demand naming a parameter the call does not
supply is a recorded skip. Inside a function, such a fact is about the
binding it names: after `let n = 0`, `xs`'s elements are no longer known to be
`< n`, and a return tail under a binding that rebinds `n` is a recorded skip
rather than checked against the local. A lambda whose parameter is spelled like
a name the demand mentions is not read as that name. On a record field
(`xs : List({Int | _ < n})` naming the sibling field `n`), on a variant
constructor argument (`W(List({Int | _ < n}))`, where `n` is bound by nothing)
or on an expected function codomain, such a refinement is a recorded skip,
never checked.

The same holds for a **return**. A call to a function whose container return
names a parameter and was proved at its definition carries that return at the
call's own arguments:

```march
fn below(n : Int) : List({Int | _ < n}) do [n - 1, n - 2] end

fn t(k : {Int | _ <= 10}) : Int do
  sum_small(below(10)) + sum_small(below(k))   -- both proved (_ < 10)
end
sum_lt5(below(10))                              -- violated: _ < 10 does not imply _ < 5
```

Only an argument that is a variable, a literal, or `+`/`-`/literal-`*`
arithmetic over them is substituted. `below(f(x))` carries nothing. A
`let`-bound result (`let ys = below(k)`) keeps the fact until a name it
mentions is rebound. A recursive call to the function being checked carries the
return at its own arguments, so `clamp(t, n)` inside
`fn clamp(xs, n) : List({Int | _ <= n})` is `_ <= n`. A tuple component works
the same way, and so does a block-level `fn` whose return names only its own
parameters. A function passed as a value carries nothing, because there are no
arguments to substitute.

When such a return fails to imply what a call demands, the result is a
violation only if every caller variable it or the demand mentions is
constrained by a refinement or a guard (`k` above), and the checker can read
every condition on the way to the call. Under a guard it cannot translate
(`if small(k)`), a pattern it does not record (`Some(3) ->`), a `match` arm
after one whose failure it does not record, or a later arm of a `match do`
cond, the call is a recorded skip instead. An `Int` literal arm (`3 ->`) is
recorded: inside it the scrutinee is `3`, and after an unguarded one it is
not. A `Bool` local bound to a comparison or connective (`let ok = k < 5`) is
read as that comparison in a guard, until `ok` or a name it mentions is
rebound. Any other local the guard or the demand mentions (`let ok =
small(k)`, a value destructured from a computed local, a lambda's parameter)
makes the call a skip rather than a violation. If no fact constrains the
variable (`sum_small(below(n))` with `n : Int`), the call is a recorded skip,
unless no value of it could work (`need_ge(below(n), n)` against
`List({Int | _ >= n})` is violated for every `n`). A pattern binder spelled
like a name the slot mentions (`Cons(n, _)` over `List({Int | _ < n})`) gets no
fact from it.

### Relational element refinements

An element refinement says something about each element on its own:

```march
List({Int | _ > 0})   -- every element is positive
```

Some facts are about two values at once. Take a list of key/value pairs where
every value must be bigger than its key. No refinement on the keys alone, or
on the values alone, can say that. It is a fact about the key and the value of
the same pair.

The running example in this section is an association list:

```march
type Assoc(k, v) = ANil | ACons(k, v, Assoc(k, v))
```

To state the fact, give each slot a name and let one slot's predicate mention
the other's name:

```march
Assoc({x : Int | true}, {y : Int | y > x})   -- every value is bigger than its key
```

Here `x` names the key and `y` names the value. `true` means the key on its own
is unconstrained. `y > x` is the relation.

**An entry** is the values one constructor holds for the related slots: the
`k` and `v` fields of one `ACons`. The relation must hold of every entry.

```
ACons(1, 5, ACons(2, 9, ANil))
      ^  ^        ^  ^
      entry (1, 5)   entry (2, 9)
```

Both entries have a value bigger than its key, so this value satisfies the
relation. `ANil` holds no key and no value. It is no entry, so it owes nothing.

The checker uses a relation in three ways.

**Building a value owes the relation, once per entry.** Each `ACons` you write
is checked over its own two fields:

```march
mod Build do
  type Assoc(k, v) = ANil | ACons(k, v, Assoc(k, v))

  fn need_up(_a : Assoc({x : Int | true}, {y : Int | y > x})) : Int do 0 end

  fn ok() : Int do need_up(ACons(1, 5, ACons(2, 9, ANil))) end    -- proved
  fn bad() : Int do need_up(ACons(1, 5, ACons(7, 3, ANil))) end   -- violation
end
```

The violation names the entry that breaks it:

```
refinement violation: the entry (7, 3) passed to `need_up` does not satisfy precondition `y > x`
```

**Matching an entry gives you the relation.** If you bind the key and the value
from the same constructor pattern, the checker knows they are related:

```march
mod Match do
  type Assoc(k, v) = ANil | ACons(k, v, Assoc(k, v))

  fn need_gt(k : Int, v : {Int | _ > k}) : Int do v - k end

  fn first_gap(a : Assoc({x : Int | true}, {y : Int | y > x})) : Int do
    match a do
      ANil -> 0
      ACons(k, v, _) -> need_gt(k, v)                 -- proved
    end
  end

  fn mixed(a : Assoc({x : Int | true}, {y : Int | y > x})) : Int do
    match a do
      ACons(k, _, ACons(_, v, _)) -> need_gt(k, v)    -- skip: no fact the checker derived constrains `v`
      _ -> 0
    end
  end
end
```

In `mixed`, `k` is the first entry's key and `v` is the second entry's value.
They are not one entry, so nothing relates them. Both names must be pattern
variables of the same constructor.

**Passing to a weaker demand works when the relation implies it.** A function
may ask for less than a value promises. Then the checker asks whether every
entry that keeps the promise also meets the demand. This is called projection.

```march
mod Project do
  type Assoc(k, v) = ANil | ACons(k, v, Assoc(k, v))

  fn need_pos_vals(_a : Assoc(Int, {Int | _ > 0})) : Int do 0 end

  fn pos_up(a : Assoc({x : Int | x > 0}, {y : Int | y > x})) : Int do
    need_pos_vals(a)   -- proved
  end

  fn up(a : Assoc({x : Int | true}, {y : Int | y > x})) : Int do
    need_pos_vals(a)   -- violation (e.g. x = -1, y = 0)
  end
end
```

`need_pos_vals` asks only that every value be positive. In `pos_up`, every key
is positive and every value is bigger than its key. So every value is
positive, and the call is proved. In `up`, keys may be negative. The entry
`(-1, 0)` has a value bigger than its key, but the value is not positive. The
checker reports that entry:

```
refinement violation: an element of the container passed as `a` does not satisfy the expected element refinement `_ > 0` (e.g. x = -1, y = 0)
```

**The names are local to each type.** A demand may spell the same relation with
other names. Only the meaning is compared:

```march
mod Rename do
  type Assoc(k, v) = ANil | ACons(k, v, Assoc(k, v))

  fn need_up(_a : Assoc({a : Int | true}, {b : Int | b > a})) : Int do 0 end

  fn renamed(a : Assoc({x : Int | true}, {y : Int | y > x})) : Int do
    need_up(a)   -- proved: `b > a` is `y > x`
  end
end
```

A relation also travels the way any element refinement does. A proved
annotated `let` carries it. So do a proved declared return and the recursive
call of the function being checked:

```march
mod Bump do
  type Assoc(k, v) = ANil | ACons(k, v, Assoc(k, v))

  fn need_up(_a : Assoc({x : Int | true}, {y : Int | y > x})) : Int do 0 end

  fn bump(a : Assoc({x : Int | true}, {y : Int | y > x})) : Assoc({x : Int | true}, {y : Int | y > x}) do
    match a do
      ANil -> ANil
      ACons(k, v, t) -> ACons(k, v + 1, bump(t))   -- proved: the recursive call keeps it
    end
  end

  fn use_bump(a : Assoc({x : Int | true}, {y : Int | y > x})) : Int do
    need_up(bump(a))                               -- proved
  end
end
```

**Details.**

- A slot can mention the names of all its siblings, in any order.
- If a parameter has the same name as a slot's name, the slot's name wins
  inside the type:

  ```march
  fn f(x : Int, a : Assoc({x : Int | true}, {y : Int | y > x})) : Int do … end
  -- inside the type, `x` in `y > x` is the key, not the parameter `x`
  ```

- A slot predicate is split at its top-level `&&`. A part that mentions no
  sibling stays an ordinary fact about that slot. So a predicate over one slot
  is always an ordinary element refinement:

  ```march
  {y : Int | y > 0 && y > x}   -- `y > 0` is a fact about each value; `y > x` is the relation
  ```

- Two slots may mention each other. Each slot's predicate is then one
  relation:

  ```march
  Assoc({x : Int | x < y}, {y : Int | y > x})
  ```

- A constructor whose only field is another container passes the relation on
  to that container, when the inner container holds all the related slots:

  ```march
  type Outer(k, v) = O(Assoc(k, v))   -- a relation on Outer is checked on the inner Assoc's entries
  ```

- You cannot write a relation over type-variable slots.
- You cannot write a relation between two different entries, such as "the keys
  are sorted".

**What is not checked.**

- **A relation is lost when the value goes through a generic function.**
  Calling `need_up` on the result of `shift(a)` is a skip, even when `a`
  carries the relation. A function generic in `k` and `v` keeps each slot's
  own facts. But it may pair the key of one entry with the value of another.
  This `shift` does exactly that:

  ```march
  mod Shift do
    type Assoc(k, v) = ANil | ACons(k, v, Assoc(k, v))

    fn need_up(_a : Assoc({x : Int | true}, {y : Int | y > x})) : Int do 0 end

    fn shift(a : Assoc(k, v)) : Assoc(k, v) do
      match a do
        ACons(k1, _, ACons(_, v2, rest)) -> ACons(k1, v2, rest)
        _ -> a
      end
    end

    fn t() : Int do need_up(shift(ACons(5, 6, ACons(0, 1, ANil)))) end   -- skip
  end
  ```

  The input's entries `(5, 6)` and `(0, 1)` both have a value bigger than its
  key. The result has the single entry `(5, 1)`, which does not. So the call
  is a `parametric-source-unproved` skip, with this message:

  ```
  a relation between `k` and `v` is not preserved through `shift`: a function parametric in them may pair the components of different entries
  ```

  A generic reverse is treated the same way. To carry a relation through a
  combinator, give the combinator a
  [two-argument abstract refinement](#two-arguments-a-relation-between-sibling-slots).

- **A relation on a type that is not entry-shaped is ignored, with a
  warning.** Every constructor must hold one value for each related slot, or
  none of them. This type breaks that rule:

  ```march
  mod Shape do
    type Two(k, v) = K(k) | V(v)

    fn need_two(_t : Two({x : Int | true}, {y : Int | y > x})) : Int do 0 end   -- warning: refinement_unchecked

    fn go() : Int do need_two(V(0 - 5)) end   -- no obligation
  end
  ```

  `V(-5)` holds a value and no key. It sits in no entry, so the value has no
  key to be compared with. The relation is therefore treated as not written.
  It is never assumed and never owed. The checker warns:

  ```
  This relation is not checked: `Two`'s constructor `K` carries a value for `x` without one for `y`, so a relation between them has no entries to hold of
  ```

  The same warning covers these shapes:

  - a slot whose type is itself a container;
  - a slot inside a nested container that mentions an outer slot's name;
  - a constructor that holds some related values directly and others inside a
    nested container;
  - a constructor that holds them inside another type, where they are not one
    entry.

  ```march
  {xs : List(Int) | true}                            -- a slot whose type is a container
  Assoc({x : Int | true}, List({y : Int | y > x}))   -- a nested slot names the outer `x`
  type Mix(k, v) = MX(k, List(v))                    -- `k` direct, `v` inside a List
  type Pairs(k, v) = Pairs((List(k), List(v)))       -- inside a tuple of lists: no entry
  ```

  One type application of both slots does count as entry-shaped. `Map` is
  fine, because it holds its keys and values in one `HEntry(k, v)`.

### Through a polymorphic call

A function that is generic in its element type cannot invent an element, so its
result keeps its argument's element refinement:

```march
fn t(xs : List({Int | _ > 0})) : Int do
  sum_pos(List.drop(List.take(xs, 2), 1))   -- proved, by parametricity
end
```

The checker reads where a value of the element type can **enter** the callee
(its *sources*): an element of a container argument, the argument itself, or the
result of a function argument. Here every source is an element of `xs`. When
sources disagree, the result carries nothing:
`List.append(pos, neg)` holds elements from both lists. A type variable that only
appears in a function argument's *parameters* (`sort_by`'s `cmp : a -> a -> Bool`)
is handed out, not received, so it is not a source.

The rule reads the callee's declared signature, so the checker first confirms
that the signature tells the truth about the callee:

- **The type variable must really be generic.** A type variable in a March
  signature is not rigid: `fn bad(xs : List(a)) : List(a) do [0 - 5] end`
  typechecks, with `a` fixed to `Int` by the body. The checker reads the
  *inferred* parameter types. A variable the body fixed, merged with
  another, or let in through an unannotated parameter carries nothing.
- **The body must not be able to create one.** A function that reaches a builtin
  returning a type variable it was not given (a decoder such as `from_json`, a
  typed global lookup, an actor call), an FFI extern, or an interface method
  whose result mentions a type variable, directly or through another function,
  carries nothing. The builtin classification is computed from the
  typechecker's own builtin table. An interface method counts even when its
  result is one of its arguments' types (`fn norm : t -> t`) and even when the
  module has a single `impl` of it: that `impl` is written at one type and may
  return any value of it. Such a function counts wherever its name appears, not
  only where it is called: passed as an argument (`apply1(dflt, 1)`), bound by
  `let` (`let g = dflt`), stored in a record or tuple, or piped to.
- **A callee with a bound on the variable carries nothing.**

When any of these fails, the call's element obligation is a recorded skip:
silent by default, an error under `cap verified`.

### `map`, `flat_map` and friends: meeting a demand

A call whose result carries no element refinement of its own can still meet the
one its position *demands*. The checker matches the callee's return type
against the demand, then requires every source of the demanded type variable to
meet it:

```march
fn a(ys : List(Int)) : Int do
  sum_pos(List.map(ys, fn y -> if y > 0 do y else 1 end))   -- proved: every tail of the lambda is > 0
end

fn b(pos : List({Int | _ > 0})) : Int do
  sum_pos(List.map(pos, fn y -> y + 1))   -- proved: y comes from pos, so y > 0
end

fn c(ys : List(Int)) : Int do
  sum_pos(List.flat_map(ys, fn y -> [1, 2]))   -- proved
end
```

As `b` shows, a one-parameter lambda passed where the callee's function
argument takes the element type receives its source's element refinement as a
fact, both for this check and for every obligation inside the lambda body.

A *named* function passed there contributes its declared return refinement,
but only when each of its own refined parameters is met by what the callee
hands it at that position: the element refinement of the source there, or (for
a fold's accumulator) the demand itself, see
[Folds](#folds-an-accumulator-invariant). With
`fn dbl(x : {Int | _ > 0}) : {Int | _ > 0}`, `sum_pos(List.map(pos, dbl))`
proves and `sum_pos(List.map(ys, dbl))` over an unrefined `ys` is a skip naming
`dbl`'s unmet precondition.

A lambda with several parameters gets the same fact position by position: each
parameter assumes the element refinement of the type variable at its place in
the callee's function type, when every source of that variable is an element.

```march
fn need_pos(k : {Int | _ > 0}) : Int do k end

fn d(xs : List({Int | _ > 0}), ys : List({Int | _ > 0})) : Int do
  sum_pos(List.zip_with(xs, ys, fn (x, y) -> x + y))       -- proved: x from xs, y from ys
end

fn e(xs : List({Int | _ > 0})) : Int do
  List.fold_left(xs, 0, fn (acc, x) -> acc + need_pos(x))  -- proved: x comes from xs
end

fn s(xs : List({Int | _ > 0})) : List({Int | _ > 0}) do
  List.sort_by(xs, fn (a, b) -> need_pos(a) < need_pos(b)) -- proved: a -> a -> Bool, both from xs
end
```

`fold_left`'s accumulator gets no *domain* fact: its type variable also enters
through the bare initial value and the callback's own result, so
`fn (acc, x) -> need_pos(acc) + x` is a skip. (A demand on the fold's *result*
is different: the accumulator may then assume it, see
[Folds](#folds-an-accumulator-invariant).) A lambda in which any parameter
carries a refinement annotation of its own receives no fact at all (an
[annotated accumulator](#an-annotated-accumulator) whose annotation was proved
aside: its siblings keep theirs), a fact
that names one of the lambda's own parameters is not given to any of them,
and a lambda with fewer parameters than the function type takes arguments (other
than a one-parameter lambda) gets nothing.

A source that does not meet the demand gives a **skip**, never a violation, with
the reason `parametric-source-unproved`. `sum_pos(List.map(ys, fn y -> 0))` is
fine when `ys` is empty, and whether it is empty is the caller's data. Under
`cap verified` the skip is an error, as always.

The same rule applies when the callee returns a single value of the type
variable rather than a container of them, and the demand is a scalar
refinement: a precondition, an annotated `let`, an element of a literal, or a
function's declared return.

```march
fn f(o : Option({Int | _ > 0}), xs : {List({Int | _ > 0}) | len(_) > 0}) : Int do
  need_pos(Option.unwrap_or(o, 1))                         -- proved: an element of o, or 1
  need_pos(Option.unwrap_or_else(o, fn () -> 1))           -- proved
  need_pos(List.fold_left(xs, 1, fn (acc, x) -> x))        -- proved: x comes from xs
  need_pos(List.head(xs) + 1)                              -- proved: List.head(xs) > 0
  need_pos(Option.unwrap_or(o, 0))                         -- skip: the default can fail it
end

fn g(o : Option({Int | _ > 0})) : {Int | _ > 0} do
  Option.unwrap_or(o, 1)                                   -- proved
end
```

An element demand on such a call works the same way: when the value the call
returns is itself a container (`b` instantiated to `List(Int)` at the call),
the whole demand is `b`'s, and each source must meet it as a container. With
`fn pick(c : Bool, x : b, y : b) : b`, `sum_pos(pick(c, pos, [3]))` is proved
and `sum_pos(pick(c, pos, zs))` with `zs : List(Int)` is a skip. A fold's
list-building accumulator is the case that matters; see
[Folds](#folds-an-accumulator-invariant).

### Callbacks and user-written combinators

A callback's refined codomain is a fact wherever its result lands, including in
an element position, and a structurally recursive self-call carries the
function's own element return (the same induction rule as
[Tier 2](#limitations)). Together these prove a hand-written refined `map`:

```march
fn map_pos(xs : List(Int), g : (Int) -> {Int | _ > 0} needs c) : List({Int | _ > 0}) needs c do
  match xs do
    Nil -> Nil
    Cons(h, t) -> Cons(g(h), map_pos(t, g))   -- proved
  end
end
```

The contract is enforced where the callback is passed. A lambda whose return
can break a declared codomain refinement is reported with a witness input,
exactly like a named function:

```march
map_pos(ys, fn y -> y - 1)    -- error: the lambda returns 0 for y = 1
```

A lambda that names a local variable of its enclosing function cannot be run on
its own, so for it the check stays a skip.

A callback type's codomain may name the domain's argument:
`keep : ({x : Int | true}) -> {Bool | _ == (x > 0)}`. Inside the higher-order
function, a guard `if keep(h)` then establishes `h > 0` (and its `else` branch
`h <= 0`), and `let b = keep(h)` binds `b == (h > 0)`. Where a callable is
passed, it is checked under its own parameter name: `fn y -> y > 0` and a
named `is_pos(n : Int) : {Bool | _ == (n > 0)}` both satisfy that codomain,
and `fn y -> y >= 0` or `is_nonneg(n) : {Bool | _ == (n >= 0)}` do not.

A codomain that applies one of the function's *abstract refinements*
(`keep : ({x : a | true}) -> {Bool | _ == p(x)}`, with `p` also in the
signature) does not constrain what may be passed for it: `p` stands for
whatever that callable returns, so any callable satisfies it and the pass site
records no obligation.

### Abstract refinements: `filter` keeps what its predicate says

`List.filter` returns the elements its predicate accepted, and its signature
says so:

```march
fn filter(xs : List(a), pred : a -> Bool[p] needs c) : {List(a[p]) | subset(elts(_), elts(xs))} needs c
```

`p` is an *abstract refinement*. The signature uses it twice:

```march
pred : a -> Bool[p]   -- defines p: whatever pred returns for an element
List(a[p])            -- every element of the result satisfies p
```

At each call, `p` stands for whatever the passed predicate computes. The
shorthand means exactly this spelled-out form, which is also accepted:

```march
fn filter(xs : List(a), pred : ({x : a | true}) -> {Bool | _ == p(x)})
    : {List({a | p(_)}) | subset(elts(_), elts(xs))}
```

The shorthand has three forms:

```march
T[p]                -- means {T | p(_)}, e.g. List(a[p]), Option(a[p]), List(Bool[p])
D -> Bool[p]        -- the definer: means ({x : D | true}) -> {Bool | _ == p(x)}
k -> v -> Bool[p]   -- a definer of a two-argument p
```

A few rules about the definer:

- If the callback's domain already names its argument, the definer keeps that
  name.
- If the domain is refined over `_`, it must name its argument instead.
- Breaking either rule is a parse error that says so.
- A curried callback of two arguments defines a `p` of two arguments. It
  relates two sibling slots; see [Two arguments](#two-arguments-a-relation-between-sibling-slots).
- A tuple domain is one argument, a tuple. So it defines nothing over the
  tuple's parts. Writing one is a parse error, and the message writes the
  curried chain for you.

```march
({v : Int | v > 0}) -> Bool[p]   -- keeps the name `v`
(a, a) -> Bool[p]                -- parse error: one tuple argument
```

Here is `List.filter` at work, with this demand:

```march
fn sum_pos(xs : List({Int | _ > 0})) : Int do … end

sum_pos(List.filter(ys, fn y -> y > 0))     -- proved
let zs = List.filter(ys, fn y -> y > 0)
sum_pos(zs)                                 -- proved
sum_pos(List.filter(pos, fn y -> y < 100))  -- proved when pos : List({Int | _ > 0}):
                                            --   the input's own fact carries over
sum_pos(List.filter(ys, fn y -> y >= 0))    -- skip: abstract-refinement-too-weak
```

At the call, the checker puts the lambda's body in place of `p`. Then it
decides one question for an arbitrary element: does the body imply the
demand?

A predicate too weak for the demand is a skip, never a violation. Filtering an
empty list is fine whatever the predicate. So a too-weak predicate is an error
only under `cap verified`. The reason is `abstract-refinement-too-weak`, and
the message names the lambda and the demand.

Inside `filter` itself, `p` is an uninterpreted function. The body proves its
own return from its guard on `pred(h)` and from the callback's contract. So the
fact is proved, not assumed.

**Your own functions can declare one.** Give a callback parameter a type
ending in `Bool[p]`, and put `a[p]` in an element slot of the return:

```march
fn keep_if(xs : List(a), pred : a -> Bool[p] needs c) : List(a[p]) needs c do … end
```

The body must prove that return like any other element contract. A body that
does not prove it lends nothing at its calls. One that returns its input
unfiltered is an example.

Passing any callable for the defining parameter is always allowed. `p` is, by
definition, what that callable returns. So the pass site owes no codomain
obligation.

**`p` can also sit on a parameter.** Then it is an obligation on the caller,
checked as if the parameter's elements carried the passed predicate:

```march
fn need(xs : List(a[p]), keep : a -> Bool[p] needs c) : Int needs c do … end

need(pos, fn y -> y > 0)      -- proved, when pos : List({Int | _ > 0})
need([1, 2], fn y -> y > 0)   -- proved
need([0, 1], fn y -> y > 0)   -- violation
need(ys, fn y -> y > 0)       -- skip, when ys : List(Int)
```

Inside `need`, the elements of `xs` carry `p`.

**Negation and combined slots.** An element slot may combine `p(_)` with `&&`,
`||` and `!` or `not`. It may also use the ordinary vocabulary over the
element. Spell the negation with `!`, or with `not` and parentheses. `not` is a
function, so it needs the parentheses:

```march
{a | !p(_)}       -- ok
{a | not(p(_))}   -- ok
{a | not p(_)}    -- syntax error
```

At a call, the checker reads the slot with `p` replaced by the passed
predicate:

```march
fn rej(xs : List(a), pred : a -> Bool[p] needs c) : List({a | !p(_)}) needs c do
  match xs do
  Nil -> Nil
  Cons(h, t) -> if pred(h) do rej(t, pred) else Cons(h, rej(t, pred)) end
  end
end

fn sum_nonpos(xs : List({Int | _ <= 0})) : Int do … end
sum_nonpos(rej(ys, fn y -> y > 0))     -- proved: `!(y > 0)`
sum_nonpos(rej(ys, fn y -> y > 5))     -- skip: `!(y > 5)` is too weak
```

A slot may also sit at a concrete base type, as in `Range`'s helper:

```march
pfn filter_list(xs : List(Int), f : Int -> Bool[p]) : List(Int[p]) do … end
```

**Helpers inside a definition.** An accumulator helper may take a parameter
whose elements carry `p`. It is checked like any other parameter:

- If you push an element on the branch where `pred` rejected it, that is a
  violation.
- If you push it without testing `pred`, that is a skip.

```march
acc : List(a[p])   -- the helper's accumulator parameter
Cons(h, acc)       -- pushed where pred(h) was false: violation
```

A recursive helper's element return is proved by induction only when every
element precondition of its recursive call is proved. A skip or a violation
there leaves the return unproved. Then the helper lends nothing to its
callers. This holds for a concrete slot too, such as an accumulator of
positive `Int`s.

The recursive call must also pass the function's own callback, unchanged, for
each abstract refinement:

```march
filt(t, pred)           -- covered
filt(t, fn y -> true)   -- not covered
let q = pred            -- an alias: not covered
```

Two callbacks passed in swapped order, or a rebound `pred`, are not covered
either. A definition may pass its own callback on to another combinator, for
example to `List.filter` inside a `myfilter` with the same signature.

**Shapes that are not read.** If `p` is applied under anything but `&&`, `||`
and `!`, the slot is not read at a call. Two abstract refinements in one slot
are not read either. Both are `abstract-refinement-uninstantiated`. Applying
`p` to another function's result is an error:

```march
{a | p(_) == false}   -- not read at a call
{a | p(q(_))}         -- an error
```

**What can instantiate `p`.** Besides an inline lambda:

```march
fn is_pos(n : Int) : {Bool | _ == (n > 0)} do n > 0 end

sum_pos(List.filter(ys, is_pos))              -- a named predicate: proved
sum_pos(List.filter(ys, fn y -> is_pos(y)))   -- the same (`fn y -> g(y)` is `g`)
let keep = fn y -> y > 0
sum_pos(List.filter(ys, keep))                -- a let-bound lambda: proved
fn keep_pos(ys : List(Int), k : ({x : Int | true}) -> {Bool | _ == (x > 0)}) : Int do
  sum_pos(List.filter(ys, k))                 -- a callback parameter: proved
end
```

A named function or a callback contributes its proved Bool contract over its
one parameter, the shape `is_pos` has above. The `==` may be written either
way round. A contract the definition does not prove never reaches a caller.
So it never instantiates `p` either. A predicate whose return type is a plain
`Bool` instantiates nothing.

A `let`-bound lambda is read as the lambda itself. It shadows a top-level
function of the same name. It stops counting once its name is rebound.

**Lambda bodies.** A lambda's body is read as an exact predicate over its
parameter, never a weaker one. The reader understands:

- `&&`, `||`, `!` and `not`;
- `if`;
- a `match` on a Bool, with `true` and `false` arms, or one of them and `_`,
  and no guards;
- a call to a `let`-bound lambda, read as its body with the arguments put in;
- a call to a function or callback with a proved Bool contract over any number
  of parameters, read as that contract with the arguments put in order.

```march
fn gt(n : Int, m : Int) : {Bool | _ == (n > m)} do n > m end

sum_pos(List.filter(ys, fn y -> is_pos(y) && y < 100))             -- proved
sum_pos(List.filter(ys, fn y -> if y > 0 do y < 100 else false end)) -- proved
sum_pos(List.filter(ys, fn y -> gt(y, 0)))                         -- proved: `y > 0`
sum_pos(List.filter(ys, fn y -> gt(0, y)))                         -- skip: too weak
sum_pos(List.filter(ys, fn y -> is_pos(y) || y < 100))             -- skip: too weak
```

A too-weak skip prints the lambda and what it was read as:

```
`fn y -> is_pos(y) || y < 100` (read as `y > 0 || y < 100`) does not imply `_ > 0`
```

The body may also mention the caller's own local variables (its parameters,
`let`s, lambda parameters and `match` binders). The element fact then names
that variable, and it is read in the caller's scope, where the variable's own
refinement can discharge the demand. This is how a `List.filter` with a captured
bound proves a relational return:

```march
fn small(xs : List(Int), n : Int) : List({Int | _ < n}) do
  List.filter(xs, fn y -> y < n)       -- proved; `small(ys, 10)` is `List({Int | _ < 10})`
end
fn g(xs : List(Int), k : {Int | _ <= 10}) : Int do
  sum_lt10(List.filter(xs, fn y -> y < k))   -- proved from `k <= 10`
end
fn h(xs : List(Int), k : Int) : Int do
  sum_lt10(List.filter(xs, fn y -> gt(y, k)))   -- skip: nothing bounds `k`
end
```

A captured variable must be one the call can see and that nothing rebinds on
the way to the use. A module-level name is declined, and the message names it.
A `let`-bound lambda, or a `let`-bound result, whose captured variable is
rebound before the call or the use is forgotten, so the call is a skip. A
`let`-bound lambda that captures a variable is still declined when it is
*called inside* the lambda body (`fn y -> f(y) && y > 0`), and so is a capture
the reader would only introduce by inlining.

Calls to `let`-bound lambdas are inlined at most four deep. `f4` calling `f3`
calling `f2` calling `f1` is read. One level more is declined, and the message
names the bound.

A helper's Bool contract holds only for arguments that meet its refined
parameters. So the reader inlines a helper only where each of those is proved
at the call. The facts come from two places:

- what the combinator's callback domain promises, which for a plain
  `a -> Bool[p]` is nothing;
- what the lambda has already decided on the way to the call, such as the left
  side of `&&` or `||`, or an `if` condition.

```march
fn weird(a : {Int | _ > 0}) : {Bool | _ == (a > 0)} do a > 0 end

sum_pos(List.filter(ys, fn y -> weird(y)))            -- declined: weird's precondition is not proved
sum_pos(List.filter(ys, fn y -> y > 0 && weird(y)))   -- proved: read as `y > 0 && y > 0`
```

**The standard library.** These combinators carry `p`:

- `List.filter`, `List.take_while` and `List.partition`;
- `List.find`, with an `Option` result;
- `Option.filter`;
- the bare `filter` (`Prelude.filter`), `Enum.filter`, `Enum.take_while` and
  `Iterable.filter`, each returning a `List`;
- `Enum.find` and `Iterable.find`, each returning an `Option`;
- `Range.filter`, whose predicate is over `Int`;
- `Deque.filter`, returning a `Deque`.

The last bullet of
[What element refinements do not do](#what-element-refinements-do-not-do)
explains how a type whose elements sit in `List` fields is checked.

```march
fn one_pos(o : Option({Int | _ > 0})) : Int do … end
one_pos(List.find(ys, fn y -> y > 0))         -- proved
one_pos(Option.filter(o, is_pos))             -- proved
sum_pos(List.take_while(ys, is_pos))          -- proved
sum_pos(filter(ys, fn y -> y > 0))            -- proved: Prelude.filter
one_pos(Enum.find(ys, fn y -> y > 0))         -- proved
sum_pos(Range.filter(Range.new(0, n), fn y -> y > 0))  -- proved
sum_pos(Deque.to_list(Deque.filter(d, fn y -> y > 0))) -- proved
```

Each proves its own contract on the definition side. None is assumed.

**Tuples: `List.partition`.** A return that is a tuple of containers carries
one element slot per component:

```march
fn partition(xs : List(a), pred : a -> Bool[p] needs c) : (List(a[p]), List({a | !p(_)})) needs c

let (pos, neg) = List.partition(ys, fn y -> y > 0)
sum_pos(pos)                                  -- proved: `y > 0`
sum_nonpos(neg)                               -- proved: `!(y > 0)`
sum_pos(neg)                                  -- skip: too weak (`!(y > 0)`)
match List.partition(ys, fn y -> y > 0) do
(pos, _) -> sum_pos(pos)                      -- proved
end
```

A component reaches a demand only when you destructure the call directly.
There are two ways:

- a `let` with a tuple pattern;
- a `match` with exactly one arm, no guard, whose pattern is a tuple of names
  and `_`.

Each name then stands for its component of that call. An alias of the name
keeps it. The fact ends when the name, or a name the call mentions, is
rebound.

```march
let (a, b) = g(…)                  -- a let with a tuple pattern
match g(…) do (a, _) -> … end      -- one arm, a tuple of names and `_`
let p2 = pos                       -- an alias keeps the fact
```

Your own function may declare such a return, abstract or not:

```march
fn split_pos(xs : List(Int)) : (List({Int | _ > 0}), List(Int)) do … end
```

Every tail is checked component by component. A tail may be a tuple literal,
a recursive call through the structural induction hypothesis, or a call to
another proved tuple return. A recursive result destructured in the body
carries the hypothesis as well:

```march
let (yes, no) = part(t, pred)
```

`List.partition` uses a tail-recursive accumulator, a top-level helper named
`partition_go`. Its `yes` and `no` parameters carry the two element slots, and
they are checked at every push. So both halves are proved on the definition
side.

#### Two arguments: a relation between sibling slots

Some filters decide on a key and a value together. Their callback takes two
arguments, so it defines a `p` of two arguments.

In March a two-argument callback is a curried chain, whichever way the
combinator calls it. A tuple domain is one argument:

```march
D1 -> D2 -> Bool   -- two arguments
(D1, D2) -> Bool   -- ONE argument, a tuple
```

The definer applies `p` to both of its argument names, in order. Each use of
`p` then relates two sibling slots of one type, as a
[relational element refinement](#relational-element-refinements) does. The
shorthand marks every slot that `p` relates, in slot order:

```march
type Assoc(k, v) = ANil | ACons(k, v, Assoc(k, v))

fn filt(a : Assoc(k, v), keep : k -> v -> Bool[p] needs c) : Assoc(k[p], v[p]) needs c do
  match a do
    ANil -> ANil
    ACons(k, v, t) -> if keep(k, v) do ACons(k, v, filt(t, keep)) else filt(t, keep) end
  end
end
```

It means exactly the spelled-out form, which is also accepted:

```march
fn filt(a : Assoc(k, v), keep : ({x : k | true}) -> ({y : v | true}) -> {Bool | _ == p(x, y)})
    : Assoc({x : k | true}, {y : v | p(x, y)}) do
  …
end
```

The slot markings mean one relation only because `p` takes two arguments. The
checker reads that from the definer in the same signature. With a
one-argument `p`, the same markings are two separate facts, one per slot:

```march
keep : k -> v -> Bool[p]   -- with Assoc(k[p], v[p]): one relation over each entry
keep : k -> Bool[p]        -- with Assoc(k[p], k[p]): two facts, one per slot
```

A domain may name its argument in the chain, as for one argument. Two domains
may not share one name:

```march
({x : Int | x > 0}) -> v -> Bool[p]
```

**What the return means.** The return says that every entry of the result
satisfies `p`. Inside `filt`, `p` is an uninterpreted function of two
arguments. Calling `keep` on a key and a value is `p` of that key and value.
So the guard in the body is exactly what it needs to prove its return.

**At a call, `p` is what the passed callable computes.** The checker compares
the relation it produces with the demand. A demand about one slot is met by
[projection](#relational-element-refinements), as for a written relation:

```march
mod Filt do
  type Assoc(k, v) = ANil | ACons(k, v, Assoc(k, v))

  fn filt(a : Assoc(k, v), keep : k -> v -> Bool[p] needs c) : Assoc(k[p], v[p]) needs c do
    match a do
      ANil -> ANil
      ACons(k, v, t) -> if keep(k, v) do ACons(k, v, filt(t, keep)) else filt(t, keep) end
    end
  end

  fn need_pos(_a : Assoc(Int, {Int | _ > 0})) : Int do 0 end
  fn need_up(_a : Assoc({x : Int | true}, {y : Int | y > x})) : Int do 0 end

  fn t1(a : Assoc(Int, Int)) : Int do need_pos(filt(a, fn (_k, v) -> v > 0)) end          -- proved
  fn t2(a : Assoc(Int, Int)) : Int do need_up(filt(a, fn (k, v) -> v > k)) end            -- proved: the relation itself
  fn t3(a : Assoc(Int, Int)) : Int do need_pos(filt(a, fn (k, v) -> k > 0 && v > k)) end  -- proved: projected onto the values
  fn t4(a : Assoc(Int, Int)) : Int do need_pos(filt(a, fn (k, v) -> v > k)) end           -- skip: too weak (a negative key)
  fn t5(a : Assoc(Int, Int)) : Int do need_pos(filt(a, fn (_k, v) -> v >= 0)) end         -- skip: too weak
end
```

The two skips are `abstract-refinement-too-weak`. The message for `t4` is:

```
`fn (k, v) -> v > k` does not imply `_ > 0`
```

In `t4`, an entry such as `(-1, 0)` passes the filter, and its value is not
positive.

**What you can pass for a two-argument `p`:**

- an uncurried lambda, for a combinator that calls its callback with both
  arguments at once;
- a curried lambda, for a combinator that calls it in two steps (today that
  counts only for a parameter's `p` and for the assumed returns of `Map.filter`
  and `HashMap.filter`, below; see "Not yet");
- either of those bound by `let`;
- a function with a proved Bool contract over two parameters;
- a callback parameter that itself defines a two-argument abstract refinement
  of the enclosing function, passing its own `p` on.

A lambda may capture the caller's own variables, under the rule for one
argument ([captured variables](#abstract-refinements-filter-keeps-what-its-predicate-says)):
`filt(a, fn (k, v) -> v > k + n)` gives `y > x + n`, read with `n`'s own
refinement. A captured name that is also a parameter of the callee (a slot
`{y : v | p(x, y) && y > n}` of a callee with its own `n`) or a slot binder
stays the caller's (since 2026-10-26).

```march
fn (k, v) -> v > k                                       -- uncurried lambda
fn k -> fn v -> v > k                                    -- curried lambda
fn above(k : Int, v : Int) : {Bool | _ == (v > k)} do … end   -- a named function
keep : k -> v -> Bool[q]                                 -- a callback parameter, passing its q on
```

Anything else is `abstract-refinement-uninstantiated`, and the message says
why. Two cases are worth knowing.

**A name bound twice.** A lambda that binds one name twice in one parameter
list is not a program at all. Since 2026-10-22 the typechecker rejects it as
[`duplicate_binder`]({{ site.baseurl }}/docs/errors/duplicate_binder/). It
rejects a function's parameter list and a pattern the same way. Before that,
the interpreter and compiled code disagreed about which argument the name
meant. A curried chain that reuses a name is ordinary shadowing, and it still
typechecks. It instantiates nothing. The call is an
`abstract-refinement-uninstantiated` skip.

```march
fn (x, x) -> x > 0                  -- duplicate_binder
fn two(a : Int, a : Int) : Int      -- duplicate_binder
(a, a)                              -- duplicate_binder, in a pattern
fn k -> fn k -> k > 0               -- typechecks; skip: "the lambda passed for `p` binds `k` twice"
```

**A chain ending in a concrete contract.** Nothing checks the callable passed
for such a parameter against its contract. So inside the function, calling it
gives no fact. Passing it on to `filt` instantiates nothing. A one-argument
codomain contract, by contrast, is checked at each call, as above.

```march
kk : ({x : Int | true}) -> ({y : Int | true}) -> {Bool | _ == (y > x)}   -- carries no fact yet
```

**`p` can also sit on a parameter.** Then the argument's entries must meet the
relation that the passed callable computes. A callable that makes the
relation constant still binds it. Passing one that always returns `false` is a
violation for any non-empty argument:

```march
fn need(a : Assoc({x : k | true}, {y : v | p(x, y)}), keep : k -> v -> Bool[p] needs c) : Int needs c do … end

need(ACons(1, 2, ANil), fn (k, v) -> v > k)       -- proved
need(ACons(1, 2, ANil), fn (_k, _v) -> false)     -- violation: the entry (1, 2)
```

**A slot may also mention another parameter of the callee.** That name is read
at the call's argument for it. This holds on a return and on a parameter
alike:

```march
{y : Int | p(x, y) && y > n}   -- `n` is the call's argument for the parameter `n`
```

**The input's slot facts carry over. Its relations do not.** A fact about each
value of the input still holds of each value of the result, as for one
argument. A relation on the input is not carried. The result's entries are not
the input's, and a function generic in `k` and `v` may pair the key of one
entry with the value of another (see `shift` under
[relational element refinements](#relational-element-refinements)).

```march
-- a : Assoc(Int, {Int | _ > 0})
filt(a, fn (_k, v) -> v < 100)   -- meets Assoc(Int, {Int | _ > 0 && _ < 100})
```

**The signature is checked.** Each of these mistakes is an
`abstract_refinement_misuse` error, and the message gives the fix:

- the definer does not apply `p` to every argument of its chain, once each, in
  order;
- a use of `p` does not name distinct binders of sibling slots, for example it
  marks a single slot or a number of slots other than two;
- an argument has different types in the definer and in a use;
- the container is not entry-shaped (every constructor must hold one `k` and
  one `v`, or neither; see
  [relational element refinements](#relational-element-refinements));
- one `p` is used with two arities.

```march
p(y)                                   -- under a two-argument callback: error
p(y, x)                                -- arguments out of order: error
Assoc(k, v[p])                         -- one slot: error, the fix is Assoc(k[p], v[p])
Assoc(k, {v | p(_)})                   -- the same
HamtMap(HEntry(k, v))                  -- inside another type, one type application of both: fine
```

**Not yet.** Inside a body, a callback called in two steps gives the second
step no fact. So a combinator written that way does not prove its relational
return, and its calls instantiate nothing. (March has no syntax for calling
the result directly, as in `keep(k)(v)`.)

```march
let g = keep(k)
if g(v) do … else … end   -- no fact about k and v
```

**`Map.filter` carries it, assumed.** Its callback is curried, and it decides
on a key and a value together:

```march
@[assume]
fn filter(m : Map(k, v), pred : k -> v -> Bool[p] needs c, cmp : k -> k -> Bool needs c2)
    : {Map(k[p], v[p]) | subset(keys(_), keys(m))} needs c, c2 do … end
```

```march
mod MapFilter do
  fn need_vals(_m : Map(String, {Int | _ > 0})) : Int do 0 end
  fn need_rel(_m : Map({x : Int | true}, {y : Int | y > x})) : Int do 0 end

  fn t1(m : Map(String, Int)) : Int do
    need_vals(Map.filter(m, fn _k -> fn v -> v > 0, Map.str_cmp))    -- proved
  end
  fn t2(n : Map(Int, Int)) : Int do
    need_rel(Map.filter(n, fn k -> fn v -> v > k, Map.int_cmp))      -- proved
  end
  fn t3(m : Map(String, Int)) : Int do
    need_vals(Map.filter(m, fn _k -> fn v -> v >= 0, Map.str_cmp))   -- skip: too weak
  end
end
```

`Map`'s body goes through a list of tuples, and it calls `pred` in two steps.
So the checker cannot prove the entry fact. It is `@[assume]`d, like every
other `Map` contract.

`@[assume]` on a function whose return has an element entry assumes that
entry. The entry may be slots, relations or abstract applications. The body is
not checked against it. The definition counts one `trusted` postcondition per
entry in `--refine-report`, and it is accepted under `cap verified`.

At a call, an assumed entry is instantiated like a proved one, with two
differences:

- An assumed callee is asked only that its type variables are generic in its
  inferred type. Its parameters must be annotated.
- The input's own element facts are not added. A map of positive values,
  filtered to values below 100, does not meet a demand for values that are
  both. The too-weak message says so.

```march
-- m : Map(String, {Int | _ > 0})
Map.filter(m, fn _k -> fn v -> v < 100, Map.str_cmp)   -- does not meet `_ > 0 && _ < 100`
```

The property test in `test/stdlib/test_map.march` checks the fact at run time.

`HashMap.filter` carries the same assumed entry fact, with no comparator and
no key-set contract:

```march
@[assume]
fn filter(m : HashMap(k, v), pred : k -> v -> Bool[p] needs c) : HashMap(k[p], v[p]) needs c do … end
```

Its property test is in `test/stdlib/test_hash_map.march`. `OrderedMap.filter`
and a list of pairs do not carry it yet; see
[Limitations](#open-gaps-in-element-and-abstract-refinements).

#### `Map`'s own functions

`Map.insert`, `get`, `get_or`, `remove`, `keys`, `values`, `merge`,
`map_values` and `singleton` carry a refined map's key and value facts. This
is not assumed: each is annotated with its generic type, and the parametric
element rule (the one `List.reverse` uses) checks that its body cannot make a
`k` or a `v`. So every value of the result entered through an argument, and a
demand on the result is checked against each one.

```march
mod MapFlow do
  fn need_vals(_m : Map(String, {Int | _ > 0})) : Int do 0 end
  fn one_pos(_o : Option({Int | _ > 0})) : Int do 0 end

  fn t1(m : Map(String, {Int | _ > 0})) : Int do
    need_vals(Map.insert(m, "b", 5, Map.str_cmp))   -- proved: m's values, and 5
  end
  fn t2(m : Map(String, {Int | _ > 0})) : Int do
    need_vals(Map.insert(m, "b", 0, Map.str_cmp))   -- skip: 0 is not positive
  end
  fn t3(m : Map(String, {Int | _ > 0})) : Int do
    one_pos(Map.get(m, "a", Map.str_cmp))           -- proved
  end
  fn t4(m : Map(String, Int)) : Int do
    need_vals(Map.map_values(m, fn v -> v * v + 1)) -- proved: from the lambda
  end
end
```

`Map`'s representation hides both parameters: its values sit in a trie of
lists of pairs, not in fields the checker models. A type like that is a source
only when it is declared opaque (`ptype` or `opaque type`), and only when no other
declaration of the same name is a plain `type`. No construction of
such a value establishes an element fact (it is a recorded skip), so its facts
come only from declarations, assumed returns and these parametric calls. A
plain `type` with the same hidden shape stays a skip.

These do not carry it: `Map.empty()` (no parameter shows `k` and `v` are
generic, so it is not a source and `Map.insert(Map.empty(), …)` is a skip),
the functions over lists of pairs (`from_list`, `to_list`, `entries`), and the
unannotated `merge_with`. `HashMap`'s and `Set`'s functions other than the
filters are not annotated yet.

#### What abstract refinements do not do

These apply to one argument and two alike. Where a demand meets one of them,
the reason is `abstract-refinement-uninstantiated`. The two-argument gaps are
also collected under
[Limitations](#open-gaps-in-element-and-abstract-refinements).

- **A predicate with no proved Bool contract instantiates nothing.** This is
  true by name and when called inside a lambda. No contract is inferred from a
  body. Passed by name, a predicate must also take one parameter. A bare
  two-parameter `gt` has no one-argument meaning. Calling it inside a lambda
  is read:

  ```march
  sum_pos(List.filter(ys, fn y -> gt(y, 0)))   -- read as `y > 0`
  ```

- **Some lambda bodies are not translated.** The checker declines them, and
  the message names the construct. These are:
  - a body that mentions a name besides its parameter;
  - a block with `let`;
  - a `match` on anything but a Bool, or one with guards;
  - an `if` or Bool `match` used as a non-Bool value;
  - a call to a function with no proved contract, or to the lambda's own
    parameter;
  - a call whose head is computed;
  - a `let`-bound lambda that names itself;
  - inlining deeper than four `let`-bound lambdas.

  Int-valued helpers are not inlined. Neither is a helper whose refined
  parameters are not proved at the call inside the lambda.

  ```march
  fn y -> y > m       -- mentions `m`: declined
  fn y -> score(y) > 3   -- with score : {Int | _ == …}: not inlined
  ```

- **A callback parameter's contract is taken on trust from its callers.**
  Inside `keep_pos` above, the contract on `k` instantiates `p`. But it is only
  as good as the obligation at each place `keep_pos` is called. Today, passing
  a callable whose return is not known to meet it is a skip there, not a
  violation.

- **`Map.filter` does not keep its input's facts.** `Map`'s other functions
  carry them by parametricity (see [`Map`'s own functions](#maps-own-functions)),
  but an assumed callee is never conjoined with its input. A fold's
  accumulator invariant needs no abstract refinement at all; see
  [Folds](#folds-an-accumulator-invariant).

- **Not every combinator carries `p`.**
  - `drop_while` (`List`, `Enum`) keeps no element fact. Its result starts at
    the first element that FAILS `pred`, so nothing holds of all of it.
  - `List.filter_map`'s callback returns an `Option`, not a `Bool`, so nothing
    defines `p`.
  - `List.find_index` returns an index, not an element.

- **A tuple component counts only through direct destructuring.** These carry
  no component fact:
  - taking a component with a function such as `Tuple.first`;
  - binding the tuple whole and taking it apart later;
  - a `match` with more than one arm, or with a refutable component;
  - a tuple `let` whose call mentions one of its own names;
  - a nested tuple, or a tuple inside a container;
  - a tuple passed on to another function.

  ```march
  Tuple.first(g(…))                  -- no fact
  let r = g(…)                       -- then `match r do …`: no fact
  (Cons(_, pos), _) -> …             -- a refutable component: no fact
  let (xs, b) = g(xs)                -- the call mentions `xs`: no fact
  ```

- **A String callback on the definition side is not read yet.** Inside a
  combinator over a list of strings, calling the callback does not yet reflect
  as `p`. So a body written by hand over strings does not prove its return.
  Delegating to `List.filter` does.

  ```march
  f : String -> Bool[p]   -- `f(h)` inside the body is not read as `p(h)`
  ```

- **`p` only works in an element slot.** It does not work on a bare scalar
  return, and not through `interface`/`impl` dispatch.

  ```march
  (a) -> {a | p(_)}   -- not supported
  ```

### Folds: an accumulator invariant

A demand on the result of a fold is read as the invariant its accumulator
keeps. Look at `List.fold_left`'s signature:

```march
fn fold_left(xs : List(a), acc : b, f : b -> a -> b needs c) : b needs c
```

It is generic in `b`. So every `b` it returns is either the initial value or
a result of `f`. Every `b` it hands to `f` is one of those again. The demand
therefore holds when two things do:

- **the base**: the initial value meets it;
- **the step**: `f` returns a value that meets it, assuming the demand of each
  of its parameters whose type is exactly `b`.

```march
fn need_nn(k : {Int | _ >= 0}) : Int do k end
fn need_pos(k : {Int | _ > 0}) : Int do k end

fn count(ys : List(Int)) : Int do
  need_nn(List.fold_left(ys, 0, fn (acc, _x) -> acc + 1))      -- proved
end

fn drained(pos : List({Int | _ > 0})) : Int do
  need_nn(List.fold_left(pos, 0, fn (acc, x) -> acc - x))      -- skip: the step can break it
end

fn summed(pos : List({Int | _ > 0})) : Int do
  need_pos(List.fold_left(pos, 0, fn (acc, x) -> acc + x))     -- skip: the base 0 fails it
end

fn running_max(ys : List(Int)) : {Int | _ >= 0} do
  List.fold_left(ys, 0, fn (a, x) -> if x > a do x else a end) -- proved, at a return
end
```

The step may also use what its other parameters know. In `drained`, `x` has
`pos`'s element refinement. The step may use anything it captures too. Adding
a captured positive `m` proves, and adding a captured unrefined `m` does not.

Nothing about how often, or in what order, the step runs is assumed. Running
it zero times is the base. So these all work the same way:

- `fold_right`, whose accumulator is the second parameter;
- the curried `Enum.fold`, whose step is read as one two-parameter lambda;
- `Enum.reduce`, which has no initial value: the list's elements are the base,
  and both parameters assume the demand;
- a fold you write yourself.

Nothing here is specific to the stdlib's folds. The rule applies to any
function generic in its return variable, with a callback that consumes it.

**The accumulator can be a container.** Then an element demand on the fold's
result sets `b` to that refined list. The initial list must meet it. The step,
assuming the list it is handed meets it, must build one that does.

```march
fn sum_pos(xs : List({Int | _ > 0})) : Int do 0 end

fn reversed(pos : List({Int | _ > 0})) : Int do
  sum_pos(List.fold_left(pos, [], fn (acc, x) -> Cons(x, acc)))       -- proved
end

fn kept(ys : List(Int)) : List({Int | _ > 0}) do
  List.fold_left(ys, [1], fn (acc, x) -> if x > 0 do Cons(x, acc) else acc end) -- proved
end

fn copied(ys : List(Int)) : Int do
  sum_pos(List.fold_left(ys, [], fn (acc, x) -> Cons(x, acc)))        -- skip: x is not known positive
end

fn seeded(pos : List({Int | _ > 0})) : Int do
  sum_pos(List.fold_left(pos, [0], fn (acc, x) -> Cons(x, acc)))      -- skip: the base [0] fails it
end
```

`List.fold_right`, the curried `Enum.fold` and a nested fold prove the same
way. In a nested fold, the inner fold's initial value is the outer
accumulator, which meets the demand by the outer assumption. A curried step's
inner parameter also gets its element refinement here:

```march
need_pos(Enum.fold(pos, 1, fn a -> fn x -> a + x))   -- proved: `x` comes from pos
```

**Which stdlib folds carry it.**

- `List.fold_left`, `List.fold_right` and the prelude's `fold_left`;
- `Enum.fold`, `Iterable.fold`, `Enum.reduce` and `Range.reduce`;
- `Map.fold`, `Set.fold` and `HashMap.fold`;
- `SortedSet.fold` and `OrderedMap.fold`, whose collection parameter is a
  record (`{cmp: …, tree: …}`): the parametricity check matches a declared
  record field by field;
- `Array.fold_left`, `RRB.fold`, `RRB.fold_left`, `Deque.fold_left` and
  `Deque.fold_right`;
- `Hamt.fold`, whose callback is curried.

Each declares its accumulator `b` and its callback's arrow. The parametricity
checks read those:

```march
f : b -> k -> v -> b   -- the map folds
f : b -> a -> b        -- the rest declare one of these two
f : a -> b -> b
```

`List.scan_left` and the curried `Enum.scan` return every accumulator value as
a list. So an element demand on their result is the same invariant:

```march
sum_nn(Enum.scan(ys, 0, fn a -> fn _x -> a + 1))   -- proved
```

```march
fn entries(m : Map(String, Int)) : Int do
  need_nn(Map.fold(m, 0, fn (acc, _k, _v) -> acc + 1))         -- proved
end

fn shrink(d : Deque.Deque(Int)) : Int do
  need_nn(Deque.fold_left(d, 0, fn (acc, _x) -> acc - 1))      -- skip: the step can break it
end
```

These folds do **not** carry it, and a demand through them stays a skip:

- the `NativeArray` folds, such as `fold_int`: the body is one builtin, which
  the checks cannot see through;
- `Seq.fold`, `Seq.fold_while` and the folds built on them, `JsonStream.fold`
  and `Flow.reduce`: the accumulator travels through a closure stored in data.

None of these is `@[assume]`d. Parametricity is checked, never taken on trust.

A refuted base or step is a **skip, never a violation**. Each has its own
reason, `accumulator-base-unproved` or `accumulator-step-unproved`, so the
report says which half failed. A failing base can be harmless on a non-empty
list. A failing step can be harmless on an empty one. And a true property
need not be an invariant of the step. A fold that adds 1 from 0 never returns
-1, but "not -1" before a step does not imply "not -1" after it. Under
`cap verified` the skip is an error, as always.

The argument rests on the callee being unable to make a `b` of its own. So it
applies only where the [parametricity checks](#through-a-polymorphic-call)
pass. A "fold" gets no assumption, and keeps the plain
`parametric-source-unproved` skip, when it does any of these:

- its body fixes `b`;
- it feeds the step a value it built;
- it takes an unannotated callback;
- it calls a decoder or an interface method returning a type variable;
- it is marked `@[trusted]` or `@[assume]`, or dispatched through an `impl`.

The rule also declines a step that uses `let?` or `let*`, and a step whose
parameter is spelled like a name the demand mentions. An accumulator
parameter with its own refinement annotation is the next subsection's case.

Only a demand the checker already traces reaches a fold:

- a closed scalar demand: a precondition, an annotated `let`, or a closed
  return;
- an element demand on the call, or a declared element return.

```march
one_pos(Enum.reduce(pos, …))           -- an element demand on the call
sum_pos(List.fold_left(pos, [], …))    -- the same
: {Int | _ >= lo}                      -- a relational scalar return: not traced yet
```

A `let`-bound fold result used later carries nothing, unless the accumulator
is annotated (below). The step's tails are checked where the lambda is
written. So a tail that names something bound inside the step is not checked,
and the call is a skip:

```march
match acc do Cons(h, _) -> Cons(h, acc) … end   -- `h` is bound inside the step: skip
```

#### An annotated accumulator

You can state the invariant yourself by annotating the accumulator:

```march
fn (acc : {Int | _ > 0}, x) -> …
```

The annotation is checked as exactly the judgment above, with the annotation
in place of a demand. The initial value must meet it. The step, assuming it of
every parameter typed `b`, must return a value that meets it.

When it holds, `acc` may assume it inside the step's body. The call's result
carries it too. So a `let`-bound fold result has the fact with no demand on
the call:

```march
fn count(ys : List(Int)) : Int do
  let s = List.fold_left(ys, 1, fn (acc : {Int | _ > 0}, _x) ->
    let _u = need_pos(acc)                                 -- proved: acc assumes it
    acc + 1)
  need_pos(s) + need_nn(s)                                 -- both proved
end

fn above(ys : List(Int), lo : Int) : Int do
  let s = List.fold_left(ys, lo, fn (acc : {Int | _ >= lo}, _x) -> acc + 1)
  need_ge(s, lo)                                           -- proved
end

fn zeroed(ys : List(Int)) : Int do
  let s = List.fold_left(ys, 0, fn (acc : {Int | _ > 0}, _x) -> acc + 1)
  need_pos(s)                         -- skip: the base 0 fails the annotation
end

fn shrinking(ys : List(Int)) : Int do
  List.fold_left(ys, 1, fn (acc : {Int | _ > 0}, _x) -> acc - 1) -- skip: the step breaks it
end
```

The annotation is an obligation of its own, on the parameter. It is reported
against the callee, `List.fold_left`, with the same two reasons. A refuted
base or step is a skip, never a violation, for the reasons above. Under
`cap verified` it is an error.

An annotation that does not hold is not assumed, in the body or of the
result. The fact belongs to its call's result. It is retired like any other
fact when the result is rebound, or when a name the annotation mentions is
rebound, such as `lo` above.

If the call also has a demand on it, the annotation is checked and must imply
the demand. A return tail counts as a demand. If the annotation does not hold,
or does not imply the demand, the demand is tried as the invariant on its own,
as if the parameter were unannotated. The annotation is never assumed for it.

```march
need_nn(List.fold_left(ys, 1, fn (acc : {Int | _ > 0}, _x) -> acc + 1))   -- annotation and demand
```

The same gates apply. The callee must be generic in its return variable `b`
by the parametricity checks. It must not be `@[trusted]`, `@[assume]` or an
`impl` method. The shape is narrow:

- The callee's declared return is a bare type variable `b`, and the annotated
  parameter's type is exactly `b`. The lambda must be written inline. A
  `let`-bound lambda passed by name is not read as an invariant; its
  annotation is checked at the pass site, as a named function's is.
- The annotation refines the value itself, not a container's elements. An
  annotation on a list accumulator's elements stays as it was: not checked,
  not assumed.
- Exactly one parameter typed `b` is annotated. The others typed `b` assume it
  too. Two annotated ones are left as they were.
- A one-parameter lambda is checked at the pass site instead, as any refined
  callable is. That includes the outer lambda of a curried step. Annotating an
  inner curried parameter is read as above.

```march
acc : List({Int | _ > 0})                              -- a container's elements: not read
fn (a : {Int | _ > 0}, c) -> a + c                     -- passed as f : b -> b -> b: `c` assumes it too
fn (k : {Int | _ > 0}) -> k + 1                        -- passed as f : b -> b: violation at the pass site
Enum.fold(ys, 1, fn (a : {Int | _ > 0}) -> fn x -> …)  -- the outer lambda of a curried step: pass site
```

The one-parameter case is a violation because `b` does not imply `_ > 0`.

An annotation on the *element* parameter is not an invariant of anything. It
is a claim about the list's elements that nobody checks. So it is neither
checked nor assumed. Give the list the refinement instead, and the element
parameter gets it:

```march
fn (acc, x : {Int | _ > 0}) -> …   -- not checked, not assumed
xs : List({Int | _ > 0})           -- do this instead: then `x` gets it
```

### What element refinements do not do

- **Only these combinators carry an abstract refinement:** `List.filter`,
  `List.find`, `List.take_while`, `Option.filter`, `List.partition` (per
  component), `Prelude.filter` (the bare `filter`), `Enum.filter`,
  `Enum.find`, `Enum.take_while`, `Iterable.filter`, `Iterable.find`,
  `Range.filter`, `Deque.filter` and, over a key and a value together and
  assumed rather than proved, `Map.filter` and `HashMap.filter`. Each is
  instantiated from a lambda (whose body may combine `&&`/`||`/`not`/`if` and
  calls to proved helpers), a named predicate with a proved contract, a callback parameter or a
  `let`-bound lambda; see [Abstract refinements](#abstract-refinements-filter-keeps-what-its-predicate-says).
- **A scalar demand is traced only when it is closed.** `need_pos(Option.unwrap_or(o, 1))`
  is checked through `unwrap_or`'s sources (the elements of `o` and the
  default), but a demand that names another parameter of its function
  (`List.nth(xs, Option.unwrap_or(o, 0))` against `_ < len(xs)`) is not, and
  neither is a relational return (`: {Int | _ >= lo}`, so a fold's running
  maximum `>= lo` is not checked either). A block-level `fn`'s
  return tail is traced over that `fn`'s own parameters only: a captured
  variable carries no fact there. A source that fails the demand makes the call
  a skip, never a violation.
- **A fold's accumulator assumes only a demand on the fold's result.** In
  `fold_left(xs, 1, fn (acc, x) -> …)`, `x` assumes `xs`'s element refinement,
  but `acc` assumes something only while the step's result is being checked
  against a demand on the call ([Folds](#folds-an-accumulator-invariant)).
  With no such demand (`need_pos(acc)` inside the step, a `let`-bound result
  used later) it assumes nothing unless it is annotated
  ([An annotated accumulator](#an-annotated-accumulator)), and an invariant is
  never inferred. An annotation on the element parameter
  (`fn (acc, x : {Int | _ > 0}) -> …`) is neither checked nor assumed. Indexed
  invariants (`_ == len(xs)`), tuple or record accumulators, a
  callback parameter of type `List(b)` and a hand-written accumulator
  recursion (`fn sum(xs, acc : {Int | _ >= 0}) : {Int | _ >= 0}`) are not
  covered. A curried lambda (`fn a -> fn x -> …`) gives an element fact to its
  inner parameters only while its result is checked against a demand on the
  call; inside its body otherwise, only the outer parameter gets one.
- **A local `fn` with a container return lends it only when the entry names
  nothing but the `fn`'s own parameters.** Its tails are checked like a
  top-level function's, and a proved one is a fact at its later calls in the
  block (read at each call's arguments), but a return naming a captured
  variable (`List({Int | _ < k})` with `k` from outside) lends nothing. A
  recursive call inside the local carries the declared return when one of its
  arguments is a structural part of the matching parameter (`go(t, i + 1)`
  after `Cons(h, t)` of `lst`), the rule a top-level function gets, and only
  once the local's return is proved with it. So `find_index`'s shape, a local
  `go(lst, i : {Int | _ >= 0}) : Option({Int | _ >= 0})`, proves, and so does
  a `match` on its result. A non-structural self-call (`go(lst, i + 1)`)
  carries nothing. A local returning a tuple of element-refined containers has
  every component of every tail checked, but lends nothing at its calls.
- **A predicate relating different elements to each other** (sortedness,
  distinctness) cannot be written. A relation between the components of ONE
  entry can ([Relational element refinements](#relational-element-refinements));
  see [Set Refinements](#set-refinements) for what a predicate can say about a
  collection's elements as a set.
- **A parameter inside another container is followed one level, and only
  as a bare argument.** A constructor field `C(…)` of another registered
  container (`List`, `Option`, `Result`, or a variant type of the program)
  whose every argument is a bare type parameter or mentions none is checked
  as that container: in `type Dq(a) = Dq(Int, List(a), List(a))`,
  `Dq(1, [0 - 1], [])` against `Dq({Int | _ > 0})` is a violation, and
  `match d do Dq(_, f, b) -> …` gives `f` and `b` the element refinement. That
  is what lets `Deque.filter` declare `Deque(a[p])`. Any other field that
  holds a parameter (`type Box(b) = Box(Int -> b)`,
  `type Wrap(k, v) = Wrap(List((k, v)))`, a `List(List(a))` field, a field of
  a container that itself hides the parameter, a self-reference with the
  parameters permuted) has its element refinement checked at no construction:
  `Wrap([(1, 0 - 5)])` against `Wrap(Int, {Int | _ > 0})` is a recorded
  `unreflectable-subject` skip naming the constructor and the hiding type (an
  error under `cap verified`), a function returning such a construction lends
  no element fact at its call sites, and a `match` binder at that field gets
  none. Element refinements say nothing about order or size: a `Dq(a[p])`
  with its two lists swapped is still one.
- **A module-qualified container spelling is read only when it is certain.**
  `q : Queue.Queue({Int | _ > 0})` and `d : Deque.Deque({Int | _ > 0})` are
  element sources like a container declared in the module under check, so
  `sum_pos(Queue.to_list(q))` and `sum_pos(Deque.to_list(d))` are proved, and
  so is a user combinator returning `Deque.Deque(a[p])`. The qualified name
  `M.T` is resolved only when exactly one module declares a type `T` and `M`
  names that module. When two modules declare `T`, `M.T` stays unknown and
  the call is a skip.

---

## Counting the obligations: `--refine-report`

Silence is the default outcome for everything that is not a definite failure, so
silence by itself cannot tell **proved** from **skipped**. That ambiguity is not
cosmetic: `{List(a) | len(_) > 0}` once shipped with zero enforcement while the test
suite stayed green, because a contract that checks no case and a contract that
passes look identical from outside.

`--refine-report` makes the checked fraction a number:

```
$ march --check --refine-report stdlib/list.march
refinement obligations (user code): 1 proved, 0 violated, 0 trusted, 5 skipped
  skipped (partial-conjunct): 1
  skipped (unconstrained-subject): 4
  by kind: 6 precondition, 0 postcondition, 0 division
refinement obligations (user + stdlib): 17 proved, 0 violated, 0 trusted, 33 skipped
  skipped (partial-conjunct): 1
  skipped (solver-undecided): 1
  skipped (unconstrained-subject): 31
  by kind: 50 precondition, 0 postcondition, 0 division
```

> **Clear `.march/cas/artifacts-v2` and `~/.march/cas/artifacts-v2` first** (builds
> write through to the global store, so a project-only clear can still hit). A `--check` run with sources that hash to
> an artifact already in the CAS exits immediately, before parsing, so the
> report never runs and the command prints **no output** while still exiting 0.
> That looks identical to "no obligations found", which is exactly the
> ambiguity this flag exists to remove, so always run it against a cold check
> cache. (`.march/cas/vc` is a *different* cache: solver verdicts, not check
> artifacts. Clearing it forces z3 to re-decide; it does not affect whether the
> report prints.)

Two slices are printed because the compiler prepends the whole standard library
to every compilation: **user code** counts only obligations raised at call sites
in the file you named, **user + stdlib** counts every obligation raised in the
run. Use the first to judge your own module; use the second as a whole-program
coverage number.

**CI ratchets on both, from two different fixtures, and that split is
essential.** The skip **upper limit** reads `stdlib/list.march`'s `user + stdlib`
slice (28 skips, 8 proved as of 2026-07-29). The proof **floor** reads the
`user code` slice of `accept/t118` (1 proved), because an upper limit by itself is not a
ratchet: a checker that raises no obligations at all satisfies it perfectly.
The floor cannot live on `stdlib/list.march`: its `user code` slice proves 0, and
its whole-program `8 proved` is dominated by obligations that survive the very
regressions the floor exists to catch. `t118` is a program with a single
obligation, *proved* by a `List.length` guard, so it drops to `0 proved` the
moment the measure alias stops working, which is exactly what the unit-global
glob-import bug did to every March program, invisibly, while `t118` still exited
0 (a skip and a proof are both exit 0; only the count tells them apart).

Each skip is attributed to one of sixteen reasons:

| Reason | What happened |
|---|---|
| `unreflectable-predicate` | the predicate's own sub-expression named in the message has no SMT translation |
| `unreflectable-subject` | the argument named in the message could not be translated to SMT, so no goal was built |
| `sort-conflict` | reflecting it would declare one symbol at two different sorts |
| `float-sort-gate` | the float wellsortedness gate rejected the formula |
| `alias-withdrawn` | the guard used a measure alias (`List.length`, `String.byte_size`, `string_byte_length`), directly or through one `let` (`let n = List.length(ys)` then `if n > 0`), that this compilation unit had withdrawn, because something in the unit binds that name |
| `unconstrained-subject` | no fact the checker derived constrains the argument the predicate talks about |
| `partial-conjunct` | the predicate is a top-level `&&`, and the checker proved some conjuncts but not others; the message names which held and which did not |
| `opaque-application` | the goal names a function the checker has no meaning for, so it cannot reason through it |
| `nonlinear-goal` | the goal multiplies two non-constant terms (`y * y + 1`, `x * k`), and the solver, which is incomplete on non-linear integer arithmetic, settled it neither way |
| `parametric-source-unproved` | a polymorphic call's result meets an element demand only if every source of the demanded type variable does, and the source the message names did not |
| `accumulator-base-unproved` | a fold's initial value (or, for a `reduce`, the list's elements) was not proved to meet the demand or the annotated accumulator; see [Folds](#folds-an-accumulator-invariant) |
| `accumulator-step-unproved` | a fold's step, assuming the invariant of its accumulator parameters, was not proved to keep it (or the rule declined that step; the message says why) |
| `abstract-refinement-too-weak` | the predicate instantiated from the passed callable does not imply the demand; see [Abstract refinements](#abstract-refinements-filter-keeps-what-its-predicate-says) |
| `abstract-refinement-uninstantiated` | the abstract refinement could not be instantiated from what was passed (a callable with no proved contract, a lambda body the reader does not translate, a name bound twice, …); the message names why |
| `refuted-unconfirmed` | the solver refuted the goal on some path, but no concrete input was found on which the function returns a violating value (Tier 2 induction), so nothing is reported |
| `solver-undecided` | the solver proved neither the predicate nor its negation |

`unconstrained-subject`, `partial-conjunct`, `opaque-application`, and
`nonlinear-goal` are also refinements of `solver-undecided`: the VC was built and the solver ran, and each
names a more specific reason the solver could not decide it.

`alias-withdrawn` is a further refinement of `solver-undecided`, not a separate
failure: the VC was built and the solver ran, it just arrived without the fact
that would have discharged it. It is reported separately because the *action*
differs: the call is already guarded, and what has to change is a name binding
elsewhere in the unit. See [the alias-withdrawal note](#a-withdrawn-alias-names-itself)
below.

**Where a skip is reported differs by reason.** `unconstrained-subject`,
`partial-conjunct`, `opaque-application`, `unreflectable-predicate`, and
`unreflectable-subject` print at every call site that has one, because each
of their messages now names the specific sub-expression or argument that
failed, so repeating it is a distinct fact each time, not the same line
twice. Three residual reasons (`solver-undecided`, `sort-conflict`,
`float-sort-gate`) keep the older, once-per-module throttle: one hint per
module, because their message says the same thing regardless of which call
raised it, so repeating it at every site would be noise, not information. A
diagnosed reason's message does not repeat: "no fact ... constrains `n`" and
"`_ >= 0` established here; `_ < len(xs)` not" describe different calls, so
suppressing the second because the first already printed would hide a real
finding.

**Which one gets blamed.** A call's argument (the "subject") is reflected
first; if that reflection fails, the whole call is filed as
`unreflectable-subject` naming the argument, and the predicate is never even
reached. Only when the subject itself reflects fine does a further failure
get filed as `unreflectable-predicate`, naming the innermost sub-expression
of the predicate that had no translation. The same rule applies to a
postcondition: the function's own return expression is the subject there, so
a return expression that fails to reflect is `unreflectable-subject`, not
`unreflectable-predicate`, even if the postcondition itself is unrelated. One
gap: a predicate that never reaches the bare subject at all (it only applies
a measure to it, or passes it to an opaque call) still blames the predicate
when it is itself unreflectable, even though the subject may also be opaque;
distinguishing that case would need reflecting the subject speculatively,
which risks forcing work that would not otherwise happen (see the induction
hazard note in `specs/progress/2026-09-02-unreflectable-predicate-attribution.md`).
A sibling parameter's actual (not the refined parameter's own subject, but
another argument the predicate mentions by name) is not covered by this rule
yet and still blames the predicate; see the same progress note.

Two generated examples, one per reason:

```
$ march --check test/native/simd_lane_panic.march

-- HINT: REFINEMENT -- test/native/simd_lane_panic.march

precondition `0 <= _ && _ < 4` on `Simd.extract_i32x4` was NOT verified here.
the argument `lane(1)` could not be translated to SMT, so no goal was built

25 |     println(Simd.extract_i32x4(v, lane(1)))
                 ^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^
```

`lane(1)` is a call to an unrefined function, so its own value could not be
reflected; the predicate `0 <= _ && _ < 4` is never reached.

```
mod UpDoc do
  needs IO.Console

  pfn is_prime(n : Int) : Bool do n == 2 || n == 3 || n == 5 || n == 7 end

  fn f(n : {Int | is_prime(_)}) : Int do n end

  fn main() : () needs IO.Console do
    println(f(7))
  end
end
```

```
$ march --check up_doc.march

-- WARNING: REFINEMENT -- up_doc.march

`is_prime` is not a measure or known predicate, so this refinement is not checked. Annotate the function `@[measure]`, or use a supported predicate.

6 |   fn f(n : {Int | is_prime(_)}) : Int do n end
                      ^^^^^^^^^^^



-- HINT: REFINEMENT -- up_doc.march

precondition `is_prime(_)` on `f` was NOT verified here.
the predicate's `is_prime(_)` has no SMT translation

9 |     println(f(7))
                ^^^^
```

Here the subject (`7`) reflects fine; `is_prime` is an ordinary function, not
a measure or a supported predicate operator, so the predicate itself has no
SMT translation, and the message names it.

`alias-withdrawn` follows neither rule: outside `cap verified` it prints no
hint at all, not even once per module. It still counts toward
`--refine-report`'s skip totals, and under `cap verified` it becomes its own
error; see [the alias-withdrawal note](#a-withdrawn-alias-names-itself) below.

```
$ march --check <file>

-- HINT: REFINEMENT -- <file>

precondition `len(_) > 0` on `head` was NOT verified here.
no fact the checker derived constrains `ys`

10 |     head(ys)
         ^^^^^^^^
```

The residual reasons still print the longer canned paragraph, unchanged:

```
-- HINT: REFINEMENT -- <file>

precondition `len(_) > 0` on `head_of` was NOT verified here.
reason: solver-undecided — the solver proved neither the predicate nor its negation
note: March reports only definite failures, so a contract it cannot decide
is accepted in silence. Add `cap verified` to this module to make every
unverifiable obligation an error instead; `--refine-report` lists them all.
```

Under `cap verified` the same split holds, just escalated to an error instead
of a hint; see [`cap verified`](#cap-verified-turning-silence-into-an-error)
below for the exact rendering.

The ledger records both **precondition obligations raised at call sites** and
**postcondition obligations**: a function's own return value checked against
its declared return refinement. Each obligation includes a `kind` (precondition
or postcondition; the line's third column, `division`, is the kind
`Obligation.Division` reserves for a `cap no_panic` divisor), printed as a `by kind`
breakdown line under each slice's headline; the headline totals themselves do
not distinguish kinds; a proved postcondition is a proved obligation like any
other. `cap verified` escalates an undischarged precondition *and* an
undischarged postcondition; see below.

---

## Termination: `--termination-report`

The refinement checker never assumes a recursive function's return refinement
before that return is proved, because a function that never returns would make
any return refinement "provable". Termination checking is what will allow that
assumption, the induction hypothesis
(`specs/2026-10-26-termination-checking-design.md`). The first step is a report:

```
$ march --check --termination-report prog.march
termination report: 3 recursive units, 1 calling a non-positive function value
term	C	int-dec	prog.march:2:5	down	top	scc=1	cert=unproved:no-structural-arg
term	A	structural	prog.march:5:5	len2	top	scc=1	cert=structural
term	?	none	prog.march:11:5	spin	top	scc=1	cert=unproved:no-structural-arg
term	F	value	prog.march:14:5	w	top	scc=1	cert=unproved:non-positive
  by class: ?=1 A=1 C=1 F=1
  certificate: 1 structural, 0 metric, 0 trusted, 3 unproved
  trusted: 0 builtin or extern callees
  unresolved: 0 callees
```

There is one line per recursive *unit* of your code. A unit is a top-level function, a
local `fn` (named `outer/inner`), an actor handler, an `impl` method (`impl Show.show`), an
interface's default method, or a top-level `let` (a lambda's body runs at each call). A unit
is recursive when it sits in a cycle of the call graph. The graph has three kinds of edge:

- a direct call;
- a call inside a lambda or a `let*` continuation;
- a function named as a value (`apply(f, x)` inside `f`).

So recursion that runs only through a callback still counts.

Every callee name is resolved the way the checker resolves a call: a local binder
first, then the enclosing module and its `use` / `import`s, out to the top level, then
an `alias`ed module (`alias Other as Z` makes `Z.g` reach `Other.g`). A call to an
interface method (`show(x)`), or to a builtin an interface constrains (`==`, `<`),
reaches every `impl` of that interface the argument's type can dispatch to. A builtin
or an `extern` is assumed to terminate. Any other name is **unresolved**: it may
diverge, so its cycle is not certified (`cert=unproved:unresolved`) and the report's
`unresolved:` line lists it.

The second and third columns classify how the unit recurses:

| Class | Shape | Meaning |
| --- | --- | --- |
| A | `structural` | some argument is a pattern component of the matched parameter at every recursive call |
| B | `int-dec` / `int-asc` | an `Int` parameter moves by a positive literal (`n - 1`, `n / 2`, `i + 1`) at every call, and the parameter appears in an ordering comparison or a refinement |
| C | `int-dec` / `int-asc` | the same metric, but nothing bounds it: `if n == 0 do … else down(n - 1)` loops on `down(-1)` |
| D | `lex` | no single position falls, but some position falls at every call with the earlier ones unchanged (Ackermann) |
| F | `lambda` / `ref` | recursion through a lambda or a function value |
| E | `diverges` | marked `@[diverges]` (itself, a function in its cycle, or the function enclosing a local `fn`): not claimed to terminate |
| `E?` | `none` | no syntactic metric, and the cycle waits on something outside the program: it reaches a builtin that receives a message, accepts a connection, reads a socket, a file or a process, reads the clock, or reads a `Vault` another task writes |
| `?` | `none` | no syntactic metric |

`mutual` after the shape means the unit shares its cycle with other functions; `scc=`
gives the cycle's size.

The classification is syntactic and changes no verdict. In particular, an `Int`
argument like `n - 0`, `n / 1` or `n - (0 - 1)` is **not** a metric. The tail-call
check still calls such a call "structurally recursive", because that check is about
stack depth, not termination.

### The structural certificate

The last column is a **certificate**: whether the checker can prove that the unit's
cycle terminates. For now the only proof is structural, and an unproved unit is
reported, never warned about. `cert=structural` holds for a cycle when:

- each member matches on a parameter, and every call in the cycle passes a *pattern
  component* of the caller's matched parameter, as a bare variable, at the callee's
  position. Arithmetic (`n - 1`), a nullary constructor (`f(Nil)`) and the parameter
  itself never count. The match must be on the parameter's own value: after
  `let xs = Cons(0, xs)` (or an arm, lambda, `let?` or local `fn` binding `xs`),
  `match xs` is a match on something else, and its components are not smaller than
  the argument;
- a component name is trusted only if every binding of that name in the body is
  structural. `Cons(_, t)` of a *second* list reusing the outer `t` spoils it;
- in a cycle of several functions, each member is measured on one of its parameters,
  and every call in the cycle passes a component of the caller's parameter in the
  callee's. The parameters may have different types: a `Tree` recursing through its
  `List(Tree)` of children is certified, because a component has fewer constructors
  than the value it came from, whatever its type;
- no member names a member of its own cycle as a value (`apply(f, x)` inside `f`):
  the arguments of such a call are unknown;
- no member calls a function value whose type mentions a **non-positive** type.

A type is non-positive when it occurs to the left of an arrow inside its own
definition, directly (`type Fix = Fix(Fix -> Int)`), through a type it is mutually
defined with, or through a generic type that uses its parameter on the left of an
arrow. Such a type lets a program loop with no recursion in sight:

```march
type Fix = Fix(Fix -> Int)
fn w(f : Fix) : Int do match f do Fix(g) -> g(f) end end
fn omega() : Int do w(Fix(w)) end    -- never returns
```

`w` is listed with `cert=unproved:non-positive` although it is not recursive.
`type T = T(Int -> Int)` is positive and blocks nothing.

The reasons are `no-structural-arg`, `reference`, `non-positive` and
`unresolved` (a member calls a name the checker cannot resolve, above).
`Int` recursion (`down(n - 1)`) is the job of a metric, below.

### Metrics and `@[decreases]`

A cycle that is not structural can still be shown to terminate by a **metric**: a
number, computed from the parameters, that stays at least 0 and falls at every
recursive call. The checker proves this with the solver at each recursive call,
using the same facts it uses for a precondition there: the guards on the way to
the call and the parameters' refinements.

Without an annotation, the metric is the function's first `Int` parameter.
This `fib` needs nothing written:

```march
fn fib(n : Int) : Int do
  if n < 2 do n else fib(n - 1) + fib(n - 2) end
end
```

At each call, `n >= 2` holds, so `n - 1` and `n - 2` are at least 0 and below `n`.

Where the first `Int` parameter is not the right measure, write one with
`@[decreases(...)]`:

```march
@[decreases(100 - n)]
fn up(n : Int) : Int do
  if n >= 100 do 0 else up(n + 1) end
end
```

A metric may use the function's parameters, `Int` literals, `+`, `-`, `*`, `/`
by a positive literal, and measures such as `len`. A list or another data type is
not a number by itself, so measure it:

```march
@[decreases(len(xs) - i)]
fn scan(xs : List(Int), i : {Int | _ >= 0}, acc : Int) : Int do
  if i >= List.length(xs) do acc else scan(xs, i + 1, acc + 1) end
end
```

Several metrics, separated by commas, are compared left to right: a call is fine
if the first one falls (and stays at least 0), or the first stays equal and the
rest fall by the same rule. That covers Ackermann's function:

```march
@[decreases(m, n)]
fn ack(m : Int, n : Int) : Int do
  if m <= 0 do n + 1
  else if n <= 0 do ack(m - 1, 1)
  else ack(m - 1, ack(m, n - 1)) end end
end
```

In a cycle of several functions, each function has its own metric, all of the
same length, and every call in the cycle must decrease from the caller's metric to
the callee's. When one function of a cycle carries `@[decreases]`, the others
either carry one too or use their first `Int` parameter (only when the metrics
have one component).

The order the checker tries is fixed: the structural certificate first; then the
written `@[decreases]`, if there is one, and only that; then the first `Int`
parameter. When none of these works, `--refine-infer` can search for a metric to
write (see "Inferring a metric" below).

A metric must really stay at least 0. This loops on `down(-1)`, and is not proved:

```march
@[decreases(n)]
fn down(n : Int) : Int do
  if n == 0 do 0 else down(n - 1) end
end
```

```
warning: `down` is not shown to terminate: the recursive call `down(n - 1)`
is not shown to decrease `n`: e.g. n = -1 [termination_unproved]
```

The fix is an exit that covers negative numbers (`if n <= 0`), or a parameter
refined to `{Int | _ >= 0}`.

**When you are told.** Termination is reported, not enforced:

- `termination_unproved` is a warning, and only for a function that carries
  `@[decreases]`. Unannotated recursion is listed by `--termination-report` but
  never warned about.
- In a `cap verified` module, `termination_unproved` on an annotated function is
  an error.
- A metric outside the fragment above, naming something that is not a parameter,
  or with a different length from the rest of its cycle, is an `invalid_decreases`
  error. `@[decreases]` on a function that is not recursive is an
  `attribute_no_effect` warning.

Under `--termination-report`, every recursive unit of your code gets its metric
checked: `cert=metric` when every call proves, `cert=trusted` when an
`@[assume]` or `@[trusted]` function accepted an unproved one, and
`cert=unproved:not-decreasing` otherwise. Other reasons are `invalid-decreases`,
`no-int-parameter` (a function of the cycle has no `Int` parameter),
`unannotated:<name>` (a function of an annotated cycle has no metric of the right
length) and `shadowed` (a recursive call sits under a binding that reuses a name
the metric reads, so the metric would read the inner value). `--refine-report`
counts the checks as `termination` in its `by kind:` line. Calls to builtins and
`extern` functions are assumed to terminate; the report's `trusted:` line lists
them. A name the checker cannot resolve is never assumed to terminate; the
`unresolved:` line lists it.

### Inferring a metric

When neither the structural certificate nor the first `Int` parameter works,
`march --refine-infer` (and `forge refine --infer`) search for a metric and
propose it as an `@[decreases(...)]` to add. `--termination-report` runs the
same search and lists what it found.

A plain `--check` runs the search too, but only where a proof needs it (see
[Loops the checker certifies by itself](#loops-the-checker-certifies-by-itself)).

For each cycle the checker could not certify, it tries at most 8 candidate
metrics, in this order:

1. each `Int` parameter, in parameter order;
2. `b - i`, for an `Int` parameter `i` that some recursive call passes as
   `i + 1` (or `i + k`), when the body compares `i` with `b` and `b` is a
   literal or built from parameters every recursive call passes unchanged
   (`i >= b` or `i < b` gives `b - i`; `i > b` or `i <= b` gives `b - i + 1`),
   and `len(x) - i` for such an `i` and a list or string `x` passed unchanged;
3. `len(x)`, for a `List` parameter `x`;
4. pairs of the above, in parameter order, compared left to right.

The metric phase 2 already tried (the first `Int` parameter, or your own
`@[decreases]`) is not tried again. Each candidate is checked exactly as if you
had written it: every recursive call of the cycle must prove that it decreases.
A candidate is proposed only if all of them prove; nothing is assumed.

```march
fn up(n : Int) : Int do
  if n >= 100 do 0 else up(n + 1) end
end

pfn count_to(i : Int, hi : Int, acc : Int) : Int do
  if i >= hi do acc else count_to(i + 1, hi, acc + 1) end
end
```

```
$ march --check --refine-infer up.march
inferred refinements: 0 proposed, 0 refused; user skips 0 -> 0 (47 probes, 1 rounds)
inferred metrics: 2 proposed, 0 not inferred
  up (up.march:1)  @[decreases(100 - n)]  [termination, class B, 1 of 1 candidate checked]
  count_to (up.march:5)  @[decreases(hi - i)]  [termination, class B, 3 of 8 candidates checked]
```

`--refine-infer-apply` writes each attribute in front of its function's `fn`, on
the same line, then re-checks the module. A proposal is written only when that
re-check certifies its cycle. A cycle of several functions gets one attribute
per function, and is written whole or not at all. A written metric can also give
a refined return its induction hypothesis (below): `--refine-report
--refine-infer` counts the obligations that closes, from the same re-check.

A list falls through a helper's proved return. Here `len(lst)` is inferred,
because `pop_front` promises a shorter list:

```march
fn pop_front(xs : {List(Int) | len(_) > 0}) : {List(Int) | len(_) < len(xs)} do
  match xs do
    Cons(_, t) -> t
    Nil -> xs
  end
end

fn walk(lst : List(Int), acc : Int) : Int do
  match lst do
    Nil -> acc
    Cons(_, _) -> walk(pop_front(lst), acc + 1)
  end
end
```

Some proposals are shown but not written:

- a metric for a local `fn` (`chunks/go`), since a local `fn` takes no
  attribute;
- a metric that would replace a `@[decreases]` you wrote. The editor offers that
  replacement as a quick fix (below).

A function the search cannot help is listed as `no metric inferred`, with how
many candidates were checked. When there were more than 8, the line says the cap
was reached. A function that really can loop never gets a proposal: `up` with an
`n == 100` exit loops from 101, and none of its candidates proves. The search
also cannot see through a byte test. `Json.skip_ws(s, i + 1)` stops when
`string_byte_at(s, i)` is not a space. The search tries `len(s) - i` (an index
climbing through a string it passes unchanged), but nothing tells the checker that
a space means `i` is still inside `s`, so no metric is inferred for it.

Under `--termination-report`, each searched unit gets a line:

```
infer	up.march:1:5	up	@[decreases(100 - n)]	1 of 1 candidate checked
infer	scan.march:4:5	skip_ws	none	1 of 1 candidate checked
  inferred: 1 of 2 uncertified units
```

### The induction hypothesis

A proof of termination is what lets the checker assume a recursive function's
own return refinement at its recursive calls. This assumption is the
**induction hypothesis**. With it, `sum_to` proves:

```march
fn sum_to(n : {Int | _ >= 0}) : {Int | _ >= 0} do
  if n == 0 do 0 else n + sum_to(n - 1) end
end

fn caller(k : {Int | _ >= 0}) : Int do need_nn(sum_to(k)) end
```

Here is the reasoning, step by step:

1. The call `sum_to(n - 1)` meets its precondition, because `n - 1 >= 0` when
   `n != 0`.
2. The metric `n` falls at that call.
3. So the checker may assume that the call's result is `>= 0`.
4. `n + (something >= 0)` is `>= 0`, so the return refinement holds.
5. Once proved, the contract is a fact at `caller`'s call too.

The hypothesis is used only when all of these hold:

- **The cycle is certified.** Its certificate is `structural` or `metric`.
  A cycle that is `unproved` gets no hypothesis, and neither does one that is
  `trusted`. Without this rule, a function that never returns would "prove"
  any return refinement at all:

  ```march
  fn loopy(x : Int) : {Int | _ < 0} do loopy(x) end
  ```

  This function has no metric, so its return refinement is not proved. The
  return stays a skip, and a call that depends on it is not reported as a
  violation.
- **Everything it calls is certified too.** If any recursive function the
  cycle calls (directly or further down) is not certified, or anything it calls
  is unresolved, the hypothesis is withheld. A call into a function that may
  never return could make the whole cycle never return. This includes a call
  through an `alias`, a `use` or `import`, an interface method's `impl`, and a
  top-level `let` lambda.
- **The recursive call is checked.** The checker must have reached the call,
  and proved every precondition there. A call that breaks a precondition gets
  no hypothesis:

  ```march
  fn f(n : {Int | _ >= 0}, k : {Int | _ > 0}) : {Int | _ > 0} do
    if n == 0 do k else f(n - 1, k - 1) end
  end
  ```

  Here `f(n - 1, k - 1)` decreases `n`, but it breaks `k > 0` when `k = 1`.
  So `f`'s return refinement is not proved, and that is correct: `f(1, 1)`
  returns `0`.
- **A cycle of several functions proves all together, or not at all.** Each
  function's return refinement is checked assuming all the others at their
  recursive calls. They are accepted only if every one of them proves.
  If one is false, none is accepted, even those that would prove under the
  false one's hypothesis.

The hypothesis serves every kind of return refinement:

- a number or `Bool` return (`{Int | _ >= 0}`);
- a data type return (`{List(Int) | len(_) == n}`);
- an element return (`List({Int | _ > 0})`), for a top-level function or a
  local `fn`.

A data type, element or local `fn` return uses the hypothesis only at a call
to itself. In each case, structural recursion already had a hypothesis; a
certified metric now gives one too:

```march
@[decreases(n)]
fn replicate(x : {Int | _ > 0}, n : {Int | _ >= 0}) : List({Int | _ > 0}) do
  if n == 0 do Nil else Cons(x, replicate(x, n - 1)) end
end
```

Without `@[decreases(n)]`, the metric would be the first `Int` parameter, `x`.
`x` does not change at the call, so the cycle would not be certified.

A call can now sit inside arithmetic in a return expression, for example
`n + sum_to(n - 1)` or `1 + len2(t)`. The call's proved contract is a fact
there, just as it is for a call returned on its own or bound with `let`. This
works for any function with a proved contract, recursive or not.

The checker looks for a hypothesis only after the ordinary proof has failed.
It then checks termination only for the cycles that could use one. These are
cycles with a return refinement that is still unproved, or with an element
return. A module with neither does no extra work. The termination checks made
for the hypothesis are not added to the `--refine-report` totals.
`--termination-report` and `@[decreases]` still list them, as before.

### Attribute names are checked

A function attribute the compiler does not know is ignored, so a misspelling
would silently do nothing. The checker warns about it (`unknown_attribute`),
with a suggestion when the name is close to a known one:

```
warning: Unknown attribute `@[decrease]` on `f`: it is ignored.
note: did you mean `@[decreases]`?
```

The function attributes are `@[abstraction]`, `@[assume]`, `@[decreases]`, `@[diverges]`,
`@[measure]`, `@[no_alloc]`, `@[no_warn_race]`, `@[no_warn_recursion]`, `@[trusted]`,
`@[trusted_linear]` and `@[vectorize]`.

### Functions meant to run for ever: `@[diverges]`

Some functions are not supposed to end: a server's accept loop, a reader that
waits for the next frame, a ticker that runs until the program stops. Mark one
`@[diverges]`:

```march
@[diverges]
fn accept_loop(listener : Listener) : Int do
  match Socket.accept(listener) do
    Err(_) -> 0
    Ok(conn) ->
      handle(conn)
      accept_loop(listener)
  end
end
```

The attribute says the function is not claimed to terminate. The checker then:

- files no termination obligation for it;
- never assumes its return refinement at its own recursive calls (the induction
  hypothesis), nor at the recursive calls of any cycle that reaches it;
- lists it in `--termination-report` with `cert=diverges`, under class E.

Callers do not have to repeat the attribute. That a caller *may* diverge is
worked out for it, through the call graph, and the report lists such callers:

```
  may diverge through @[diverges]: 2 units: main, serve_all
```

A local `fn` cannot carry an attribute. It is covered when the function around
it is marked. One mark on any function of a recursive cycle covers the whole
cycle, except in a `cap total` module, where every function of the cycle must be
marked (see "Requiring termination: `cap total`").

`@[diverges]` cannot be combined with `@[decreases]`, which claims a metric that
proves the function does terminate, or with `@[measure]`, since a measure is a
logical definition and must terminate. A measure that calls a `@[diverges]`
function, directly or through other calls, is rejected too. Each of these is a
`diverges_conflict` error.

The standard library marks its event loops this way: the cluster's accept,
tick and link-reading loops, the frame readers of `NetKernel`, `NodeCall`,
`NodeSend` and `PeerReader`, the `Csv` and `File` row and line readers, the
`Session` and `SessionNode` drain and heartbeat loops, and the `Topology`
placement loop. A test checks that no event loop in the standard library is left
unmarked, except a short, explained list of loops that do end (a retry with a
counter, a poll with a deadline) and of loops inside local functions.

### Actor handlers

An actor handler runs once per message, so it must return for each one. Its own
body is not a loop: `send(self(), Again(k + 1))` puts a message in the mailbox
and returns, so it is not a recursive call. A handler may still call a function
that does not return. `--termination-report` then says so:

```
handler	prog.march:7:7	Counter.Spin	may not return: it reaches `spin`, whose recursion is not shown to terminate
```

This is a report line, never a warning, except in a `cap total` module.

### Requiring termination: `cap total`

By default termination is only reported. A module that wants every function
proved to terminate declares `cap total`:

```march
mod Counting do
  cap total

  fn countdown(n : Int) : Int do
    if n <= 0 do 0 else countdown(n - 1) end
  end

  @[diverges]
  fn serve(n : Int) : Int do serve(n + 1) end

  fn main() do serve(0) end
end
```

In a `cap total` module, `termination_unproved` is an error for:

- a recursive function whose cycle has no certificate (structural, a proved
  metric, or `@[trusted]`);
- a function that calls one, or calls an unresolved name;
- a function that calls a `@[diverges]` function without being marked
  `@[diverges]` itself;
- a function in a recursive cycle with a `@[diverges]` function, unless it is
  marked `@[diverges]` too: under `cap total` one mark does not cover the
  cycle, as Idris's `partial` covers only the function it is written on;
- an actor handler that may not return.

`main` and its local functions are exempt, and so is a function marked
`@[diverges]`, which says plainly that it may run for ever. Like `cap verified`,
the cap covers the declarations of its own module; a nested `mod` declares its
own.

A call through an interface (`show(x)` with `x` of a type variable) reaches
every `impl` of the interface, and an `impl` that does not terminate is an error
on its own method. The call itself is not: the `impl` is picked by a value at run
time, so the caller terminates whenever the `impl` it is given does, as with any
function passed as an argument. A call on a known type (`show(Box(1))`) names
its `impl` where it is written, so an `impl` that may not terminate makes the
caller an error too.

Builtins that run an `impl` count as such calls: string interpolation
(`"${e}"`) and `to_string` run `Show`, as does `println`; `==`, `!=`, `eq` run
`Eq`; `<`, `<=`, `>`, `>=`, `compare` run `Ord`; `hash` runs `Hash`; `to_json`,
`from_json` and `from_json_events` run the derived Json codecs; and `own` runs
`Drop`. The same holds for the induction hypothesis: a function whose
interpolation runs an `impl Show` that calls the function back gets no
hypothesis unless that cycle is certified.

### Editor repairs

The editor offers quick fixes on a `termination_unproved` diagnostic that
`march --check-json` reports:

- **change `n == 0` to `n <= 0`**, when the counterexample is negative and the
  exit is `n == 0`. The diagnostic says so in a note
  (`note: the exit `n == 0` misses a negative `n`; `n <= 0` covers it.`), and the
  editor offers the change only when asked: it changes what the program does (a
  call that never returned now returns the base case), so it is not a machine
  fix, `forge fix` never applies it, and it is not a preferred quick fix;
- **mark the function `@[diverges]`**, replacing its `@[decreases(...)]` if it
  has one;
- **add `@[decreases(e)]`**, when the compiler inferred a metric and checked it
  (see "Inferring a metric"). The diagnostic then ends with
  `note: try `@[decreases(e)]`.`, and the fix inserts the attribute, or replaces
  a `@[decreases(...)]` that failed. Inference runs only under `--refine-infer`
  or `--termination-report`, and only for a cycle of one top-level function, so
  a diagnostic from a plain `--check` has no such note.

---

## Which functions are reflected: `--reflect-report`

A predicate can use a function whose body is *reflected*: automatically, every
function that terminates, has no effects, and calls only such functions; one
that can panic is reflected where it does not (see [Reflection](#reflection-your-functions-in-predicates) and
`specs/2026-10-29-refinement-reflection-design.md`). `--reflect-report` shows
which functions qualify, and for each one that does not, the first rule that
stops it. For this program:

```march
mod Prog do
  needs IO.Console
  fn noisy(n : Int) : Int do
    println("hi")
    n
  end
  fn mid(n : Int) : Int do noisy(n) + 1 end
  fn half(n : Int) : Int do n / 2 end
  fn ratio(a : Int, b : Int) : Int do a / b end
end
```

the report is:

```
$ march --check --reflect-report prog.march
reflect report: 4 functions, 1 reflected
reflect	prog.march:3:5	noisy	no	R3:calls println (prog.march:4:4)
reflect	prog.march:7:5	mid	no	R6:calls noisy, which is not reflected (prog.march:7:27)
reflect	prog.march:8:5	half	reflected	unfold
reflect	prog.march:9:5	ratio	no	R4:divides by a value nothing shows is non-zero (prog.march:9:5)
  top-level: 1 of 4 reflected
  first blocker: R3=1 R4=1 R6=1
```

The rules, in the order the report checks them:

- **R1**: a top-level `fn`, or a local `fn` (a local is named `outer/go`). A
  local `fn` that reads a variable of the function around it qualifies only
  in the loop-helper shape described under
  [Loops the checker certifies by itself](#loops-the-checker-certifies-by-itself);
  any other capture is reported as `R1:captures <name>`. `main`, `impl`
  methods and actor handlers are not reflected.
- **R2**: it terminates. A recursive function needs a `structural` or `metric`
  certificate, the same one `--termination-report` prints; `trusted`,
  `diverges` and `unproved` do not count. A `metric` certificate comes from
  `@[decreases]`, or from a metric the checker finds itself when a proof needs
  the function. Either way the checker only knows it once it has walked the
  module, so such a module is checked twice: the second time with the
  certificate.
- **R3**: no effect: no `spawn`, `send`, `dbg`, or effectful builtin such as
  `println`.
- **R4**: no typed hole, and every `/` or `%`
  by something other than a non-zero literal divides by a value the function
  itself shows is non-zero: a parameter refined `_ != 0`, `_ > 0` or `_ < 0`,
  or a branch that has ruled zero out (`if b == 0 do 0 else a / b end`,
  `b != 0 && a / b > 1`). Facts it can't read as written, such as a
  refinement `v * v > 0`, go to the solver, over the `Int` parameters only.
  In a `cap no_panic` module the division obligation the solver proved counts
  too.
  An `Int` overflow is allowed: it panics, so it never gives a value the
  checker disagrees with.
  A `panic`, `todo`, `unreachable`, `exit` or runtime `assert` is allowed too:
  the row reads `unfold, where it does not panic`, and the function has no
  definition on a path that stops
  ([Functions that can panic](#functions-that-can-panic)). A `@[measure]`, a
  function that takes functions, and a function with a `Float` in its
  parameter or result types are the exceptions; for them these still block
  (`R4:calls panic`, `R4:has a runtime `assert``, `R4:calls f, which can
  panic`). `MARCH_REFLECT_PARTIAL=0` restores the refusal for every function.
- **R5**: every `match` covers all cases, including a guarded match whose
  unguarded arms do not cover.
- **R6**: every callee is itself reflected, or a builtin the solver understands
  (`+`, `-`, `*`, comparisons on `Int` and `Float`, `&&`, `||`, `not`, the
  length functions, the Int bit operations, and `hash` as an unknown function). `==` is allowed when every `Eq` it can reach is itself
  total and pure. Any other interface call (`show`, string interpolation, a
  user `compare`) blocks.
- **R7**: no function values: no lambda, no function-typed parameter, no
  function passed or stored as a value. The exception is a call of a function
  that takes functions with a lambda or a reflected function's name
  ([Functions that take functions](#functions-that-take-functions)); the
  function taking them is listed `specialised`, with how many of its calls got
  a definition. In a lemma that takes a function, a function whose only
  blockers are its own function parameters (taking, calling, capturing or
  passing on one) has a definition too; `--reflect-report` lists it as `for any
  function`.
- **R8**: every parameter and the result have a solver sort; a function
  returning `Unit` is not reflected.
- **R9**: not marked `@[trusted]`, `@[assume]` or `@[opaque]`.
- **R11**: bare `len`, `elts`, `keys`, set operators, and `is_<Ctor>` denote
  the built-in predicate vocabulary. The checker warns about a shadowing
  declaration (`predicate_vocabulary_shadowed`). A fully qualified call such
  as `Deque.singleton(x)` resolves to its visible declaration and follows
  the usual reflection rules, including inside the module's own source file.

### Loops the checker certifies by itself

Two common ways to write a loop used to keep a function out of predicates.
Both are now handled without an annotation.

**A loop that counts with an `Int`.** A recursive function whose recursion is
not structural needs a metric (rule R2). When one of your predicates or lemmas
uses such a function, the checker searches for the metric itself, with the
candidates listed under [Inferring a metric](#inferring-a-metric), and proves
it at every recursive call exactly as if you had written `@[decreases]`:

```march
mod Sums do
  fn tri(n : Int) : Int do
    if n <= 0 do 0 else n + tri(n - 1) end
  end

  @[lemma]
  fn tri_closed(n : {Int | _ >= 0}) : {Unit | 2 * tri(n) == n * (n + 1)} do
    if n == 0 do () else tri_closed(n - 1) end
  end
end
```

`tri` is reflected with the metric `n`. The lemma `tri_closed` is recursive
too, and its recursion is over an `Int`, so it gets the same search: its
recursive call is an induction hypothesis only once a metric is proved. A
recursion that does not get closer to a base case finds no metric, and stays
out of the logic (a function) or is rejected as `invalid_lemma` (a lemma).

The search runs only for what a proof needs: a function that a predicate or a
lemma in your own files uses (directly or through other functions), one that
a lemma your code calls uses, or a recursive lemma in your own files. A program that reasons about none of this
pays nothing. Each certificate found costs one more check of the module, as a
written `@[decreases]` does. If the search is slow or picks nothing, write the
metric: `@[decreases(e)]` is tried first and stops the search for that
function. `MARCH_REFLECT_INFER=0` turns the search off.

**A helper nested in a function.** A local `fn` may read the parameters of the
function it is written in. The checker passes them to the helper as extra
arguments:

```march
fn repeat_sum(x : Int, n : Int) : Int do
  fn go(i : Int, acc : Int) : Int do
    if i >= n do acc else go(i + 1, acc + x) end
  end
  go(0, 0)
end

@[lemma]
fn repeat_sum_example() : {Unit | repeat_sum(2, 3) == 6} do
  with fuel(repeat_sum, 8) do () end
end
```

`repeat_sum` and `repeat_sum/go` are both reflected (`go` with the metric
`n - i`), so the lemma's statement is a predicate the checker can prove. The
function has to appear in a predicate or a lemma for this to happen: a call in
ordinary code alone does not start the search.
The shape is narrow on purpose:

- the helpers are the first things in the body of a top-level function with
  one clause, no guard and no refined parameter;
- a helper reads only plain parameters of that function, of type `Int`,
  `Bool`, `String` or a list of those, and does not rebind them;
- every use of the helper is a call (it is not passed as a value).

A helper that reads a `let`-bound value, a helper nested in another helper, or
one defined after the first statement is still reported as `R1:captures`.
`with fuel(f, N)` also applies to the helpers nested in `f`.

A helper has no name you can write in a lemma, so it can be used through its
function (`repeat_sum(2, 3)`) but not reasoned about by induction. To prove an
inductive law about a loop, write the loop as a top-level function, private if
you like, and state the lemma about that.

A recursive group is reflected as a whole or not at all. A reflected function
whose parameters are refined shows the guard each use will carry, for example
`unfold (guard: n >= 0)`. Like `--termination-report`, the flag bypasses the
compile cache. To read a termination certificate for every recursive function of
your code it runs the refinement check a second time, on the side, so the
obligations `--refine-report` counts are the same with or without it. It changes no
verdict: nothing uses reflection yet.

To compare runs obligation by obligation, `--refine-report-sites=all` prints one
line per obligation of any verdict, not just the skipped ones:

```
proved	user	prog.march:12:12	precondition	need	_ < 10
skip	user	prog.march:13:12	unconstrained-subject	precondition	need	_ < 10
```

Use `march --proof-diagnostics prog.march` to see failed user proof obligations
with their expected conditions, source spans, and the refinements and path
conditions in scope. Each report includes an interpreter replay when March
confirmed one. Paste its `Recheck` command to focus the proof report on that
selector. The command checks the same entry and imports and keeps the full
check's exit status. A selector uses the obligation's kind, name, source
location, and path order at that site.

`--proof-diagnostics-json` emits one NDJSON row per user obligation, or one row
when paired with `--recheck-proof`. It includes the solver's reason for a query
that returned unknown, budgets, resource counts when measured, and cache status.
Source facts describe the proof context. Reflected definitions and transitive
trusted dependencies have separate fields.

For proved obligations, `trusted_dependencies` lists the named `@[assume]`
return contracts and stdlib manifest entries left available in a successful
recheck. March withholds candidates at contract admission, so the test also
follows dependencies through intermediate proofs. `[]` means the obligation
proved with all of these facts withheld. The check shares replay results across
obligations, with a limit of 24 rechecks per report. `null` means the report did
not establish a set, for example when the obligation was unproved or the
recheck limit was exhausted. The result describes a sufficient proof under the
checker and solver budget in that run. The checker still uses its built-in logic
and the source facts about the current function's inputs.

---

## Getting a contract proposed for you: `forge refine`

`--refine-report` tells you an obligation went unproven; it does not tell you
what contract would have proved it. `forge refine <fn>` (equivalently
`march --refine-suggest <fn>`) answers that question:

```
$ forge refine split
lib/text.march:10  split
    n : Int  ->  n : {Int | _ > 0}
  discharges all 1 unproven obligation(s)
```

The mechanism matters more than the output. The obligation ledger records a
span, a callee and a verdict; it does **not** record which parameter is to
blame, and there is no truthful way to recover that after the fact, since an
argument is an arbitrary expression over several parameters. So the tool does
not attribute anything. It hypothesises a refinement onto the signature,
re-runs the *real* checker over the function **and every caller of it in the
unit**, and keeps the candidate only if, site by site, it proves at least one
obligation, breaks none, and creates no violation. A candidate that would turn a
caller's call into a violation is reported as `refused (caller-violation)` with
that call, not proposed.

Two consequences follow, both intentional:

- **A suggestion cannot over-claim.** It exists because `Refine_check` proved
  something under it, so `march check` after applying it reports what the tool
  predicted. There is no parallel VC generator to drift.
- **A suggestion cannot exceed the checker.** Where the checker is incomplete
  (a `len(xs)` fact that does not propagate from a caller to a callee, say), the
  tool reports `no candidate refinement discharges any of them` rather than
  proposing a contract that would not, in fact, help.

Where several candidates verify, the **weakest** is proposed: `_ != 0` before
`_ > 0`, `_ >= 0` before `_ > 0`, `_ < len(xs)` before
`_ >= 0 && _ < len(xs)`. A contract narrows the set of callers a function
accepts, so proposing a stronger one than the body needs is a real cost, not a
harmless conservatism.

The grammar is finite by design (sign and non-zero contracts on `Int`/`Float`,
`len(_) > 0` on `List`/`String`, index contracts against each list or string
parameter in the same signature). It will miss contracts it cannot spell; it
will not invent one it did not prove.

See [`forge refine` in the Tooling guide](../../docs/tooling.md#forge-refine-suggest-a-refinement-type)
for the per-function command surface, including `--apply`, `--all`, `--budget`
and the editor code action.

The per-function tool proposes a parameter contract for one function, from a
fixed grammar. With `--postconditions` it proposes a return contract instead.

To propose **every** kind of refinement the checker can verify, use
module-wide inference. It works over a whole module or project at once, and it
covers returns, element and abstract refinements, and fold accumulators.
Preview the edits with `--diff`, and write them with `--apply`. See the next
subsection.

```
march --check --refine-infer FILE   # one module
forge refine --infer                # the whole project
```

### Module-wide inference: `march --refine-infer` and `forge refine --infer`

`--refine-infer` runs the same assume-and-re-check loop over every function in
user code. It covers every kind of refinement the checker can verify:

| Kind | Example proposal |
|---|---|
| scalar parameter / return | `b : {Int \| _ != 0}`, `: {Int \| _ > 0}` |
| relational | `i : {Int \| _ < n}` (a demand a callee makes, re-spelled in the caller); a return over a parameter, `inc(x : Int) : {Int \| _ > x}` |
| element parameter / return | `xs : List({Int \| _ > 0})`, `: (List({Int \| _ > 0}), Int)`, each slot of a `Map` (`: Map(String, {Int \| _ > 0})`), `Deque.Deque({Int \| _ > 0})` |
| relational element | `: Assoc({x : Int \| true}, {y : Int \| y > x})`, when a caller demands exactly that type |
| abstract | `pred : a -> Bool[p]` with `: List(a[p])`, `Option(a[p])`, `Deque.Deque(a[p])`, or `partition`'s `(List(a[p]), List({a \| !p(_)}))`; two arguments, `keep : k -> v -> Bool[p]` with `: Assoc(k[p], v[p])` |
| fold accumulator | `fn (acc : {Int \| _ > 0}, x) -> …`, a `fold_right` step's `fn (x, acc : …)`, any literal or `Int`/`Float` parameter as the initial value |
| termination metric | `@[decreases(100 - n)]` on a recursive function nothing certified (see "Inferring a metric") |
| lemma call | `List.reverse_reverse(xs)` above a call reflection could not finish, or a lemma to prove (see "Lemmas: proving what one unfolding cannot") |

**Where candidates come from.** The program is mined first:

- the predicate a skipped obligation asks for;
- refinements already written in signatures the function can see;
- comparisons in its body, and, for a scalar return, the relation its tail
  has to a parameter: a tail `x + 1` offers `_ > x`, `_ >= x` and
  `_ == x + 1`, a tail `x - 1` offers `_ < x`, `_ <= x` and `_ == x - 1`,
  and a tail `x + y` offers `_ == x + y` (at most four, and only when the
  function has a caller in the unit).

Only then are candidates taken from the fixed grammar. Each slot gets at most
12, weakest first by implication (the relational returns come on top). A
predicate that does not mention the value (`true`) is never a candidate. A
relation between two slots of a container (`Assoc({x : Int | true}, {y : Int |
y > x})`) is offered only when a caller passes the function's result, or the
function passes its parameter, to a parameter declared with exactly that type.

**The search order.** The search is a fixpoint over the call graph, callees
first. Returns and abstract refinements are tried before preconditions,
because they cost no caller anything. A precondition moves the obligation to
the callers. A return that holds only through its tail call tries the
callee's return too. A return is proposed only when the checker proves it,
**and** some caller gets something from it.

**A precondition must prove a site, not delete it.** Take this function:

```march
pfn set_n(j : Int, n : Int, v) do
  if j >= n do v else set_n(j + 37, n, Array.set(v, j, 0 - j)) end
end
```

`n : {Int | _ <= j}` closes the `Array.set` index obligation only because the
`else` can no longer run. So for each site a precondition closes, the checker
also asks whether any execution still reaches it. A site that is reachable
without the precondition and dead with it does not count for the proposal. If
no other site is left, or too few to pay for the obligations the precondition
adds at its callers, the candidate is rejected as `vacuous-branch`:

```
  set_n: rejected (vacuous-branch) param n : _ <= j
    closes `Array.set` at array_trie_drop_leak_probe.march:46:26 only by making its branch unreachable
```

A precondition that proves a real site, and as a result also makes a branch
dead, is still proposed. The dead branch's site still counts in its total.

```
$ march --check --refine-infer app.march
inferred refinements: 2 proposed, 1 refused; user skips 3 -> 1 (58 probes, 2 rounds)
  pos_only (app.march:4)  return/elem : List({Int | _ > 0})  [element-return, closes 1]
  total (app.march:6)  param xs/elem : List({Int | _ > 0})  [element-param, closes 1]
  go: refused (caller-violation) param n : _ > 0
    would break the call at app.march:9:21
```

**Previewing and applying.**

- `--refine-infer-diff` prints the edits as a diff.
- `--refine-infer-apply` writes them, through the same splicer the editor's
  code action uses. Then it re-checks the program. If the result is not
  exactly the predicted one, it reverts every edit and exits 3. A mismatch is
  a bug in the tool, never something to fix by hand.
- A second run after applying proposes nothing.

**For a whole project, use `forge refine --infer`.** It runs inference over
the project as one checked unit, so a caller in another file counts. A project
that does not check as a unit is tried one file at a time. `--apply-public`
and `--allow-caller-violations` pass through. `--fixpoint` is now the same
thing as `--infer`. The
[Tooling guide](../../docs/tooling.md#infer-every-contract-forge-refine---infer)
covers the command in full.

```
forge refine --infer            # print the proposals
forge refine --infer --diff     # print them as a diff
forge refine --infer --apply    # write them, then re-check
```

**Other outputs and switches.**

- `--refine-infer-json` emits the same results as JSON (version 1).
- With `--refine-report`, the report also prints the ledger as it will be once
  the proposals are applied. For a `cap verified` module, it also says how
  many of the module's errors they close.
- `--refine-infer-kinds` restricts the kinds, as in `--refine-infer-kinds k1,k4`.
  The kind `decreases` names the termination metrics, and `lemma` the lemma
  calls; a list without one infers none of that kind.
- `--refine-infer-budget N` caps the probes. The default is 3000.
- `--allow-caller-violations` accepts a refused precondition.

```
refinement obligations (user code, if applied): …
```

**In the editor**, the code actions "Infer refinements for `f`" and "Infer
refinements in this file" run the same inference and apply the same bytes. A
precondition that adds unproven obligations at its callers is marked as
needing confirmation.

A proposal on a public function with no caller in the unit is marked, because
its real callers are elsewhere. Nothing is proposed for a program that does
not check.

**It cannot exceed the checker.** Like the per-function tool, it never
proposes a contract the checker does not prove, however natural. Examples it
misses today:

- a relation kept from a parameter to the return (`bump(a)` keeping `y > x`
  needs both annotations at once; one root at a time is tried).

The limits are:

- a fold accumulator's initial value must be a literal, a difference of two
  literals, or an `Int`/`Float` parameter, and a curried step
  (`fn acc -> fn x -> …`) is not annotated;
- no mutually recursive functions, which are reported `scc-unsupported`.

---

## Coverage audit: does the checker even look at this refinement?

`--refine-report` counts obligations that were actually filed. It has
nothing to say about a declared refinement that never reaches a
goal-building call site at all, because no code path in the checker ever
looks at that position. `--refine-audit` (`lib/refinecheck/refine_audit.ml`)
answers that prior question directly: for every `{Base | pred}` written
anywhere in the module, does any extractor in the checker ever consult it?

```
$ march --check --refine-audit stdlib/list.march
coverage audit (user code): 7 enforced, 0 inert (warned), 0 unenforced
coverage audit (user + stdlib): 63 enforced, 0 inert (warned), 0 unenforced
```

Every declared refinement lands in exactly one of three buckets:

- **Enforced**: the checker's own extractor for this position accepts the
  declared type, so an obligation gets filed against it (at a call site for
  a parameter, or against the function's own body for a postcondition). A
  parameter with no caller yet still counts Enforced: what matters is that
  the position is wired into the checker's scope machinery, not whether a
  call site exists today. See below for why this reading is correct rather
  than a loophole.
- **Inert (warned)**: a `sig` entry, an `extern` signature, or an
  `interface` method whose refinement the compiler already names in its own
  warning. Nothing new here; the audit confirms that warning still fires.
- **Unenforced**: declared, silent, and nothing tells you. No extractor
  ever reads this position, so a value violating the written predicate is
  accepted without complaint.

Every `Unenforced` site prints one line, naming the file position, the
enclosing declaration, the predicate, and the specific reason no extractor
reaches it. For:

```march
mod PINAUDIT1 do
  type Box = { v : {Int | v > 0} }

  fn f(n : {Int | n > 0}) : {Int | _ > 0} do
    n
  end

  fn main() : Int do
    f(1)
  end
end
```

```
$ march --check --refine-audit t.march
coverage audit: t.march:2:26: field `Box.v`: v > 0: a record (or actor-state) field's declared type is never re-examined once a value is constructed; the checker has no extractor for a stored field, only for a parameter, a return, or a let-binding
coverage audit (user code): 2 enforced, 0 inert (warned), 1 unenforced
coverage audit (user + stdlib): 65 enforced, 0 inert (warned), 1 unenforced
```

`f`'s parameter and return are both Enforced. Only `Box.v`'s field
refinement is Unenforced. There is no extractor for a stored field at all,
only for a parameter, a return, or a let-binding. The `user + stdlib` total
(65) is this file's own 2 sites plus the 63 the shipped stdlib always
contributes.

### Why an uncalled parameter still counts as Enforced

This is the design's central subtlety. Enforcement is not a property of
having a caller; it is a property of the checker's scope machinery accepting
the declared type at all. `refined_param_ty` running over
`fn f(n : {Int | n > 0}) : Int do ... end` registers `n > 0` as a fact
inside `f`'s body and would raise an obligation at *any* call site, present
or future. Adding one tomorrow gets checked automatically, because the
position is already wired in. This is the same distinction
`--refine-report` already draws between an obligation that is unproven and
one that was never filed; the audit stays consistent with it instead of
inventing an incompatible second notion of "checked."

A lambda's own parameter (`fn (n : {Int | n > 0}) -> n`) was the textbook
case of "genuinely Unenforced rather than merely uncalled" until 2026-09-13:
no scope machinery ran over an `ELam`'s parameters, so *no* call through it
was ever obliged. A `let`-bound lambda is now a local function for the
checker (direct calls obliged through the callee environment) and passing
any refined callable is obliged at the pass site, so the position reports
Enforced; see the Limitations section's higher-order entry.

### Where the current baseline stands

A sweep of the corpus `scripts/refine-oracle.sh` already walks
(`test/native/*.march` and `stdlib/*.march`, ~300 files) finds 63 declared
refinements, every one Enforced: zero Unenforced, zero Inert. That result is
committed at `test/refine_audit/corpus.baseline` and ratcheted in CI
(`.github/workflows/ci.yml`'s "Refinement coverage audit ratchet" step,
beside the existing obligation ratchet). It is regenerated the same way the
TIR golden snapshots are:
`UPDATE_SNAPSHOTS=1 ./_build/default/test/test_refinecheck.exe -e`.

An empty baseline over real code is a true finding, not evidence the audit
does nothing, but an audit that silently broke would also report an empty
baseline, which is why a second, deliberately non-empty fixture set exists:
`test/refine_audit/holes/`, one small program per known unenforced position
(a refinement on a tuple element; a fixture leaves the set when its
position becomes enforced, as twelve of them did on 2026-09-13, the two-layer
container one last),
pinned at `test/refine_audit/holes.baseline`. If that baseline ever reports
zero Unenforced sites, the audit itself is broken; the test that diffs it
fails loudly rather than passing.

The positions currently known to be Unenforced, none of which the corpus
above happens to exercise. Unenforced cuts both ways: since 2026-09-13 the
checker also walks an escaping lambda's or block-level `fn`'s body (and a
handler's, when its message name clashes) with those parameter refinements
*stripped* from scope, exactly as it already did for a non-adoptable `impl`
method. Before that, the body assumed
`n > 0` from a `fn (n : {Int | n > 0}) -> need(n)` while `g(0)` obliged
nobody, and `cap verified` accepted the program. The plan that turns each
position into a real contract, obligation and assumption together, is
`specs/plans/2026-09-13-refinement-enforcement-holes-plan.md`.

- (Closed 2026-09-13.) A lambda's own parameter: a `let`-bound lambda obliges
  its direct callers like a block-level `fn`, and passing any refined
  callable is obliged at the pass site (see the higher-order limitation
  entry). A lambda that is returned or stored, and called later through a
  field, is the same gap a top-level function has.
- (Closed 2026-09-13.) A block-level `fn`'s own parameter and return type are
  now enforced: every direct `inner(...)` after the definition, and every
  recursive call inside it, is obliged through the callee environment, and
  the return refinement is verified against the body. The body assumes its
  parameter refinements only while `inner` never escapes callee position
  (returned, aliased, or passed where the pass-site check cannot oblige it);
  an escaping local is walked with them stripped. See
  `specs/progress/2026-09-13-block-fn-refinement-enforced.md`.
- (Closed 2026-09-13.) An `impl` method's parameter when the method's bare
  name is not adoptable (more than one `impl` defines it, or a top-level
  `fn` shares the name): the call is now resolved by the *first argument's
  type*, the rule compilation dispatches by, and checked against that
  impl's own contract. A call whose receiver type the typechecker cannot
  name (a type variable, no or several matching impls) is a recorded skip,
  counted by `--refine-report` and an error under `cap verified`. The
  method body still assumes its parameter refinements only when the name is
  adoptable; obliging callers without letting the body assume is sound.
- (Closed 2026-09-13.) An actor's state field: an inductive invariant. The
  state's refined fields are obliged at `init` and at every handler's result
  (an update `{ state with ... }`, or a fresh literal at a tail), and assumed
  of the incoming `state` in every handler body.
- (Closed 2026-11-09.) Two-state handler guarantees: `on Msg(…) ensures P do`,
  where `state` and the bare fields in `P` are the returned state and `old(e)`
  reads the incoming one. Proved per handler as the `@invariant` is (the
  invariant assumed of the incoming state), a violation shows both states, and
  each is a ledger row `<Actor>.<Msg>.ensures` listed by `--guarantees`. See
  [Handler guarantees](actors.md#handler-guarantees-ensures-and-old).
- (Closed 2026-11-08.) An actor's `@invariant`: an inductive invariant too,
  over its bare field names (or `state.f`), and it may call the program's own
  functions, unfolded as in any contract. The state `init` builds must
  satisfy it, and each handler's result must satisfy it, given an incoming
  `state` that does and the handler's parameter refinements (assumed exactly
  when the body assumes them). A violation is a `return_refinement_violated`
  error naming the actor and handler, with the breaking state and message; an
  undecided one is a recorded skip (`<Actor>.init`, `<Actor>.<Msg>`), an error
  under `cap verified`. A handler's sends and replies are not part of the
  claim. Before this, the predicate was read only across a hot deploy. A
  record-returning function benefits too: `{ r with f: e }` over a named `r`
  reflects, `r` returned as it is no longer conflicts on sorts, a simple
  `let` ahead of a record tail is inlined, and a binder left free in the tail
  never turns a model into a reported counterexample.
- (Closed 2026-09-13.) A handler's own parameter: `on Inc(n : {Int | n >
  0})` obliges every construction of `Inc(...)` in the program (`send`,
  `Actor.call`, a message bound to a `let` first), and the handler body
  assumes `n > 0` exactly then. A message name defined by two handlers, or
  shared with a variant constructor, is obliged per actor (since 2026-11-04):
  `Counter.Inc(..)` (or `Counter_Msg.Inc(..)`) is checked against `Counter`'s
  handler, and so is a bare `Inc(..)` whose checked type is `Counter`'s message
  type (`let m : Counter.Msg = Inc(..)`, or a `migrate_msg` result); a bare
  shared name with no recorded type is a recorded `message-unresolved` skip.
  The body assumes the refinement, shared name or not: both backends run a
  message only on its own actor, dropping another actor's or a variant's value
  of the same name (the interpreter since 2026-11-05, by the message's checked
  type). A fresh state literal at a handler's
  tail is checked with the assumed parameter refinements in scope. **Trust boundary:** a message arriving from a remote node was
  built by code this compiler did not check; the handler's assumption is
  stated here as that boundary, not enforced across it.
- (Closed 2026-09-13.) A record field or a variant constructor argument:
  every construction is obliged — a record literal (typed by its field set;
  two types of one shape make it ambiguous and it is not obliged, fail
  closed), an update `{ r with f: e }` for the updated fields, a constructor
  application `W(e)` — and every reader of the field through a
  record-typed variable assumes it. A `linear` wrapper is transparent.
  Program-wide, two constructors (or a constructor and an actor message)
  sharing a name withdraw the contract, neither obliged nor assumed.
- (Closed 2026-09-13.) A refinement inside a registered container's type
  argument — `List`, `Option`, `Result`, a user variant such as `Tree({Int |
  _ > 0})`, any stdlib type defined as one, and nested containers
  (`List(List({Int | _ > 0}))`) — is a contract on
  every value flowing into the position — a literal element-wise, a
  container-typed variable by element implication (its own element
  refinement must imply the expected one, refuted with a witness element
  otherwise), anything else a recorded skip — at a parameter, a return, an
  annotated `let`, or a field; and a fact about every element a `match`
  takes out (`Cons(h, t)`, `Some(x)`, `Node(_, x, right)`); a polymorphic
  call carries it through its declared signature (`let h = first(xs)` with
  `first : List(a) -> Option(a)`; `let x = List.head(xs)` gives `x` the
  refinement itself), refusing any callee that could manufacture an element
  (`put(xs : List(a), v : a)`). Still unenforced: a tuple element, an arrow
  side, a second layer of a stacked refinement, and a type with no registered
  constructor model.
- (Closed 2026-09-13.) A `{String | ...}` return type is verified against
  the body: a literal tail and the predicate's literal meet on one `Str`
  constant, `len(_)` is the returned string's byte length, and a String
  built by a call is a recorded skip. Its postcondition does not yet
  propagate to callers.
- (Closed 2026-09-13, with one shape left open on purpose.) A refined
  default parameter obliges a full-arity call: `f(1, 0)` resolves to the
  `f$2` arity variant the runtime dispatches to. A multi-head function
  keeps its first head's declared types through the clause merge when that
  head dominates (no guard, every parameter a plain variable), so its
  refinement is the function's contract; a refinement on a non-dominating
  head is still dropped, since another head may legitimately handle the
  value, and the audit keeps reporting it. See below.

See `specs/todos/2026-09-03-lambda-param-refinement-unchecked.md`,
`specs/todos/2026-09-03-impl-method-param-refinement-unchecked.md`,
`specs/todos/2026-09-03-actor-state-and-handler-refinement-unchecked.md`,
`specs/todos/2026-09-01-nested-refinement-enforcement.md`,
`specs/todos/2026-09-03-string-return-refinement-unchecked.md`, and
`specs/todos/2026-09-03-desugar-dropped-refinement-unchecked.md`.

### Why the audit needs the pre-desugar AST too

A whole-plan review of this design found two shapes where the POST-desugar
declaration list alone is not enough:

- A multi-head function's clause merge rebuilds every parameter with no
  declared type at all, so a refined parameter on one of the original
  clauses is not `Unenforced`; it is simply absent, with no site and no
  disposition, which is worse than a false negative.
- A default-argument function survives desugar only under mangled
  arity-variant names (`f$2`, `f$1`, ...). A refined parameter on the
  survivor used to report `Enforced`, correctly describing what the
  checker's extractor accepts at that decl, but incorrectly implying a
  plain call `f(...)` is covered by it: no decl named `f` remains, so no
  such call resolves to anything refined.

Both are fixed by diffing the pre-desugar site list against the
post-desugar one: a pre-desugar site with no matching post-desugar
occurrence (same enclosing declaration name and predicate text) is reported
`Unenforced`, overriding whatever a post-desugar site at a similar position
would otherwise say. `Return` is the one exception: it matches by predicate
text alone, not by name, because a postcondition is checked against a
function's own body with no notion of a caller, so a default-argument
function's renamed full-arity variant is still correctly `Enforced` for its
return type even while its parameter is not. Confirmed directly: `fn f(a :
Int, b : Int \\ 1) : {Int | _ > 0} do a - b end` called as `f(0, 5)` still
errors under `cap verified` (`f$2` does not satisfy its return type
constraint), unaffected by this fix.

```
$ march --check --refine-audit --refine-report t6e.march
coverage audit: t6e.march:3:27: param `f` #1: b > 0: this refinement was declared here, but no occurrence with the same enclosing name and predicate text survives desugaring: either the declared type was discarded entirely (a multi-head function's clause merge drops every parameter type before the checker ever sees it) or it now lives only under a mangled name a plain call cannot resolve to (a default-argument function's arity variant, e.g. `f$2`). See specs/todos/2026-09-03-desugar-dropped-refinement-unchecked.md.
coverage audit (user code): 1 enforced, 0 inert (warned), 1 unenforced
```

(`t6e.march` is `fn f(a : Int, b : {Int | b > 0} \\ 1) : Int do a + b end`,
called as `f(1, 0)`.) Pinned at `test/refine_audit/holes/default_param.march`
and `multi_head.march`; `type_arg.march`, `arrow_domain.march`, and
`linear_wrapper.march` add fixtures for the three nested positions this
list already named but the holes set had not yet covered (a whole-plan
review finding). This comparison covers only the entry file and its
resolved imports, not the shipped stdlib, which a sweep already established
contains neither shape today.

`Refine_check.check_module` takes this pre-desugar list as an optional
`?pre_desugar_decls` argument alongside `?audit`; omitting it (every caller
before this fix) keeps behavior identical to before.

---

## Promoting a skip: a demonstrated precondition failure

Most skips stay silent because the checker cannot *prove* anything either way.
A narrow slice is different: the checker can show the skip is a real bug. When
an argument reaches a refined parameter and the obligation is skipped, the
checker executes the *enclosing* function on the solver's model, watches for a
genuine `panic`, and then checks whether repairing just that one argument makes
the function return instead. If both hold, the skip is promoted to a warning
(an error under `cap verified`) instead of staying silent.

```march
mod Stats do
  fn percentile(xs : {List(Float) | len(_) > 0}, p : {Float | _ >= 0.0 && _ <= 100.0}) : Float do
    match xs do
    Nil -> panic("Stats.percentile: empty list")
    _   -> percentile_sorted(sort_floats(xs), p)
    end
  end

  fn median(xs : List(Float)) : Float do
    percentile(xs, 50.0)
  end
end
```

```
`median` propagates a requirement it doesn't declare.

`percentile` requires  len(_) > 0
but median([]) panics — "Stats.percentile: empty list"

help: declare what `median` actually needs —
        fn median(xs : {List(Float) | len(_) > 0}) : Float
`forge fix` can apply this.
```

**What the warning claims, precisely.** It says `median` panics on some input
(`[]`), a fact about the caller. It does not say `percentile` raised that
panic incorrectly; `percentile`'s own contract, `len(_) > 0`, is exactly what
rules `[]` out, and `percentile` is not at fault for panicking on an input it
declared it does not accept. The bug is that `median` does not forward the
requirement it relies on.

**Status and offer.** Outside `cap verified` the promotion is a warning; inside
it, the same message is a compile error, worded identically apart from the
`WARNING`/`ERROR` banner. The `help:` block shows the precondition to declare
on the caller, and `forge fix` can rewrite the signature for you. Not every
promotion gets a `help:` block: when the callee has more than one unforwarded
precondition and no single-parameter fix is unambiguously correct, the
promotion still fires but the `help:` is omitted. A wrapper forwarding both
arguments of `Stats.quantile`, which requires `len(_) > 0` on its list and
`_ >= 0.0 && _ <= 1.0` on its float, is exactly this shape and reports with no
`help:` block. (`Stats.quantile_default` itself used to be that wrapper; since
2026-09-22 it declares both preconditions.)

### Promotion and the standard library

Promotion is not attempted at spans inside the standard library when the
stdlib is merely imported: those diagnostics are filtered from the printed
stream before promotion ever runs, so paying the execution cost there would
produce a count nobody could see. Compiling a stdlib file directly as the
entry file is different: its own spans are then user spans, not filtered
stdlib spans, and it reports its own promotions the same as any other module.

### The `violated` count

`--refine-report` records a promotion under `violated`, the same bucket used
for a contract the solver proved can never hold. A nonzero `violated` count on
a module without `cap verified` is therefore not necessarily a bad annotation;
it can be a demonstrated call-site failure the checker found on its own. The
report does not currently distinguish the two shapes.

---

## The `--no-measure-axioms` Flag

Pass `--no-measure-axioms` to reflect `@[measure]` functions **symbolically**
instead of axiomatising them. This skips the datatype/quantifier reasoning (and
the soundness gate), trading structural measure reasoning for speed. It changes
only diagnostics, never the compiled artifact. Refinement checking of plain
`Int`/`Bool` predicates is unaffected and always cheap.

```bash
march --check --no-measure-axioms app.march
```

---

## `cap verified`: turning silence into an error

March's default stance is **definite failure only**: a false positive on correct
code is the cardinal sin, so anything the checker cannot decide stays silent. A
module that wants the opposite bargain ("these contracts are a guarantee, not a
best effort") declares `cap verified`, and every obligation the checker cannot
discharge inside it — a **precondition at a call site**, or a **return
refinement** at a definition — becomes a compile error:

```march
mod Checked do
  cap verified

  fn head_of(xs : {List(Int) | len(_) > 0}) : Int do
    match xs do
    Cons(h, _) -> h
    Nil        -> 0
    end
  end

  fn ok(ys : List(Int)) : Int do
    if List.length(ys) > 0 do head_of(ys) else 0 end   -- proved; no error
  end
end
```

Dropping the guard entirely turns the same call into an error naming the
precondition, the callee, and why it could not be discharged. With nothing at
all constraining `ys`, the reason is `unconstrained-subject`:

```
`cap verified` module: cannot verify precondition `len(_) > 0` on `head_of`
(unconstrained-subject: no fact the checker derived constrains `ys`)
note: guard the call or strengthen what is known here, rewrite the predicate
into the fragment the checker supports, or remove `cap verified` from this
module — it asks for every obligation to be discharged
```

Weakening the guard instead of dropping it (`if List.length(ys) >= 0 do
head_of(ys) else 0 end`, which is always true and proves nothing) leaves a fact
in scope, so the reason falls back to the residual `solver-undecided`:

```
`cap verified` module: cannot verify precondition `len(_) > 0` on `head_of`
(solver-undecided: the solver proved neither the predicate nor its negation)
note: guard the call or strengthen what is known here, rewrite the predicate
into the fragment the checker supports, or remove `cap verified` from this
module — it asks for every obligation to be discharged
```

Note that if `head_of`'s `Nil` arm panics instead of returning a value, dropping
the guard produces a different error altogether: the checker can demonstrate
the panic, and the skip is *promoted* rather than reported as
`unconstrained-subject`. See
[Promoting a skip](#promoting-a-skip-a-demonstrated-precondition-failure) above.

### A withdrawn alias names itself

The measure aliases (`List.length`, `String.byte_size`, `string_byte_length`)
are withdrawn for the **whole compilation unit** the moment anything in it could
make the spelling denote a different function; see the shadowing rules under
each alias above. The gate is unit-global and syntactic on purpose: it does not
ask whether the competing binding could actually win at this call, because the
precise answer needs a resolver the pass does not have there, and the errors are
asymmetric (over-suppress = a missed proof, silence; under-suppress = a false
positive on correct code).

Under `cap verified` a missed proof is not silence, so a withdrawal is visible;
and it must not be mistaken for a solver failure. This program is guarded by the
exact idiom the alias exists for, and is still an error:

```march
mod Ver3 do
  cap verified
  mod Internal do
    mod List do
      fn length(xs : List(Int)) : Int do 99 end
    end
  end
  fn head(xs : {List(Int) | len(_) > 0}) : Int do 0 end
  fn go(ys : List(Int)) : Int do
    if List.length(ys) > 0 do head(ys) else 0 end
  end
end
```

```
`cap verified` module: cannot verify precondition `len(_) > 0` on `head`
(alias-withdrawn: the guard uses `List.length`, but this compilation unit also
BINDS that name, so the checker withdrew its built-in measure meaning and the
guard proved nothing)
note: at least one binding of `List.length` in this compilation unit
(ver3.march:5) withdrew the alias for the WHOLE unit, including this call — the
gate is unit-global and syntactic, so it does not matter whether that binding
could ever win here.  There may be others: renaming or moving every one of them
out of this unit restores the alias, and restating the fact as a refinement
avoids the guard entirely
```

The nested `length` is reachable only as `Ver3.Internal.List.length` and does
**not** win at runtime; the gate does not care, and that is the point of the
message. The same applies to a bare-name binding anywhere in the unit, including
one in an unrelated function (`let string_byte_length = n + 1`) or in a
`MARCH_LIB_PATH` dependency you never opened; the reported span is where to
look.

The note names *at least one* binding; a unit may hold several, and the alias
comes back only when every one of them is gone.

**Attribution is conservative, and the bar is causal relevance rather than mere
presence.** All four of these must hold, or the general `solver-undecided`
message stands:

1. the skip is a solver-undecided one (a withdrawal removes an assumption; it
   cannot cause an earlier reflection or sort failure);
2. the predicate applies the measure the alias routes to;
3. a **positive** path condition applies the withdrawn spelling **to this
   obligation's own argument**, either directly, or laundered through exactly
   **one** `let`: `let n = List.length(ys)` followed by `if n > 0` is the same
   author intent stopped by the same withdrawal. The laundered walk re-checks
   the *recorded application* against the obligation's own argument (so
   `let n = List.length(zs)` is not a guard on `ys`), and the recorded fact is
   shadow-disciplined: rebinding either the laundering name (`let n = 5` in
   between) or the collection itself (`let ys = zs` in between) retires it,
   and a two-`let` chain (`let a = List.length(ys)` then `let n = a`) stays
   general;
4. the spelling measures the same kind of thing as that argument: `List.length`
   for a list, `String.byte_size` / `string_byte_length` for a String.

Conditions 3 and 4 are what keep the reason from swallowing unrelated failures.
`if List.length(zs) > 0 do head(ys) else 0 end` is not a guard on `ys`: delete
the competing binding and it is undischarged all the same, so the withdrawal was
never the cause and "guard the call" is the correct advice. A negated guard,
`if List.length(ys) > 0 do 0 else head(ys) end`, does not fail to prove the
predicate: it *disproves* it, and with the binding removed reports a real
refinement violation, so it is never dressed up as a shadowing story. And since
all three spellings route to the single name `len`, condition 4 is what stops a
withdrawn `List.length` being blamed for an undischarged `{String | len(_) > 0}`.

The cost is coverage: a guard laundered through a **chain** of locals
(`let a = List.length(ys)` then `let n = a`), applied to a non-variable actual,
or established in a caller falls back to the general message. That is the
intended trade: the reason exists to explain one specific confusion, not to
claim every skip.

Verified 2026-07-29 (both triggers report `alias-withdrawn` with the causing
span; a guard on a different variable, a cross-measure guard, and a negated
guard all still report `solver-undecided`, each matched against a control with
the competing binding deleted). An unguarded call was `solver-undecided` too at
the time; since the diagnosed causes shipped it reports `unconstrained-subject`
instead, and `unconstrained-subject` is excluded from alias-withdrawal
attribution by condition 1 above the same way `solver-undecided` is. The
one-`let` laundered walk was
added and verified 2026-07-31: the laundered witness reports `alias-withdrawn`,
and its four wrong-attribution controls (a laundered guard on a *different*
collection, a rebound laundering name, a rebound collection, and a two-level
chain) all keep `solver-undecided`, with the negated laundered guard never
blamed.

### `@[trusted]`: a scoped, conspicuous escape hatch

`cap verified` is all-or-nothing at the module level: one obligation the
checker cannot discharge forces the author to either rewrite the predicate,
strengthen what the call site knows, or drop `cap verified` for the *entire*
module, even if every other function in it verifies cleanly. `@[trusted]` is
a per-**function** escape hatch: it accepts, as an assertion, whatever the
checker could not discharge inside that one function, without disarming the
capability for its siblings.

```march
mod Trusted1 do
  cap verified

  fn inner(xs : {List(Int) | len(_) > 0}) : Int do 0 end

  @[trusted]
  fn go(zs : List(Int)) : Int do
    inner(zs)   -- SKIPPED (nothing here proves len(zs) > 0) --
                -- accepted as an assertion, not an error, because `go` is trusted
  end

  fn main() : Int do go([1]) end
end
```

Without `@[trusted]` the call inside `go` would be the exact `head_of`-style
error above. With it, the obligation is still recorded (as its **own**
verdict, `Trusted`, never folded into `proved`), so `--refine-report` shows
exactly how much of a module's "verification" is actually an assertion rather
than a proof:

```
refinement obligations (user code): 0 proved, 0 violated, 1 trusted, 0 skipped
```

**This is an intentional soundness hole, and it is scoped as narrowly as
possible on purpose:**

- **Only a `Skipped` obligation is eligible.** `@[trusted]` never suppresses a
  `Violated`: a predicate demonstrably violated — proved impossible by the
  solver, or refuted by a [counterexample that was actually
  run](#counterexamples-the-failing-input-in-source-terms) — is a bug in the
  annotation, not an incompleteness to wave through. `go() do inner(0 - 5) end`
  under `@[trusted]` still reports the refinement violation exactly as it
  would without the attribute; so does a `@[trusted]` function whose body a
  witness proves violates its own return contract.
- **Scoped to the one function that has the attribute.** A sibling
  function in the same `cap verified` module that is not itself `@[trusted]`
  is unaffected: one annotation does not silently disarm the module.
- **A no-op outside `cap verified` warns.** `@[trusted]` only changes anything
  inside the `strict_verified` escalation path; on a function in a module that
  never declares `cap verified` it warns that the attribute has no effect,
  rather than silently having no effect: the exact failure mode (an attribute
  that changes no behaviour, mistaken for one that does) this subsystem keeps
  producing.

Verified 2026-07-30. Corpus: `accept/t132` (an otherwise-undischargeable
`cap verified` module rescued by `@[trusted]`), `reject/t133` (a definite
violation inside a `@[trusted]` function is still reported).

**Scope and limits.** State these clearly before relying on it:

- **Strictly opt-in, and scoped to the decl list that declares it.** A
  `cap verified` module calling into an ordinary one does not make the callee's
  module strict: only obligations *raised* at call sites lexically inside the
  strict decl list escalate.
- **Not inherited by nested modules.** Intentionally: the compiler prepends the
  entire standard library as sibling module declarations, so an inherited flag
  would turn every stdlib module strict the moment one user module asked for
  verification.
- **Both preconditions and postconditions escalate (since 2026-07-30).** The
  ledger records both kinds (see `--refine-report` above), and `cap verified`
  now escalates a `Skipped` obligation raised at a call site *or* on a
  function's own return refinement: an undischarged postcondition is a
  compile error under `cap verified`, exactly like an undischarged
  precondition. This is the last place a fact was granted without obliging
  anyone; `cap verified`'s promise ("if it compiles, it is proved") now
  covers return refinements too. `@[trusted]` reaches this escalation the same
  way it reaches `check_call`'s. Bracketed by
  `reject/t134_refine_postcondition_strict_undischarged` (an undecidable
  return refinement under `cap verified`) and
  `accept/t135_refine_postcondition_strict_trusted` (the same function rescued
  by `@[trusted]`).
- **Every declaration form is traversed** (since 2026-07-29). The pass once visited
  only `DFn` and nested `DMod` and ended in a `| _ -> ()` wildcard, so calls
  inside an `impl` method, an `interface` default body, a top-level `let`, an
  actor handler or a `test` raised no obligation and could not escalate. Both
  this walk and `cap no_panic`'s division walk are now exhaustive over `A.decl`
  with no wildcard, so a new declaration form is a compile error rather than a
  silent hole. A `describe` block recurses and inherits the enclosing module's
  capability; a nested `mod` still re-derives its own.

  **What "traversed" does and does not buy you.** Traversing a body means obligations
  *raised inside it* are reported. Whether a **refinement written on an `impl`
  method's own parameter** is enforced is a separate question, and the answer is
  intentionally conditional:

  - The contract is adopted (registered so every caller must establish it)
    only when the method name unambiguously denotes it: no `fn` in the same
    module owns the name, only one `impl` defines the method, and (since
    2026-07-30) no `use` in the same declaration list imports the name. A call
    resolved by NAME cannot tell two impls' contracts apart, and checking
    correct code against a predicate it never touches is the failure this
    subsystem must never have.
  - The `use` side of that test **fails closed on a glob**. `use Other.{run}`
    is an enumerated import, so only `run` is withdrawn. `use Other.*`,
    `import Other` (a bare `import` parses to the *same* `UseAll`) and
    `import Other, except: [f]` name a module this pass cannot see, so whether
    they bind the method name is undecidable here and **every** `impl` method
    in that declaration list is withdrawn. `use Other` with no selector binds
    the module, not any bare name, and withdraws no name. Failing closed costs
    silence; failing open would cost a false positive.
  - The competition is assessed over **one declaration list**, and the review of
    this change examined both cross-list nestings end-to-end (2026-07-31). An
    enclosing `use` over a nested `impl` turned out NOT to be a hole: the call
    inside the nested module really dispatches to the impl, so adoption matches
    dispatch. The **mirror** shape (a `use` in a *nested* module shadowing an
    *enclosing* contract, reaching plain `fn` contracts as well as `impl`
    methods) was a live false positive at the time this was written and is
    now CLOSED; see item 6 in [Open holes](#open-holes-stated-as-of-2026-07-29).
  - When the name is ambiguous the refinement binds **no one**: the body is
    traversed with it stripped, so it cannot discharge anything either. Unenforced
    means unusable in both directions: never "assumed in the body but demanded
    of no caller", which is how `fn run(b, k : {Int | k != 0})` once made
    `m / k` provable under `cap no_panic` while `run(Box(4), 0)` compiled and
    then divided by zero.
  - A refinement written in the **`interface`'s own method signature**
    (`fn run : a -> {Int | _ > 0} -> Int`) is still **not** enforced at call
    sites. No body assumes it either, so it is a missing check rather than an
    unsound one, but do not rely on it. Put the refinement on the `impl`
    method's own signature instead. Since 2026-07-30 the pass warns about it
    outside `cap verified`; since 2026-08-03, inside a `cap verified` module
    this is promoted to an **error**, the same asymmetric-silence reasoning
    as the `check_call`/`check_post` escalation elsewhere in this section; see
    [A refinement in an interface signature enforces no contract](#a-refinement-in-an-interface-signature-enforces-no-contract).
  - The same is true of a refinement in a **`sig`** signature or an **`extern`**
    signature, and since 2026-07-31 both **warn** as well. A `sig` refinement is
    simply never read (the fix is the module's own `fn` definition); an
    `extern` one cannot be honoured at all, since the callee is not March code
    (the fix is a March wrapper, with the foreign result checked at run
    time). See
    [The same applies to a `sig` or an `extern` signature](#the-same-applies-to-a-sig-or-an-extern-signature).
- **`cap no_panic`'s divisor check tries to DISCHARGE before it rejects**
  (since 2026-07-29). Every outcome short of `Refine.Verified` is an error
  (that is what the capability promises), but "we could not reflect the
  predicate" is not itself an outcome. A divisor refinement outside the linear
  fragment is now passed to z3 anyway: `{v : Int | v * v > 0}` is exactly
  `v != 0` over the integers, and rejecting it was a false positive on a
  *complete* proof. Predicates that reflect but prove no fact (`v * v >= 0`,
  true of every integer) come back `Refuted`, and ones z3 cannot decide come
  back `Unverified`; both are still errors. Path conditions are reflected with
  their negations on both routes, so the `else` side of `if d == 0` discharges
  the obligation exactly as `if d != 0` does on the `then` side. Bracketed by
  `accept/t121` and `reject/t122`.
- **Every fact `cap no_panic`'s divisor check reads is retired when its name is
  REBOUND** (since 2026-07-29). The divisor is identified by bare name, and so
  are all three channels (the path condition, the refined parameter, the `let`
  value), so a `let`, a lambda parameter, a `match` binder, a `let?` pattern or
  a local `fn` that rebinds that name drops everything known about the outer
  variable. Without it, `if d == 0 do 0 else (let d = 0; 10 / d) end` passed
  `--check` and then panicked. Note the direction: unlike the refinement pass,
  where dropping a fact means silence, dropping one here means an ERROR, so the
  retirement is intentionally over-approximate: a guard is re-established by
  re-stating it inside the rebinding scope. `reject/t123`.
- **`@[trusted]` (since 2026-07-30) is a per-function escape hatch.** See
  [above](#trusted-a-scoped-conspicuous-escape-hatch). It accepts a `Skipped`
  obligation as an assertion (recorded as its own `Trusted` verdict, never a
  `Violated`), scoped to the one function that has the attribute.

### Open holes, stated as of 2026-07-29

Everything above states what these capabilities *do*. This is the complementary
list (what a reader must not assume), kept here rather than only in
`specs/todos/` so that no one reads a guarantee out of the absence of a
caveat. None of these is known to be *unsound* in the "assumed but unchecked"
sense; each is a check that does not happen.

1. **A refinement in an `interface`'s own method signature is unenforced.**
   No body assumes it either. Put it on the `impl` method's parameter.
2. **The measure-alias gates are unit-global.** One real competitor anywhere
   in the compilation unit (including in a `MARCH_LIB_PATH` dependency you
   never opened) disables `List.length` / `String.byte_size` /
   `string_byte_length` as measure aliases for the entire program. Under the
   default stance that is silence; under `cap verified` it is a build failure,
   which is why the `alias-withdrawn` reason exists.
3. **Postconditions are in the ledger and escalated (since 2026-07-30).**
   `check_post` records an obligation at every exit (proved, violated, or
   skipped with a reason), so `--refine-report` counts return refinements too,
   and `cap verified` now escalates an undischarged **return** refinement
   exactly as it already escalated an undischarged precondition.

   Since 2026-08-30 a return refinement that is violated for *some* input is
   an error in **every** module, not only a `cap verified` one, whenever a
   [counterexample](#counterexamples-the-failing-input-in-source-terms)
   confirms it by execution — `fn f(n : Int) : {Int | _ >= 0} do n end` no
   longer compiles anywhere. That is not a widening of the definite-failure
   stance but a stronger refutation search under it: the failing input was
   run and observed to fail, so it is a demonstrated bug rather than an
   undecided obligation. Contracts that remain genuinely undecided are
   untouched, and stay silent outside `cap verified` as before. The
   2026-07-29 composition work remains confined to `check_call`, though: a
   parameter's promise composes into a *call* in the body, but `check_post`
   still composes no list or ADT measure through a **postcondition**; that is
   a separate, still-open gap from escalation.
4. **`@[trusted]` now reaches postconditions too (since 2026-07-30).** It
   suppresses the escalation both `check_call`'s and `check_post`'s `note`
   perform, scoped to the one function that has the attribute.
5. **`collect_direct_names` in `lib/desugar/desugar.ml` is exhaustive over
   `A.decl` (since 2026-07-30) but still does not cover `interface`/`impl`
   METHOD names.** It determines which self-qualified spellings
   `strip_entry_self_qual` rewrites, so an entry module that declares the name
   only as a method keeps the qualified spelling, which is what makes
   `accept/t126` / `t127` discriminating. Anyone closing that residual must
   re-verify those two by mutation: folding method names in makes the entry
   module's `List.length(ys)` rewrite to a bare `length(ys)`, and both
   witnesses would then pass regardless of the behaviour they pin.
6. **CLOSED (2026-07-31).** A `use` in a NESTED module no longer loses to an
   ENCLOSING contract of the same name. `resolve_call`'s lexical walk over
   `modpath_prefixes` is now scope-aware: `ctx.uses` includes a third
   component, the modpath of the module that recorded it, and at each prefix
   the walk consults that prefix's own definition, then that SAME prefix's
   own `use`-imports, before falling outward to the next prefix. That makes a
   nested `use` beat an enclosing definition (matching runtime dispatch)
   while an outer module's `use` still loses to an inner module's own
   definition: the imbalance a naive "move the `use` step first" fix would
   have gotten backwards, since `ctx.uses` inherits into nested modules while
   declaration-list competition does not. Pinned by the `resolve-precedence`
   suite in `test/test_refinecheck.ml` (obligation-count assertions, since a
   correctly-resolved call and a silently-skipped one are both quiet) and
   verified against real dispatch with a two-file `MARCH_LIB_PATH` fixture.
   (The opposite nesting, enclosing `use` over a nested `impl`, was examined
   in the original review and was never a hole: adoption already matched
   dispatch there. Since 2026-07-30 a `use` in the *same* declaration list
   competes for adoption, glob imports failing closed.)
7. **`alias-withdrawn` attribution follows a laundered guard one `let` deep,
   and no deeper.** `let n = List.length(ys)` followed by `if n > 0` is
   attributed to the withdrawal (closed 2026-07-31); a chain
   (`let a = List.length(ys)` then `let n = a`) still falls back to the
   general `solver-undecided` message even when the withdrawal really was the
   cause. A related pre-existing approximation is unchanged: condition 3
   checks that the guard *applies the spelling to the argument*, not that the
   guard would have *discharged* the obligation, so `if List.length(ys) >= 0`
   is attributed to the withdrawal although `len >= 0` proves no fact about
   `len > 0`, identically in the direct and laundered spellings. On the
   laundered path, a mention of the laundering name is counted only when it is
   FREE: a lambda parameter in the guard that only collides with the name
   is not evidence (fixed 2026-07-31 after review; `expr_mentions_free`). The
   DIRECT path retains the mirror-image pre-existing hole: an application
   under a binder that shadows the subject (`fn ys -> List.length(ys) > 0`
   passed to a combinator) still counts. Logged in `specs/todos/`; fixing it
   changes direct-path behavior that predates the laundering work.

---

## `cap no_panic`: Divisions That Can't Panic
{: #cap-no_panic--divisions-that-cant-panic}

`cap verified`'s sibling takes the same "silence is not good enough" stance and points
it at one specific runtime panic: integer division by zero. Declare `cap no_panic` in a
module and **every** `/` and `%` in it must have a divisor the checker can prove
non-zero. Anything short of a proof is a compile error: that's the whole promise, and
it's why this capability fails closed where the default refinement stance fails open.
(The implementation history of each rule below is in the `cap no_panic` bullets under
[`@[trusted]`](#trusted-a-scoped-conspicuous-escape-hatch)'s "Scope and limits".)

A divisor is discharged by a literal, by a path condition, or by a refinement on the
parameter it came from. Both sides of a guard count:

```march
mod NonlinearDivisor do
  needs IO.Console
  cap no_panic

  fn scale(d : {v : Int | v * v > 0}) : Int do
    10 / d
  end

  fn guarded(d : {v : Int | v * v > 0}) : Int do
    if d == 0 do 0 else 10 / d end
  end

  fn main() needs IO.Console do
    println(int_to_string(scale(2) + guarded(5)))
  end
end
```

Both of those are accepted. `v * v > 0` is exactly `v != 0` over the integers, and the
checker passes such a predicate to the solver rather than declining to read it:
rejecting a *complete* proof for being written unusually was a false positive on
correct code. The stance itself hasn't moved: a predicate that reflects but proves
no fact (`v * v >= 0`, true of every integer) is still an error, and so is one the
solver can't settle. And on the `else` side of `if d == 0` the fact in scope is
`not (d == 0)`, which discharges the division on its own.

**It covers the whole module.** The division walk descends into every declaration form,
not just `fn` and nested `mod` bodies, so this program is a compile error rather than a
runtime "division by zero":

```march
mod ImplDiv do
  needs IO.Console
  cap no_panic

  type Box = Box(Int)

  interface Runner(a) do
    fn run : a -> Int
  end

  impl Runner(Box) do
    fn run(b) do
      match b do
        Box(n) -> 100 / n
      end
    end
  end

  fn main() needs IO.Console do
    println(int_to_string(run(Box(2))))
  end
end
```

Add an `if n != 0` guard and it's accepted: the walk reads the body, it doesn't just
distrust it. Top-level `let`s, `interface` defaults, actor handlers, `app` hooks and
`test` bodies are covered the same way.

**A rebound name inherits no fact from the old one.** Every fact the divisor check reads
is keyed by a bare variable name (the path condition, the parameter's refinement, a
`let`'s value), so rebinding that name retires all of them. Each of these is caught
rather than silently accepted:

```march
if d == 0 do 0 else (let d = 0; 10 / d) end     -- else side
if d != 0 do (let d = 0; 10 / d) else 0 end     -- then side
if d == 0 do 0 else ap(fn d -> 10 / d) end      -- lambda parameter
if d == 0 do 0 else match o do Some(d) -> 10 / d ... end   -- match binder
```

(Compressed onto one line each for comparison; March has no `;`, so the `let` really
sits on its own line inside the branch.)

A `let`, a local `fn`, a lambda parameter, a `let?` pattern or a `match` binder
drops everything known about the outer variable of that name. Note which way this
errs: in the ordinary refinement checker, losing a fact means silence, but here it
means an *error*, so the retirement is intentionally over-eager. If you need the guard
inside the rebinding scope, re-state it there. Correct code is unaffected:
`let d = 5` followed by `10 / d` still passes, because the new binding replaces the old
fact rather than just erasing it.

**One imbalance to know:** a refinement on an `impl` method's parameter can discharge a
division inside that method's body only when callers are actually obliged to establish
it; the two passes share one adoption rule (`Refine_check.adoptable_impl_methods`) so
they can't drift apart. See the "What 'traversed' does and does not buy you" note under
[`@[trusted]`](#trusted-a-scoped-conspicuous-escape-hatch) for when that adoption
happens.

---

## Limitations

Refinements are intentionally a *pragmatic slice* of dependent typing. Know the
edges:

- **`Int`/`Bool`/`Float` values, record fields, `String` (narrowly), plus ADT
  constructor *tags*.** `Float` refinements are **comparisons only** (`>= > <=
  < == !=` against float literals or another float value); float **arithmetic**
  inside a predicate (`_ +. 1.0 > 0.0`) is out of scope and makes the whole
  predicate skipped rather than guessed at (see
  [Float Refinements](#float-refinements)). A predicate may range over the
  `Int`/`Bool` **fields of a record** (see
  [above](#refining-a-record-over-its-fields)); a record field
  of an unreflected type is opaque, but only that field; its siblings are
  still checked at a call site. `String` supports only
  `len` and literal equality (see
  [String Refinements](#string-refinements)). Over a **variant**
  (multi-constructor) ADT the checker reasons about the constructor tag only
  (`is_Some(_)`), never the payload: `{Option(Int) | is_Some(_)}` is checkable,
  a predicate about the `Int` inside is not. (A refinement on the payload's
  *type*, `Option({Int | _ > 0})`, is an
  [element refinement](#element-refinements-refining-what-a-container-holds)
  and is checked.) **Sets of elements** are
  supported through the set vocabulary (`elts`, `keys`, `member`, `subset`,
  …; see [Set Refinements](#set-refinements)), with cardinality through
  ground facts only and list structure only inside a proof by recursion.
  Refinements over
  other types aren't supported.
- **A tag refinement composes only for the constructor the caller promised.**
  A constructor literal or a `match` narrowing establishes the fact where the
  call is written, and, since 2026-07-29, so does the caller's own parameter
  contract: forwarding a `{Option(Int) | is_Some(_)}` *parameter* to a function
  expecting the identical contract is proved (`2 proved, 0 skipped`). A
  *different* constructor is intentionally not assumed: with
  `outer(p : {Option(Int) | is_None(_)})`, the call `inner(p)` against
  `is_Some(_)` stays **skipped** rather than reported, even though the two
  testers are exclusive. See [A Parameter's Own Contract Is a Fact Inside Its
  Body](#a-parameters-own-contract-is-a-fact-inside-its-body).
- **A refined `let` annotation is CHECKED against its bound expression**
  (since 2026-07-30). `let ys : {List(Int) | len(_) > 0} = []` is a refinement
  violation reported at the `let` ("bound expression does not satisfy type
  annotation `len(_) > 0`"), not a fact the checker adopts. Conversely, a
  `let` annotation that *is* proved does grant its fact: `let ys : {List(Int) |
  len(_) > 0} = [1]` followed by `inner(ys)` proves both obligations. Until that
  date the annotation was believed on sight: it entered the scope channel
  unconditionally, so a later call needing a non-empty list was reported
  **proved** off an assumption no one had established, and `cap verified` (its
  promise being "if it compiles, it is proved") accepted the module. That made
  a `let` annotation the one refined position in the language that obliged
  no one.

  The obligation is the ordinary one, with the ordinary stance: the annotation
  is checked exactly as a call's argument is checked against a parameter's
  precondition, so an expression the checker can neither prove nor refute is
  **skipped**, never reported. An unproven annotation also **grants no fact**:
  it is not simply unverified-but-trusted. In

  ```march
  fn go(zs : List(Int)) : Int do
    let ys : {List(Int) | len(_) > 0} = zs
    inner(ys)
  end
  ```

  the annotation is undecidable (no fact is known about `zs`), so it is skipped
  *and* `inner(ys)` is skipped too, rather than proved off an assumption the
  binding failed to establish. All three spellings of the refined value behave
  alike: `_`, a declared binder (`{v : List(Int) | len(v) > 0}`), and the bound
  name itself (`len(ys) > 0`).
- **A contract that contradicts its own guard makes the guarded branch
  provable as dead code.** In `fn outer(ys : {List(Int) | len(_) > 0}) do if
  List.length(ys) == 0 do inner(ys) else 0 end end` the guarded call *proves*:
  the caller's promise and the guard cannot both hold, so the branch is dead
  code and its obligation is discharged against an unsatisfiable path. This is
  expected and safe-direction (the call can never execute with a violating
  value), not a gap in checking.
- **A caller's own contract forwards through a call, including when it mentions
  another parameter.** `fn pick(xs : List(Int), i : {Int | _ >= 0 && _ < len(xs)})`
  calling `at(xs, i)` (where `at` declares the same contract) *proves*. Until
  2026-08-03 it did not: the assumption side mapped every name that was not the
  refinement's own subject to no value, and a single such name discarded the whole
  predicate, so the call was silently unchecked. A promise is retired when any
  name it mentions is rebound between the parameter and the call, so a shadowed
  name never lends its fact to a new binding.
- **A local `let` carries a fact forward only for a simple `Int` value.**
  An integer literal, an `Int` variable, `+`/`-`/literal-`*` over those, or an
  `if` of them (see "A local `let`" above). `let u = [1, 2]` then `inner(u)`
  against a non-empty contract is skipped, as is any other non-`Int` binding;
  pass the value directly or restate the fact with `assert`.
- **Incomplete (by the definite-failure stance).** The checker catches values
  that are *definitely* wrong and stays silent otherwise. It will not prove
  every true property; quantified/measure facts in particular sometimes return
  "unknown" and are skipped. This never produces a false positive, but it does
  mean some real guarantees go unchecked.
- **Two higher-order shapes are checked; the rest are not.** A call made
  *through* a refined function-typed parameter is checked:
  `fn ap(f : ({Int | _ >= 0}) -> Int) : Int do f(-3) end` is now rejected,
  exactly like a direct call to a function with a parameter that has that same
  refinement. So is a call through a **local alias** of a named function:
  `let g = takepos  g(-3)` is rejected when `takepos`'s parameter is refined.
  A refinement on the *elements* of the parameter's domain is a demand too
  (since 2026-12-13): with `g : (List({Int | _ < 5})) -> Int`, the call
  `g(ys)` is checked as a call to a named function with that parameter type
  is, so `ys : List({Int | _ < 60})` is a violation and an unrefined `ys` is a
  recorded skip. A demand that names a parameter of the enclosing function
  (`_ < n`) is a skip.
  Both are single-argument shapes only (a curried or tupled multi-argument
  callback type is out of scope, and fails typecheck on any call regardless).
  Checked since 2026-09-13, at the **pass site** (contravariant subtyping):
  passing a refined callable — a named function, a `let`-bound lambda, a
  block-level `fn`, or an inline lambda — where a function type is expected
  is allowed only if that type's *domain* implies the callable's own
  parameter refinement for every value. `apply(f : Int -> Int, x : Int)`
  called as `apply(take_n, -3)` is therefore rejected at the pass of
  `take_n`, with a witness (`-1`), because `Int` promises nothing and
  `true ⇒ _ >= 0` is refuted; it was the accept witness `t77` until then and
  is `reject/t77_refine_hof_pass_site_rejected.march` now. The remedy is
  unchanged: refine the higher-order function's *own* parameter type
  (`f : ({Int | _ >= 0}) -> Int`), which both discharges the pass and obliges
  the call inside. A domain spelled as a type variable (`List.map`'s) promises
  nothing either, so passing a refined function to a generic combinator is
  rejected the same way. A named callable of two or more parameters (a
  top-level or local `fn`, a `let`-bound lambda) is checked the same way
  since 2026-12-13, one parameter per domain of the expected `a -> b -> c`
  type: `List.fold_left(ys, 1, dec2)` with `dec2(a : {Int | _ > 100}, x : Int)`
  is rejected at the pass of `dec2`. At a domain spelled as a type
  variable `t`, the position may assume what every source of `t` gives: the
  agreed element refinement of the lists `t` comes from
  (`List.fold_left(pos, 1, g)` with `pos : List({Int | _ > 0})` meets
  `g(acc, x : {Int | _ > 0})`), or the function's own refinement there when
  every argument of type `t` meets it and the function's proved return keeps
  it (an induction: `List.fold_left(ys, 1, keep)` with `keep(a : {Int | _ >
  0}, x) : {Int | _ > 0}` is proved; with `0` as the initial value it is
  rejected). Any other way `t` reaches the combinator (a `List(t)` argument
  that is not an agreed element source, an `Option(t)`) assumes nothing.
  An inline lambda of two or more
  parameters is not checked here: an annotated accumulator parameter is an
  invariant (see "Folds: an accumulator invariant") and an annotated element
  parameter is inert.
  Still **not** checked:
  - inferring a higher-order function's own requirement from its body: the
    checker never looks inside `f` to derive what `f` needs, it only checks
    what the caller's own declared type or a resolvable alias already states;
  - dispatch through an `interface`/`impl`: which concrete implementation
    runs is not resolved by this pass, so no refinement travels through it.
- **Why general higher-order/polymorphic flow is out of reach by construction,
  the architectural limit.** `TRefine` (the internal type-carry for `{T |
  p}`) is intentionally **transparent to unification**: `repr` strips it to the
  base type, which is what keeps refinements invisible to `occurs`,
  generalization, instantiation, and the rest of the ~35 sites that canonicalise
  through `repr`; only 8 sites needed bespoke handling. But the same
  transparency means a refinement persists only where it is *not unified*,
  i.e. on a function's own declared parameters at a direct call. The moment a
  refined function's type is unified against a polymorphic slot (`apply(f, x)`
  with `apply(f, x) = f(x)`), unification strips the predicate before the
  callee's body sees it at all, so `apply(take_n, -3)` typechecks even though
  `take_n : {Int | _ >= 0} -> Int`. This is not a missing case to fill in; it
  is what transparent-`repr` `TRefine` means. The only known route past it is
  making refinements *participate* in unification as a subtyping relation
  (`{T | p} <: {T | q}` discharged as a real SMT obligation instead of
  stripped), a fundamentally larger change to the bidirectional core, since it
  also requires threading a path/assumption context through `infer_expr`/
  `check_expr` that does not exist today, and it flips the soundness contract
  from "report only definite failure" to "prove or reject," which reopens the
  false-positive risk the current design was built to avoid. That path
  (internally "Path 2: refinement subtyping in unification") was explored and
  explicitly **shelved** as a separate future project rather than pursued now:
  it is a multi-month, quarter-scale core-typechecker effort with real
  abandonment risk, while the shipped direct-call/path-sensitive checker
  already delivers most of the practical value (preconditions, bounds, path
  sensitivity, postconditions) at a fraction of the cost. If it is later
  revisited, the plan is to validate the subtyping judgment's soundness in
  March's Lean 4 mechanization track first, and to keep it independent of the
  `apply`-style `infer_app` precondition emission that was also considered and
  rejected (it would regress path sensitivity without adding higher-order
  checking).
- **Measures see structure, not elements.** Element values inside a data
  structure are opaque to a measure (`size`/`len`/`depth` never inspect them).
  Measures are single-argument, recursive over structure, and return `Int`/`Bool`.
- **An unproven postcondition does not reach callers.** If the checker can't
  prove a declared return refinement at the definition (an opaque body, a
  predicate it can't reflect, or a body that routes its value through a local
  `let` binding rather than returning it directly), the declaration is still
  accepted but callers learn no fact from it. Only proven postconditions are
  assumed at call sites.
- **Relational postconditions propagate, but only as far as the definition side
  got.** A return refinement mentioning a parameter (`{Int | _ == n + 1}`,
  `{Int | _ < len(xs)}`) *is* instantiated at call sites by substituting the
  call's arguments, but only if the definition **proved** it, so a relational
  contract the solver cannot discharge travels no further than a closed one
  would. Propagation is also skipped when an argument is missing, when the
  predicate mentions anything that is neither the binder nor a parameter, or
  when the callee takes a pattern parameter. See the propagation section above.
- **Structural induction (Tier 2): relating a measure across a recursive
  operation now works, within a narrow shape.** `size(insert(t, x)) == size(t)
  + 1` *is* provable automatically, and therefore propagates to call sites. Z3
  still does no induction; what the checker supplies is the **induction
  hypothesis**: at a self-recursive call with an argument that is a *proper component*
  of the matched parameter, the function's own postcondition is assumed about
  that call's result, and each `match` arm is then discharged separately against
  the measure's recursion equations.

  **What is proven:**
  - a single-clause, unguarded function with a body that is entirely a `match` on one
    parameter, with flat constructor-pattern arms;
  - a single-clause, unguarded function with a body that is entirely a **constructor
    application**: `fn push(t : Tree, x : Int) : {Tree | size(_) == size(t) + 1}
    do Node(t, x, Leaf) end`. No induction is needed here (there is no recursive
    call to hypothesise over), just one unfolding of the measure's recursion
    equation;
  - **any other single-clause, unguarded body**: a bare parameter, a `let`,
    an `if`, a call, a `match` on something other than a declared-ADT
    parameter. Each return position is checked on its own, with **no**
    induction hypothesis (a self-call there is an unknown value), under the
    path conditions that reach it. `fn f(xs : List(Int)) : {List(Int) |
    len(_) == len(xs)} do xs end` is proved, and the same contract with
    `+ 5` is reported. Until 2026-10-24 these bodies filed **no obligation at
    all**, so a false length contract on one passed in silence;
  - every shape **records its verdict in the obligation ledger** (one
    postcondition per function), so `--refine-report` distinguishes "attempted
    and proved" from "never looked at". A refutation is reported only when the
    interpreter reproduces it; an unproved contract is a recorded skip, an
    error under `cap verified` (since 2026-10-24; Tier 2 skips used to pass
    `cap verified` unreported). A return refinement Tier 2 does not model at
    all (several clauses, a guard, which desugar rewrites over fresh argument
    names, or a return type no measure describes) is also a recorded skip,
    never silence;
  - a return refinement over a **variant ADT** (`{Tree | …}`, `{List(Int) | …}`)
    with a predicate that mentions a **`@[measure]`**, or, over a `List`, the
    built-in **`len`** and **`elts`**, which follow the list's `Cons` cells
    inside the induction;
  - a body whose leading statements are **local `fn` definitions** followed by
    one of the shapes above;
  - a tail that **calls another function** whose return refinement is proved,
    including a local `fn` defined in the same body (`reverse`'s `go`): the
    call stands for a value satisfying that contract. A contract is only ever
    used once proved, so two functions cannot prove each other;
  - the function's own **parameter refinements** as hypotheses: every call is
    obliged to establish them, so `acc : {List(a) | member(prev, elts(_))}` is
    an invariant the body may use;
  - self-recursion into any recursive component (left or right, it is the
    pattern that determines it, not a position);
  - **relational** (`size(_) == size(t) + 1`) and **closed** (`size(_) >= 1`)
    predicates alike;
  - an accumulator parameter that *grows*: the induction is on the matched
    parameter only, so the hypothesis is universally quantified over the rest.

  - **mutual recursion** whose cycle is certified to terminate: a call to the
    *other* function of the cycle carries that function's hypothesis, in a
    constructor field or a list element alike (`Cons(node_insert(c, x), rest)`
    inside a child-list insert). The functions of a cycle are admitted together:
    all prove, or none does.

  **What is not proved (each is a recorded skip):**
  - **a recursive call inside a lambda, or behind a nested `match`.** Only the
    top-level `match`'s pattern equation is supplied, so an arm with a tail that sits
    under a second `match` cannot see the inner scrutinee's shape.
  - **non-structural recursion, unless its cycle is certified to terminate.** A
    recursive call on the whole parameter, on a reconstructed value, or on anything
    `structural_subvars` does not certify as a component gets **no** hypothesis,
    unless a termination metric certifies the call (see "The induction
    hypothesis" under Termination). This is a correctness requirement, not a
    completeness one: a proven postcondition is *added* to the assumption set
    that call-site checks prove `¬goal` against, and adding assumptions makes a
    violation easier to prove, so an unsound hypothesis would manufacture false
    positives on correct code, not just fail to help.
  - **anything needing a lemma.** A true property the hypothesis by itself cannot
    reach returns unknown and is skipped. Use an `assert` lemma there.

  Int-returning postconditions are unaffected: they still go down the Tier 0/1
  path, which this does not touch.

- **A measure with a value that is a *scalar constructor field* is INERT: it
  discharges no obligation in either direction.** Established by a feasibility gate on
  2026-08-05 while attempting a bounds contract for `Array.get`/`set`/`pop`.
  `Array` stores its own count, so `Array.length` is a single-arm field read:

  ```march
  @[measure]
  fn length(v : PVec(a)) : Int do
    match v do
    PVec(n, _, _, _) -> n
    end
  end
  ```

  This is accepted with no error and no warning from the soundness gate, is
  shape-OK for `build_measure_preamble`, and produces a **correct** axiom
  (`forall ((n Int) …) (= (length (PVec n …)) n)`). It still proves no goal. The
  cause is upstream of the axioms, in call-site reflection: `reflect_field`
  recurses into a constructor field only when its sort is a data type other
  than the opaque `Elem`, and mints a **fresh unconstrained constant** for
  everything else, on the (until now universally true) assumption that a scalar
  field is "irrelevant to a structural measure". So
  `length(PVec(3, 0, TrieEmpty, Cons(x, Nil)))` reaches z3 as
  `(length (PVec _e3 _e2 TrieEmpty (Cons _e1 Nil)))` (the literal `3` erased),
  and `1 < _e3` is neither valid nor unsatisfiable. Both directions are
  `solver-undecided`.

  Note what is **not** the cause, each disproved by a dedicated probe: a
  single-arm measure is fine (`Box(_, _) -> 3` proves), non-recursion is fine,
  a constructor with a scalar field the measure does *not* read is fine
  (`N3(k, rest) -> 1 + size3(rest)` proves), and the syntactic non-negativity
  classification is irrelevant. The sole discriminator is whether the measure's
  **value depends on an erased field**.

  A **warning** is emitted at the measure's definition, but only for a **bare
  field read** (`-> n`). A body that computes with the erased field (`-> n + 0`,
  `-> n * 2`) is equally inert and warns **not at all**. The predicate is
  intentionally narrow because the broader "mentions an erased field" version
  false-positived on `Zleaf(n) -> 0 * n`, with a value that does not actually depend
  on `n`; under-warning is the safe direction, but it means **silence is not
  evidence that a measure works**.

  Consequence (historical, resolved 2026-09-13/14): `Array.get`/`set`/`pop`
  could not be given a dischargeable bounds contract and stayed on
  `cap no_panic`'s syntactic ban list; they are contracted now (see the
  `List.nth` paragraph). Fixing this
  means reflecting a scalar field concretely when the actual argument is a
  literal (`term_fits_sort` already accepts a scalar term at an `SInt`/`SBool`
  field, so the ill-sorted-VC hazard that motivated the erasure does not apply
  to that case), keeping the fresh constant only for a non-literal scalar.
  Because that widens what **every** existing contract can prove, it needs a
  full stdlib + ecosystem sweep for new false positives, not a "still compiles"
  check. Tracked in `specs/todos/2026-08-05-measure-over-scalar-ctor-field.md`.

- **The stdlib HAMT (`Map`) is well beyond this.** `stdlib/map.march` stores
  `HEntry(k,v) = HEmpty | HLeaf(Int,k,v) | HBranch(Int, List(HEntry(k,v))) |
  HCollision(Int, List((k,v)))` and inserts via a hash-indexed descent. A local
  reduced model shows **three stacked obstacles**, in the order they bite:
  1. **The built-in `List`'s element sort is opaque.** The checker models
     `List` as `Nil | Cons(Elem, List)` with `Elem` an uninterpreted sort, so a
     count measure that must recurse *into* a list element (`lcount(Cons(h,t)) =
     hcount(h) + lcount(t)`, where `h : Elem` but `hcount : HEntry -> Int`) is
     ill-sorted and is dropped: neither measure gets axiomatised, and no step
     downstream can run. Substituting a *user-defined* child list for the
     built-in one, changing no other detail, makes the same postcondition prove and
     propagate. This obstacle precedes induction entirely.
  2. **The nested `match`.** With (1) worked around, `node_insert` still reaches
     its child by matching the child list, so the tail lives under a second
     `match` with a pattern equation that is not built (see above). Bounded and
     addressable.
  3. **The child is fetched by index, not bound by a pattern.** The real code
     does `let child = list_nth_safe(children, idx)`. `structural_subvars`
     certifies pattern binders only, so `child` is not smaller in structure by
     any test the checker has; and it would need a length/termination lemma
     the checker cannot currently state. On top of that the real `HEntry` is
     generic in `k`/`v`, `Map` wraps it in a `ptype`, and `node_insert` includes
     an `eq` callback and a `level` counter, none of which the measure
     infrastructure models.

  So: the answer to "does the structural test recognise a child fetched from a
  `List` by index?" is **no**; and obstacle (1) stops the measure from existing
  before that question is even reached.
- **`Bool` predicates use the operator forms, not a bare binder.**
  `{Bool | _ == true}`, `{Bool | _ != false}` and the connectives `&& || not`
  are checked; the bare-binder spelling `{Bool | not _}` is a **parse error**,
  so write `{Bool | _ == false}` instead.
- **A `Float` inside a record or constructor is only a value.** Reflected
  functions and lemmas carry it through; at a call site a record literal's
  float field is an unknown value, so the record's other fields are still
  checked but nothing is concluded about the float.
- **Float special values have their own words.** `is_nan`, `is_infinite` and
  `is_finite` (since 2026-11-15); see
  [NaN, infinities and finite values](#nan-infinities-and-finite-values-is_nan-is_infinite-is_finite).
- **An AXIOMATISED measure applied to the refined value itself is now
  enforced against the actual argument** (fixed 2026-07-29; this bullet
  previously documented the opposite as a limitation, and that limitation was a
  *bug*). The axiomatised resolver discarded the actual and reasoned about an
  unconstrained placeholder tree instead, so a `{Tree | size(_) > 0}` contract
  checked no case at all: `inner(Leaf)` was accepted and
  `inner(Node(Leaf, 5, Leaf))` was not proved: both simply skipped, and a skip
  exits 0 exactly as a proof does. Confirmed again 2026-07-29 in every direction:
  `inner(Leaf)` against `{Tree(Int) | size(_) > 0}` is **reported** (exit 1),
  `inner(Node(Leaf, 5, Leaf))` is **proved** (exit 0, `1 proved`), `big(Leaf)`
  against `{v : Tree(Int) | size(v) > 2}` is now **reported** rather than
  silent, and `{v : Tree(Int) | size(v) < 0}` is still caught for any argument
  from the non-negativity axiom by itself. So a constructor literal in this
  position has its measure computed from the recursion equations, exactly as a
  measure applied to a *different* parameter always did (`get(Node(Leaf, 5,
  Leaf), 3)` above), and exactly as the built-in list `len` does for `head([])`
  against `{List(a) | len(_) > 0}`. The same fix is what lets an ADT measure
  contract compose across a call boundary; see [A Parameter's Own Contract Is
  a Fact Inside Its Body](#a-parameters-own-contract-is-a-fact-inside-its-body).

  What truly stays out of reach is the shape with no value to reflect: where
  the argument is neither a constructor literal nor a variable the pass can
  name, the unconstrained placeholder is still the fallback and the obligation
  is skipped.
- **Performance: measures can be slow on a cold cache.** Quantified + datatype
  reasoning is far more expensive per query than plain arithmetic. Verdicts are
  content-addressed and cached (warm rebuilds are fast), and the cost is
  isolated to call sites that actually mention a measure, but a cold build of
  measure-heavy code pays for it. See the flag below. A *non-recursive*,
  Int-valued measure (every arm translates with no measure call) is emitted as
  a quantifier-free `define-fun` (an `ite` over constructor testers with
  `let`-bound selectors) instead of `declare-fun` + forall axioms
  (`measure_definition`, 2026-09-14). Under the quantified encoding z3 answered
  every *satisfiable* query over such a measure `unknown (incomplete
  quantifiers)` only at the 3 s per-query timeout then in force, so a single contracted
  `Array.get` in the stdlib cost ~1 min of cold checking per program; the
  definition decides the same query in ~30 ms in both directions. Recursive
  and set-valued measures keep the axioms.
- **A predicate can call a name the checker doesn't understand; it now tells
  you.** Predicate bodies aren't typechecked, so `{Int | totally_bogus_fn(_) >
  0}` used to compile clean and enforce no contract. The checker now warns when a
  predicate applies a function outside its known vocabulary: the comparison,
  arithmetic, and boolean operators (`==`, `!=`, `<`, `<=`, `>`, `>=`, `+`,
  `-`, `*`, `negate`, `not`, `&&`, `||`), the built-in `len`, every ADT's
  `is_<Ctor>` tester, and any function annotated `@[measure]`. This is a
  Warning, not an Error (the program still
  compiles), but it tells you the refinement it's attached to is not actually
  checked, so you can annotate the function `@[measure]` or switch to a
  supported predicate.

### Open gaps in element and abstract refinements

The October 2026 features stop at these edges. Each one is a recorded skip:
never a violation, and an error under `cap verified`. Each has an open item in
`specs/todos/`, except the two marked as design rulings.

- **Some `Map` functions, and `HashMap`'s and `Set`'s, carry no element
  fact.** `Map.empty()`, the list-of-pairs functions and `merge_with` are not
  sources; `HashMap` and `Set` functions other than the filters are not
  annotated. (Todo: Map element flow, the remainder.)
- **`OrderedMap.filter` carries no entry fact yet**, unlike `Map.filter` and
  `HashMap.filter`. (Todo: OrderedMap filter two-argument abstract.)
- **A list of pairs is not modelled.** A tuple element is not a container
  type, so a list of pairs has no element slots, and no relation over its
  parts. This is also why `Map.filter`'s entry fact is assumed rather than
  proved. (Todo: tuple elements, list of pairs, abstract.)
- **A curried callback with a concrete contract carries no fact.** Inside the
  function, calling it gives no fact. Nothing checks the callable passed for
  it. Only a chain whose result applies an abstract `p` is read; see
  [Two arguments](#two-arguments-a-relation-between-sibling-slots). (Todo:
  chain predicate contract pass site.)
- **A callback called in two steps gives no fact.** If a body takes the
  partial call into a `let` and then tests the result, it establishes nothing.
  So a combinator written that way does not prove its relational return.
  (Todo: abstract curried two-step call, no fact.)
- **A relation is lost through a generic function.** A function generic in `k`
  and `v` keeps each slot's fact. But it may pair one entry's key with another
  entry's value, as `shift` does, so its result is a recorded skip. To carry a
  relation through a combinator, give it a two-argument abstract refinement.
  (No todo: a ruling, recorded in the progress note for phase 1b of the
  multi-argument abstract refinements.)
- **A container named with a module qualifier is unknown when its bare
  name is ambiguous.** If two modules each declare `Bx`, a parameter typed
  `A.Bx({Int | _ > 0})` gives no element fact, and the call is a skip. A
  qualifier on a uniquely declared container, such as `Queue.Queue` or
  `Deque.Deque`, is read. (No todo: a ruling, recorded in the progress note
  for the `Deque.to_list` element fact.)

```march
Map.insert(Map.empty(), "b", 5, cmp)    -- into a positive-value demand: skip
List((k, v))                            -- a list of pairs: no slots
kk : ({x : Int | true}) -> ({y : Int | true}) -> {Bool | _ == (y > x)}   -- no fact
let g = keep(k)                         -- then `if g(v)`: no fact
need_up(shift(a))                       -- the relation is lost: skip
b : A.Bx({Int | _ > 0})                 -- two modules declare `Bx`: skip
```

---

## Conformance status

Refinement types are now a conformance-tested part of the language reference
(widening slice 12; `core-march-types.md` §2.14). The central fact §2.14
pins down: `{T | pred}` is completely transparent to `typecheck.ml`'s own
unification (a refined type has the identical typing derivation as its
base type); checking happens entirely in the separate `lib/refinecheck`
pass this page already describes, at exactly two sites, both mechanically
witnessed: a **precondition** at a direct call (accept/reject pair
`t75`/`t71`) and a **postcondition** on the function's own body
(`t76`/`t72`). The "direct calls only" limitation this page's own
Limitations section stated was, at the time, a passing corpus fact:
`accept/t77_refine_hof_bypass_limitation` proved a refined function called
*through* a higher-order parameter was NOT checked (since closed; see the
end of this section). `cap no_panic`'s division-safety
check is confirmed as a second, independent `Refine.discharge` consumer
(`t78`/`t73`). Golden `g46_refinement_erasure` witnesses the zero-runtime-
footprint property this transparency implies: a program with obligations that
are all proved at `--check` time runs byte-identically interpreted and
compiled, since neither backend inserts any runtime predicate check.

Two higher-order call shapes have since been closed (348 refinecheck tests as
of 2026-07-29: 16 covering Tier 2 structural induction, 9 covering `Bool` and
`Float` refinements, and 8 covering call-boundary contract composition):
a call through a refined function-typed *parameter*, and a call through a
*local alias* of a named refined function; both previously fell through
`resolve_call`'s named-callee-only resolution and were silently skipped.
The remaining boundary, `apply(take_n, -3)` through an unrefined
`f : Int -> Int`, held as `accept/t77_refine_hof_bypass_limitation.march`
until 2026-09-13, when contravariant subtyping at the pass site closed it
(`specs/progress/2026-09-13-hof-pass-site-contravariance-closes-t77.md`);
the same program is now `reject/t77_refine_hof_pass_site_rejected.march`,
rejected at the pass of `take_n` rather than at the indirect call.

The typing corpus now stands at **229 programs (114 accept, 115 reject)**, with
each refinement feature bracketed from BOTH sides. That pairing is intentional
and essential: an accept-only witness cannot distinguish a working contract
from one that silently checks no case, which is exactly how the `_` and
named-binder spellings of a measure over the refined value shipped unenforced
until 2026-07-27 (`accept/t115`–`t117`, `reject/t114`–`t116`; `reject/t116`
additionally pins that a contract declared in a *stdlib* signature reaches a
user call site at all). The `List.length` → `len` alias added 2026-07-28 is
bracketed the same way (`accept/t118`, `reject/t117`): the accept file exits 0
whether the guard is read or the obligation is simply skipped, so only the
reject file shows the alias is doing the real work. Call-boundary **composition**
(2026-07-29) is bracketed the same way and for the same reason
(`accept/t128`, `reject/t129`): the accept file exits 0 whether the inner call
composed or was silently skipped, so only the reject file (where a
intentionally weaker caller contract must NOT launder the stronger callee
requirement, while a real violation on the same shape is still caught) shows
that composition fires exactly where it should and in no other place. Two witnesses
pin soundness rather than a feature:
`accept/t110` (an unproven postcondition must not propagate) and `accept/t113`
(a NaN-only `Float` predicate must stay satisfiable; it fails the moment
anyone re-encodes floats as reals).

On the operational side, golden `g46_refinement_erasure` is the only refinement
program in the 46-program golden corpus, and it exercises `{Int | _ >= 0}`
only. Erasure was separately confirmed again 2026-07-27 for every later form (ADT
tags, `Bool`, `Float`, `String` `len`, non-empty `List`, and the stdlib
`List.head`/`Option.unwrap` contracts) by diffing interpreted against compiled
output on one program using all of them: an exact byte match, exit 0 both. The
golden corpus itself remains 46/46 MATCH.

---

## Errors you'll see

The [Error Messages tour]({{ site.baseurl }}/docs/error-messages/) shows what the refinement checker prints when it cannot prove a property, each with a program you can edit and re-check in the browser:

- [An index that can be out of range]({{ site.baseurl }}/docs/error-messages/#index-out-of-range)
- [A call that fails whenever its branch runs, with the counterexample the solver found]({{ site.baseurl }}/docs/error-messages/#counterexample)
- [A return value that does not meet its refined return type]({{ site.baseurl }}/docs/error-messages/#return-refinement)
- [A recursion the checker cannot prove terminates]({{ site.baseurl }}/docs/error-messages/#termination)
- [A division that may be by zero in a `cap no_panic` module]({{ site.baseurl }}/docs/error-messages/#division-no-panic)

---

## See also

- [Type System](type-system.md): the types refinements attach to
- [Linear Types](linear-types.md): the other compile-time safety layer
- [Pattern Matching](pattern-matching.md): `match` guards feed path sensitivity
- [Lemmas]({{ site.baseurl }}/docs/lemmas/): proving what one unfolding cannot, with `@[lemma]`
- [Capabilities]({{ site.baseurl }}/docs/capabilities/): `cap no_panic` and `cap verified` beside the other behavioral caps
- [Safety by Construction](safety-by-construction.md): refinements as one of three layers
