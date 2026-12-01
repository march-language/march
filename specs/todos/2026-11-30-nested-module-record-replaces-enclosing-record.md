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
