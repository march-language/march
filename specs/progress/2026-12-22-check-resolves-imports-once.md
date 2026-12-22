# `march check` shares the resolver's work across its listed files (2026-12-22)

Package A8 of `specs/plans/2026-12-21-compiler-speed-parallel-plan.md`, from the typecheck audit
(`specs/plans/audits/2026-12-21-typecheck-audit.md`, E1): a third of `march check` on forgepm was
`resolve_imports`, called once per listed file (116 files), each call walking the whole search
path.

## What was repeated

The per-file parse was already shared: the resolver's file cache (`file_cache` in
`lib/resolver/resolver.ml`, 2026-12-02) keeps each library file's parse and desugar across calls.
Counted on forgepm, 301 library files were parsed 301 times over the 117 calls. What each call
still redid, measured with stamps inside `resolve_imports` (forgepm, 117 calls, 11.1 s in all):

| Part of each call | Time over the check |
|---|---|
| explicit imports (`load_refs` of the entry: `find_file`, `user_provides`) | 1.4 s |
| discovery phase 1: read and digest every library file, `realpath` each | 3.1 s |
| the reachability fixpoint (`seed_reaches` for every seed x discovered pair) | 4.4 s |
| discovery phase 2: `load_refs` of each kept module | 3.9 s |

## The change

`Resolver.session`: memos shared by the `resolve_imports` calls of one check. `run_check_cmd`
makes one and passes it to every per-file call (`?session`). It holds:

- each file's cache entry (the read and digest), each directory's listing, each `realpath`;
- `find_file` and `user_provides`, keyed by the search path (interned to an int) and the module
  name;
- the reachability verdicts: per seed, per library file, the result of `seed_reaches`. A file is
  numbered by its position in the walk of the library directories, which the session fixes, so a
  number names the same file in every call.

Every memo is a pure function of the files on disk (which do not change during one check) and of
its key. Every per-call decision stays per call: what is loaded, reached, kept, sorted and
emitted, which errors and `[lib]` notes are reported. So each call returns what it returned
before, and the dedup pass's first-occurrence rule and the per-file attribution of resolve errors
are untouched. A call without a session (the compile path, the LSP, the REPL, the tests) gets a
fresh session for that call alone, which is the old per-call memo scope.
`MARCH_NO_RESOLVER_CACHE=1` also gets a fresh session per call.

The plan offered two shapes: one resolver call for the whole file list, or shared caches across
the calls. This is the second. One call would have had to reproduce each file's own search path
(its source directory first), its own reachability seed and its own explicit-import set, and the
order the dedup pass sees; the memos give the same speed without changing any of those.

## Evidence

- Test first: `resolver: a check session reads a shared dependency once` (run_compiler). Three
  entries sharing a dependency. Before the change it read the dependency 3 times (the assert for
  1 failed with `Received: 3`); with a session it reads every file once and parses each library
  file once, and each call's errors, decls and user files equal the separate calls' (also with
  `strict_parse`).
- Differential of `march check` (output and exit code), old binary vs new, each binary in its own
  checkout of the same tree (the compiler treats files under its own repo's `test/` specially,
  so one binary checking another tree's files differs on its own: a first attempt did that and
  produced a false red). Three parts:
  1. every file in `test/errors`, `test/test_reports`, `test/stdlib` and `forge/test` alone, and
     each of their directories as one multi-file check;
  2. with `MARCH_LIB_PATH` set, because without it the resolver discovers nothing and none of the
     changed code runs (part 1 alone stayed green under the perturbation below): each of
     `test/stdlib`, `test/test_reports`, `test/imports`, `test/session`, `test/cap_mock`,
     `examples/bastion_tests` checked whole with itself as the library path, every file of
     `test/imports` and `test/stdlib` alone with its directory as the library path, and the
     bastion, conduit, depot and march_doc libraries each checked whole;
  3. forgepm, below.

  Red first: a binary whose memoized reachability verdicts were flipped on a hit differed on 11
  of part 2's checks (bastion's library and 10 `test/imports` files) and on forgepm. Green: no
  difference anywhere (see the PR for the counts).
- forgepm (117 listed files, about 300 library files on the search path): the forge registry
  was not reachable from the session, so beacon, silo and the beacon-* packages are missing
  (depot came from its git repository) and the check ends in 188 errors, the same for both
  binaries. Output identical (3 runs each); `resolve_imports` 11.1 s -> 2.1 s; the whole check
  about 42.8 s -> 36.0 s (interleaved runs, see the PR).

## Left

The remaining 2.1 s is the per-call work that is not a pure memo: building each call's discovered
list, the fixpoint walk over memoized verdicts, the sort, and emitting the kept modules.
