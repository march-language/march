# Termination graph: a stdlib body's bare name no longer reaches the entry file's top level

From `specs/todos/2026-10-28-termination-diverges-gaps.md` (the item is removed there).

The graph (`Refine_term.build`) resolves a bare name lexically, out to the top level, and
the entry file's declarations sit at that top level. So `List`'s `impl Show`, calling
`show(h)` on an element, got an edge to a user's `fn show`. With
`fn show(s : Set(Int)) : String do to_string(Set.to_list(s)) end` (as in
`test/native/set_ops_shared_comparator.march`), `show` came out a recursive unit:
`term ? none mutual … show top scc=3 cert=unproved:no-int-parameter`. There is no such
cycle at run time.

Fix: while the walked declaration is in a prepended stdlib file (`file_is_stdlib`, and
not the entry itself, which `--stdlib-source` also registers as stdlib):

- a key that only non-stdlib files declare is hidden from `lookup` (`hidden_from_lib`),
  so the name goes on to interface dispatch, as it does with no user function of that
  name;
- a key that one stdlib file and some user file both declare means the stdlib one
  (`lib_decl`), the mirror of the existing own-file rule for user code.

Now `--termination-report` on that fixture says `0 recursive units`.

Test: "a stdlib body's bare name does not reach the entry file's top level" in
`test/test_refine_term.ml` (group `termination-report`), run through the driver because
the unit tests prepend no stdlib. Seen failing without the fix.
