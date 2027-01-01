# Refinement checker: three things found while proving the `Authority` laws

**Filed:** 2027-01-01, with `specs/progress/2027-01-01-authority-path-host-walk-laws.md`. Each was
worked around in `stdlib/authority.march`; none is fixed.

1. **A nested instance sort is not declared, and z3 rejects the question.** A function that
   returns `Result((String, Bool, Int, Option(List(String))), String)` is listed as reflected.
   Every question that mentions it fails in z3:

   ```
   (error "Invalid function declaration: unknown sort
           'M_Result$$Tup4$Str$Bool$Int$M_Option$M_List$Str$Str'")
   ```

   The question declares `M_Result$$Tup4$Str$Bool$Int$M_Option$M_List$Str` (one `$Str` short) and
   a `$Tup4$Str$Bool$Int$M_Option$M_List` whose last field is `Option(List(Elem))`. The name of an
   instance flattens its arguments, so where the list's element ends and the result's error type
   begins is read wrongly. `Result((String, Bool), String)` works.
   Reproduce: `MARCH_REFINE_Z3_ERRORS=<file>` on a lemma about such a function.
2. **A question z3 rejects is reported as `reflect-fuel`.** The row reads as "raise the fuel",
   which cannot help. A rejected question should have its own reason.
3. **A user function named like a set operator cannot be called in a refinement.** In a
   predicate, `subset(a, b)` is the checker's operator on sets, also when the module defines its
   own `subset`. The result was `unreflectable-predicate` or `sort-conflict`, depending on the
   statement. `Authority.subset` is stated through `scopes_within` for this reason. The same
   should hold for `union`, `inter`, `diff`, `member`, `empty`, `card`, `elts`, `singleton`.

Two more that are limits, not bugs, and cost time:

- A helper that takes a tuple is not unfolded when the tuple is not a visible constructor, so
  `match parse(x) do Ok(t) -> helper(t, y) end` says nothing about `helper`. Matching the tuple
  in the same function body works, and so does a declared type with a lemma per helper.
- A lemma whose body matches on a call (`match parser(x) do ...`) puts the call in the question
  at the top level, where every case of the callee is unfolded. For a large callee the question
  is not proved. A ghost projection (`fn pat_of(x) do match parser(x) do ... end end`) keeps the
  callee closed.
