# `[P2]` `use Yaml.*` and `use Toml.*` fail with "Module not found" in a plain compile (2026-12-19)

**Fixed (2026-12-19).** `lib/resolver/resolver.ml` no longer decides "the stdlib serves this
import" from a hand-kept list: `is_stdlib_module` asks `Module_registry.find_stdlib_file`, i.e.
whether some `stdlib/*.march` declares the name as its top-level `mod`. The old list named 58
modules (one misspelled: `Uuid` for `UUID`) of the 142 the stdlib declares, so 85 failed under
`use M.*`: Actor.Theory, AhoCorasick, Authority, Base64, CRDT, Check, Cli, Cluster, ClusterAuth,
ClusterConn, ClusterLoad, ClusterNode, Compress, ConsistentHash, Control, Deque, Diagnose,
Diagnostics, DistLink, DistSupervisor, Dns, Forge, Gen, GlobalPid, GlobalRegistry, Gpu, Handle,
Handshake, HashMap, Html, HttpAcme, IO, Js.Audio, Js.Canvas, Js.Dom, JsonStream, LazyNicheProbe,
LinearMap, Membership, Merkle, MlDsa, MlKem, Msgpack, NativeArray, NetFrame, NetKernel, Node,
NodeCall, NodeCert, NodeIdentity, NodeQueue, NodeRpc, NodeSend, Parallel, Parser, PeerReader,
PeerRegistry, RRB, Recon, RemoteCall, RingBuf, Scheduler, Scope, Session, Session.Theory,
SessionAP, SessionNode, ShellRender, Sigil, Signal, Simd, Socket, Swim, SwimDriver, System, Task,
Toml, Topology, Trace, UUID, Udp, VectorClock, WorkDispatch, Xml, Yaml. The list survives only as
a fallback for a toolchain that finds no stdlib directory.

Two follow-on changes in the same function: a stdlib-named import whose user file sits at the
conventional path beside the entry (or on `MARCH_LIB_PATH`) still loads that file
(`user_provides`), so a user's own `mod Parser` / `mod Node` / `mod Task` is not swallowed now
that those names count as stdlib (this also fixes the same bug for names the old list had, e.g.
a user `mod Config`); and when the whole dotted path is a stdlib module (`use Js.Dom`), its
prefix `Js` is no longer looked up as a separate file.

Tests: `test/test_compiler.ml` (resolver group) "`use M.*` resolves for every stdlib module" and
"a user module named like a stdlib module still loads from its file"; `test/dune` runs
`test/imports/use_yaml_toml.march` interpreted and compiled against `use_yaml_toml.expected`.

---

Found while testing the stdlib fuzz plan's Task 13 (PR #1572).

```
mod U do
  use Yaml.*
  needs IO.Console
  fn main() do println(Yaml.to_string(YInt(1))) end
end
```

`march u.march` (and `march test` / `march --compile --test` on `test/stdlib/test_yaml.march`)
fails with ``Module `Yaml` not found (looked for `yaml.march` in the source directory).
[import_unresolved]``. The same with `use Toml.*`. `use Json.*` works.

Cause: `lib/resolver/resolver.ml`'s `stdlib_module_names` (the list that suppresses the
not-found error for imports the bundled stdlib serves) lists `Json` but not `Yaml` or `Toml`,
and probably other stdlib modules too. `test_stdlib_march.exe` does not go through the resolver,
so the stdlib tests pass there. A file that happens to sit in a directory containing some
`yaml.march` resolves it, which hides the bug in ad hoc runs.

Fix: derive the list from the stdlib directory's `mod` declarations instead of maintaining it by
hand, or at least add every module `stdlib/` declares, with a test that `use M.*` compiles for
each.
