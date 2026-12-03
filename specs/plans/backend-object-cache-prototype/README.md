# Backend object cache prototype (throw-away)

Scripts behind `specs/plans/incremental-codegen-cas-baseline-4.md`. They test the ideas in
`specs/plans/precompiled-stdlib-plan.md` **without changing the compiler**: compile a program
once, split its `.ll` text into a stdlib unit and a user unit, compile each with `clang -c`, link
with the compiler's own link command, and compare. Not used by CI or tests. `exp2.sh`'s edit
kinds are the hit-rate test for the plan's S3 (object cache); delete this directory once S3 lands.

Needs a built compiler and forge (`dune build bin/main.exe forge/bin/main.exe`), the staged runtime,
`clang`, `python3`, and GNU `time` at `/usr/bin/time`.

| Script | What it does |
|---|---|
| `split_ll.py` | `classify` (provenance table → stdlib/user), `split` (`.ll` → `stdlib.ll` + `user.ll`, stdlib unit in sorted symbol order, external globals declared rather than defined in it), `fnbodies` |
| `refine_classes.py` | Classifies what provenance misses: drop glue, actor glue, `$clo_wrap`, eq helpers, shared entry points |
| `split_run.sh DIR NAME OPT` | Split, compile, link and run one program; diff monolithic vs split output. `DIR` needs `NAME.ll`, `prov.out` (`--dump-provenance`) and `err.txt` (`MARCH_ECHO_CC=1`) from one `--compile` |
| `exp.sh OPT OUT` | Stages `examples/topology_app`, does three leaf edits, keeps stamps, `.ll`, clang command and provenance |
| `exp2.sh OUT` | Stdlib-unit stability under seven kinds of user edit |
| `core_closure.py LL PROV CLASSES` | What a stdlib-only compile would contain: functions reachable from monomorphic stdlib functions, by count and IR bytes |
| `unit_stability.py BASE.ll BASE.prov NEW.ll NEW.prov` | Groups functions by source module and counts how many per-module units change between two builds, before and after per-unit renumbering |
| `why_diff.py BASE.ll NEW.ll` | Why two stdlib units differ: added/removed/changed functions, and which changes survive per-function renaming of locals, labels and numbered globals |

Known limits: the prototype splits a whole-program emission, so every unit carries the whole
program's atom table, function table and drop registrations. The real per-unit emitter (P1) has to
handle those itself. Classification uses name heuristics where provenance is missing.
