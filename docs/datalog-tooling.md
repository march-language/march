---
layout: docs
title: Asking Questions About a Project
nav_order: 15.85
permalink: /docs/datalog-tooling/
scrollmd: true
---

# Asking questions about a project

forge can answer questions about your project: why a package is in the build, which code needs
the network, which functions nothing calls. It answers them with Datalog rules over facts the
compiler and forge already know. Every answer can print its proof: the facts it rests on, and
the rule behind each step.

This page is a tour of those commands on one small project. It also shows how to write rules:
in a rules file for forge, and inside a March program, where the compiler checks them.

| Question | Command |
|---|---|
| Why is this package in my build? | `forge why PACKAGE` |
| Do my dependencies form a cycle? | `forge tree --cycles` |
| Which dependencies hold a capability? | `forge audit --why CAPABILITY` |
| What keeps a dependency from its newest release? | [`forge outdated`]({{ site.baseurl }}/docs/tooling/#outdated-dependencies) |
| Before an upgrade, what would break or behave differently? | [`forge impact PACKAGE`]({{ site.baseurl }}/docs/tooling/#upgrade-impact) |
| After an upgrade, which of my calls reach something new? | [`forge audit --paths`]({{ site.baseurl }}/docs/capability-audit/#paths) |
| Which of my code needs a capability, and how is it reached? | `forge facts --why-cap CAPABILITY` |
| Anything else about functions, modules and packages | `forge facts --rules FILE GOAL` |
| What must stay true in this project? | `rules.dl`, checked by `forge check` |

None of these commands builds or runs your program.

New to Datalog? Read [Writing rules](#writing-rules) first. It takes five minutes.

## Writing rules

A Datalog program is facts and rules. A **fact** says that something holds. A **rule** says
what follows from other facts. The engine works out everything that follows, and stops.

```
layer("Shop", 3).                        % a fact
layer("Billing", 2).

calls(M, N) :- refs(F, G), fn(F, user, M), fn(G, user, N), M != N.
```

Read `:-` as "if", and a comma as "and". The rule says: module `M` calls module `N` if some
function `F` refers to `G`, `F` is a user function of `M`, `G` is a user function of `N`, and
the two modules differ.

- **A name with a capital letter is a variable.** The same variable in two places must hold
  the same value. That is how a rule joins facts: `F` ties `refs` to the first `fn`.
- **A lowercase name or a quoted string is a value.** `user` and `"Shop"` are values. Quote a
  value that starts with a capital letter, or it is a variable.
- **`_` matches anything.**
- **Every statement ends with a full stop.** `%` starts a comment.

**Two rules with the same head mean "or".** A rule may also use its own head, which is how
you follow a chain of any length:

```
reached("Shop.main").
reached(G) :- reached(F), refs(F, G).
```

**`not` asks that a fact is absent.** Each variable under `not` must also appear in a plain
atom of the same rule, so the engine knows which values to test:

```
dead(F) :- fn(F, user, _), not reached(F).
```

**Comparisons** are `=`, `!=`, `<`, `<=`, `>` and `>=`. **Arithmetic** binds a new variable
with `:=` and can use `+`, `-`, `*` and parentheses:

```
depth("Shop.main", 0).
depth(G, D) :- depth(F, C), refs(F, G), fn(G, user, _), D := C + 1.
lattice depth min.
```

`lattice depth min.` keeps only the smallest last column for each function, so `depth` is the
length of the shortest chain from `main`. Without it a function reached by two chains would
have two depths, and a cycle of calls would count up without end. `max` works the same way.

**A label names a rule in proofs.** Write it in brackets before the rule:

```
[upward] bad_call(F, G) :- refs(F, G), fn(F, user, M), fn(G, user, N),
                           layer(M, A), layer(N, B), A < B.
```

**What the engine refuses.** A rules file is checked before it runs, and these are errors:

| Mistake | Message |
|---|---|
| A variable only under `not`, in the head, or in a comparison | ``rule `bad#1`: variable `H` is not bound by a positive atom in the body`` |
| A relation with two widths | `` `fn` is used with 3 argument(s) here and 2 elsewhere`` |
| `a` needs `not b` and `b` needs `not a` | `` `b` depends on its own negation ... so the rules have no stratification`` |
| A relation that is read and never defined | `` `ded` is read but never defined`` |

**Try it.** A rule text can carry its own facts, so a few lines of March are enough to
experiment. `Datalog.facts(db, "dead")` gives the rows of one relation:

```march
let tried = Datalog.run(~dl"""
  refs(main, parse).
  refs(parse, token).
  refs(old_parse, token).
  fn(main). fn(parse). fn(token). fn(old_parse).

  reached(main).
  reached(G) :- reached(F), refs(F, G).
  dead(F) :- fn(F), not reached(F).
""", [])
match tried do
  Err(e) -> println(Datalog.error_to_string(e))
  Ok(db) ->
    let rows = Datalog.facts(db, "dead")
    println(string_join(List.map(rows, fn r -> Datalog.fact_to_string(Datalog.fact("dead", r))), ", "))
end
```

It prints `dead(old_parse)`. Change a fact or a rule and run it again. The "Download for Scroll" button at the top
of this page gives the page as a notebook, where this cell is live.

Rules have no order, no loops and no side effects. If a rule set looks right line by line, it
is right as a whole: that is the main reason to use them. The full syntax is in
[The rule syntax]({{ site.baseurl }}/docs/datalog/#the-rule-syntax).

There are two places to write rules:

- **In a rules file**, for forge to run over the facts of your project. Most of this page.
- **In a March program**, as a `~dl"..."` literal over your own data. See
  [Rules in your own program](#rules-in-your-own-program).

## The example project

`shop` is an app with one dependency, `netlib`, which depends on `fmt`:

```text
$ forge tree
shop
└── netlib
    └── fmt
```

Its own code is three modules:

- **`Shop`** holds `main`.
- **`Billing`** computes totals. `Billing.converted` asks `Netlib.rate` for an exchange rate,
  and that opens a socket.
- **`Store`** writes a line to a file.

## Dependencies

`forge why` prints every path from your project to a package:

```text
$ forge why fmt
shop -> netlib -> fmt
```

`--explain` prints one proof in place of the paths. Each line is a fact. The facts indented
under it are the ones it follows from, and the name in brackets is the rule that was used:

```text
$ forge why --explain fmt
reaches(shop, fmt)  [transitive]
  depends(shop, netlib)
  reaches(netlib, fmt)  [direct]
    depends(netlib, fmt)
```

A line with no rule name, such as `depends(shop, netlib)`, is a fact that was given: here, a
line of a `[deps]` table. All proofs on this page read the same way.

`forge tree --cycles` lists the packages that depend on themselves:

```text
$ forge tree --cycles
no dependency cycles
```

## Capabilities across dependencies

`forge audit --why` asks which dependencies hold a capability, and how your project pulls each
one in. It reads the `needs` lines of each dependency.

```text
$ forge audit --why IO.Network
IO.Network: no dependency needs it

A part of IO.Network is held by 1 dependency

  netlib needs IO.NetConnect, a part of IO.Network
    no grant
    shop -> netlib
```

The answer has two lists. The first holds dependencies that need the capability itself or a
wider one (`IO` contains `IO.Network`). The second holds dependencies that need a part of it.
Here `netlib` needs `IO.NetConnect`, the right to open outgoing connections, which is a part of
`IO.Network`. Under each dependency are its grant in your `forge.toml` and the paths to it.

`--explain` shows why a dependency is on the list:

```text
$ forge audit --why IO.Network --explain
  netlib needs IO.NetConnect, a part of IO.Network
      part(netlib, "IO.NetConnect")  [part]
        root(shop)
        reaches(shop, netlib)  [direct]
          depends(shop, netlib)
        needs(netlib, "IO.NetConnect", "IO.NetConnect")
        asked("IO.Network")
        under("IO.NetConnect", "IO.Network")  [parent]
          parent("IO.NetConnect", "IO.Network")
    no grant
```

The command only reports, so it exits 0 whatever it finds. More about it, and about the checks
that do fail a build, is in [Capability Audit]({{ site.baseurl }}/docs/capability-audit/#why-who-holds-a-capability-and-how-the-project-reaches-them).

## Capabilities in your code

`forge audit --why` stops at the package. `forge facts --why-cap` goes inside: it lists the
functions that `main` reaches whose own code needs the capability, each with one shortest chain
of references.

```text
$ forge facts --why-cap IO.Network
IO.Network: nothing that Shop.main reaches needs it

A part of IO.Network is needed by 1 function

  Socket.connect needs IO.NetConnect, a part of IO.Network
    Shop.main -> Billing.converted -> Netlib.rate -> Socket.connect
```

This is the answer to "why does `main` need the network?": through `Billing.converted`.

- **`--from FN`** starts at another function instead of `main`.
- **`--all`** also lists the stdlib functions below the answers.
- **`--explain`** prints a proof under each answer instead of the chain.

```text
$ forge facts --why-cap IO.FileWrite
IO.FileWrite: Shop.main reaches 1 function that needs it

  Store.save needs IO.FileWrite  (/home/me/shop/lib/store.march:4)
    Shop.main -> Store.save

  and 1 function of the stdlib below these (--all lists them)
```

## The facts

Both commands above are fixed rules over a set of facts. `forge facts` prints the facts
themselves, one per line, with tabs between the fields. For `shop` that is 240 lines; these
are some of them:

```text
schema	1
fn	Billing.converted	user	Billing
fn	Billing.total	user	Billing
refs	Billing.converted	Netlib.rate
refs	Netlib.rate	Socket.connect
cap	Store.save	IO.FileWrite
at	Store.save	/home/me/shop/lib/store.march	4
module_needs	Billing	IO.NetConnect
cap_parent	IO.NetConnect	IO.Network
module_pkg	Billing	shop
depends	shop	netlib
```

| Fact | Meaning |
|---|---|
| `fn F ORIGIN MODULE` | A function. `ORIGIN` is `user`, `stdlib` or `synthetic` |
| `refs F G` | `F`'s body names `G`: a call, or `G` passed as a value |
| `cap F C` | `F`'s own code needs capability `C` |
| `unknown F` | `F` calls a value the compiler could not trace |
| `module_needs M C` | Module `M` declares `needs C` |
| `cap_parent K P` | Capability `P` directly contains `K` |
| `at F FILE LINE` | Where `F` is declared |
| `pkg P`, `depends P Q`, `module_pkg M P` | The packages, their `[deps]`, and each module's package |

The full list, with `lemma`, `module` and `obligation`, is in
[Tooling]({{ site.baseurl }}/docs/tooling/#program-facts). The first line is the schema
number. Schema 1 may still change.

## Your own questions

Write rules in a file and ask for one goal. This file defines two relations:

```
% queries.dl
reached("Shop.main").
reached(G) :- reached(F), refs(F, G).
dead(F) :- fn(F, user, _), not reached(F).

crosses(F, G, P, Q) :- refs(F, G), fn(F, user, M), fn(G, user, N),
                       module_pkg(M, P), module_pkg(N, Q), P != Q.
```

`dead` is the user functions that `main` never reaches. `crosses` is the calls that go from
one package into another.

```text
$ forge facts --rules queries.dl 'dead(F)'
dead("Billing.unused_discount")

$ forge facts --rules queries.dl 'crosses(F, G, P, Q)'
crosses("Billing.converted", "Netlib.rate", shop, netlib)
crosses("Netlib.show", "Fmt.money", netlib, fmt)
crosses("Shop.main", "Netlib.show", shop, netlib)
```

A goal is a relation with a variable or a value in each place. `'crosses(F, G, shop, Q)'`
keeps only the calls that leave `shop`. Quote the goal so the shell leaves it alone.

`--explain` works here too. A `not` line in a proof means that the fact was looked for and is
not there:

```text
$ forge facts --rules queries.dl 'dead(F)' --explain
dead("Billing.unused_discount")
  dead("Billing.unused_discount")  [dead#1]
    fn("Billing.unused_discount", user, "Billing")
    not reached("Billing.unused_discount")
```

`dead#1` is the first rule for `dead`. A rule with a label shows the label instead.

A misspelt relation is an error, not an empty answer:

```text
$ forge facts --rules queries.dl 'ded(F)'
error: `ded` is read but never defined: no rule has it as its head, and the facts have no such relation
```

A rules file can hold facts of its own next to the compiler's. This one gives each module a
layer and reports calls that go up:

```
% layers.dl
layer("Shop", 3).
layer("Billing", 2).
layer("Store", 2).
layer("Netlib", 1).
layer("Fmt", 0).

[upward] bad_call(F, G) :- refs(F, G), fn(F, user, M), fn(G, user, N),
                           layer(M, A), layer(N, B), A < B.
```

```text
$ forge facts --rules layers.dl 'bad_call(F, G)'
no answers
```

## Rules that must stay true

A question you would ask again on every change belongs in `rules.dl`, at the project root.
`forge check` runs it after typechecking. Every relation named `violation`, or whose name
starts with `violation_`, must have no answers.

```
% rules.dl
% Store must not reach the network.
reaches(F, F) :- fn(F, user, _).
reaches(F, H) :- reaches(F, G), refs(G, H).
within(C, C) :- cap(_, C).
within(C, P) :- within(C, K), cap_parent(K, P).
violation_store_offline(F, G) :- fn(F, user, "Store"), reaches(F, G), cap(G, C), within(C, "IO.Network").
```

```text
$ forge check
  4.99s
checked 3 file(s) in /home/me/shop/lib
project rules hold
```

Now suppose someone makes `Store.save` call `Billing.converted`. The program still typechecks,
because `Store` declares the capability it now needs. The rule fails, and the proof shows the
way from `Store.save` to the socket:

```text
$ forge check
  4.87s
checked 3 file(s) in /home/me/shop/lib
project rules broken:
  violation_store_offline("Store.save", "Socket.connect")
    violation_store_offline("Store.save", "Socket.connect")  [violation_store_offline#1]
      fn("Store.save", user, "Store")
      reaches("Store.save", "Socket.connect")  [reaches#2]
        reaches("Store.save", "Netlib.rate")  [reaches#2]
          reaches("Store.save", "Billing.converted")  [reaches#2]
            reaches("Store.save", "Store.save")  [reaches#1]
              fn("Store.save", user, "Store")
            refs("Store.save", "Billing.converted")
          refs("Billing.converted", "Netlib.rate")
        refs("Netlib.rate", "Socket.connect")
      cap("Socket.connect", "IO.NetConnect")
      within("IO.NetConnect", "IO.Network")  [within#2]
        within("IO.NetConnect", "IO.NetConnect")  [within#1]
          cap("Socket.connect", "IO.NetConnect")
        cap_parent("IO.NetConnect", "IO.Network")
error: the project breaks its own rules
error: project rules failed (/home/me/shop/rules.dl)
```

`forge check` exits 1, so the same command guards the rule in CI and in a pre-commit hook.

**Rules that cannot run fail the check as well.** A rule that was not checked must not look
like one that holds. That covers a relation nothing defines, a facts relation written with the
wrong number of fields, a `rules.dl` with no `violation` relation, and a forge that cannot find
its `forge-march` program (see [Where the rules run](#where-the-rules-run)).

## Contracts as facts

The compiler also knows which [refinement contracts]({{ site.baseurl }}/docs/refinement-types/)
it proved. Say `Billing.total` takes and returns `{Int | _ >= 0}`:

```text
$ forge facts --obligations | grep ^obligation
obligation	0	Shop.main	precondition	proved	7
obligation	1	Shop.main	precondition	proved	7
obligation	2	Billing.total	postcondition	proved	4
obligation	3	Billing.converted	precondition	skipped	9
obligation	4	Billing.converted	precondition	proved	9
```

Each line is one contract the checker looked at: its number, the function it is in, its kind,
the verdict (`proved`, `violated`, `trusted` or `skipped`) and the line. These facts need the
z3 solver, so plain `forge facts` leaves them out. Rules that mention `obligation` get them
without the flag.

This rule finds every contract that `main` can reach and that is not proved:

```
% unproved.dl
reaches(F, F) :- fn(F, user, _).
reaches(F, H) :- reaches(F, G), refs(G, H).
open(F, G, K, V) :- reaches(F, G), obligation(_, G, K, V, _), V != proved.
```

```text
$ forge facts --rules unproved.dl 'open("Shop.main", G, K, V)'
open("Shop.main", "Billing.converted", precondition, skipped)
```

`Billing.converted` passes `cents` on to `total` without knowing that it is not negative.
Named `violation_unproved`, in `rules.dl`, the same rule keeps every contract under `main`
proved.

## Writing rules that say what you mean

Four things about the facts decide whether a rule is right.

- **`cap` holds the exact capability.** `Socket.connect` needs `IO.NetConnect`, so
  `cap(G, "IO.Network")` does not match it. Follow `cap_parent`, as the `within` rules above
  do. `forge check` prints a note when a rule names a capability that has parts and no rule
  reads `cap_parent`.
- **Names are the compiler's.** A function is `Mod.fn`. An impl method is
  `Mod.Iface$Type.method`. An actor's handler is `Mod.Actor_Message`. Print the facts and
  search them when a name does not match.
- **A method call goes through a dispatch node.** A call of `area(s)` is a `refs` to
  `Mod.area`, and `Mod.area` refers to every impl. A rule that follows `refs` reaches every
  impl the call could run, so it can report more than one run would touch, never less.
- **Quote a name that starts with a capital letter.** `Billing` alone is a variable.
  `"Billing"` is the module.

## What the rules cannot see

- **A value of unknown origin.** If a function calls a value the compiler could not trace,
  such as a function read out of a record, the facts hold an `unknown` line for it and no
  `refs` for the call. `--why-cap` says so in its answer, and `forge check` prints a note
  naming those functions. A rule that must be sure can add its own:
  `violation_untraced(F) :- fn(F, user, "Store"), unknown(F).`
- **Builtins and FFI.** A builtin is not a function. What it needs appears as a `cap` of the
  function that calls it. Foreign code is not in the facts at all.
- **Code that is not reached.** The stdlib is included only as far as your code refers to it.
- **`forge audit --why` reads declarations.** It trusts each dependency's `needs` lines;
  `--inferred` asks about what the code uses instead.

For a built program, `forge cap inspect BINARY` is the check that does not depend on any of
this: see [Capability Audit]({{ site.baseurl }}/docs/capability-audit/#auditing-a-compiled-binary).

## Rules in your own program

The engine behind these commands is the stdlib's `Datalog` module, and a March program can use
it on its own data. Write the rules as a `~dl"..."` literal and declare each relation as a
record type. The compiler then checks the rules against the types when it builds the program.

```march
mod Layers do
  needs IO.Console

  type Calls = { from : String, to : String }
  type Layer = { name : String, level : Int }
  type Upward = { from : String, to : String }
  derive Relation for Calls
  derive Relation for Layer
  derive Relation for Upward

  fn main() do
    let rules = ~dl"""
      [upward] upward(M, N) :- calls(M, N), layer(M, A), layer(N, B), A < B.
    """
    let facts =
      List.append(
        Datalog.encode_all(calls_relation(), [{ from: "web", to: "db" }, { from: "db", to: "web" }]),
        Datalog.encode_all(layer_relation(), [{ name: "web", level: 2 }, { name: "db", level: 1 }]))
    match Datalog.run(rules, facts) do
      Err(e) -> println(Datalog.error_to_string(e))
      Ok(db) ->
        let bad = upward_where(db, { from: None, to: None })
        let _ = List.map(bad, fn u -> println(u.from ++ " calls up into " ++ u.to))
        match List.head_opt(bad) do
          None -> println("layers hold")
          Some(u) ->
            match Datalog.why(db, upward_relation(), u) do
              Some(proof) -> println(Datalog.proof_to_string(proof))
              None -> println("no proof recorded")
            end
        end
    end
  end
end
```

<!-- scroll:run Layers.main() -->

```text
db calls up into web
upward(db, web)  [upward]
  calls(db, web)
  layer(db, 1)
  layer(web, 2)
```

How the pieces fit:

1. **`derive Relation for Calls`** makes the record type a relation named `calls`, with one
   column per field. It writes `calls_relation()` and `calls_where(db, pattern)`.
2. **`~dl"""..."""`** is the rule text. It is checked at compile time.
3. **`Datalog.encode_all`** turns your values into facts. **`Datalog.run`** works out what
   follows.
4. **`upward_where`** reads answers back as typed values. `None` leaves a column open, and
   `Some("web")` fixes it.
5. **`Datalog.why`** gives the proof of one answer.

A mistake in the literal is a compile error with a caret inside the text. Here `layer` is
misspelt:

```text
-- RULES -------------------------------------- layers.march

Nothing defines the relation `layers`. [dl_rule]

13 |       [upward] upward(M, N) :- calls(M, N), layer(M, A), layers(N, B), A < B.
                                                              ^^^^^^

    Did you mean `layer`?
    run `march --explain dl_rule`
```

The compiler also refuses the wrong number of columns and a column of the wrong kind, such as
a string compared with `level`. For rule text that your program reads at run time, use
`Datalog.of_string(text)`, which returns a `Result`. The full guide, with a worked access
policy, updates and typed queries, is [Datalog]({{ site.baseurl }}/docs/datalog/).

## Actors that wait for each other

`forge facts --actors` runs rules over what actors send, call and start. It lists cycles of
`Actor.call`, where each actor waits for the next and none can answer, with the code behind
each wait. It also lists messages that no code makes and actors that no code starts. The
rules are in `forge/march/actors.march`, and
[Tooling]({{ site.baseurl }}/docs/tooling/#what-the-actors-do-to-each-other) has a version
of them for your `rules.dl`.

## Which tests a change reaches

`forge test --affected` uses the same engine on a different set of facts: the graph of the
lowered test program, with a hash of each definition. Its rules are short enough to read in
one go, in `forge/march/affected.march`. The main one says that a definition is dirty if its
hash changed or if it uses a dirty one:

```
[changed] dirty(D) :- def(D, H), not was(D, H).
[uses] dirty(D) :- uses(D, E), dirty(E).
```

`forge test --affected --explain` prints the proof for each test it runs. See
[Tooling]({{ site.baseurl }}/docs/tooling/#only-the-affected-tests).

## Where the rules run

The rules run in `forge-march`, the part of forge that is written in March, on the same
`Datalog` module your programs can import. forge looks for it next to its own executable and
in `../libexec`.

| Install | Has `forge-march` |
|---|---|
| Release archive after 0.10.0 | Yes, in `libexec/` |
| Built from the repository with `dune build` | Yes, next to `forge` |
| Installed with `opam` | No |

Without it, `forge facts` still prints the facts, and `forge tree` and `forge why PACKAGE`
still work. The commands that need rules say that the program was not found. Set
`FORGE_MARCH_BIN` to its path if it lives elsewhere.

`march facts FILE...` prints the compiler's facts for single files, outside any project. It
has no `pkg`, `depends` or `module_pkg` facts.

## See also

- [Datalog]({{ site.baseurl }}/docs/datalog/): the engine, as a library for your own programs
- [Tooling]({{ site.baseurl }}/docs/tooling/#program-facts): the reference for `forge facts`
  and every relation
- [Capability Audit]({{ site.baseurl }}/docs/capability-audit/): `forge audit` in full
- [Capabilities]({{ site.baseurl }}/docs/capabilities/): what a `needs` line means
