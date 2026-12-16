# forge audit compares grants entry by entry, as text

Logged 2026-11-23 by ocap phase 6, Task 7 (concern 1).

`Cmd_audit.diff_grants` compares a dependency's recorded grant with its current one as two
lists of strings. A widened or removed grant is an escalation (exit 1); a narrowed or newly
added grant is not. Because entries are compared as text, replacing `IO.Network` with the
narrower `IO.NetConnect("a.test")` is reported as a new entry, `its grant now ALSO allows:
IO.NetConnect("a.test")`, and fails the audit, although the dependency's authority shrank. The
same holds for reordered scope options or a path written with a trailing `/`. This errs toward
review, never toward silence.

What to do: parse both grants (`Dep_grants.parse_scope_text`) and compare them as scopes,
using the scope-containment test the compiler uses for `needs` (`Cap_scope.within`,
`Host_scope`, `Name_scope`): an entry is new only when no recorded entry contains it. Keep
the text form in `forge.caps.lock`.

## Fixed (2026-12-16)

`Cmd_audit.diff_grants` asks `grant_entry_covered` whether an entry is new: it is not when the
other side writes it, or when every scope it names is covered by a scope of some entry there.
Entries are parsed with `Dep_grants.parse_scope_text` and compared with
`Capture_set.scope_covers`, the containment test the capture pass uses for `needs` (the
capability lattice, then `Cap_scope.scope_subsumes`, the host-pattern cover or
`Name_scope.subsumes` on the scope argument). An entry that does not parse is compared as text,
so it still errs toward review. `forge.caps.lock` keeps the text form.

Now: `IO.Network` to `IO.NetConnect("a.test")` reports only "its grant no longer allows:
IO.Network" and exits 0; a trailing `/` or reordered `methods(...)`/`no_redirects` options is no
change. The reverse direction, a parent directory and another host still escalate.

Test: `forge/test/test_forge_grants.ml`, "diff: widened grant escalates" (new cases; fails
without the fix).
