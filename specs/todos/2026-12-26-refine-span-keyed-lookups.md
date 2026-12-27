# Refinement stage: a fifth of the time is polymorphic `compare` in table lookups

**Filed:** 2026-12-26, from the third A2 profile
(`specs/progress/2026-12-26-refine-install-shared-analysis.md`).

On a forgepm body edit (warm VC cache, zero solver calls) about 18 to 21% of the refinement
stage's samples end in the C runtime's `compare` (`do_compare_val`, `memcmp`). No caller is
above 1.5%: it is the cost of `Hashtbl` lookups keyed on `Ast.span` (a record with the file
name) and on strings, in every phase. (Call resolution, the one place that stood out, has
remembered its answers per scope since the same day.)

The span-keyed tables are the `type_map` reads in `Refine_reflect`, `Reflect_state.call_sym`
and the termination graph's site tables. A `Hashtbl.Make` over spans, with an equality that
compares the integers first and the file by identity before content, would cut the cost of a
lookup. It changes no answer if the equality is still structural. The type map is created in
`lib/typecheck`, so it is a change across libraries, which is why the third round left it.

Guard: `scripts/oracle-base.sh refine types ir`.
