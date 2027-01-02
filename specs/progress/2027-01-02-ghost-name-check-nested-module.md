# A ghost function in a nested module took its name away from every program

**Fixed:** 2027-01-02

## What was wrong

`Ghost.alone_in_file` (`lib/desugar/ghost.ml`) said when another file's
top-level names do not count against a ghost function's name. It was true only
for a ghost function declared DIRECTLY in the one module that is its file
(`2026-12-25-ghost-name-check-own-file.md`). A ghost function in a module
nested in that one was still compared with every top-level name of the program.

So `mod CRDT do mod ORSet do ghost fn kept … end end` made a program with its
own `fn kept` fail, in `stdlib/crdt.march`, whether or not the program used
CRDT:

```
stdlib/crdt.march:2203:13: error: `kept` is ghost code, but another declaration
visible here is also named `kept`, so its calls cannot be told apart and erased.
[ghost_misuse]
```

Found by five native fixtures (`shown`, `kept` three times, `counts`) and the
WebSocket end-to-end server test, which has `fn kept()`.

## The fix

`alone_in_file` also accepts ghost code (a `ghost fn`, or a function with
ghost parameters) declared in a module nested in the file's one top-level
module, when no expression of the file names it bare outside the modules that
declare ghost code of that name and the modules nested in them.

Why that is enough. Erasure keys a bare name on the file alone
(`classify`: `bare_files`), so what must hold is: every bare `f` of the file
that erasure treats as ghost really means a ghost `f`.

- A bare `f` inside a module that declares ghost `f`, or nested in one, means a
  declaration of an enclosing module of the same file (lexical scope,
  innermost first). That declaration is ghost: a non-ghost `f` anywhere in the
  file is a collision by itself (`file_names`, unchanged), and two ghost
  declarations of one name must agree on their ghost parameters
  (`check_names`, unchanged).
- A bare `f` anywhere else in the file could mean another file's top-level `f`
  or an import. The rule refuses that case: the collision is reported as
  before.

The search for a bare name ignores locals, so a local that shadows `f` outside
the declaring module also keeps the collision (conservative). A name written
only in a refinement is not an expression erasure sees, and is not looked at.
A lemma keeps the old rule.

## Tests

`test/test_refine_ghost.ml`, six cases named "nested ghost fn: …":

- a program with its own `held` next to a library's nested ghost `held`
  checks, and prints 10 interpreted and compiled (7 is its own `held`);
- the emitted LLVM IR holds `Box.bump` and no `Box.held`;
- a program with its own `kept`, `shown` and `counts` uses `CRDT.ORSet` and
  `CRDT.GCounter` and prints the right values;
- a sibling module that names `held` bare: still `ghost_misuse`;
- the file's own module naming `held` bare: still `ghost_misuse`;
- two nested modules that each declare ghost `held`: accepted.

The compiler from before the change refuses the first program with
`ghost_misuse` (checked by hand with a build of the earlier commit).
