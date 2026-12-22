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
Toml, Topology, Trace, UUID, Udp, VectorClock, WorkDispatch, Xml, Yaml. The old list survives
verbatim as `legacy_stdlib_module_names`: the fallback for a toolchain that finds no stdlib
directory, and the names for which no user module is ever looked for (below), so they behave
exactly as before.

Changes in `load_refs`, so no import that found a user file before binds to the stdlib now,
and none that bound to the stdlib now finds a user file (reviews of PR #1581 found both in
earlier versions, each with a silent case):
- `user_provides`: a newly recognised stdlib name still loads from the user's file when the
  resolver finds one where `find_file` looks: the conventional path in each search directory,
  then the file in each search directory's tree that declares the module. A user `mod Parser`
  in `my_parser.march` beside the entry wins (`test/imports/user_parser_shadow/`; printed the
  stdlib's `1,2` in the first version, `99,99` now). For the 58 legacy names it is always false:
  the old code never looked for them, so a `math.march` beside the entry leaves `use Math` on
  the stdlib (`test/imports/legacy_math_shadow/` prints `1.5`; the second version printed the
  user's `99.`), a `list.march` beside it leaves `use List.*` working, and
  `test/native/entry_module_named_list.march` does not replace `List` under `test/`. Whether a
  conventional legacy-named file should win is filed:
  `specs/progress/2026-12-19-legacy-stdlib-name-user-module-never-preferred.md`.
- User-file candidates are tried for every dotted prefix first. Only when none has a file and
  the whole path is a stdlib module (`use Js.Dom`) is the import left to the stdlib, so a user
  `js.march` with `mod Js do mod Dom` and a user `Parser.Extra` nested in `my_parser.march`
  still load.

Tests: `test/test_compiler.ml` (resolver group) "`use M.*` resolves for every stdlib module",
"a user module named like a stdlib module still loads from its file", "... in another file,
still loads", "a user submodule under a stdlib-named module still loads", "a user prefix of a
stdlib dotted path still loads", "a stray `mod List` beside the entry does not replace the
stdlib", "a conventional math.march / list.march beside the entry does not replace the
stdlib"; `test/dune` runs `test/imports/use_yaml_toml.march`,
`test/imports/user_parser_shadow/` and `test/imports/legacy_math_shadow/` interpreted and
compiled against their `.expected`.

Not fixed here, filed: `specs/todos/2026-12-19-use-nested-stdlib-submodule-not-found.md`
(`use Compress.Gzip`), `specs/todos/2026-12-19-glob-import-to-string-breaks-interpolation.md`,
`specs/progress/2026-12-19-legacy-stdlib-name-user-module-never-preferred.md`.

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
