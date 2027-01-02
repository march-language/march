---
layout: docs
title: Lemmas
nav_order: 5.55
permalink: /docs/lemmas/
---

> Part of the March Language Reference; see [specs/lang/index.md](index.md).

# Lemmas

A **lemma** is a function that proves something. You mark it `@[lemma]`, state a theorem in
its result type, `{Unit | P}`, and write the proof as ordinary March code: a `match` or an
`if` to split cases, a recursive call for induction, calls of other lemmas, and `assert` for
an intermediate step. The compiler checks the proof with the z3 solver on every build. Once
a lemma is proved, its theorem is a fact after every call of it, and the
[refinement checker]({{ site.baseurl }}/docs/refinement-types/) can use that fact to prove
your contracts.

A lemma never runs. The compiler removes every lemma, and every call to one, before the
program is built, interpreted or loaded in the REPL. A program behaves exactly as it would
with its lemmas deleted, so a lemma costs nothing at run time.

Lemmas are also useful outside refinements. `forge test` tests the lemmas it can't prove,
and re-runs the proved ones to catch a compiler bug. `forge doc` lists them as laws of the
functions they mention, `forge search --law` finds them, and the editor offers rewrites they
justify. A lemma in a `cap verified` module is a law the build enforces: a change that
breaks it fails the build.

