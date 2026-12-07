`[P1]` A test build charged the test module for every capability the program uses (2026-12-06)

Found on sigil and scroll with 0.9.0: `forge test` rejected a test module with `cap_ceiling`
("Module `TestMd` uses `IO.NetListen` but does not declare `needs IO.NetListen`") although its
tests are pure Markdown rendering. `forge fix` then added the line, and five more.

**Cause.** A test build routes each call of an interceptable IO builtin through a generated
wrapper (`__march_dispatch_http_server_set_timeouts`, `lib/tir/mock_dispatch.ml`), injected by the
driver into the entry file under a bare name. `Cap_attrib.attribute` charged the wrapper as
itself: a bare name's owner is the entry module, which is never transparent. So the capability of
every builtin reachable anywhere in the program (sigil's dev server in `Serve`, kept alive as a
user function) landed on the test module, whatever the tests call. A release build has no wrapper
and charges the caller.

**Done.** Attribution sees through a dispatch wrapper (`Io_ops_gen.is_dispatch_name`) to its
callers, so a test build charges what a release build does; a wrapper nothing non-transparent
reaches names its callers' modules, as a release build names the stdlib module the call is
written in.

A test file still RUNS under its module's `needs` line (specs/lang/capabilities.md, "The REPL and
tests"): a test that really performs IO needs the line at run time. Only the compile-time demand
for capabilities the test never reaches is gone.

Tests (`test/test_cap_ceiling.ml`): "test build: the library is charged, not the test module" and
"test build: a library missing its needs is still caught".
