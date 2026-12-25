---
layout: docs
title: Datalog
nav_order: 15.8
permalink: /docs/datalog/
---

# Datalog

The standard library has a Datalog engine, the `Datalog` module. You give it rules and facts,
and it works out everything that follows from them. It suits questions about graphs and
hierarchies: what can reach what, who may do what, what depends on what. It can also say why
an answer holds.

This page shows the checked way to use it: rules written as a `~dl"..."` literal, which the
compiler checks, over relations declared from record types.

## A first program

```march
mod Routes do
  needs IO.Console

  type Edge = { from : String, to : String }
  type Reach = { from : String, to : String }
  derive Relation for Edge
  derive Relation for Reach

  fn main() do
    let rules = ~dl"""
      reach(X, Y) :- edge(X, Y).
      reach(X, Z) :- edge(X, Y), reach(Y, Z).
    """
    let edges = [{ from: "a", to: "b" }, { from: "b", to: "c" }]
    match Datalog.run(rules, Datalog.encode_all(edge_relation(), edges)) do
      Err(e) -> println(Datalog.error_to_string(e))
      Ok(db) ->
        let found = Datalog.rows(db, reach_relation())
        println(string_join(List.map(found, fn r -> r.from ++ " -> " ++ r.to), ", "))
    end
  end
end
```

It prints `a -> b, a -> c, b -> c`. Three things happen here:

1. `derive Relation for Edge` makes the record type `Edge` a relation named `edge`, with the
   columns `from` and `to`.
2. The `~dl` literal is checked when the program is compiled. Write `egde(X, Y)` and the build
   fails, with a caret under `egde`.
3. `Datalog.rows` gives the answers back as `Reach` records, not as untyped constants.

## Relations from record types

`derive Relation for T` works on a record type whose fields are `String` or `Int`. It writes
one public function, `<name>_relation()`, of type `Datalog.DlRelation(T)`.

- **The relation's name** is the type's name in snake case: `Edge` gives `edge`, `PathStep`
  gives `path_step`, `HTTPHop` gives `http_hop`.
- **The columns** are the fields in the order they are written.
- A `String` field is a symbol column. An `Int` field is an integer column.

A type with type parameters, a variant type, a record with no fields, or a field of any other
type is refused at the `derive`.

These functions take the relation as their first argument after the database:

| Function | What it gives |
|---|---|
| `Datalog.encode(r, x)` | The value `x` as a fact |
| `Datalog.encode_all(r, xs)` | A list of values as facts, in order |
| `Datalog.rows(db, r)` | Every row of the relation as a value, sorted |
| `Datalog.holds(db, r, x)` | Whether the value is a row of the relation |
| `Datalog.decode_fact(r, f)` | A fact as a value, or `None` if it is not one of this relation |
| `Datalog.relation_name(r)` | The name the relation has in rules |

## The rule syntax

```
edge(a, b).                              % a fact
reach(X, Y) :- edge(X, Y).               % a rule: the head holds when the body does
far(X) :- node(X), not reach(a, X).      % negation
big(X) :- size(X, N), N > 100.           % comparison: = != < <= > >=
next(X, M) :- count(X, N), M := N + 1.   % arithmetic: + - * and parentheses
lattice dist min.                        % keep only the smallest last column per key
[base] reach(X, Y) :- edge(X, Y).        % a label, shown in explanations
```

- A name that starts with a capital letter is a variable. `_` matches anything.
- A lowercase name or a quoted string is a symbol. Digits are an integer.
- `%` starts a comment that runs to the end of the line.

## What the compiler checks

A `~dl` literal is checked in two steps. First, what the engine itself would refuse:

- a syntax error;
- a relation used with two different numbers of columns;
- a variable in the head, in a negated atom, in a comparison or in arithmetic that no positive
  atom binds;
- a relation that depends on its own negation (no stratification);
- a `lattice` declaration on a relation with no value column, or declared twice.

Then, against the relations in scope:

- **A relation nothing defines.** Every relation read in a rule body must be the head of a
  rule or fact in the literal, or a relation declared with `derive Relation`.
- **The wrong number of columns** for a declared relation.
- **A column of the wrong kind.** A variable that stands in a `String` column and an `Int`
  column, a symbol in an `Int` column, arithmetic on a `String`, a comparison between the two
  kinds. Kinds also flow through relations the literal defines for itself.

Each error has the code `dl_rule` and points inside the literal. Run
`march --explain dl_rule` for a worked example.

A relation is in scope when its `<name>_relation` function is: declare the type in the same
module, or `import` the module that does.

## Rules built at run time

`~dl"..."` stands for `Datalog.of_string_exn("...")`, and a direct call with a string literal is
checked the same way. It needs the whole text at compile time, so it refuses interpolation. For a rule text
your program reads or builds, call `Datalog.of_string(text)`. It makes the same checks as the
first step above, at run time, and returns a `Result`. It knows nothing of your record types.

## More of the engine

The same database value supports more than `run`:

- `Datalog.add(db, facts)` and `Datalog.retract(db, facts)` update a database and report what
  became true and what stopped being true.
- `Datalog.run_with(prog, facts, Datalog.DlFirst, max_rounds)` records how each fact was
  derived; `Datalog.explain(db, fact)` then gives the proof tree, and
  `Datalog.proof_to_string` prints it.
- `Datalog.query(db, atom)` matches one atom with variables.

`forge facts` and `forge audit --why` are built on this engine; see [Tooling](tooling.md).

## Limits

- Columns are `String` or `Int` only.
- A `~dl` literal is parsed again each time it is evaluated. Bind it once and reuse the value.
- A literal is one program. Two literals do not see each other's rules.
- A misspelt name at the *head* of a rule defines a new relation; only names that are read
  are checked. Declare the relations you care about as types to catch that too: a declared
  relation written with the wrong columns is an error wherever it stands.
- Record types are structural. Two record types with the same fields are one type, so give
  each relation its own function: `Datalog.rows(db, reach_relation())` decides which rows you
  get, not the annotation on the result.