This page shows how to write lemmas, how to use them, and what they don't do yet. The
[Refinement Types]({{ site.baseurl }}/docs/refinement-types/#lemmas-proving-what-one-unfolding-cannot)
chapter has the reference summary.

## On this page

**Start here**

- [Which tool do I need?](#which-tool-do-i-need)
- [How it fits with the rest of March](#how-it-fits-with-the-rest-of-march)
- [Why lemmas: one unfolding is not induction](#why-lemmas-one-unfolding-is-not-induction)
- [Your first lemma](#your-first-lemma)

**Writing lemmas**

- [The five rules](#the-five-rules)
- [Induction: a recursive call](#induction-a-recursive-call)
- [Steps: `assert` inside a lemma](#steps-assert-inside-a-lemma)
- [Decided steps and fuel](#decided-steps-and-fuel)
- [Proof hints: `assert … by`, `calc`, `reveal`, `with fuel`](#proof-hints-assert--by-calc-reveal-with-fuel)
- [Ghost code: proof-only parameters, bindings and functions](#ghost-code-proof-only-parameters-bindings-and-functions)
- [When a lemma does not prove](#when-a-lemma-does-not-prove)
- [When a lemma is false](#when-a-lemma-is-false)

**Using lemmas**

- [A call gives the caller a fact](#a-call-gives-the-caller-a-fact)
- [Hypotheses: refined parameters](#hypotheses-refined-parameters)
- [A fact stays in its branch](#a-fact-stays-in-its-branch)
- [Arguments must be pure](#arguments-must-be-pure)
- [Lemmas over functions](#lemmas-over-functions)
- [`cap verified`: proofs required](#cap-verified-proofs-required)
- [Lemmas from the standard library](#lemmas-from-the-standard-library)
- [Which lemma to call: `--refine-infer`](#which-lemma-to-call---refine-infer)

**Lemmas beyond refinements**

- [Tested by `forge test`](#tested-by-forge-test)
- [Catching a miscompile](#catching-a-miscompile)
- [Laws in `forge doc`](#laws-in-forge-doc)
- [Finding laws: `forge search --law`](#finding-laws-forge-search---law)
- [Rewrites in the editor](#rewrites-in-the-editor)
- [Interface laws](#interface-laws)
- [Which functions have laws: `--law-coverage`](#which-functions-have-laws---law-coverage)
- [Lemmas as a spec for code someone else writes](#lemmas-as-a-spec-for-code-someone-else-writes)

**Limits**

- [What lemmas don't do (yet)](#what-lemmas-dont-do-yet)
- [See also](#see-also)

## Which tool do I need?

| You want | Write |
|---|---|
| The checker to know a fact it can't work out by itself | A `@[lemma]` that proves it, called before the place that needs it |
| A proof by induction over a list or tree | A lemma that matches on the value and calls itself on the smaller part |
| To spell out one step of a longer proof | `assert step` inside the lemma |
| The checker to follow a function's calls further | `@[reflect(fuel: N)]` on that function (default 2, at most 8), or `with fuel(f, N) do … end` for one proof |
| A step proved with helper facts that should not leak | `assert P by do … end` |
| A chain of equalities or inequalities, each step checked | `calc do … end` |
| An `@[opaque]` function's definition, for one proof | `reveal f` |
| A value only the proof needs (a bound, an abstraction, a history) | A `ghost` parameter, `ghost let` or `ghost fn`: checked, then erased |
| A theorem that only holds for some inputs | Refined parameters on the lemma: `n : {Int \| _ >= 0}` |
| Every lemma in a module to be proved, or the build fails | `cap verified` in that module |
| To know whether a law you can't prove yet is even true | Leave it unproved; `forge test` tests it on generated inputs |
| To find the laws about a function | `forge search --law NAME`, or the "Laws" list on its `forge doc` page |

## How it fits with the rest of March

| Concept | Where lemmas meet it | Chapter |
|---|---|---|
| **Refinement types** | A lemma's theorem is a refinement on `Unit`. A proved lemma gives the checker a fact it can use to prove other contracts. | [Refinement Types]({{ site.baseurl }}/docs/refinement-types/) |
| **Reflection** | A theorem can call your own functions because the checker reflects them: pure, total, terminating functions become definitions the solver can unfold. | [Reflection]({{ site.baseurl }}/docs/refinement-types/#reflection-your-functions-in-predicates) |
| **Termination** | A recursive lemma is an induction only if its recursion terminates. The checker uses the same termination check as `--termination-report`, and searches for an `Int` metric itself when the recursion is not structural; write `@[decreases(e)]` when it finds none. | [Termination]({{ site.baseurl }}/docs/refinement-types/#termination---termination-report) |
| **Pattern matching** | A `match` in a lemma splits the proof into cases; each arm proves the theorem for its shape. | [Pattern Matching]({{ site.baseurl }}/docs/pattern-matching/) |
| **Capabilities** | `cap verified` turns an unproved lemma, or a lemma call whose hypothesis is not proved, into an error. | [Capabilities]({{ site.baseurl }}/docs/capabilities/) |
| **Testing** | `forge test` runs each lemma's theorem on generated inputs, as a property test or as a check of the compiler. | [Tooling](https://github.com/march-language/march/blob/main/docs/tooling.md) |

---

## Why lemmas: one unfolding is not induction

The refinement checker can use your own functions in a contract. When it meets a call such
as `cat(xs, ys)`, it **unfolds** it: it replaces the call with the function's body, as far
as the facts it has can decide which arm runs. Here is list concatenation, and a function
that demands its second argument equal its first:

```march
mod Main do
  fn cat(xs : List(Int), ys : List(Int)) : List(Int) do
    match xs do
      Nil -> ys
      Cons(h, t) -> Cons(h, cat(t, ys))
    end
  end

  fn need_eq(a : List(Int), _b : {List(Int) | _ == a}) : Int do 0 end

  fn left(ys : List(Int)) : Int do
    need_eq(ys, cat(Nil, ys))          -- proved: one unfolding of cat
  end

  fn right(xs : List(Int)) : Int do
    need_eq(xs, cat(xs, Nil))          -- not proved
  end

  fn main() : Int do 0 end
end
```

`cat(Nil, ys) == ys` takes one unfolding: the first argument is `Nil`, so the first arm
runs. `cat(xs, Nil) == xs` is just as true, for every list, but the checker can't see it.
With `xs` unknown it doesn't know which arm runs. Even if it took the `Cons` arm, it would
be left with `cat(t, Nil) == t`, the same question one element shorter. No number of
unfoldings settles it. The checker says so in a hint:

```
precondition `_ == a` on `need_eq` was NOT verified here. [refinement_unverified]
the proof may need more unfolding of `cat`; add a lemma call or `assert`, or raise `@[reflect(fuel: N)]`
```

A question that comes back one element smaller is a proof by **induction**. It holds for
`Nil`; and if it holds for `t`, it holds for `Cons(h, t)`. The checker doesn't do induction
by itself. A lemma is how you give it one.

## Your first lemma

```march
mod Main do
  fn cat(xs : List(Int), ys : List(Int)) : List(Int) do
    match xs do
      Nil -> ys
      Cons(h, t) -> Cons(h, cat(t, ys))
    end
  end

  @[lemma]
  fn cat_nil(xs : List(Int)) : {Unit | cat(xs, Nil) == xs} do
    match xs do
      Nil -> ()
      Cons(_, t) -> cat_nil(t)
    end
  end

  fn need_eq(a : List(Int), _b : {List(Int) | _ == a}) : Int do 0 end

  fn right(xs : List(Int)) : Int do
    cat_nil(xs)
    need_eq(xs, cat(xs, Nil))          -- proved: the lemma's theorem holds here
  end

  fn main() : Int do 0 end
end
```

Read `cat_nil` as a proof:

- **The theorem** is in the result type: `cat(xs, Nil) == xs`, for every `xs`. The value
  is `()`; what matters is the predicate.
- **The `Nil` arm** is the base case. Here `cat(Nil, Nil)` unfolds to `Nil`, so the theorem
  holds and the arm returns `()`.
- **The `Cons` arm** is the step. The call `cat_nil(t)` gives the fact
  `cat(t, Nil) == t`. That is the induction hypothesis. Unfolding `cat(Cons(h, t), Nil)`
  once gives `Cons(h, cat(t, Nil))`, which the hypothesis turns into `Cons(h, t)`.

The checker proves the theorem at every place the body returns. When it does, the lemma is
**admitted**, and every call of `cat_nil` adds `cat(xs, Nil) == xs` for the arguments of
that call. In `right`, that is the fact `need_eq` needed.

---

## The five rules

A lemma never runs, so nothing at run time can catch a false one. The rules below make sure
a body that the checker accepts really is a proof. A lemma that breaks one is the error
[`invalid_lemma`]({{ site.baseurl }}/docs/errors/invalid_lemma/), which names the rule.

- **L1. The result type is `{Unit | P}`.** `P` is the theorem. It talks about the
  parameters, not about the unit value `_`.
- **L2. The body is total and pure.** No effects (`println`, `send`, `spawn`). No way to
  fail: no `panic`, `todo`, typed hole, a division the checker can't prove safe, or a
  `match` that might not match. No lambdas. The body never binds a parameter's name again,
  with a `let` or a pattern, because the theorem is about the parameters as they were
  passed in. `assert` is allowed, as a proof step. A function that can panic (`List.head`,
  `List.nth`) may be named in an `assert`'s predicate and in the theorem; calling it
  anywhere else in the body is refused ("calls head, which can panic, outside an
  `assert`"). See
  [Functions that can panic]({{ site.baseurl }}/docs/refinement-types/#functions-that-can-panic).
- **L3. It calls only what the logic knows:** reflected functions, other lemmas,
  constructors, and the builtins the solver understands (arithmetic and comparisons on `Int`
  and `Float`, `&&`, `||`, `not`).
- **L4. Recursion must terminate.** A recursive call is an induction hypothesis, and that is
  only sound when the recursion is on something smaller, so the checker must be able to
  prove that the recursion ends.
- **L5. It is only ever called.** A lemma can't be passed as a value, and can't also carry
  `@[opaque]`, `@[measure]`, `@[diverges]`, `@[trusted]` or `@[assume]`.

Each rule closes one way to "prove" something false. A `panic` path proves anything on that
path. An effect would silently vanish when the call is removed. A function the logic can't
see has no definition to reason with. An induction over a recursion that doesn't end is
circular. A lemma used as a value would have to exist at run time.

## Induction: a recursive call

Recursion in a lemma is induction. Match on the value, prove the small cases directly, and
in the others call the lemma on the smaller parts. Each recursive call adds the theorem for
those parts, which is the induction hypothesis.

Associativity of `cat` is induction on the first list. The other two arguments pass through
unchanged:

```march
mod Main do
  fn cat(xs : List(Int), ys : List(Int)) : List(Int) do
    match xs do
      Nil -> ys
      Cons(h, t) -> Cons(h, cat(t, ys))
    end
  end

  @[lemma]
  fn cat_assoc(xs : List(Int), ys : List(Int), zs : List(Int)) : {Unit | cat(cat(xs, ys), zs) == cat(xs, cat(ys, zs))} do
    match xs do
      Nil -> ()
      Cons(_, t) -> cat_assoc(t, ys, zs)
    end
  end

  fn main() : Int do 0 end
end
```

The checker accepts the recursive call as a hypothesis only when two things hold:

- the recursion terminates. Here it is structural: `t` is part of the matched `xs`. A lemma
  that recurses on something else needs a termination metric, as any function does. For a
  recursion over an `Int` (`lemma(n - 1)` under `n > 0`) the checker finds the metric itself
  (see [Termination]({{ site.baseurl }}/docs/refinement-types/#termination---termination-report));
- the call meets the lemma's own hypotheses, if its parameters are refined
  ([below](#hypotheses-refined-parameters)).

A lemma can also call other lemmas. Their theorems become facts for the rest of the arm.
That is how a long proof is split into small ones, as in the next section.

## Steps: `assert` inside a lemma

Outside a lemma, `assert` is checked at run time, and the checker assumes it afterwards.
Inside a lemma nothing runs, so `assert` means something else: it is **a step of the proof**.
The checker proves the asserted fact from what it knows at that point, and then uses it for
the rest of the proof.

An `assert` the checker can't prove is reported, and the proof goes on **without** it. It is
never assumed. So `assert false` proves nothing, and a wrong step can cost you the proof but
can never make a false theorem pass.

Here is `rev(rev(xs)) == xs`. It needs two helper lemmas, and five `assert` steps when the
checker is only allowed one unfolding per call (`@[reflect(fuel: 1)]` on `cat` and `rev`;
fuel is the next section):

```march
mod Main do
  @[reflect(fuel: 1)]
  fn cat(xs : List(Int), ys : List(Int)) : List(Int) do
    match xs do
      Nil -> ys
      Cons(h, t) -> Cons(h, cat(t, ys))
    end
  end

  @[reflect(fuel: 1)]
  fn rev(xs : List(Int)) : List(Int) do
    match xs do
      Nil -> Nil
      Cons(h, t) -> cat(rev(t), Cons(h, Nil))
    end
  end

  @[lemma]
  fn cat_nil(xs : List(Int)) : {Unit | cat(xs, Nil) == xs} do
    match xs do
      Nil -> ()
      Cons(_, t) -> cat_nil(t)
    end
  end

  @[lemma]
  fn cat_assoc(xs : List(Int), ys : List(Int), zs : List(Int)) : {Unit | cat(cat(xs, ys), zs) == cat(xs, cat(ys, zs))} do
    match xs do
      Nil -> ()
      Cons(_, t) -> cat_assoc(t, ys, zs)
    end
  end

  @[lemma]
  fn rev_cat(xs : List(Int), ys : List(Int)) : {Unit | rev(cat(xs, ys)) == cat(rev(ys), rev(xs))} do
    match xs do
      Nil ->
        cat_nil(rev(ys))
      Cons(h, t) ->
        rev_cat(t, ys)
        cat_assoc(rev(ys), rev(t), Cons(h, Nil))
    end
  end

  @[lemma]
  fn rev_rev(xs : List(Int)) : {Unit | rev(rev(xs)) == xs} do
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

  fn main() : Int do 0 end
end
```

Each `assert` is one unfolding, and each uses the ones before it. Without them, at fuel 1,
`rev_rev` is `lemma_unproved`. Remove the two `@[reflect(fuel: 1)]` lines and the checker
takes these steps itself, so the asserts become optional: keep them if they make the proof
easier to read.

## Decided steps and fuel

The checker unfolds every call in a query once. When an unfolding produces another call, the
checker unfolds that one too, but only if it can already tell which arm runs, from the facts
it has: a known constructor, an earlier step's value, or plain arithmetic. That is a
**decided step**. A step it can't decide is left alone, so the checker never guesses.

How many rounds of decided steps it takes is the function's **fuel**. The default is 2.
`@[reflect(fuel: N)]` sets it for one function, from 1 to 8:

```march
mod Main do
  @[reflect(fuel: 5)]
  fn cat(xs : List(Int), ys : List(Int)) : List(Int) do
    match xs do
      Nil -> ys
      Cons(h, t) -> Cons(h, cat(t, ys))
    end
  end

  fn need_eq(a : List(Int), _b : {List(Int) | _ == a}) : Int do 0 end

  fn four() : Int do
    need_eq(Cons(1, Cons(2, Cons(3, Cons(4, Nil)))), cat(Cons(1, Cons(2, Cons(3, Cons(4, Nil)))), Nil))
  end

  fn main() : Int do 0 end
end
```

At the default fuel this check is skipped with the reason `reflect-fuel`: walking a
four-element list takes more steps than that. At fuel 5 it is proved. Fuel never helps with
an unknown list, though: `cat(xs, Nil)` has no decided steps at all, and that is what lemmas
are for.

`@[reflect]` on its own does not switch reflection on (that is automatic). It asserts that
the function **is** reflected, so a later edit that adds a `println` is an error,
[`invalid_reflect`]({{ site.baseurl }}/docs/errors/invalid_reflect/), instead of a quiet loss of
every proof that used the function. Fuel outside 1 to 8 is the same error. Use `@[opaque]`
to keep a function out of the logic.

## Proof hints: `assert … by`, `calc`, `reveal`, `with fuel`

Four statements help a proof along without changing what the program does. All four are
checked by the compiler and then erased: none of them runs (a `with fuel` body is ordinary
code and does run). They work in any function, not only in lemmas.

**`assert P by hint`** proves `P` using the hint's facts, then gives the code after it `P`, and
only `P`. The hint is one lemma call, or a `do … end` block of lemma calls, `let`s and
asserts:

```march
mod Main do
  fn need_eq(a : Int, _b : {Int | _ == a}) : Int do 0 end

  fn total(xs : List(Int), ys : List(Int)) : Int do
    assert List.sum_int(List.append(xs, ys)) == List.sum_int(xs) + List.sum_int(ys) by do
      List.sum_int_append(xs, ys)
    end
    need_eq(List.sum_int(xs) + List.sum_int(ys), List.sum_int(List.append(xs, ys)))
  end

  fn main() : Int do 0 end
end
```

A plain lemma call does the same job, but its fact then stays for the rest of the block, in
every later query. That makes later checks slower, and a later proof can end up resting on a
fact you did not mean it to use. With `assert … by` the helper facts stay inside the hint.
Unlike a plain `assert`, which is checked when the program runs, `assert … by` is checked by
the compiler only: a `P` it cannot prove is reported (`unverified`, or an error under
`cap verified`) and is not assumed afterwards. Every assertion and helper precondition
inside the hint must also be proved, even if the final goal is independently true.

Hints follow the same purity and termination restrictions as lemmas: effectful,
panicking, divergent, and unreflectable calls are rejected. This validation also runs
when reflection is disabled. Hint bindings have their own lexical scope. A binding
that shadows a free name used in `P` is rejected. A final
`if` or `match` in the hint must establish `P` at every branch exit.

For an outermost bounded `forall`, the binder is available in the hints as
an arbitrary value. The proof may use the domain bounds or membership and
must establish the body for that value. The enclosing scope gets the
universal fact after the block. See [bounded quantifiers](refinement-types.md#bounded-quantifiers).

**`calc`** writes a proof as a chain. Each step compares the previous term with the next
(`==`, `<`, `<=`, `>`, `>=`) and may have its own hint; each step is proved on its own, so a
step that does not follow is reported by its number (`calc step 2`). Every proved step is a
fact afterwards, so a chain of `==` and `<=` gives the caller the first term `<=` the last.

```march
mod Main do
  fn need_eq(a : Int, _b : {Int | _ == a}) : Int do 0 end

  fn swapped(xs : List(Int), ys : List(Int)) : Int do
    calc do
      List.sum_int(List.append(xs, ys))
      == List.sum_int(xs) + List.sum_int(ys) by List.sum_int_append(xs, ys)
      == List.sum_int(ys) + List.sum_int(xs)
    end
    need_eq(List.sum_int(ys) + List.sum_int(xs), List.sum_int(List.append(xs, ys)))
  end

  fn main() : Int do 0 end
end
```

Steps are written on their own lines starting with the operator; the terms between them are
ordinary expressions (a comparison inside a term needs parentheses).

**`reveal f`** lets the rest of its block use the definition of an `@[opaque]` function, as if
it were reflected. Outside that block `f` stays opaque, so the cost of unfolding it is paid
only where a proof needs it. It applies to a function that `@[opaque]` is the only reason for
keeping out of the logic, and that does not call itself: a recursive `@[opaque]` function
stays opaque.

**`with fuel(f, N) do … end`** runs its body with `f`'s fuel set to `N` (1 to 8; a value outside
that range is taken as the nearest bound) for the checks inside. When a lemma ends with a
fuel block, the checker proves its theorem at each exit from the block, using the fuel
and proved facts in scope at that exit. Statements after a fuel block use the surrounding
proof scope. A `reflect-fuel` skip says which function ran out. A `reflect-budget` skip
means the query held more calls than the checker unfolds (32); `MARCH_REFLECT_DEBUG=budget`
prints, for each such query, how many unfoldings each function took, which shows what to move
into a helper lemma.

## Ghost code: proof-only parameters, bindings and functions

Some contracts talk about a value the program never computes: the bounds every key of a search
tree lies between, the set a structure represents, the input a loop started from. **Ghost code**
carries such a value for the proof and is removed before the program runs, as lemmas are.
There are three forms:

```march
ghost fn bst(t : Tree, lo : Int, hi : Int) : Bool do … end        -- a proof-only function
fn contains(ghost lo : Int, ghost hi : Int, t : {Tree | bst(_, lo, hi)}, x : Int) : Bool do … end
ghost let top = hi                                                 -- a proof-only binding
```

- A **`ghost fn`** (or `ghost pfn`) is never compiled. The refinement checker reflects it, so it
  must be pure, total and terminating ([`invalid_reflect`]({{ site.baseurl }}/docs/errors/invalid_reflect/)
  otherwise), and it may take `@[reflect(fuel: N)]`.
- A **ghost parameter** (`ghost s : T`) is an ordinary parameter to the checker: other
  parameters' refinements and the result's may mention it, and a caller passes an argument for
  it. The compiled function has no such parameter, and its callers pass nothing.
- A **`ghost let`** names a proof-only value inside a body.

`ghost` is a keyword only in these three places. `let ghost = 1`, `fn ghost()` and `ghost(x)`
still use it as a name.

### The rule: ghost values never reach the running program

A ghost value may appear only where nothing runs: in refinements, in another ghost binding, as
a ghost argument, as a lemma argument, in a proof hint (`assert … by`, `calc`) and in a ghost
function's body. Anywhere else is
[`ghost_in_runtime`]({{ site.baseurl }}/docs/errors/ghost_in_runtime/): a runtime branch, a
return value, a pattern match, a closure, an argument to a runtime parameter. So no behaviour
of the program can depend on ghost code, and deleting it changes nothing that runs. Ghost code
also may not use a `linear` or `affine` value, since removing that use would change which part
of the program consumes it.

Erasure is the same kind of pass as lemma erasure: it runs after the refinement checker, reads
only the syntax, and gives the same program with or without a solver. To remove the right
arguments without the typechecker it resolves calls conservatively. A bare call `f(…)` is
ghost when it is written in the file that declares ghost `f` and no local of that name shadows
it. So a ghost function's name must not also be a function, value or import visible there, nor
a global or builtin (`map`, for one). Another file's names do not count when the ghost
function sits directly in a module that is its whole file, as a stdlib module is: your own
`fn count` never clashes with a ghost `count` inside a module you load. The same holds for a
ghost function in a module nested in that one (`CRDT.ORSet.kept`), as long as the file names
it bare only inside a module that declares it, or inside one nested in such a module. A qualified call `M.f(…)` is ghost when the program's
module `M` declares ghost `f`, so `List.member(…)` is never confused with a user's ghost
`member`. A name that breaks this is
[`ghost_misuse`]({{ site.baseurl }}/docs/errors/ghost_misuse/).

### Example: a search tree's order

On the tree alone, "every key in the left subtree is smaller" needs a quantifier. With two
ghost bounds it is a recursive `Bool` function the checker unfolds, and the lookup below proves
that each recursive call searches an ordered subtree. The bounds exist only in the proof:

```march
mod Bst do
  type Tree = Leaf | Node(Tree, Int, Tree)

  @[reflect(fuel: 4)]
  ghost fn bst(t : Tree, lo : Int, hi : Int) : Bool do
    match t do
    Leaf -> true
    Node(l, v, r) -> lo < v && v < hi && bst(l, lo, v) && bst(r, v, hi)
    end
  end

  @[lemma]
  fn split(l : Tree, v : Int, r : Tree, lo : Int, hi : Int)
      : {Unit | !bst(Node(l, v, r), lo, hi) || (lo < v && v < hi && bst(l, lo, v) && bst(r, v, hi))} do
    ()
  end

  fn contains(ghost lo : Int, ghost hi : Int, t : {Tree | bst(_, lo, hi)}, x : Int) : Bool do
    match t do
    Leaf -> false
    Node(l, v, r) ->
      split(l, v, r, lo, hi)
      if x < v do contains(lo, v, l, x)              -- proved: bst(l, lo, v)
      else
        if x > v do contains(v, hi, r, x)            -- proved: bst(r, v, hi)
        else true end
      end
    end
  end

  fn main() : Int do
    if contains(0, 10, Node(Node(Leaf, 1, Leaf), 5, Leaf), 1) do 1 else 0 end   -- proved
  end
end
```

The compiled `contains` takes `t` and `x` only, and the program is the one you would get by
deleting `bst`, `split` and every ghost parameter and argument (the compiler's test suite checks
the IR is identical). The full example, with a membership function and a lemma that a key
outside the bounds is absent, is `test/refine/ghost/bst.march`.

### Not yet

- Ghost parameters go on a module-level `fn` with one clause of named parameters and no `when`
  guard, not on impl methods or local functions; a function with ghost parameters is called
  directly, never passed as a value.
- A `Bool` result contract stated with a ghost function (`contains`'s `_ == mem(t, x)`) is not
  proved yet, for the reason given in [What lemmas don't do (yet)](#what-lemmas-dont-do-yet):
  only an `Int` result contract uses the facts of its body.
- Ghost state for actors (a handler's message history) is planned after these rules settle.

## When a lemma does not prove

When the checker can't show the theorem at every place the body returns, the lemma is
**unproved**. Here is `cat_nil` with no proof at all, just `()`:

```march
mod Main do
  fn cat(xs : List(Int), ys : List(Int)) : List(Int) do
    match xs do
      Nil -> ys
      Cons(h, t) -> Cons(h, cat(t, ys))
    end
  end

  @[lemma]
  fn cat_nil(xs : List(Int)) : {Unit | cat(xs, Nil) == xs} do
    ()
  end

  fn main() : Int do 0 end
end
```

```
the lemma `cat_nil` is not proved: its theorem `cat(xs, Nil) == xs` was shown on 0 of the 1 paths through its body, so calls to it give no facts [lemma_unproved]
```

[`lemma_unproved`]({{ site.baseurl }}/docs/errors/lemma_unproved/) is a warning (an error under
`cap verified`). An unproved lemma gives its callers **nothing**: its theorem is never
assumed on its word. The message counts the paths, so "1 of 2 paths" tells you one arm
already works.

To fix it, look at the arm that fails and ask what the checker is missing there:

- **A case split.** If the theorem depends on the shape of a value, `match` on it.
- **The induction hypothesis.** If the arm leaves the same question about a smaller value,
  call the lemma on that value.
- **Another fact.** If the arm needs a law about a helper, prove that law as its own lemma
  and call it.
- **A smaller step.** If a step is true but too big, state it as an `assert` just before it.
  The report (`march --check --refine-report-sites=all`) shows which asserts proved.
- **More fuel.** If the arm only needs more decided steps, raise the fuel of the function
  being unfolded.

## When a lemma is false

When the theorem is false, the checker says so and shows an input where it fails. It runs the
theorem on the solver's candidate and reports it only when the theorem really is false
there:

```march
mod Main do
  fn twice(n : Int) : Int do n + n end

  @[lemma]
  fn twice_grows(n : Int) : {Unit | twice(n) >= n} do
    ()
  end

  fn main() : Int do 0 end
end
```

```
the lemma `twice_grows` is false: its theorem `twice(n) >= n` does not hold at n = -1 [refinement_violated]
```

This is an error, `refinement_violated`, in any module. The fix is usually a hypothesis: the
theorem holds for `n >= 0`, which the next part shows how to say.

---

## A call gives the caller a fact

A lemma call on its own line (or `let _ = cat_nil(xs)`) adds the theorem, with the call's
arguments in place of the parameters, as a fact for the rest of that block. The call
`cat_nil(xs)` adds `cat(xs, Nil) == xs`; `cat_nil(ys)` would add `cat(ys, Nil) == ys`.

Put the call before the place that needs the fact. The fact is used by what follows: the
preconditions of later calls, the refined arguments passed to them, as in
[Your first lemma](#your-first-lemma), and the function's own refined `Int` result.

The call doesn't have to be a statement of its own. A call that always runs before the
place that needs the fact gives the fact there, wherever it sits:

| The call is | Its fact reaches |
|---|---|
| A statement, or `let _ = l(..)` | the rest of the block |
| A named `let u = l(..)`, or inside another `let`'s right-hand side | the rest of the block |
| A statement of a nested `do ... end` block | the rest of that block, and the rest of the outer one |
| An argument of an earlier call, or a tuple element | the statements after the one it is in |
| Part of an `if` condition | both branches, and the statements after the `if` |

A call that may not run gives nothing after it: one in an `if` or `match` branch (outside
that branch), in a lambda, or on the right of `&&` or `||`. A fact that names a variable
bound again after the call (`let l = Nil0`) is dropped, since it is about the old value.

## Hypotheses: refined parameters

A lemma's parameters can carry refinements. Those are the theorem's **hypotheses**: the proof
may assume them, and every call has to prove them.

```march
mod Main do
  fn twice(n : Int) : Int do n + n end

  @[lemma]
  fn twice_grows(n : {Int | _ >= 0}) : {Unit | twice(n) >= n} do
    ()
  end

  fn need_at_least(n : Int, m : {Int | _ >= n}) : Int do m end

  fn ok(k : Int) : Int do
    if k >= 0 do
      twice_grows(k)
      need_at_least(k, twice(k))      -- proved
    else
      0
    end
  end

  fn not_ok(k : Int) : Int do
    twice_grows(k)                    -- k may be negative: no fact
    0
  end

  fn main() : Int do ok(3) + not_ok(3) end
end
```

In `ok`, the `if` establishes `k >= 0`, so the call proves its hypothesis and adds
`twice(k) >= k`. In `not_ok` it can't:

```
this call of the lemma `twice_grows` gives no facts: its precondition is not proved here, and a lemma is never run, so there is no check to fall back on [lemma_unproved_call]
```

An ordinary call with an unproved precondition might still be fine at run time. A lemma call
never runs, so the checker's only safe choice is to give nothing.
[`lemma_unproved_call`]({{ site.baseurl }}/docs/errors/lemma_unproved_call/) is a warning, and an
error under `cap verified`.

A hypothesis can call your own functions, and an inductive proof can rely on it. Here
`okz(g)` says every message in `g` carries 0, and the lemma uses it twice: to prove the
recursive call's hypothesis `okz(k)`, and in the step itself (the message's own `s` is 0):

```march
mod Main do
  type G = GEnd | GMsg(Int, G)

  fn okz(g : G) : Bool do
    match g do
      GEnd -> true
      GMsg(s, k) -> s == 0 && okz(k)
    end
  end

  fn cnt(g : G) : Int do
    match g do
      GEnd -> 0
      GMsg(s, k) -> s + cnt(k)
    end
  end

  @[lemma]
  fn okz_cnt(g : {G | okz(_)}) : {Unit | cnt(g) == 0} do
    match g do
      GEnd -> ()
      GMsg(_, k) -> okz_cnt(k)
    end
  end

  fn main() : Int do 0 end
end
```

## A fact stays in its branch

A lemma's fact holds where the call is, and in what comes after it in the same block. It
does not leak into another branch:

```march
mod Main do
  fn cat(xs : List(Int), ys : List(Int)) : List(Int) do
    match xs do
      Nil -> ys
      Cons(h, t) -> Cons(h, cat(t, ys))
    end
  end

  @[lemma]
  fn cat_nil(xs : List(Int)) : {Unit | cat(xs, Nil) == xs} do
    match xs do
      Nil -> ()
      Cons(_, t) -> cat_nil(t)
    end
  end

  fn need_eq(a : List(Int), _b : {List(Int) | _ == a}) : Int do 0 end

  fn branch(xs : List(Int), flag : Bool) : Int do
    if flag do
      cat_nil(xs)
      need_eq(xs, cat(xs, Nil))       -- proved
    else
      need_eq(xs, cat(xs, Nil))       -- not proved: the fact is in the other branch
    end
  end

  fn main() : Int do 0 end
end
```

If both branches need it, call the lemma before the `if`.

## Arguments must be pure

A lemma call is removed before the program runs, and its arguments are removed with it. So
each argument must be something whose removal changes nothing:

- a variable or a literal;
- a constructor or a tuple of such terms, such as `Cons(x, Nil)`;
- a call of a reflected function (pure, total, terminating), such as `rev(ys)`;
- a builtin the logic knows, such as `n + 1`.

Anything else, such as a call that prints, is the error
[`lemma_argument_impure`]({{ site.baseurl }}/docs/errors/lemma_argument_impure/): erasing it
would erase what it does. Bind the value to a name first, so the effect stays and only the
lemma call goes:

```march
mod Main do
  needs IO.Console

  fn cat(xs : List(Int), ys : List(Int)) : List(Int) do
    match xs do
      Nil -> ys
      Cons(h, t) -> Cons(h, cat(t, ys))
    end
  end

  @[lemma]
  fn cat_nil(xs : List(Int)) : {Unit | cat(xs, Nil) == xs} do
    match xs do
      Nil -> ()
      Cons(_, t) -> cat_nil(t)
    end
  end

  fn noisy_list() : List(Int) do
    println("building")
    Cons(1, Nil)
  end

  fn main() : Int needs IO.Console do
    let xs = noisy_list()             -- not cat_nil(noisy_list())
    cat_nil(xs)
    0
  end
end
```

## Lemmas over functions

A lemma can take a function. It then says something about **every** function of that type that
always returns and has no effect:

```march
fn insert_by(x : a, xs : List(a), cmp : a -> a -> Bool) : List(a) do
  match xs do
  Nil -> Cons(x, Nil)
  Cons(h, t) ->
    let f = cmp(x)
    if f(h) do Cons(x, xs) else Cons(h, insert_by(x, t, cmp)) end
  end
end

@[lemma]
fn insert_len(x : a, xs : List(a), cmp : a -> a -> Bool)
  : {Unit | len(insert_by(x, xs, cmp)) == len(xs) + 1} do
  match xs do
  Nil -> ()
  Cons(_, t) -> insert_len(x, t, cmp)
  end
end
```

The checker knows one thing about `cmp`: called with equal arguments, it gives equal results.
`cmp(x, y)` and `let f = cmp(x)` followed by `f(y)` mean the same.

**Assume something about the function.** "The result is sorted" is false for a comparator that
answers `false` both ways. Write what you need as a ghost function over the values in play, and
put it in the theorem's condition:

```march
-- cmp puts x and every element of xs in some order
ghost fn total_with(x : a, xs : List(a), cmp : a -> a -> Bool) : Bool do
  match xs do
  Nil -> true
  Cons(h, t) -> (cmp(x, h) || cmp(h, x)) && total_with(x, t, cmp)
  end
end

@[lemma]
fn insert_sorted(x : a, xs : List(a), cmp : a -> a -> Bool)
  : {Unit | if sorted_by(xs, cmp) && total_with(x, xs, cmp)
            do sorted_by(insert_by(x, xs, cmp), cmp) else true end} do …
```

**Which functions a theorem may pass it to.** A function that takes functions, when it follows
every other rule of [reflection]({{ site.baseurl }}/docs/refinement-types/#which-functions-are-reflected---reflect-report)
and only calls its function parameters or passes them on. A local `fn` that uses the enclosing
function's parameter counts too. `--reflect-report` lists such a function as `for any function`,
or as `specialised` when its calls with a lambda also have a definition.

**What it does not do:**

- **It says nothing about a running program's function values.** In a program, `f` may read a
  clock or stop the program, so two calls `g(x, f)` are not known to be equal, and calling the
  lemma does not change that.
- **In a program it can't be applied to one function yet.** There `insert_len(x, xs, my_cmp)`
  is accepted but gives no facts, and a lambda is an error. Inside a lemma a function's name
  works: see below.
- `@[symbolic]` lemmas can take functions as well, and accept lambdas. They check a fixed shape,
  such as a list of two elements, not every size.

### One function: write its name

Inside a lemma, a function's name can be written where a function is expected: in the theorem,
or as the argument of another lemma.

```march
fn lt(a : Int, b : Int) : Bool do a < b end
fn by_lt(a : Int) : Int -> Bool do fn b -> lt(a, b) end   -- the comparator programs pass

@[lemma]
fn insert_len_lt(x : Int, xs : List(Int))
  : {Unit | len(insert_by(x, xs, by_lt)) == len(xs) + 1} do
  insert_len(x, xs, by_lt)      -- the law for every function, applied to this one
end
```

The name stands for the function itself. Each full application of it in the proof is a call of
the function, and the checker unfolds that call as it unfolds any other (so
[fuel](#decided-steps-and-fuel) counts the same way). Nothing else is known about the name, so a
law about `by_lt` proves nothing about another function of the same type.

**Which names.** The rule is the one for calling: the function must be usable in a predicate
(it always returns, has no effect, cannot fail, is not `@[opaque]` and has no `@[assume]`
contract). Two shapes are read:

- a function with no function in its signature, such as `fn inc(n : Int) : Int`;
- a function that only curries another one: `fn by_lt(a) do fn b -> lt(a, b) end`. March has no
  partial application, so every comparator is written this way. The name `by_lt` then stands for
  `lt`: same arguments, same order, nothing computed in between.

The function the name stands for (`inc`, `lt`) must not be polymorphic, and a function named
directly needs its parameter and result types written.

Anything else is refused, and the lemma is reported `not proved` with the reason
(`` `noisy` is not reflected, so this refinement is not checked: it calls println ``):

- a wrapper that computes (`fn b -> lt(a, b + 1)`) or swaps the arguments (`fn b -> lt(b, a)`):
  write that as a named function and curry it;
- a lambda in the theorem, with or without a captured variable;
- a name that is not passed straight to a function: `let c = if flag do by_lt else by_gt end`.

**In a function's own body.** A function that passes such names on is itself usable in a
predicate:

```march
fn max_of(a : Int) : Int -> Int do fn b -> Math.max_int(a, b) end

fn merge(a : Map(String, Int), b : Map(String, Int)) : Map(String, Int) do
  Map.merge_with(a, b, max_of, Map.str_cmp)
end
```

`Map.merge_with` is defined for any function, and here it is given two that the checker
knows, so a theorem can mention `merge(a, b)` and the laws of `Map.merge_with` apply to it.
The rules for `merge` itself do not change: a lambda among the arguments, a name the rule
above refuses, or a function that names itself (which makes it recursive) keep it out, and
`--reflect-report` says which.

---

## `cap verified`: proofs required

By default an unproved lemma, and a lemma call whose hypothesis isn't proved, are warnings.
In a module that declares `cap verified`, both are errors:

```march
mod Main do
  cap verified

  fn cat(xs : List(Int), ys : List(Int)) : List(Int) do
    match xs do
      Nil -> ys
      Cons(h, t) -> Cons(h, cat(t, ys))
    end
  end

  @[lemma]
  fn cat_nil(xs : List(Int)) : {Unit | cat(xs, Nil) == xs} do
    match xs do
      Nil -> ()
      Cons(_, t) -> cat_nil(t)
    end
  end

  fn main() : Int do 0 end
end
```

This module builds. Replace the body of `cat_nil` with `()` and the build fails with
`lemma_unproved`.

## Lemmas from the standard library

The standard library proves lemmas about `List`: `List.append_nil`, `List.append_assoc`,
`List.len_append`, `List.reverse_reverse`, `List.reverse_append`, `List.len_reverse`,
`List.len_take`, `List.len_drop`, `List.take_drop`, `List.take_append`, `List.drop_append`,
`List.nth_opt_append`, `List.sum_int_append`, `List.sum_int_reverse`, `List.product_int_append`,
`List.product_int_reverse`, `List.is_empty_len`, `List.head_opt_nth_opt`, `List.head_opt_append`,
`List.drop_last_snoc` and `List.len_drop_last`, laws that compose `take` and `drop`
(`List.drop_drop`, `List.take_take`, `List.drop_take`, `List.take_cons`, `List.take_beyond`,
`List.drop_beyond`, `List.nth_opt_drop`, `List.nth_opt_take`, `List.nth_opt_reverse`) and laws
about `List.sort` (`List.len_sort`, `List.sort_sorted`, `List.sort_idempotent`,
`List.sort_reverse`, `List.sort_append_comm`, `List.sort_append_sort`, `List.sum_int_sort`);
about `Option` (`is_none_not_some`,
`zip_is_some`, `len_to_list`, `to_list_is_some`), `Result` (`is_err_not_ok`) and
`Math` (`min_int_comm`, `max_int_comm`, `min_plus_max`, `clamp_int_within`,
`clamp_int_idem`, and for Floats `min_float_comm`, `max_float_comm`, `clamp_float_within`,
`abs_idem`, `abs_nonneg`, `sqrt_neg_nan`); about `Tuple` (`swap_swap`, `first_swap`,
`second_swap`, `first_second_make`, `len_to_list`, `len_zip`), `Duration`
(`to_milliseconds_add`, `add_comm`, `add_assoc`, `subtract_add`, `unit_steps`,
`compare_antisym`, `compare_zero`), `Queue` (`size_to_list`, `size_push_back`,
`size_push_front`, `is_empty_size`, and its helpers `len_rev`, `list_len_len`,
`len_list_append`) and `Deque` (`size_push_front`, `size_push_back`, `is_empty_size`); and
about protocols in `Session.Theory` (`dual_dual`,
`project_dual`, `pairwise`, `projections_compose`, `progress`; see [What is proved about a protocol]({{ site.baseurl }}/docs/choreography/#what-is-proved-about-a-protocol)).
You call them like your own lemmas, so
you don't need to re-prove `reverse(reverse(xs)) == xs` in every project. The manifest
`stdlib/lemmas.verified` lists the ones that are proved; a listed lemma is admitted without
re-proving it on every build.

`Math.min_int`, `Math.max_int` and `Math.clamp_int` state their laws in their result types
instead, so you get them without a call: `min_int(a, b)` is at most `a` and `b` and is one of
them, and `clamp_int(x, low, high)` is within `[low, high]` when `low <= high`. The Float
versions do the same unless an argument is NaN: `min_float(a, b)` and `max_float(a, b)` are
bounded by both and equal to one of them, and `clamp_float(x, low, high)` is within
`[low, high]`.

`Map` proves its lookup laws from its own trie code, for any key type and any comparator:
`Map.get_after_insert` (the inserted key is found), `Map.get_after_insert_other` (every other
key keeps its answer), `Map.get_empty`, and `Map.insert_keeps_paths` with `Map.empty_paths`
(insert keeps the trie well formed along the path of every key). They are stated about
`Map.raw_get` and `Map.raw_insert`, the code `Map.get` and `Map.insert` run: those two carry
assumed contracts about their key sets, and a function with an assumed contract has no
definition in the logic. Each law says in its condition what it needs: the key is equal to
itself under the comparator, the path of the key's hash is well formed (`Map.path_valid`),
and for a second key with the same hash that no stored key is equal to both
(`Map.unbridged`).

`Map.well_formed(m, cmp)` is the invariant of a whole trie: every leaf and bucket is where the
hash of its keys puts it, every branch has one child per occupied slot, and no bucket holds
two keys that are equal under `cmp`. `Map.empty_well_formed` says it of the empty map,
`Map.insert_keeps_well_formed` and `Map.remove_keeps_well_formed` that the operations keep it,
and `Map.well_formed_paths` that it gives `Map.path_valid` for every key. Insert needs one
condition: the new key is equal to at most one stored key of its hash (`Map.one_match`), which
holds for every key when the comparator's equality is transitive.

On the invariant rest the laws of the other operations. `Map.get_after_remove` and
`Map.get_after_remove_other`: a removed key is gone and every other key keeps its answer.
`Map.entries_match_get` (and `Map.to_list_match_get`): the entries a key matches, those with
its hash that are equal to it under the comparator (`Map.matching`), are exactly the one `get`
finds. `Map.fold_over_entries`: `fold(m, acc, f)` is a left fold over `entries(m)`
(`Map.fold_pairs`), for every `f`. `Map.get_after_merge_with`: looking a key up in
`merge_with(a, b, f, cmp)` gives the combination of the two lookups (`Map.merge_opt`): the
answer of `a` for a key that `b` lacks, and for a key that `b` holds with value `vq` that
value, or `f(x)(vq)` when `a` holds `x`. The merge laws need every step of the merge to be as
`Map.merge_steps` says, which a transitive equality gives; there is no way to say that once
for every comparator.

`Map.merge_with_commutes`, `Map.merge_with_associative` and `Map.merge_with_idempotent` say
that `merge_with` is commutative, associative and idempotent at a key where the joining
function is: for example, a lookup of `q` in `merge_with(a, b, f, cmp)` and in
`merge_with(b, a, f, cmp)` gives the same answer when `f(x)(y) == f(y)(x)` for the two values
the maps hold for `q`. They compare lookups and not maps, because two tries with the same
entries can differ in the order inside a bucket.

**String keys.** For `Map.str_cmp` the conditions are proved, not assumed: two strings neither
of which is less than the other are the same string. `Map.str_one_match`, `Map.str_unbridged`,
`Map.str_merge_steps` and `Map.str_first_key` say so for every well-formed map, and
`Map.str_get_after_merge_with` and `Map.str_merge_with_keeps_well_formed` are the merge laws
with nothing left to show but `Map.well_formed`:

```march
Map.str_get_after_merge_with(a, b, q, f)
-- !well_formed(a, str_cmp) || !well_formed(b, str_cmp)
--   || raw_get(merge_with(a, b, f, str_cmp), q, str_cmp)
--      == merge_opt(raw_get(a, q, str_cmp), raw_get(b, q, str_cmp), f)
```

**Vector clocks and counters.** On these rest the laws of `VectorClock.merge`:
`merge_commutes`, `merge_associative` and `merge_idempotent`, each for one actor's slot
(`VectorClock.slot`), `slot_after_merge`, `merge_keeps_well_formed`, and `merge_dominates`:
after a merge no actor's count (`VectorClock.value_at`, what `get` answers) is lower than in
either clock, when no stored count is negative (`VectorClock.counts_at`, which
`merge_keeps_counts` says `merge` keeps). `CRDT.max_merge`, the join `GCounter.merge` and
`PNCounter.merge` apply to their maps, has the same three laws (`CRDT.max_merge_commutes`,
`max_merge_associative`, `max_merge_idempotent`).

**The counters.** `CRDT.GCounter` and `CRDT.PNCounter` state the same laws of their own `merge`,
one actor at a time: `GCounter.merge_commutes`, `merge_associative`, `merge_idempotent` (about
`GCounter.slot(c, id)`, the count stored for an actor), `merge_takes_larger` (after a merge an
actor's count is the larger of the two, so not lower than either), and the same four for
`PNCounter` about its increments and decrements (`up_slot`, `down_slot`). For `value`:
`GCounter.value_after_increment` (`value` goes up by one), `value_after_add`, and
`value_after_merge`: `value(merge(a, b)) >= value(a)` when `b` holds no negative count
(`GCounter.non_negative`, which `new` establishes and `increment`, `add` and `merge` keep).
`PNCounter.value_after_step`: an increment raises `value` by one and a decrement lowers it by
one. An increment does not commute with `merge` in general: `merge(increment(a, id), b)` keeps
the larger count for `id`, so an increment is absorbed when `b` already counts more for `id`
than `a`. `GCounter.increment_commutes_with_merge` is the law with its condition (`b` counts no
more for `id` than `a`, which holds when only one replica counts under each actor name), and
`increment_survives_merge` says the count after the merge is at least the incremented one.

**The register.** `CRDT.LWWRegister.merge(a, b)` keeps the later of two writes in an order
given by three functions: the clock's sum, the clock's entries as one string, and `to_string`
of the value. The checker reads none of the three, so the laws are stated of
`LWWRegister.merge_by(a, b, weigh, key, text)`, which takes them as arguments, for every
choice of the three; `merge(a, b)` is `merge_by(a, b, VectorClock.sum, ..)` with its own `key`
and `text`. `merge_by_associative` and `merge_by_idempotent` hold with no condition.
`merge_by_commutes` holds for two registers that are not TIED (`tied_by`: the three functions
agree on them), and `merge_by_tied` says what happens when they are: each order keeps the
register it was given first. So the two orders always give a value with the same `text`
(`merge_by_commutes_in_text`), and the same value when `text` tells any two values apart.
`to_string` does not for every type: two `Float`s can print alike, and then
`get(merge(a, b))` and `get(merge(b, a))` differ. `LWWRegister.merge_ord(a, b)` (the value
type has `Ord`) breaks that tie with `compare` instead. Its laws are stated of
`merge_ord_by(a, b, weigh, key, above)` for any `above`: `merge_ord_by_commutes_in_get` (the
two orders read the same value when, of the two values, at most one is above the other and
two with neither above are equal), `merge_ord_by_commutes_in_clock` (the two orders keep
clocks with the same key and total), `merge_ord_by_idempotent`. Not proved: associativity,
and that `merge_ord` is `merge_ord_by` with `compare`. `set_wins`: a write made on top of a
register wins a merge with it, in either order.

**The set.** `CRDT.ORSet.merge` is described one key at a time. `ORSet.tags_at(s, k)` is the
list of live tags stored for a key, `holds(s, k)` says it is not empty (what `contains` answers
for an element with that key), and `buried(s, t)` that a tag is tombstoned.
`tags_after_merge`: the tags of a key after a merge are the tags of both sets, without
duplicates and without any tag tombstoned in either. `buried_after_merge`: a tag is tombstoned
in the merge exactly when it is in one of the sets. From these: `merge_commutes` (a key is in
`merge(a, b)` exactly when it is in `merge(b, a)`), `unseen_tag_survives` (add wins: a tag that
neither set has tombstoned keeps its key in the merge), `buried_after_remove` with
`remove_spares_unseen_add` (a remove tombstones exactly the tags its key held, so an add it had
not seen survives the merge), `gone_after_remove`, `holds_after_add`, and `merge_self`: `merge(s, s)` holds exactly the keys that have a tag that is
not tombstoned. That is every key of `s` unless a tombstoned tag is still stored, which
happens when one tag was given to two elements and one of them was removed; for a set whose
adds used a tag of their own, `merge_idempotent`. The laws are about membership, not about
`elements`: when the two sets hold different elements under one key, `merge(a, b)` keeps the
element of `a` and `merge(b, a)` that of `b`.

Under `value` is `Map.total(m)`, the sum of the values of a map from String to `Int`:
`Map.str_total_after_insert` (an insert moves the sum by the new value less the one it
replaced), `Map.fold_add_value` (`fold(m, acc, Map.add_value)` is `acc + total(m)`), and
`Map.max_merge_total` (a merge that keeps the larger value does not lower the sum of the first
map, when the second holds no negative value: `Map.values_nonneg`).

**Every clock and count map the API builds.** The laws above carry conditions
(`VectorClock.well_formed`, `counts_at`). The functions that make a clock keep them:
`VectorClock.new_well_formed` and `new_has_no_slot` for the empty clock, and for `increment`
and `advance` the laws `increment_keeps_well_formed`, `increment_keeps_counts`,
`advance_keeps_well_formed` and `advance_keeps_counts` (`merge_keeps_well_formed` and
`merge_keeps_counts` for `merge`). So the conditions hold of every clock made with `new`,
`increment`, `advance` and `merge`; only a clock written with the constructor around a map made
elsewhere can fail them. The same laws say what the operations do:
`value_after_increment` (the actor's count goes up by one), `value_after_advance` (it becomes
the larger of the old count and the timestamp), `slot_after_increment_other` and
`slot_after_advance_other` (no other actor's slot changes), and `get_reads_slot` (`get` is
`value_at`). For the counters, `CRDT.add_count(m, actor, n)` is the step `GCounter.increment`,
`GCounter.add` and the two `PNCounter` operations apply to a count map, with
`add_count_keeps_ok`, `count_after_add`, `count_after_add_other` and
`add_count_keeps_count_ok` (for an `n` that is not negative), `empty_counts` for the empty map
and `max_merge_takes_larger` for the join.

These functions call `Map.raw_empty`, `Map.raw_get_or` and `Map.raw_insert`, the code of
`Map.empty`, `Map.get_or` and `Map.insert`, so that they have definitions in the logic.
`Map.str_empty_well_formed`, `str_get_empty`, `str_insert_keeps_well_formed`,
`str_get_after_insert` and `str_get_after_insert_other` are the laws of those three at String
keys. `Map`'s own contracts about `keys` stay assumed: `get`'s contract holds only of a
well-formed map, and a contract has no way yet to say that every `Map` a program holds is one.

## Which lemma to call: `--refine-infer`

When a call is not verified and the hint says the proof may need more unfolding of a function,
`march --check --refine-infer` (and `forge refine --infer`) looks for a lemma call that closes
it. A candidate is a lemma, yours or the standard library's, whose theorem mentions a call
appearing in the arguments, or in a `let` they read. Each one is checked by putting the call in
your program and checking it again. It is proposed only if the call proves the obligation, its
own preconditions prove, and nothing that was proved before stops proving. At most 8 candidates
are checked for each call.

```march
fn need_same(a : List(Int), b : {List(Int) | b == a}) : Int do 0 end

fn use_it(xs : List(Int)) : Int do
  need_same(xs, List.reverse(List.reverse(xs)))
end
```

```
$ march --check --refine-infer use.march
inferred lemma calls: 1 proposed, 0 not inferred
  use_it (use.march:4)  List.reverse_reverse(xs)  [closes the precondition `b == a` on `need_same`, 1 of 4 candidates checked]
```

`--refine-infer-apply` writes the call on its own line above the statement, then checks the file
again. A call it can't write that way (the statement shares its line with a match arrow, say)
is listed with "apply by hand".

When no lemma closes it, the tool prints the lemma that would. Its theorem is what the call
needs, with every `let` replaced by its right-hand side, over the function's own parameters.
Here `use_it` calls a `rev` of your own, which no lemma is about:

```
  use_it (use.march:4): no lemma call inferred for the precondition `b == a` on `need_same` (0 of 0 candidates checked)
    a lemma stating this would close it (checked; not applied, prove it first), called as `use_it_lemma(xs)` before line 4:
      @[lemma]
      fn use_it_lemma(xs : List(Int)) : {Unit | rev(rev(xs)) == xs} do
        ()
      end
```

"Checked" here means the obligation proves when the theorem is assumed at that point. The
skeleton is never written for you: its body is `()`, which proves nothing. Write the proof
(see [Induction: a recursive call](#induction-a-recursive-call)), then call it.

Two limits: the tool proposes calls only for a call's precondition, not for a function's own
return contract, and only one call per obligation.

---

## Tested by `forge test`

A lemma you haven't proved yet may still be false. `forge test` finds out: for every project
source file with a `@[lemma]`, after the tests pass, it evaluates each lemma's theorem on
generated inputs. `march --check --lemma-test FILE` does the same for one file. The inputs
are boundary `Int`s (`0`, `1`, `-1`, the largest and smallest `Int` and their neighbours),
then 100 random draws from a fixed seed, 20261031, so a run is repeatable. An input outside
a refined parameter is skipped.

For this file:

```march
mod Laws do
  fn cat(xs : List(Int), ys : List(Int)) : List(Int) do
    match xs do
      Nil -> ys
      Cons(h, t) -> Cons(h, cat(t, ys))
    end
  end

  fn len_of(xs : List(Int)) : Int do
    match xs do
      Nil -> 0
      Cons(_, t) -> 1 + len_of(t)
    end
  end

  @[lemma]
  fn cat_nil(xs : List(Int)) : {Unit | cat(xs, Nil) == xs} do
    match xs do
      Nil -> ()
      Cons(_, t) -> cat_nil(t)
    end
  end

  @[lemma]
  fn len_cat(xs : List(Int), ys : List(Int)) : {Unit | len_of(cat(xs, ys)) == len_of(xs) + len_of(ys)} do
    ()
  end

  @[lemma]
  fn cat_comm(xs : List(Int), ys : List(Int)) : {Unit | cat(xs, ys) == cat(ys, xs)} do
    ()
  end
end
```

the report is one line per lemma:

```
lemma-test	laws.march	cat_comm	COUNTEREXAMPLE	the theorem is false at xs = Cons(-12, Nil), ys = Cons(-11, Cons(4, Nil))
lemma-test	laws.march	cat_nil	holds	49 inputs, interpreter; 12 compiled
lemma-test	laws.march	len_cat	tested	tested, not proved: 73 inputs
lemma-test: 3 lemmas (seed 20261031, 100 draws + boundary Ints): 1 admitted, 2 unproved
lemma-test: RED (1 lemma false on a concrete input)
```

- An **unproved** lemma is a property test. `len_cat` is true but has no proof yet, so it is
  `tested, not proved`. `cat_comm` is false, and the run fails with the input that shows it.
- An **admitted** lemma (`cat_nil`) is checked too; see the next section.
- An `Int` overflow is reported as `overflow?`, not as a counterexample, because the proofs
  treat `Int` as unbounded ([below](#what-lemmas-dont-do-yet)).
- A theorem may use the logic's `len` (a list's length, a string's length in bytes). The
  test gives it the same meaning, in the interpreter and in the compiled check.
- A lemma whose parameter type has no input generator (a `String`, a `Float`, a record) is
  `not-tested`.

The tests are separate programs. Your build still removes every lemma.

## Catching a miscompile

A proved lemma is true, so if it is false when the program actually runs, the bug is in
March. `forge test` checks for that: it evaluates each admitted lemma's theorem in the
interpreter, and in a small program compiled with the native compiler, on the same inputs.
A false result is `FALSE` (interpreter) or `COMPILED-FALSE` (compiled), and the run fails.
Either one means the compiler or runtime disagrees with the logic, which is a bug to report.
That is the `interpreter; 12 compiled` in `cat_nil`'s line above.

## Laws in `forge doc`

On a `forge doc` page, each function lists the lemmas whose theorem calls it, under the
heading **Laws**, with the theorem as written. `cat`'s entry above would show
`cat(xs, Nil) == xs` and the other two. The list does not yet say which laws are proved and
which are only tested.

## Finding laws: `forge search --law`

`forge search --law TEXT` finds lemmas whose theorem contains `TEXT` (case and spaces
ignored) or calls a function named `TEXT`:

```
forge search --law cat          # every law that mentions cat
forge search --law "== xs"      # laws whose theorem contains this text
```

Each result prints the theorem and the functions it is about
(`law: cat(xs, Nil) == xs  (about: cat)`); `--json` carries it as `law`. A plain
`forge search NAME` also lists the lemmas about `NAME`, after the function itself.

## Rewrites in the editor

When a proved lemma's theorem is an equation, `lhs == rhs`, the editor offers to rewrite an
expression of the shape `lhs` into `rhs`, and names the lemma that justifies it. With
`cat_nil` proved, the cursor on `cat(Cons(1, zs), Nil)` offers
**Rewrite to `Cons(1, zs)`**.

Rewrites are offered only for lemmas the last check proved, and only left to right. They
come from the open file's lemmas; lemmas from other files and dependencies are not used yet.
They need the language server's refinement checking, which is on with `MARCH_LSP_REFINE=1`.

## Interface laws

**Not on `main` yet.** Laws declared on an interface (say, `combine` is associative for every
`Monoid`), which each `impl` must prove, or at least pass as tests, are being built. This
section will describe them when they land.

## Which functions have laws: `--law-coverage`

`march --check --law-coverage FILE` lists the file's **pure** functions (the ones the checker
reflects: they terminate, have no effects and cannot fail) by whether a law covers them. A law
**covers** a function when its theorem calls it; a call inside the proof does not count. Only
a proved lemma covers anything: one that is not proved is listed apart.

```
law coverage: M: 1 of 3 pure functions have a law (1 more only by unproved laws)
  uncovered (public)  zip  m.march:30
  unproved only  rev  m.march:8  (rev_rev)
  covered  cat  m.march:2  (cat_nil, cat_assoc)
  higher-order (no law)  map2  m.march:41
```

A function that takes a function (`map2`) and has no law is listed apart and left out of the
count. It can have one: see [Lemmas over functions](#lemmas-over-functions). An `impl` method is listed under its impl when its
interface declares laws, with whether they are proved for it
(`impl Monoid for Int: combine  covered  m.march:8  (combine_assoc (via Monoid))`, or
`unproved only`). The report lists the file's own functions; `--law-coverage-all` lists every
user file the check loaded. `--law-coverage-json` prints one JSON object per function instead.

**Covered is not the same as pinned down.** `--law-strength` makes small edits to each covered
function's body, one at a time (return a parameter unchanged, swap two arguments, change a
literal or a comparison, swap two match arms' results, drop the recursive call), and runs its
laws on generated inputs with the edit in place. An edit every law still accepts is
behaviour the laws leave open:

```
  covered  rev  m.march:8  (len_rev)
    strength: 3 of 3 edits survive
    survives: return `xs` unchanged  m.march:8
    survives: drop the recursive call  m.march:11
```

`len_rev` says `rev` keeps the length, which returning `xs` unchanged also does. A law like
`rev(cat(xs, ys)) == cat(rev(ys), rev(xs))` rules that edit out. Edits that do not change
what the function returns (swapping the operands of `+`) are dropped, not reported; when every
edit is, the line says `strength: no edit changed its behaviour`. An edit that makes the function
loop or fail where it returned before does not survive: a law that holds on fewer inputs under
the edit decides nothing. A function
whose parameters have no input generator says `strength: not run (no input generator)`, and
each function gets 5 seconds (`MARCH_LAW_STRENGTH_MS`), after which it says
`strength: partial (budget)`.

`forge audit --laws` prints the same report for every module of a package, checked together, so
a law in `b.march` covers a function in `a.march`; `--strength` adds the edits. It needs no `forge.caps.lock` and exits 0: it is a to-do list, not a gate.

## Lemmas as a spec for code someone else writes

A lemma is a precise statement of what code must do, and the build re-checks it every time.
That makes lemmas a good way to hand work to someone else, a coding agent included: write the
laws first, in a `cap verified` module, and let them change the code.

```march
mod ListLaws do
  cap verified

  fn cat(xs : List(Int), ys : List(Int)) : List(Int) do
    match xs do
      Nil -> ys
      Cons(h, t) -> Cons(h, cat(t, ys))
    end
  end

  @[lemma]
  fn cat_nil(xs : List(Int)) : {Unit | cat(xs, Nil) == xs} do
    match xs do
      Nil -> ()
      Cons(_, t) -> cat_nil(t)
    end
  end

  @[lemma]
  fn cat_assoc(xs : List(Int), ys : List(Int), zs : List(Int)) : {Unit | cat(cat(xs, ys), zs) == cat(xs, cat(ys, zs))} do
    match xs do
      Nil -> ()
      Cons(_, t) -> cat_assoc(t, ys, zs)
    end
  end
end
```

A change to `cat` that breaks either law, or breaks its proof, now stops the build, and
`forge test` prints an input that shows a false law. The laws say what must still hold; the
build checks it, so a reviewer doesn't have to.

---

## What lemmas don't do (yet)

- **`Int` overflow is not modelled.** The logic's `Int` is a mathematical integer, with no
  largest value. A lemma such as `{Unit | inc(n) > n}` proves, although at the largest `Int`
  the program's `n + 1` wraps around. `forge test` flags such a lemma `overflow?`. Checking
  overflow in proofs is planned for a later phase.
- **A law about any function can be applied to one function only inside a lemma, by name.** See
  [Lemmas over functions](#one-function-write-its-name). A program's call of such a lemma gives
  no facts yet, and a theorem can't hold a lambda (so `map` composition can't be stated).
- **Quantifiers must be bounded.** Theorem predicates and proof assertions can use
  `forall i in lo..hi, P`, `exists i in lo..hi, P`, and membership domains
  `elts(xs)` / `keys(m)`. See [Bounded quantifiers]({{ site.baseurl }}/docs/refinement-types/#bounded-quantifiers)
  for scope, indexing definedness, and checked existential candidates. Unbounded
  quantification remains unsupported.
- **Only an `Int` result contract uses the facts before it.** A function whose result type
  is a refined `Int` is checked with the facts of its body: an earlier `let`, a lemma call or
  `assert` before the result, and the unfolding of a reflected call as the result.

  ```march
  fn grow(n : {Int | _ >= 0}) : {Int | _ >= n} do
    twice_grows(n)       -- a proved lemma {Unit | twice(n) >= n}
    twice(n)             -- proved
  end
  ```

  This needs one clause, and no `let` or pattern in the body may reuse a parameter's name.
  Any other refined result (`fn flush(xs : List(Int)) : {List(Int) | _ == xs}`, a `Bool`, a
  record) does not use those facts yet. State the need at the call that has it, as
  `need_eq` does on this page.
- **A lemma call inside a call's own arguments doesn't help that call.** In
  `need(cnt(l), cnt_nn(l))`, the fact from `cnt_nn(l)` reaches the statements after this one,
  not `need`'s own precondition: the checker reads a call's precondition before its
  arguments. Call the lemma on the line before.
- **A user type named like a stdlib type can't always be used in a theorem.** A user
  `type Tree` shares its short name with `OrderedMap.Tree`, and the checker cannot yet tell the
  two apart, so a function over it isn't used in a theorem (the warning says so). Rename the
  type. Two types of one name that are each declared inside a module of their own (`A.T` and
  `B.T`, or yours beside the library's `CRDT.GCounter.T`) ARE told apart, when every type of
  that name is: a type at the top level of the entry module, or one the library declares only
  once, still needs the rename.
  A user function or constructor named like a stdlib one (`fn unwrap`, a `Reply`
  constructor) is fine: the call resolves to your own.
- **`String` and `Bytes` theorems are limited, and `Float` ones need a NaN hypothesis.** The
  logic treats `String` and `Bytes` contents as opaque, so a round-trip law such as
  `decode(encode(s)) == s` can't be proved yet. Float operations in a body are their IEEE
  meaning, so a Float law proves once its parameters rule out NaN (`{Float | !is_nan(_)}`;
  see [Float Refinements]({{ site.baseurl }}/docs/refinement-types/#float-refinements));
  arithmetic inside a predicate (`{Float | _ +. 1.0 > 0.0}`) is still skipped. `forge test`
  can't generate `String` or `Float` inputs for a lemma either.
- **A hand-written `==` is not used.** `==` in a theorem is structural equality. A type
  with its own `Eq` (as `List` has) gets a `predicate_eq_structural` warning; for laws over
  a custom equality, write the equality as a reflected function.

## See also

- [Refinement Types]({{ site.baseurl }}/docs/refinement-types/): the checker lemmas feed, and
  its [reference summary of lemmas]({{ site.baseurl }}/docs/refinement-types/#lemmas-proving-what-one-unfolding-cannot)
- [Pattern Matching]({{ site.baseurl }}/docs/pattern-matching/): `match`, which splits a proof
  into cases
- Error pages: [`invalid_lemma`]({{ site.baseurl }}/docs/errors/invalid_lemma/),
  [`lemma_unproved`]({{ site.baseurl }}/docs/errors/lemma_unproved/),
  [`lemma_unproved_call`]({{ site.baseurl }}/docs/errors/lemma_unproved_call/),
  [`lemma_argument_impure`]({{ site.baseurl }}/docs/errors/lemma_argument_impure/),
  [`invalid_reflect`]({{ site.baseurl }}/docs/errors/invalid_reflect/)
