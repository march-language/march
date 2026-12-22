# A dev build that cannot use the cached runtime objects compiles the runtime at -O0

**Filed:** 2026-12-21, while landing `specs/progress/2026-12-13-compile-default-dev-opt0.md`.

A plain `march --compile` compiles the program at clang `-O0` and links runtime objects that
`Runtime_archive.ensure` built at `-O2` (`runtime_opt` in `bin/main.ml`). When that cache is
not eligible, the runtime `.c` files go on the same clang command as the program and are
compiled at the program's level, `-O0`:

- a cross target (`--target linux/arm64`, ...) and every wasm target,
- `--compile-so`,
- an event-loop build (`evloop_flag`),
- `MARCH_NO_RUNTIME_CACHE=1`,
- and, in any build, the per-build sources of a signed or hot-reload binary
  (`march_sig.c`, `march_reload.c`, `march_shell.c`, `march_hcr_identity.c`) and `--ffi-c`
  sources.

So `march --compile --target linux/arm64 app.march` with no level runs on an unoptimised
allocator, GC and scheduler, which the default build is documented not to do. The CAS key
still says `O0-rtO2` for these builds. Their other key inputs (target, `--compile-so`) keep
them apart from a cached-runtime build, except `MARCH_NO_RUNTIME_CACHE`, which is not a key
input: with it set, a dev build can store an -O0-runtime binary under the key a normal dev
build reads.

`--release` and `--opt N` builds are not affected: program and runtime share one level.
`forge build --release --target T` is what deploy builds use.

Options:
1. Compile the uncached runtime sources in a separate clang step at `runtime_opt ()`, then
   link. One more process per build on those paths.
2. Make the runtime object cache eligible for cross targets (keyed on the target), which
   also speeds those builds up.
3. At least add `MARCH_NO_RUNTIME_CACHE` to the CAS key.

Test: `MARCH_ECHO_CC=1 march --compile --target linux/arm64` shows the runtime sources
compiled at `-O2`.
