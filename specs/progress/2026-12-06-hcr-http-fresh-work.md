# HTTP requests run as fresh work

Found 2026-12-06 hot-deploying forgepm (a Bastion app) to prod: the patch
activated, but every page still rendered the boot code.

## Cause

Since 2026-10-31 a closure enters the epoch that created it
(`2026-10-31-hcr-closure-creation-epochs.md`). `HttpServer.listen` builds one
pipeline closure at boot, and the app's plugs are boot-time closures too. Every
request entered epoch 1, so every boundary call resolved to the boot version.
Topology apps got ABI-checked work-entry adapters
(`2026-11-01-hcr-ci-work-entries.md`); plain `HttpServer` apps had none.

## Fix

`march_work_fresh_enter()` (runtime/march_dispatch.c) pushes a frame that
records the current epoch as `fresh` and pins it. The HTTP runtime wraps each
pipeline call in it (`march_http_call_pipeline`, all three call sites: thread
pool, `march_process_one_request`, event loop).

- A closure's apply frame (`march_frame_enter_closure`) inherits `fresh` when
  its own epoch is older.
- `march_dispatch_enter_unit` selects the version for the frame's own epoch as
  before. When the frame carries a newer `fresh`, it also selects the version
  for `fresh`. If that is the same version, or its `sig_hash` equals the old
  one's, the call takes it and the new frame moves to the fresh epoch, so
  everything below runs exactly as a new request would. If the signature
  changed, the call stays on the old version, and nested calls keep being
  checked one by one. Old code never passes arguments to an incompatible
  callee.
- Closures created inside a promoted frame still capture the frame's own
  (old) epoch, and spawns inherit it, so nothing outside the request is
  promoted.
- Builds without dispatch slots return 0 from `march_work_fresh_enter` and
  push no frame.

The comparison is per call against the newest epoch only: if the newest
version changed its ABI, an intermediate same-ABI version is not used.

## Evidence

- `test/test_hcr_closure_epoch.c` `fresh_work`: same-ABI promotion runs the
  new version in an epoch-2 frame; nested boot-time closures inherit it; an ABI
  change keeps the old version; epoch pins balance. It fails at the first
  promotion assertion with `frame_promote` disabled.
- `test/test_hcr_closure_codegen.ml` "HTTP requests run the newest same-ABI
  code": a real compiled `--hot-reload` HttpServer answers `11`, takes a
  same-signature deploy of `render`, then answers `77`, under both
  `MARCH_HTTP_EVLOOP=1` and `=0`. With promotion disabled it receives `11`.
- Runtime runners: dispatch, frames, frame unwind, closure epoch, migrate
  order, reload activate4 all pass. Compiled HTTP/HTTPS end-to-end suites: 23
  tests pass.

macOS evidence only.
