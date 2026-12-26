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
two public functions:

- `<name>_relation()`, of type `Datalog.DlRelation(T)`: the relation itself.
- `<name>_where(db, pattern)`: the rows that agree with a pattern, as `T` values. See
  [Typed queries](#typed-queries).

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
| `Datalog.why(db, r, x)` | The proof that the value is a row, or `None` |
| `Datalog.select(db, r, cols)` | The rows that agree with the given columns, by position |
| `Datalog.decode_fact(r, f)` | A fact as a value, or `None` if it is not one of this relation |
| `Datalog.relation_name(r)` | The name the relation has in rules |

## Typed queries

`Datalog.rows` gives a whole relation. To ask for part of one, use the `<name>_where`
function that `derive Relation` writes. Its pattern is a record with the type's fields. Each
field is an `Option`: `Some(v)` fixes that column, `None` leaves it open.

```march
type Reach = { from : String, to : String }
derive Relation for Reach

reach_where(db, { from: Some("a"), to: None })       -- everything `a` reaches
reach_where(db, { from: None, to: Some("c") })       -- everything that reaches `c`
reach_where(db, { from: None, to: None })            -- the same rows as Datalog.rows
```

The answer is a `List(Reach)`, in the order `rows` gives. The compiler checks the pattern like
any record: a field the type does not have, a missing field, and a value of the wrong type are
compile errors.

`Datalog.select(db, r, cols)` is the function underneath. It takes the columns by position, as
a `List(Option(DlConst))`, for code that works on a relation it does not know by name.

## A decision with its proof

`Datalog.why(db, r, x)` gives the proof that a typed row holds: the rule that derived it, the
facts that rule read, and the facts it required to be absent. This makes rules a good fit for
decisions that must be explained later, such as access control.

The program below decides who may read a clinical chart. A decision is one call to `why`.

```march
mod Policy do
  needs IO.Console

  -- The facts: who treats whom, who is on call where, where patients are,
  -- which charts exist, which are restricted, and who was given consent.
  type Treats     = { clinician : String, patient : String }
  type OnCall     = { clinician : String, ward : String }
  type Admitted   = { patient : String, ward : String }
  type Chart      = { id : String, patient : String, kind : String }
  type Restricted = { chart : String }
  type Consent    = { chart : String, clinician : String }
  -- The decision the rules derive.
  type MayRead    = { clinician : String, chart : String }

  derive Relation for Treats
  derive Relation for OnCall
  derive Relation for Admitted
  derive Relation for Chart
  derive Relation for Restricted
  derive Relation for Consent
  derive Relation for MayRead

  fn policy() : Datalog.DlProgram do
    ~dl"""
      [treating] may_read(C, R) :- treats(C, P), chart(R, P, _), not restricted(R).
      [on_call]  may_read(C, R) :- on_call(C, W), admitted(P, W), chart(R, P, _), not restricted(R).
      [consent]  may_read(C, R) :- restricted(R), consent(R, C).
    """
  end

  fn facts() : List(Datalog.DlFact) do
    List.concat([
      Datalog.encode_all(treats_relation(), [{ clinician: "dr_okafor", patient: "p1" }]),
      Datalog.encode_all(on_call_relation(), [{ clinician: "dr_lind", ward: "w3" }]),
      Datalog.encode_all(admitted_relation(), [{ patient: "p1", ward: "w3" }, { patient: "p2", ward: "w4" }]),
      Datalog.encode_all(chart_relation(), [
        { id: "c1", patient: "p1", kind: "labs" },
        { id: "c2", patient: "p1", kind: "psych" },
        { id: "c3", patient: "p2", kind: "labs" }]),
      Datalog.encode_all(restricted_relation(), [{ chart: "c2" }]),
      Datalog.encode_all(consent_relation(), [{ chart: "c2", clinician: "dr_okafor" }])
    ])
  end

  -- One decision, with its reason: the proof when the rules allow it.
  fn decide(db : Datalog.DlDb, clinician : String, chart : String) : String do
    let ask = { clinician: clinician, chart: chart }
    match Datalog.why(db, may_read_relation(), ask) do
      Some(proof) -> "ALLOW " ++ clinician ++ " " ++ chart ++ "\n" ++ Datalog.proof_to_string(proof)
      None -> "DENY  " ++ clinician ++ " " ++ chart ++ ": no rule allows it"
    end
  end

  fn main() do
    match Datalog.run(policy(), facts()) do
      Err(e) -> println(Datalog.error_to_string(e))
      Ok(db) ->
        println(decide(db, "dr_okafor", "c1"))
        println(decide(db, "dr_okafor", "c2"))
        println(decide(db, "dr_lind", "c1"))
        println(decide(db, "dr_lind", "c2"))
        println(decide(db, "dr_lind", "c3"))
        let readers = may_read_where(db, { clinician: None, chart: Some("c1") })
        println("c1 readers: " ++ string_join(List.map(readers, fn r -> r.clinician), ", "))
        let mine = may_read_where(db, { clinician: Some("dr_okafor"), chart: None })
        println("dr_okafor reads: " ++ string_join(List.map(mine, fn r -> r.chart), ", "))
    end
  end
end
```

It prints:

```
ALLOW dr_okafor c1
may_read(dr_okafor, c1)  [treating]
  treats(dr_okafor, p1)
  chart(c1, p1, labs)
  not restricted(c1)

ALLOW dr_okafor c2
may_read(dr_okafor, c2)  [consent]
  restricted(c2)
  consent(c2, dr_okafor)

ALLOW dr_lind c1
may_read(dr_lind, c1)  [on_call]
  on_call(dr_lind, w3)
  admitted(p1, w3)
  chart(c1, p1, labs)
  not restricted(c1)

DENY  dr_lind c2: no rule allows it
DENY  dr_lind c3: no rule allows it
c1 readers: dr_lind, dr_okafor
dr_okafor reads: c1, c2
```

Three things to notice:

1. An `ALLOW` names its rule and every fact it rests on, including `not restricted(c1)`: the
   chart was readable because no restriction was on file.
2. A `DENY` has no proof. Datalog derives what holds; it does not record why something does
   not.
3. The last two lines are typed queries over the same decisions: who can read a chart, and
   what one clinician can read.

`Datalog.run` keeps one derivation per fact, which is what `why` needs. A database run with
`Datalog.DlOff` keeps none, and `why` then gives `None` for every derived row.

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
  became true and what stopped being true. The result equals a fresh run. Only the relations
  the change reaches are worked out again, also in a program with `not` or a lattice.
- `Datalog.run_with(prog, facts, Datalog.DlFirst, max_rounds)` records how each fact was
  derived; `Datalog.explain(db, fact)` then gives the proof tree, and
  `Datalog.proof_to_string` prints it.
- `Datalog.query(db, atom)` matches one atom with variables.

`forge facts`, `forge audit --why` and project rules are built on this engine; see
[Asking questions about a project]({{ site.baseurl }}/docs/datalog-tooling/).

## A literal is computed once

A `~dl"..."` literal is a constant, so the program it stands for is built once, at the first
evaluation, and reused after that. A function that returns a literal is cheap to call in a
loop:

```march
fn policy() : Datalog.DlProgram do
  ~dl"""
    may_read(C, R) :- treats(C, P), chart(R, P, _).
  """
end
```

- **Compiled code** keeps the program in a cell next to the literal. The first threads to
  reach it may each build it; one result is kept and used by all of them from then on.
- **The interpreter** keeps it for as long as the module is loaded.
- **`--target js` and wasm** build it at every evaluation, as before.

Building a program from a two-rule text takes about as long as running it over a handful of
facts, so this roughly halves a loop that does both.

The compiler does this by moving each literal to a private function of its module, named
`$dl0`, `$dl1` and so on. The name shows up in the output of `march facts`.

## Limits

- Columns are `String` or `Int` only.
- A text given to `Datalog.of_string` at run time is parsed on every call. A `~dl` literal is
  not: see [A literal is computed once](#a-literal-is-computed-once).
- A literal is one program. Two literals do not see each other's rules.
- A misspelt name at the *head* of a rule defines a new relation; only names that are read
  are checked. Declare the relations you care about as types to catch that too: a declared
  relation written with the wrong columns is an error wherever it stands.
- A query fixes columns to values. A query that joins relations, or compares columns, is
  written as a rule: give the answer its own record type and read it with `rows` or `where`.
- Record types are structural. Two record types with the same fields are one type, so give
  each relation its own function: `Datalog.rows(db, reach_relation())` decides which rows you
  get, not the annotation on the result.
