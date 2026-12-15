`[P3]` The JS target cannot build `Logger.with_scope` / `with_fields` / `field_count` (2026-11-25)

`march --target js` refuses a program that calls `Logger.with_scope` (or `with_span`,
`with_fields`, `field_count`): the builtins `logger_add_field`, `logger_field_count` and
`logger_pop_to_depth` have no JavaScript implementation, and js_emit's allowlist stops the
build with "builtin `logger_add_field` has no JavaScript-target implementation".

Split out of 2026-11-11-logger-with-scope-thunk-arity.md (now in progress/), whose owner
decision asked to "map `logger_pop_to_depth` on the JS target". That one builtin is not
enough: the field stack it pops is filled by `logger_add_field` and read by
`logger_field_count` / `logger_get_fields`, none of which exist on JS.

Fix: a field stack in runtime/march_runtime.mjs with the three builtins mapped in
lib/tir/js_emit.ml (call arm, `runtime_uses`, the wrapper shim), and whatever
`logger_get_fields` / the dispatch path needs for the fields to appear in output. Test: the
with_scope repro from the progress file under `--target js` and node: `1` then `0`.


## Fixed (2026-12-14)

The todo named three builtins (`logger_add_field`, `logger_field_count`,
`logger_pop_to_depth`), but none of the sixteen `logger_*` builtins
`stdlib/logger.march` calls had a JS implementation, so even `Logger.info` was refused
(`logger_dispatch`).

Fix: a "Logger" section in `runtime/march_runtime.mjs` with all sixteen, ported from the
interpreter's (`lib/eval/eval_builtins.ml`) and checked against the C runtime's: level
Info by default, per-module overrides, a newest-first field stack, named appenders newest
first, and with none registered `[LEVEL] msg {k=v, ...}` on stderr. `lib/tir/js_emit.ml`
maps the names to `march_<name>`.

Test: test_codegen "Logger logs the same lines (interp, compiled, JS)" runs one program
on the three engines (with_scope then field_count `1` then `0`, with_fields, levels, a
module level, an appender). Compared as sorted lines: the native logger buffers stderr
until exit, so the order across stdout and stderr differs by engine. Checked by hand that
each stream is byte-identical on all three.
