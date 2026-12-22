# `[P3]` REPL: two stdlib types with the same short name are still one type (2026-12-22)

Left over from PR #1609 (`specs/progress/2026-12-20-same-short-name-types-unified.md`), which
gave colliding stdlib variants their own identities in `march --check` / `--compile` / `march FILE`.
The REPL never got them, in JIT or interpreter mode. At the prompt:

    march(1)> fn describe(e : Config.Error) : String do
                match e do
                  Config.KeyMissing(_) -> "missing"
                  _ -> "other"
                end
              end
    march(2)> describe(Compress.InvalidInput("x"))
    = "other"

`:load`ing a file with the same function and `fn bad() : String do
describe(Compress.InvalidInput("x")) end` is accepted too, and `bad()` answers "other";
`march --check` on that file says "expected `Config.Error` but got `Compress.Error`". A type
typed at the prompt behaves the same way: after `type Level = L1 | L2`, `L1` is accepted
where a function takes `Logger.Level`. The browser REPL checks its inputs the same way
(`js/march_browser.ml`, `check_item_types`); not tried there.

## Cause

`Typecheck_nominal.compute` runs at the start of a whole-module check
(`Typecheck.check_module_core`). The REPL builds its stdlib env with `preregister_stdlib_types`
(constructors registered under the bare type name) and one `check_decl` per stdlib module,
and checks each input with `check_decl` / `infer_expr`, so nothing calls it.

## Fixed already (2026-12-22)

Nested whole-module checks did call it (the stdlib prelude's on a session that builds the
prelude, and the capability check of any `mod` typed at the prompt) and left their answers
behind. After that the function above was REFUSED ("expected `Error` but got `Config.Error`"),
since the annotation read the identity and the constructors the bare name. Those checks now
run inside `Typecheck_nominal.isolated`. Tests: `test/test_jit.ml` "Config.Error after a typed mod".

## What a fix needs

1. Stdlib env: run `compute` over the stdlib declarations first, use `decl_identity` in
   `preregister_stdlib_types`, and store `Typecheck.stdlib_seed` beside the cached env, as
   `get_stdlib_tc_env` in `bin/main.ml` does. (Or take that env as the REPL's.)
2. Each input: run `compute` on it with the seed before checking it. Prompt inputs have
   distinct spans (`<repl-N>`), so the span-keyed answers of earlier inputs can be kept, and
   must be: the JIT checks a generic prompt function again in later fragments.
3. Types the session declared: `compute` counts declarations in the module it is given. A
   later `mod B do type Note ... end` must not rename the `Note` an earlier `mod A` already
   put in the env under its bare name, so earlier declarations have to go in with the
   identity they were given, not be counted again. This is the part that made it more than a
   contained change: `compute` has no input for it.
4. The same for the browser REPL.

Done when both transcripts above are refused with the batch message, in both REPL modes and
through `:load`, and `describe(Config.KeyMissing("x"))` still works after a typed `mod`.
