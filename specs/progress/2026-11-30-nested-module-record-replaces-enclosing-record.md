`[P2]` A nested module's record replaces the enclosing module's record of the same name

```march
mod Main do
  mod A do
    type Info = { n : Int }
    type Wrap = { info : Info }
    mod B do
      type Info = { s : String }
    end
    fn mk() : Wrap do
      { info: { n: 5 } }     -- expected `Info` but got `Info`.
    end
  end
end
```

`A.mk` sits in the module that declares `Info = { n : Int }`, but after `mod B` the bare name
`Info` reads as B's record. Reproduced on `f5aa55ad8` (interpreter, native and `--target js`
typecheck), and unchanged by the 2026-11-30 record fixes.

Likely cause, not confirmed: `new_records` in `check_decl`'s `DMod` arm
(`lib/typecheck/typecheck.ml`) exports a public record under both `B.Info` and the bare `Info`,
and the bare key overwrites the enclosing module's entry when merged into `env.records`.

## Fixed (2026-12-12)

The suspected cause was right. `check_decl`'s `DMod` arm merges `new_records` (each public
record of the nested module under `B.Info` AND the bare `Info`) into `env.records`
preferring the new entry, so B's bare key overwrote A's. The merge now keeps the existing
entry for a bare key the enclosing scope owns (`env.own_records`: a record it declares, or
one an enclosing module declares that no nearer module redeclares); the qualified `B.Info`
is still added. A bare name the enclosing scope does not own (B's record is the only
`Info` around) is exported as before.

Test: `test_nested_record_does_not_replace_enclosing_record` (`test/test_compiler.ml`):
the todo's program plus uses of `B.Info` from A and of A's `Info` after `mod B`. Checked
on the interpreter, compiled and `--target js` by hand (all print `5`, `b`, `5`).
