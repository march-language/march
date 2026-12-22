# forge: keep the registry client, and fetch over one HTTP/2 connection (2026-12-22)

`forge deps` compiled its registry client on every run (1.4 s; 17 s with a new toolchain), then
started it once per URL, one connection each.

- **Kept client** (`forge/lib/registry_binary.ml`): `~/.march/cas/registry-client/<key>`, where the
  key covers the client's source, the compiler, and the stdlib and runtime sources. Each command
  runs its `selfcheck` once and compiles again if that fails. Clients unused for 30 days are removed.
- **Batches** (`FORGE_ACTION=fetch_many` in `forge/tasks/forge_registry.march`): up to 50 requests at
  a time on one HTTP/2 connection. The client is small on purpose: it allows no header table
  (`SETTINGS_HEADER_TABLE_SIZE` 0), reads only `:status`, and opens its windows fully at the start.
  A GET that HTTP/2 did not finish is asked again over HTTP/1.1; a POST never is.
- **Downloads** (`Dep_refetch.prefetch`): `GET .../releases/<v>/<sha256>.tar.gz`, a URL a shared cache
  can keep, and `POST .../releases/<v>/downloads`, which counts the download. A registry without
  these answers 404 and forge uses `.../download` as before. Bytes are checked against the checksum
  before they are kept, on either path.

`forge deps`, eight registry packages, empty package cache, against forgepm.org (which did not have
the new URLs yet, so downloads were still one at a time): 6.9 s before, 2.4 s after, same lockfile.

Tests: `forge/test/test_registry_fetch.ml`, against a scripted TLS server
(`registry_fixture.py`).

Not done: a download is counted even when the batched fetch of it fails, and then again by the
fallback, so a failure can count twice.
