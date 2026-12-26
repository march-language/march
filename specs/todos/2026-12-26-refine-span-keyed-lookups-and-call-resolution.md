# Refinement stage: a fifth of the time is polymorphic `compare` in table lookups

**Filed:** 2026-12-26, from the third A2 profile
(`specs/progress/2026-12-26-refine-install-shared-analysis.md`).

On a forgepm body edit (warm VC cache, zero solver calls) about 18 to 21% of the refinement
stage's samples end in the C runtime's `compare` (`do_compare_val`, `memcmp`). No caller is
above 1.5%: it is the cost of `Hashtbl` lookups keyed on `Ast.span` (a record with the file
name) and on strings, in every phase. Two places stand out a little:

- **`Refine_resolve.resolve_call_gen`**, about 6% of the stage with its callees. For every call
  the walk resolves it builds and hashes one string per enclosing module prefix and one per
  `use` at that prefix; a call of an operator, a builtin or a constructor misses at every one.
  A memo per (scope, name) would remove most of it, but `defs` is written while the gates run
  (`Refine_post`, three `Hashtbl.replace defs` sites; `Precond_infer`, one), so the memo needs
  those writes to go through one function that clears it, as `adt_ctors` does since
  2026-12-25.
- **Span-keyed tables** (`type_map` reads in `Refine_reflect`, `Reflect_state.call_sym`, the
  termination graph's site tables). A `Hashtbl.Make` over spans with an equality that compares
  the integers first and the file by identity before content would cut the per-lookup cost.
  It changes no answer if the equality is still structural; the type map is created in
  `lib/typecheck`, so it is a change across libraries.

Neither was done in the third round: each saves a few percent and touches many call sites.

Guard: `scripts/oracle-base.sh refine types ir`.
