`[P2]` Element demands on a callback-typed parameter are never checked

Found 2026-10-18 by the independent review of the element-flow phase 0 fix
(`specs/progress/2026-10-18-relational-element-refinement-scope.md`, reviewer probe H9).
A callback parameter whose DOMAIN carries an element refinement (`g : (List({Int | _ <
5})) -> Int`) obliges nothing when the body calls it: `g(ys)` with `ys : List({Int | _ <
60})` files **zero** obligations, `--refine-report` counts nothing (not even a skip), and
`cap verified` compiles it, although `ys = [59]` breaks `g`'s contract. This is not about
relational slots: the closed `_ < 5` is unchecked too. `callback_sig_of_ty`
(`lib/refinecheck/refine_scope.ml`) builds a signature for a callback only when its
domain has a top-level refinement (`refined_param_ty`) or its codomain carries one; a
domain whose only refinement is an element slot gets no signature, so `g` enters no
`cbenv` and `visit`'s `EApp` arm finds no callee to run `check_arg_elements` against. Fix
direction: also build the signature when the domain carries an element refinement
(`elem_refinement (Some dom)`), with `param_tys = [ Some dom ]` as today, so the existing
`check_arg_elements` path obliges the actual. A slot naming a parameter of the ENCLOSING
function is then in the caller's own namespace, and `instantiate_entry` (formals
`[callback_param_name]`) records it as a skip; that is conservative and should be stated,
not silently widened.

```march
mod H9 do
  cap verified
  fn go(g : (List({Int | _ < 5})) -> Int, ys : List({Int | _ < 60})) : Int do
    g(ys)      -- 0 obligations today; should be violated
  end
end
```

Pinned as wrongly accepted by `specs/lang/refine/reject/a01_callback_param_element_demand.march`, listed in
`specs/lang/refine/known-accepted.txt` (2026-11-11). The fix removes that line.

## Fixed 2026-12-13

As the fix direction said: `callback_sig_of_ty` (`lib/refinecheck/refine_scope.ml`) now
builds a signature when the domain has a refinement anywhere inside it
(`ty_has_refinement dom`), not only at the top. The signature has `refined = []` and
`param_tys = [ Some dom ]`, so the callback enters `cbenv` and the call's existing
element check obliges the actual. Nothing else changed.

Verdicts at `g(ys)` with `g : (List({Int | _ < 5})) -> Int`:

| `ys` | verdict |
|---|---|
| `List({Int | _ < 60})` | violated ("an element of the container passed as `ys`…") |
| `List({Int | _ < 3})` | proved |
| `[1, 2, 9]` / `[1, 2, 3]` | violated / proved, per element |
| `List(Int)` | skip (`unreflectable-subject`); an error under `cap verified` |
| demand `_ < n`, `n` a parameter of the enclosing function | skip (stated, conservative) |

The obligation's callee column is the actual's name (`ys`), as for a named callee with a
variable actual. Passing such a callback on is unchanged (`callable_sig_of_actual` reads
only signatures with a top-level refined parameter).

Corpus: `a01_callback_param_element_demand` left `known-accepted.txt` and became
`specs/lang/refine/reject/s09_callback_param_element_demand.march`; `KNOWN_ACCEPTED_MAX` is 1.

Tests: group `callback-elements`, the six "a callback's element demand" cases.
