---
layout: docs
title: "dl_rule"
permalink: /docs/errors/dl_rule/
---

# `dl_rule`: a `~dl` rule literal that cannot be right

A `~dl"..."` literal holds Datalog rules. The compiler checks it when the program is
built, so a mistake in the rules never waits for the program to run. The caret points
inside the literal, at the name or value that is wrong.

## A program that triggers it

```march
mod Main do
  needs IO.Console

  type Edge = { from : String, to : String }
  derive Relation for Edge

  fn main() do
    let rules = ~dl"reach(X, Y) :- egde(X, Y)."
    println(int_to_string(List.length(Datalog.dump(Result.unwrap(Datalog.run(rules, Nil))))))
  end
end
```

`egde` is read in the rule's body, but no rule defines it and no record type in scope
declares it. The note suggests `edge`, the relation of `Edge`.

## The fix

Spell the relation as it is declared.

```march
mod Main do
  needs IO.Console

  type Edge = { from : String, to : String }
  derive Relation for Edge

  fn main() do
    let rules = ~dl"reach(X, Y) :- edge(X, Y)."
    println(int_to_string(List.length(Datalog.dump(Result.unwrap(Datalog.run(rules, Nil))))))
  end
end
```

## Everything this code covers

What the Datalog engine would refuse at run time:

- a syntax error in the rule text;
- one relation written with two different numbers of columns;
- a variable in the head, under `not`, in a comparison or in arithmetic that no positive
  atom in the body binds;
- rules with no stratification: a relation that depends on its own negation;
- a `lattice` declaration on a relation with no value column, or given twice.

And what only the compiler can know, from the relations in scope:

- **A relation nothing defines.** A relation read in a body must be the head of a rule or
  fact in the literal, or declared with `derive Relation for T` on a record type in scope
  (`Edge` declares `edge`; `PathStep` declares `path_step`).
- **The wrong number of columns** for a declared relation. Its columns are the record's
  fields, in written order.
- **A column of the wrong kind.** A `String` field is a symbol column and an `Int` field
  an integer column. A variable cannot stand in both, a symbol cannot go where an integer
  is declared, and arithmetic needs integers.

## Why

The rules are a program inside your program. Without the check, a misspelt relation is
not an error at all: the rule simply never fires, and the answer is silently empty.

A rule text that is only known at run time goes through `Datalog.of_string`, which
returns a `Result` and makes the first group of checks then.

See [Datalog]({{ site.baseurl }}/docs/datalog/).
