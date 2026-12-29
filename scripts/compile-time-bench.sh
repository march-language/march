#!/usr/bin/env bash
# compile-time-bench.sh — where does a `march --compile` spend its time, and
# what does an EDIT cost once the caches are warm?
#
# This is B0 of specs/plans/incremental-codegen-cas-plan.md: the measurement
# that decides whether the incremental-compilation half of that plan is worth
# building.  It records nothing the compiler does not already print — it drives
# `--timings` (the `[timings]` stamps in bin/main.ml and Contract_pipeline) over
# a small corpus under a set of cache states and edit kinds, and folds the
# stamps into three buckets:
#
#   front end           parse … typecheck            (t[typecheck])
#   whole-program TIR   lower … opt, alloc-contract,  (t[cas-hash] - t[typecheck])
#                       unwind, cas-hash
#   back end            llvm-emit + clang            (t[clang] - t[cas-hash])
#
# The back end is exactly LLVM emission plus clang, the work B3-B5 would split.
# The middle bucket ends at the post-TIR cache lookup, so a tir-hit row has it
# in full.  Until 2026-10-07 the buckets were cut at `opt` instead, and the
# back end also held `alloc-contract` (the @[no_alloc] allocation-contract
# analyses) and `cas-hash` (the CAS SCC build + Merkle hashing).  On
# topology_app those were ~5.7 s of an 18.8 s compile before two quadratic
# name scans in them were fixed (lib/cas/scc.ml, Alloc_contract.decl_of).  The
# TSV's post_opt_ms column is t[cas-hash] - t[opt], so the old buckets are
# tir - post_opt and back + post_opt; the summary prints both tables.  With a
# compiler older than the `cas-hash` stamp the cut falls back to `opt` and
# post_opt_ms is empty.  A row's wall minus its stamped buckets is process
# start-up, the artifact copy, and (on a miss) the CAS store.
#
# Scenarios, per corpus program:
#
#   cold      fresh $HOME (no stdlib AST/tcenv cache, no runtime .o cache) AND
#             a fresh project dir (no .march/cas): what a new clone pays
#   warm      same source again, caches warm: expected source-level CAS hit
#   comment   a comment appended: expected post-TIR hit (same TIR, new digest)
#   leaf      a body-only edit to one function
#   sig       a function renamed at its definition and all call sites
#   field     a record type gains a field (layout change)
#
# Every run of an edit scenario applies a DIFFERENT edit (x + 2, then x + 3;
# one extra field, then two), so each run is a fresh miss against the warm
# cache instead of a hit on the previous run's artifact.
#
# `sig` and `field` need the compiler to still accept the edited program, so
# they run only on bench/compile_time_probe.march, which carries `-- BENCH:*`
# marker lines for exactly this.  tree_transform and topology_app get `leaf`
# through a known literal (the plan's gate is stated on topology's leaf edit),
# and no `sig`/`field`.  The table prints `n/a`
# for the rest rather than pretend.
#
# Two more corpora measure the loops a developer actually sits in:
#
#   test     test/stdlib/test_dataframe.march under `--compile --test`, the
#            compile `forge test` runs.  Scenarios cold, warm, comment, and
#            rename_test (one test's name string changes) and add_test (one
#            new test).
#   forgepm  a forge APPLICATION, driven through `forge build` and `forge
#            test`: `--corpus forgepm --forgepm-dir DIR`.  DIR is never
#            edited: it is copied (with every dependency forge.lock names,
#            from --deps-from, default ~/.march/cas/deps, and every `path =`
#            dependency) into the work dir, and built under a private HOME
#            with FORGE_OFFLINE=1.  The copy drops DIR's `.march-version` pin
#            so forge runs the `march` on PATH, which here is a logging
#            wrapper around --march: it times each compiler call forge makes
#            (`forge build` runs the check and the compile side by side) and
#            adds `--timings` to the compile.  `march check` prints no stamps
#            (specs/todos/2026-12-21-march-check-has-no-timings.md), so a
#            check row has wall, cpu and rss only.  Scenarios:
#              cold       fresh HOME and fresh copy
#              noop       nothing changed since the last build
#              edit_body  a literal added inside reserved_names(), in
#                         lib/forgepm/packages/name_policy.march
#              edit_sig   is_reserved (same file) gains a parameter its body
#                         uses, and every `NamePolicy.is_reserved(...)` caller
#                         in lib/ and test/ passes it
#              edit_type  the Email record (lib/forgepm/mail/email.march)
#                         gains a field, filled at its two construction sites
#                         (Email.new and lib/forgepm/mail/email_json.march)
#            Each is timed under both drivers, interleaved within a run
#            (scenario by scenario, build then test), so the two share the
#            machine's drift.  --scenarios cold,noop,... limits the set, and
#            --drivers build (or test; default build,test) the drivers.
#            `--opt 0` is the dev build, `--opt 2` adds `--release`.
#
# Rows for these corpora use the columns after post_opt_ms: `driver` (march,
# forge-build, forge-test), `step` (compile or check for one compiler call,
# other for forge's remaining compiler calls summed, total for the whole forge
# command), `rc`, `start_ms` (when the call began,
# from the start of the forge command), `rss_kb` and `stamps` (the raw
# cumulative `[timings]` stamps, `label=ms;...`) and `layer` (what became of
# the dependency typecheck layer: hit, built, off, or none).  The summary ends with one
# line per corpus saying which of check and compile was longer.
#
#            Before the first timed run each driver gets two untimed body
#            edits: the first makes the dependency typecheck layer
#            (specs/features/typecheck-layer.md), the second uses it.
#            The harness's own variables are CTBENCH_*, not MARCH_*: every
#            MARCH_* variable is in that layer's key.
#            On 4 or more CPUs the compiler runs its proofs beside code
#            generation, and the harness measures that: `front` is then
#            inference alone, and the `proofs` stamp is when the proofs ended.
#            MARCH_PROOF_OVERLAP=0 in the environment measures the other mode.
#
# Exit status: 1 when any scenario failed to build, or when a compile or check
# after an edit did not use the dependency typecheck layer (each is named),
# whatever else ran.
#
#   scripts/compile-time-bench.sh                       # all corpora, --opt 2, 3 runs
#   scripts/compile-time-bench.sh --opt 0 --corpus small
#   scripts/compile-time-bench.sh --runs 5 --out /tmp/ct.tsv
#   scripts/compile-time-bench.sh --opt default --corpus small --check-target
#
# `--opt default` passes no level: the build a plain `march --compile` (and a
# dev `forge build`) makes, the program at -O0 and the cached runtime at -O2.
# `--check-target` compares that build against the small-program compile-time
# target (specs/benchmarks.md, "Compile time"): it needs `--opt default` and a
# corpus with the small program, and exits 1 when the leaf-edit median misses
# it.  The target is CPU time on an idle machine; a loaded one inflates it, so
# a miss under load is not yet a regression (the check prints `uptime`).
#
# cpu_ms is user+sys of the compiler and the clang it waits for (/usr/bin/time
# -p).  The pipeline is sequential, so on a quiet machine wall ~= cpu; on a
# loaded one wall (and every bucket, which comes from wall-clock stamps) is
# inflated and cpu_ms is the number to trust.
#
# Output: a TSV of every run (default bench/results/<date>-compile-time-<arch>.tsv)
# and a median table on stdout.  Commit a baseline once, as
# specs/plans/incremental-codegen-cas-baseline.md, not as a running count.
#
# Interpreting the table against the plan's gate (§3 criterion 1): if for the
# edit scenarios at --opt 2 the back-end bucket is under ~60% of the compile,
# the unit-split/object-cache phases (B3–B5) are not where the time is.  back%
# is the back end's share of the stamped buckets, back%w its share of wall.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
EXE="${CTBENCH_EXE:-$ROOT/_build/default/bin/main.exe}"
FORGE="${CTBENCH_FORGE:-$ROOT/_build/default/forge/bin/main.exe}"
FORGEPM_DIR=""
DEPS_FROM="${HOME:-}/.march/cas/deps"
SCENARIOS=""
DRIVERS="build,test"
# Per-corpus extra compiler flags (topology_app needs its --topology digest).
EXTRA_FLAGS=()
OPT=2
CORPUS=all
RUNS=3
OUT=""
KEEP=0
CHECK_TARGET=0
# The small-program target: a body-only edit to bench/compile_time_probe.march
# (51 lines), warm caches, default dev build, median compiler+clang CPU time.
TARGET_LEAF_CPU_MS="${CTBENCH_TARGET_MS:-1000}"
while [ $# -gt 0 ]; do
  case "$1" in
    --opt)    OPT="$2"; shift 2 ;;
    --corpus) CORPUS="$2"; shift 2 ;;
    --forgepm-dir) FORGEPM_DIR="$2"; shift 2 ;;
    --deps-from)   DEPS_FROM="$2"; shift 2 ;;
    --scenarios)   SCENARIOS="$2"; shift 2 ;;
    --drivers)     DRIVERS="$2"; shift 2 ;;
    --runs)   RUNS="$2"; shift 2 ;;
    --out)    OUT="$2"; shift 2 ;;
    --march)  EXE="$2"; shift 2 ;;
    --keep)   KEEP=1; shift ;;
    --check-target) CHECK_TARGET=1; shift ;;
    -h|--help) awk 'NR==1{next} /^#/{sub(/^# ?/,""); print; next} {exit}' "$0"; exit 0 ;;
    *) echo "unknown arg: $1 (try --help)" >&2; exit 2 ;;
  esac
done

[ -x "$EXE" ] || { echo "FATAL: $EXE not built. Run: dune build --root . bin/main.exe" >&2; exit 2; }
command -v python3 >/dev/null || { echo "FATAL: python3 is required (timestamps, medians)" >&2; exit 2; }
case "$DRIVERS" in build|test|build,test) ;; *) echo "FATAL: --drivers must be build, test or build,test" >&2; exit 2 ;; esac
DRIVER_LIST="${DRIVERS//,/ }"
case "$CORPUS" in small|bench|topology|test|forgepm|all) ;; *) echo "FATAL: --corpus must be small|bench|topology|test|forgepm|all" >&2; exit 2 ;; esac
# OPT_ARGS is what every compile passes: nothing for `--opt default`.
case "$OPT" in
  default) OPT_ARGS=() ;;
  [0-3])   OPT_ARGS=(--opt "$OPT") ;;
  *) echo "FATAL: --opt must be 0-3 or default" >&2; exit 2 ;;
esac
if [ "$CHECK_TARGET" = 1 ]; then
  [ "$OPT" = default ] || { echo "FATAL: --check-target measures the default build; pass --opt default" >&2; exit 2; }
  case "$CORPUS" in small|all) ;; *) echo "FATAL: --check-target needs --corpus small (or all)" >&2; exit 2 ;; esac
fi

ARCH="$(uname -m)"; DATE="$(date +%Y-%m-%d)"
if [ -z "$OUT" ]; then mkdir -p "$ROOT/bench/results"; OUT="$ROOT/bench/results/$DATE-compile-time-$ARCH.tsv"; fi
TMP="$(mktemp -d "${TMPDIR:-/tmp}/march-ctbench.XXXXXX")"
# Every way out of the script goes through on_exit: it names each scenario
# that failed to build and turns a zero exit status into 1 when there is one.
STARTED=""        # corpora run_corpus began (each must reach its `warm` rows)
SETUP_FAILED=""   # failures with no TSV row: staging, warm-up, an edit recipe
on_exit() {
  local rc=$? failed=""
  if [ -f "$OUT" ]; then
    failed="$(awk -F'\t' -v started="$STARTED" '
      NR > 1 && $5 == "fail" { k = $1 "/" $2 ($12 != "" && $12 != "march" ? "/" $12 : "") " run " $3; if (!(k in seen)) { seen[k] = 1; print k } }
      NR > 1 && $2 == "warm" { warm[$1] = 1 }
      END { n = split(started, s, " "); for (i = 1; i <= n; i++) if (!(s[i] in warm)) print s[i] "/warm-up" }' "$OUT")"
  fi
  # A warm step measures nothing useful if the dependency typecheck layer was
  # not used: real builds use it from the third edit on.
  local cold_layer=""
  if [ -f "$OUT" ]; then
    cold_layer="$(awk -F'\t' '
      NR > 1 && $12 ~ /^forge-/ && $2 ~ /^edit_/ && $5 != "fail" && $18 != "" && $18 != "hit" {
        print $1 "/" $2 "/" $12 "/" $13 " run " $3 " (layer: " $18 ")" }' "$OUT")"
  fi
  if [ -n "$cold_layer" ]; then
    echo "NOT WARM: the dependency typecheck layer was not used in:" >&2
    printf '%s\n' "$cold_layer" | sed 's/^/  /' >&2
    [ $rc -ne 0 ] || rc=1
  fi
  [ -z "$SETUP_FAILED" ] || failed="$failed
$SETUP_FAILED"
  failed="$(printf '%s\n' "$failed" | sed '/^$/d')"
  if [ -n "$failed" ]; then
    echo "FAILED to build:" >&2
    printf '%s\n' "$failed" | sed 's/^/  /' >&2
    [ "$KEEP" = 1 ] || echo "(re-run with --keep to keep the logs in the work dir)" >&2
    [ $rc -ne 0 ] || rc=1
  fi
  [ "$KEEP" = 1 ] || rm -rf "$TMP"
  exit $rc
}
trap on_exit EXIT
echo "work dir: $TMP" >&2

ms_now() { python3 -c 'import time;print(int(time.time()*1000))'; }

printf 'corpus\tscenario\trun\topt\tstatus\ttotal_ms\tfront_ms\ttir_ms\tback_ms\tcpu_ms\tpost_opt_ms\tdriver\tstep\trc\tstart_ms\trss_kb\tstamps\tlayer\n' > "$OUT"

# ── one compile ──────────────────────────────────────────────────────────────
# compile_once <home> <projdir> <src> <corpus> <scenario> <run>
# Runs from <projdir> (so the CAS lives in <projdir>/.march) with HOME=<home>
# (so the stdlib caches and runtime .o cache live there).  Parses the
# `[timings]` stamps into the three buckets.  Status is one of:
#   miss     full pipeline ran (clang stamp present)
#   tir-hit  stamps present up to opt, no llvm-emit/clang: post-TIR CAS hit
#   src-hit  no stamps at all: the source-level CAS exited before parsing
#   fail     non-zero exit (stderr kept in the work dir)
compile_once() {
  local home="$1" proj="$2" src="$3" corpus="$4" scen="$5" run="$6"
  local err="$TMP/$corpus.$scen.$run.err" out="$proj/out.bin"
  rm -f "$out"
  local t0 t1 rc
  t0=$(ms_now)
  ( cd "$proj" && HOME="$home" /usr/bin/time -p "$EXE" --compile ${OPT_ARGS[@]+"${OPT_ARGS[@]}"} --timings ${EXTRA_FLAGS[@]+"${EXTRA_FLAGS[@]}"} "$src" -o "$out" ) \
    >/dev/null 2>"$err"
  rc=$?
  t1=$(ms_now)
  local total=$((t1 - t0))
  local status front tir back post stamps=""
  if [ $rc -ne 0 ]; then
    status=fail; front=""; tir=""; back=""; post=""
    echo "  FAIL: $corpus/$scen run $run (rc=$rc), see $err" >&2
  else
    # Stamps are cumulative seconds since just before parsing.
    read -r status front tir back post stamps < <(python3 - "$err" <<'PY'
import builtins, re, sys
t = {}
# Every result line also carries the raw stamps, `label=ms;...`, in order.
def print(*a): builtins.print(*a, ";".join(f"{k}={int(round(v * 1000))}" for k, v in t.items()) or "-")
for line in open(sys.argv[1], errors="replace"):
    m = re.match(r"\[timings\]\s+([0-9.]+)s\s+(\S+)", line)
    if m:
        t[m.group(2)] = float(m.group(1))
def ms(x): return str(int(round(x * 1000)))
if not t:
    print("src-hit", "-", "-", "-", "-"); sys.exit()
fe = t.get("typecheck")
opt = t.get("opt", t.get("escape", t.get("perceus", t.get("lower"))))
# The middle bucket ends at the post-TIR cache lookup (`cas-hash`); fall back
# to `opt` for a compiler that predates that stamp.
mid_end = t.get("cas-hash", opt)
post = ms(t["cas-hash"] - opt) if ("cas-hash" in t and opt is not None) else "-"
if fe is None or mid_end is None:
    # Something unexpected; report what we have as a miss with blanks.
    print("miss", ms(fe) if fe else "-", "-", ms(t["clang"] - fe) if ("clang" in t and fe) else "-", "-"); sys.exit()
if "clang" not in t:
    print("tir-hit", ms(fe), ms(mid_end - fe), "-", post); sys.exit()
print("miss", ms(fe), ms(mid_end - fe), ms(t["clang"] - mid_end), post)
PY
)
    [ "$front" = - ] && front=""; [ "$tir" = - ] && tir=""; [ "$back" = - ] && back=""; [ "$post" = - ] && post=""
    [ "$stamps" = - ] && stamps=""
  fi
  local cpu
  cpu=$(awk '$1=="user"||$1=="sys"{s+=$2} END{if (NR) printf "%d", s*1000}' "$err")
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\tmarch\tcompile\t%s\t\t\t%s\t\n' \
    "$corpus" "$scen" "$run" "$OPT" "$status" "$total" "$front" "$tir" "$back" "$cpu" "$post" "$rc" "$stamps" >> "$OUT"
  printf '  %-9s %-8s run %s  %-7s total %6s ms  fe %6s  tir %6s  be %6s  cpu %6s  post-opt %6s\n' \
    "$corpus" "$scen" "$run" "$status" "$total" "${front:--}" "${tir:--}" "${back:--}" "${cpu:--}" "${post:--}" >&2
}

# ── edit recipes ─────────────────────────────────────────────────────────────
# Each takes <file> <k> and rewrites <file> in place so that run k differs from
# run k-1 (fresh miss).  They edit a COPY in the project dir, never the repo.
edit_comment() { printf '\n-- bench: comment edit %s\n' "$2" >> "$1"; }

# probe: `x + 1 -- BENCH:LEAF`  →  `x + (1+k) -- BENCH:LEAF`
edit_leaf_probe() {
  local n=$((1 + $2))
  sed -i.bak -E "s/x \+ [0-9]+ -- BENCH:LEAF/x + $n -- BENCH:LEAF/" "$1" && rm -f "$1.bak"
}
# tree_transform: `Leaf(n + 1)` in inc_leaves  →  `Leaf(n + (1+k))`
edit_leaf_tree() {
  local n=$((1 + $2))
  sed -i.bak -E "s/Leaf\(n \+ [0-9]+\)/Leaf(n + $n)/" "$1" && rm -f "$1.bak"
}
# topology_app: the `{ factor: 10 }` literal Back.start returns  →  `{ factor: 10+k }`
edit_leaf_topology() {
  local n=$((10 + $2))
  sed -i.bak -E "s/\{ factor: [0-9]+ \}/{ factor: $n }/" "$1" && rm -f "$1.bak"
}
# probe: rename sig_target (definition + every call site) to sig_target_vK
edit_sig_probe() {
  # No \b: BSD sed (macOS) lacks it.  Every occurrence is followed by `(` or
  # whitespace, and the optional group swallows a previous run's suffix.
  sed -i.bak -E "s/sig_target(_v[0-9]+)?/sig_target_v$2/g" "$1" && rm -f "$1.bak"
}
# probe: Box gains k extra Int fields, and its one construction site fills them.
edit_field_probe() {
  local k="$2" tyfields="" initfields="" i
  for i in $(seq 1 "$k"); do tyfields="$tyfields, p$i : Int"; initfields="$initfields, p$i: 0"; done
  sed -i.bak -E "s/type Box = \{ v : Int, w : Int[^}]*\} -- BENCH:FIELD_TYPE/type Box = { v : Int, w : Int$tyfields } -- BENCH:FIELD_TYPE/" "$1" \
    && sed -i.bak -E "s/let b = \{ v: use_a\(xs\), w: 7[^}]*\} -- BENCH:FIELD_INIT/let b = { v: use_a(xs), w: 7$initfields } -- BENCH:FIELD_INIT/" "$1" \
    && rm -f "$1.bak"
}
# test_dataframe: the first test's name string gains a suffix.
edit_rename_test() {
  sed -i.bak -E "s/^  test \"empty DataFrame has zero rows and columns\" do$/  test \"empty DataFrame has zero rows and columns (bench $2)\" do/" "$1" && rm -f "$1.bak" \
    && [ "$(grep -c "(bench $2)\" do$" "$1")" = 1 ]
}
# test_dataframe: one new test, first in the `empty` describe block.
edit_add_test() {
  awk -v k="$2" '{ print }
    /^describe "empty" do$/ && !done {
      print "  test \"bench added test " k "\" do"
      print "    assert (DataFrame.row_count(DataFrame.empty()) == 0)"
      print "  end"
      done = 1 }' "$1" > "$1.new" && mv "$1.new" "$1" \
    && [ "$(grep -c "^  test \"bench added test $2\" do$" "$1")" = 1 ]
}

# ── one corpus program ───────────────────────────────────────────────────────
# run_corpus <name> <srcdir> <entry, relative to srcdir> <leaf-recipe|-> <sig-recipe|-> <field-recipe|->
run_corpus() {
  local name="$1" srcdir="$2" entry="$3" leaf="$4" sig="$5" field="$6"
  echo "== $name  (--opt $OPT, $RUNS runs)" >&2
  STARTED="$STARTED $name"
  local base="$TMP/$name"; mkdir -p "$base"

  # cold: fresh HOME + fresh project dir per run (stdlib caches, runtime .o
  # cache and the CAS all empty).
  local r
  for r in $(seq 1 "$RUNS"); do
    local h="$base/cold-home-$r" p="$base/cold-proj-$r"
    mkdir -p "$h" "$p"; cp -R "$srcdir"/. "$p"/
    compile_once "$h" "$p" "$p/$entry" "$name" cold "$r"
    [ "$KEEP" = 1 ] || rm -rf "$h" "$p"
  done

  # warm state: two untimed compiles.  The first, in a throwaway project dir,
  # only populates $HOME's stdlib caches; the second primes the real project's
  # CAS.  Priming straight into a fresh $HOME is not enough: the first compile
  # in a fresh $HOME produces a different post-TIR key than every later one
  # (seen on topology_app, 2026-10-04), so a comment edit would miss against
  # an artifact no steady-state compile can ever hit.
  local h="$base/home" p="$base/proj" wp="$base/home-warmup-proj"
  mkdir -p "$h" "$p" "$wp"; cp -R "$srcdir"/. "$p"/; cp -R "$srcdir"/. "$wp"/
  ( cd "$wp" && HOME="$h" "$EXE" --compile ${OPT_ARGS[@]+"${OPT_ARGS[@]}"} ${EXTRA_FLAGS[@]+"${EXTRA_FLAGS[@]}"} "$wp/$entry" -o "$wp/out.bin" ) \
    >/dev/null 2>"$TMP/$name.warmup.err" || { echo "  FAIL: HOME warm-up compile for $name, see $TMP/$name.warmup.err" >&2; return; }
  [ "$KEEP" = 1 ] || rm -rf "$wp"
  ( cd "$p" && HOME="$h" "$EXE" --compile ${OPT_ARGS[@]+"${OPT_ARGS[@]}"} ${EXTRA_FLAGS[@]+"${EXTRA_FLAGS[@]}"} "$p/$entry" -o "$p/out.bin" ) \
    >/dev/null 2>"$TMP/$name.prime.err" || { echo "  FAIL: priming compile for $name, see $TMP/$name.prime.err" >&2; return; }
  cp "$p/$entry" "$base/pristine.march"

  for r in $(seq 1 "$RUNS"); do compile_once "$h" "$p" "$p/$entry" "$name" warm "$r"; done

  # scenario=recipe pairs.  CORPUS_SCENARIOS, when a caller sets it, replaces
  # the default four (the `test` corpus has its own edit kinds).
  local scen recipe pair pairs="comment=edit_comment leaf=$leaf sig=$sig field=$field"
  [ -z "${CORPUS_SCENARIOS:-}" ] || pairs="$CORPUS_SCENARIOS"
  for pair in $pairs; do
    scen="${pair%%=*}"; recipe="${pair#*=}"
    if [ "$recipe" = "-" ]; then
      for r in $(seq 1 "$RUNS"); do
        printf '%s\t%s\t%s\t%s\t%s\t\t\t\t\t\t\tmarch\tcompile\t\t\t\t\t\n' "$name" "$scen" "$r" "$OPT" "n/a" >> "$OUT"
      done
      echo "  $name $scen: n/a (no safe edit recipe for this program)" >&2
      continue
    fi
    for r in $(seq 1 "$RUNS"); do
      cp "$base/pristine.march" "$p/$entry"
      "$recipe" "$p/$entry" "$r" || SETUP_FAILED="$SETUP_FAILED
$name/$scen run $r (edit recipe $recipe did not apply)"
      compile_once "$h" "$p" "$p/$entry" "$name" "$scen" "$r"
    done
    cp "$base/pristine.march" "$p/$entry"
  done
}

want() { [ "$CORPUS" = all ] || [ "$CORPUS" = "$1" ]; }

if want small; then
  d="$TMP/src-small"; mkdir -p "$d"; cp "$ROOT/bench/compile_time_probe.march" "$d/"
  run_corpus small "$d" compile_time_probe.march edit_leaf_probe edit_sig_probe edit_field_probe
fi
if want bench; then
  d="$TMP/src-bench"; mkdir -p "$d"; cp "$ROOT/bench/tree_transform.march" "$d/"
  run_corpus bench "$d" tree_transform.march edit_leaf_tree - -
fi
if want topology; then
  # topology_app has no `main`: `forge run` generates it from topology.toml,
  # via the digest `forge topology check` writes to .forge/topology.json, and
  # compiles with `--topology .forge/topology.json`.  Do the same: stage the
  # whole project (the entry's sibling .march files are part of the
  # source-level key), write the digest once (it holds no absolute paths), and
  # pass the flag.  Compiling the bare entry without it is not what any user
  # runs (and on 2026-10-04 it emitted invalid LLVM IR).
  [ -x "$FORGE" ] || { echo "FATAL: $FORGE not built. Run: dune build --root . forge/bin/main.exe" >&2; exit 2; }
  d="$TMP/src-topology"; mkdir -p "$d"
  cp "$ROOT/examples/topology_app/topology.toml" "$ROOT/examples/topology_app/forge.toml" "$d/"
  cp -R "$ROOT/examples/topology_app/src" "$d/src"
  ( cd "$d" && "$FORGE" topology check ) >"$TMP/topology.check.log" 2>&1 \
    || { echo "FATAL: forge topology check failed, see $TMP/topology.check.log" >&2; exit 1; }
  EXTRA_FLAGS=(--topology .forge/topology.json)
  run_corpus topology "$d" src/topology_app.march edit_leaf_topology - -
  EXTRA_FLAGS=()
fi

if want test; then
  # The compile `forge test` runs, on the largest maintained test file that
  # compiles in that mode (baseline-4 §11).  The entry is copied alone: it
  # imports only the stdlib.
  d="$TMP/src-test"; mkdir -p "$d"; cp "$ROOT/test/stdlib/test_dataframe.march" "$d/"
  EXTRA_FLAGS=(--test)
  CORPUS_SCENARIOS="comment=edit_comment rename_test=edit_rename_test add_test=edit_add_test"
  run_corpus test "$d" test_dataframe.march - - -
  CORPUS_SCENARIOS=""
  EXTRA_FLAGS=()
fi

# ── forge-driven corpus ──────────────────────────────────────────────────────
# One helper, written to the work dir, does everything here that is not a
# shell one-liner:
#   wrapper  (installed as <work dir>/bin/march)  runs the real compiler,
#            adds --timings to a compile, and appends one JSON line
#            per call to $CTBENCH_LOG: start, end, exit status, cpu, rss
#            and stamps.  The compiler's stderr reaches forge without the
#            `[timings]` lines, so forge sees what it would without the wrapper.
#   stage    copies a forge project, its path dependencies and its locked
#            dependencies into a scratch root and a private HOME.
#   rows     turns one forge command's log into TSV rows.
write_forge_helper() {
  cat > "$TMP/forge_helper.py" <<'PY'
import json, os, re, shutil, signal, subprocess, sys, tempfile, time

def now_ms(): return int(time.time() * 1000)

# ── wrapper ──────────────────────────────────────────────────────────────────
def wrapper(args):
    real, log = os.environ["CTBENCH_REAL"], os.environ.get("CTBENCH_LOG")
    if not log:
        os.execv(real, [real] + args)
    if args[:1] == ["check"]: kind = "check"
    elif "--compile" in args: kind = "compile"
    else: kind = "other"            # `march test`, `--check --reflect-parity`, ...
    run = list(args)
    # Only the compile takes --timings: `march check` has no such flag (it
    # would read it as a file name), so a check row has no stamps.
    if kind == "compile" and "--timings" not in run:
        run.insert(0, "--timings")
    import resource
    with tempfile.TemporaryFile() as err:
        t0 = now_ms()
        # The MARCH_* variables set here are ones the layer's key leaves out
        # (Stage_typecheck.env_for_key).
        env = dict(os.environ, MARCH_TYPECHECK_LAYERS_DEBUG="1")
        # --timings alone makes the compiler prove before it lowers.  Ask for
        # what the same build does without it (bin/proof_overlap.ml).
        if kind == "compile" and "MARCH_PROOF_OVERLAP" not in env and (os.cpu_count() or 1) >= 4:
            env["MARCH_PROOF_OVERLAP"] = "1"
        proc = subprocess.Popen([real] + run, stderr=err, env=env)
        # forge stops a compile it no longer wants with SIGTERM to its children.
        signal.signal(signal.SIGTERM, lambda *_: proc.terminate())
        rc = proc.wait()
        t1 = now_ms()
        ru = resource.getrusage(resource.RUSAGE_CHILDREN)
        err.seek(0)
        stamps, layer, rest = [], [], []
        for line in err.read().splitlines(keepends=True):
            m = re.match(rb"\[timings\]\s+([0-9.]+)s\s+(\S+)", line)
            if m: stamps.append([m.group(2).decode(errors="replace"), int(round(float(m.group(1)) * 1000))])
            elif line.startswith(b"[tclayer] "): layer.append(line[10:].decode(errors="replace").strip())
            else: rest.append(line)
        sys.stderr.buffer.write(b"".join(rest)); sys.stderr.buffer.flush()
    rss = ru.ru_maxrss // 1024 if sys.platform == "darwin" else ru.ru_maxrss
    rec = {"t0": t0, "t1": t1, "rc": rc, "kind": kind, "argv": args, "stamps": stamps, "layer": layer,
           "cpu_ms": int((ru.ru_utime + ru.ru_stime) * 1000), "rss_kb": rss}
    fd = os.open(log, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o644)
    os.write(fd, (json.dumps(rec) + "\n").encode()); os.close(fd)
    sys.exit(rc if rc >= 0 else 128 - rc)

# ── stage ────────────────────────────────────────────────────────────────────
SKIP = shutil.ignore_patterns(".git", ".march", ".forge", "node_modules", "_build", "*.ll")

def path_deps(root):
    """(name, path) for every `name = { path = "..." }` in root's forge.toml."""
    try: text = open(os.path.join(root, "forge.toml")).read()
    except OSError: return []
    return re.findall(r'^\s*([A-Za-z0-9_-]+)\s*=\s*\{[^}\n]*\bpath\s*=\s*"([^"]+)"', text, re.M)

def locked(root):
    """(name, coordinate) for every forge.lock package that lives in the dep
    cache: a git dependency's commit, a registry dependency's version."""
    try: text = open(os.path.join(root, "forge.lock")).read()
    except OSError: return []
    out = []
    for block in text.split("[[package]]")[1:]:
        f = dict(re.findall(r'^\s*(\w+)\s*=\s*"([^"]*)"', block, re.M))
        src = f.get("source", "")
        if src.startswith("path"): continue
        coord = f.get("commit") or f.get("version")
        if f.get("name") and coord: out.append((f["name"], coord))
    return out

def stage(src, scratch, home, deps_from):
    """Mirror src and its path dependencies under scratch at their absolute
    paths, so a relative `path = "../dep"` still resolves; an absolute one is
    rewritten in the copy.  Prints the staged project's path."""
    src = os.path.realpath(src)
    seen, todo, missing = set(), [src], []
    mirror = lambda p: os.path.join(scratch, p.lstrip("/"))
    while todo:
        root = todo.pop()
        if root in seen: continue
        seen.add(root)
        if not os.path.isdir(root):
            missing.append(f"path dependency {root}"); continue
        shutil.copytree(root, mirror(root), ignore=SKIP, symlinks=True, dirs_exist_ok=True)
        # The copy is built with the compiler under test, not a pinned one.
        pin = os.path.join(mirror(root), ".march-version")
        if os.path.exists(pin): os.remove(pin)
        manifest = os.path.join(mirror(root), "forge.toml")
        for name, p in path_deps(root):
            dep = os.path.realpath(p if os.path.isabs(p) else os.path.join(root, p))
            todo.append(dep)
            if os.path.isabs(p):
                text = open(manifest).read()
                open(manifest, "w").write(text.replace(f'"{p}"', f'"{mirror(dep)}"'))
        for name, coord in locked(root):
            frm = os.path.join(deps_from, name, coord)
            to = os.path.join(home, ".march", "cas", "deps", name, coord)
            if os.path.isdir(to): continue
            if not os.path.isdir(frm):
                missing.append(f"{name} {coord} (expected {frm}; run `forge deps` in {root})"); continue
            shutil.copytree(frm, to, ignore=shutil.ignore_patterns(".git"), symlinks=True)
    if missing:
        sys.exit("dependency sources not found:\n  " + "\n  ".join(missing))
    print(mirror(src))

# ── rows ─────────────────────────────────────────────────────────────────────
def buckets(t):
    """compile_once's cut, on cumulative-ms stamps: (status, front, tir, back, post_opt)."""
    if not t: return ("src-hit", "", "", "", "")
    fe = t.get("typecheck")
    opt = t.get("opt", t.get("escape", t.get("perceus", t.get("lower"))))
    mid = t.get("cas-hash", opt)
    post = t["cas-hash"] - opt if ("cas-hash" in t and opt is not None) else ""
    if fe is None or mid is None:
        return ("miss", fe if fe is not None else "", "", t["clang"] - fe if ("clang" in t and fe is not None) else "", "")
    if "clang" not in t: return ("tir-hit", fe, mid - fe, "", post)
    return ("miss", fe, mid - fe, t["clang"] - mid, post)

def layer_of(rec):
    """What became of the dependency typecheck layer in one compiler call:
    hit, built, off (the reason is in the log), none (it typechecked and never
    asked for one), or "" when the call reached no typecheck."""
    said = [l.split(":")[0].split()[0] for l in rec.get("layer", []) if l]
    said = [w for w in said if w in ("hit", "built", "off")]
    if said: return "hit" if set(said) == {"hit"} else next(w for w in said if w != "hit")
    # A check prints no stamps, so one that says nothing is counted as having
    # typechecked: `march check` has no source-level cache to exit from.
    return "none" if rec["kind"] == "check" or any(k == "typecheck" for k, _ in rec["stamps"]) else ""

def rows(log, corpus, scen, run, driver, forge_rc, t0, t1, default_opt):
    recs = [json.loads(l) for l in open(log) if l.strip()]
    recs.sort(key=lambda r: r["t0"])
    def opt_of(argv):
        return argv[argv.index("--opt") + 1] if "--opt" in argv[:-1] else "default"
    out, counts, built = [], {}, True
    # Every other compiler call forge made (`forge test` runs `march --check
    # --lemma-test` and `--reflect-parity` per file) folds into one `other`
    # row: their summed wall and cpu, and how many there were.
    others = [r for r in recs if r["kind"] == "other"]
    if others:
        out.append([corpus, scen, run, "", "other", sum(r["t1"] - r["t0"] for r in others), "", "", "",
                    sum(r["cpu_ms"] for r in others), "", driver, "other", max(r["rc"] for r in others),
                    others[0]["t0"] - t0, max(r["rss_kb"] for r in others), f"calls={len(others)}", ""])
    for r in recs:
        if r["kind"] == "other": continue
        counts[r["kind"]] = counts.get(r["kind"], 0) + 1
        step = r["kind"] if counts[r["kind"]] == 1 else f'{r["kind"]}#{counts[r["kind"]]}'
        t = dict(r["stamps"])
        if r["rc"] != 0: status, fe, tir, be, post = "fail", "", "", "", ""
        elif r["kind"] == "check": status, fe, tir, be, post = "ok", "", "", "", ""
        else: status, fe, tir, be, post = buckets(t)
        if r["rc"] != 0: built = False
        stamps = ";".join(f"{k}={v}" for k, v in r["stamps"])
        opt = opt_of(r["argv"]) if r["kind"] == "compile" else ""   # a check has no level
        out.append([corpus, scen, run, opt, status, r["t1"] - r["t0"], fe, tir, be,
                    r["cpu_ms"], post, driver, step, r["rc"], r["t0"] - t0, r["rss_kb"], stamps, layer_of(r)])
    # The whole command.  `forge test` also RUNS the tests: a failing test is
    # not a failed build, so it fails here only when a compiler call failed or
    # none was reached.
    compiled = any(r["kind"] == "compile" for r in recs)
    if forge_rc == 0: status = "ok"
    elif driver == "forge-test" and built and compiled: status = "tests-fail"
    else: status = "fail"
    opts = sorted(set(r[3] for r in out if r[3])) or [default_opt]
    out.append([corpus, scen, run, "/".join(opts), status, t1 - t0, "", "", "", "", "", driver, "total", forge_rc, 0, "", "", ""])
    sys.stdout.write("".join("\t".join(str(c) for c in r) + "\n" for r in out))
    # A one-line digest for the progress output.
    parts = [f"{r[12]} {r[5]} ms ({r[4] if r[12] != 'other' else r[16]}{', layer ' + r[17] if r[17] else ''})" for r in out[:-1]]
    sys.stderr.write(f"  {corpus:<9} {scen:<9} run {run}  {driver:<11} {status:<10} total {t1 - t0:>6} ms   " + ", ".join(parts) + "\n")

if __name__ == "__main__":
    name = os.path.basename(sys.argv[0])
    if name == "march": wrapper(sys.argv[1:])
    elif sys.argv[1] == "stage": stage(*sys.argv[2:6])
    elif sys.argv[1] == "rows":
        a = sys.argv[2:]
        rows(a[0], a[1], a[2], a[3], a[4], int(a[5]), int(a[6]), int(a[7]), a[8])
PY
  mkdir -p "$TMP/bin"
  { printf '#!%s\n' "$(command -v python3)"; cat "$TMP/forge_helper.py"; } > "$TMP/bin/march"
  chmod +x "$TMP/bin/march"
}

# forge_once <home> <proj> <build|test> <corpus> <scenario> <run>
# One timed forge command, from <proj>, under HOME=<home>, with the logging
# wrapper first on PATH.  Appends one row per compiler call and one `total` row.
forge_once() {
  local home="$1" proj="$2" drv="$3" corpus="$4" scen="$5" run="$6"
  local stem="$TMP/$corpus.$scen.$drv.$run" t0 t1 rc
  : > "$stem.jsonl"
  t0=$(ms_now)
  ( cd "$proj" && env -u MARCH_HOME HOME="$home" PATH="$TMP/bin:$PATH" FORGE_OFFLINE=1 \
      CTBENCH_REAL="$EXE" CTBENCH_LOG="$stem.jsonl" \
      "$FORGE" "$drv" ${FORGE_FLAGS[@]+"${FORGE_FLAGS[@]}"} ) >"$stem.log" 2>&1
  rc=$?
  t1=$(ms_now)
  python3 "$TMP/forge_helper.py" rows "$stem.jsonl" "$corpus" "$scen" "$run" "forge-$drv" "$rc" "$t0" "$t1" "$OPT" >> "$OUT"
  [ $rc -eq 0 ] || echo "    forge $drv exited $rc, see $stem.log" >&2
}
# The same command untimed, to settle caches.  It goes through the wrapper's
# logging path too: `--timings`, which that adds to a compile, is part of the
# command line and so of the typecheck layer's key.  Fails only if forge build does:
# a red test suite still leaves a compiled test runner behind.
forge_quiet() {
  local home="$1" proj="$2" drv="$3" log="$4"
  ( cd "$proj" && env -u MARCH_HOME HOME="$home" PATH="$TMP/bin:$PATH" FORGE_OFFLINE=1 \
      CTBENCH_REAL="$EXE" CTBENCH_LOG="$TMP/quiet.jsonl" "$FORGE" "$drv" ${FORGE_FLAGS[@]+"${FORGE_FLAGS[@]}"} ) >"$log" 2>&1
}

# ── forgepm edit recipes ─────────────────────────────────────────────────────
# Each takes <project root> <k>, edits the COPY, lists every file it touched
# (relative) in <project root>/.bench-touched so the caller can put the
# pristine text back, and returns non-zero unless the edit landed exactly where
# it names.  k is different on every call, so every timed build is a fresh miss.
FORGEPM_BODY_FILE=lib/forgepm/packages/name_policy.march
FORGEPM_TYPE_FILE=lib/forgepm/mail/email.march
FORGEPM_TYPE_JSON_FILE=lib/forgepm/mail/email_json.march
touched() { printf '%s\n' "$@" >> "$BENCH_TOUCHED"; }

# edit_body: reserved_names() in name_policy.march returns one more literal.
#   `"orgs", "org", "new"]`  →  `"orgs", "org", "new", "zz-bench-K"]`
forgepm_edit_body() {
  local f="$1/$FORGEPM_BODY_FILE"
  touched "$FORGEPM_BODY_FILE"
  sed -i.bak -E "s/\"orgs\", \"org\", \"new\"\]/\"orgs\", \"org\", \"new\", \"zz-bench-$2\"]/" "$f" && rm -f "$f.bak" \
    && [ "$(grep -c "\"zz-bench-$2\"\]" "$f")" = 1 ]
}
# edit_sig: is_reserved(name) becomes is_reserved(name, bench), and every
# caller, `...NamePolicy.is_reserved(ARG)` in lib/ and test/, passes K.  ARG
# holds no parentheses at any call site (2026-12-21), which the count checks.
# The body uses the new parameter (`String.byte_size(name) + bench > 0 &&`,
# always true): an unused one is optimised away after inlining, and the
# "signature edit" then compiles to the pristine program's TIR, a cache hit.
forgepm_edit_sig() {
  local root="$1" k="$2" f files n_before n_after
  f="$root/$FORGEPM_BODY_FILE"
  touched "$FORGEPM_BODY_FILE"
  sed -i.bak -E \
      -e "s/^fn is_reserved\(name\) do$/fn is_reserved(name, bench) do/" \
      -e "s/^  List\.member\(reserved_names\(\), String\.to_lowercase\(name\)\)$/  String.byte_size(name) + bench > 0 \&\& List.member(reserved_names(), String.to_lowercase(name))/" "$f" && rm -f "$f.bak" \
    && [ "$(grep -c '^fn is_reserved(name, bench) do$' "$f")" = 1 ] \
    && [ "$(grep -c '^  String.byte_size(name) + bench > 0 && List.member(' "$f")" = 1 ] || return 1
  files="$(cd "$root" && grep -rl --include='*.march*' 'NamePolicy\.is_reserved(' lib test 2>/dev/null)"
  [ -n "$files" ] || return 1
  n_before="$(cd "$root" && grep -ro --include='*.march*' 'NamePolicy\.is_reserved(' lib test | wc -l | tr -d ' ')"
  local rel
  for rel in $files; do
    touched "$rel"
    sed -i.bak -E "s/NamePolicy\.is_reserved\(([^()]*)\)/NamePolicy.is_reserved(\1, $k)/g" "$root/$rel" && rm -f "$root/$rel.bak" || return 1
  done
  n_after="$(cd "$root" && grep -roE --include='*.march*' "NamePolicy\.is_reserved\([^()]*, $k\)" lib test | wc -l | tr -d ' ')"
  [ "$n_before" = "$n_after" ]
}
# edit_type: the Email record gains `bench_fK : Int`; Email.new and the JSON
# decoder's literal (its only two construction sites) set it to 0.  Every
# other user goes through the builders or `{ email with ... }`.
forgepm_edit_type() {
  local root="$1" k="$2" f="$1/$FORGEPM_TYPE_FILE" j="$1/$FORGEPM_TYPE_JSON_FILE"
  touched "$FORGEPM_TYPE_FILE" "$FORGEPM_TYPE_JSON_FILE"
  sed -i.bak -E \
      -e "s/^  headers:   List\(\(String, String\)\)$/  headers:   List((String, String)), bench_f$k : Int/" \
      -e "s/^    headers:   \[\]$/    headers:   [], bench_f$k: 0/" "$f" && rm -f "$f.bak" \
    && sed -i.bak -E "s/headers: hs \}\)/headers: hs, bench_f$k: 0 })/" "$j" && rm -f "$j.bak" \
    && [ "$(grep -c "bench_f$k" "$f")" = 2 ] && [ "$(grep -c "bench_f$k" "$j")" = 1 ]
}

# run_forge_corpus <name> <project dir>
run_forge_corpus() {
  local name="$1" src="$2" base="$TMP/$1"
  local scens="${SCENARIOS:-cold,noop,edit_body,edit_sig,edit_type}"
  local -a FORGE_FLAGS=()
  case "$OPT" in
    0|default) ;;
    2) FORGE_FLAGS=(--release) ;;
    *) echo "FATAL: forge builds at --opt 0 (dev) or --opt 2 (--release), not --opt $OPT" >&2; exit 2 ;;
  esac
  echo "== $name  ($src, forge build + forge test, --opt $OPT, $RUNS runs, scenarios $scens)" >&2
  if [ -e "$src/.git" ]; then
    echo "   source: $(cd "$src" && git rev-parse --short HEAD 2>/dev/null)$(cd "$src" && [ -z "$(git status --porcelain 2>/dev/null | head -1)" ] || echo ' + uncommitted changes')" >&2
  fi
  has() { case ",$scens," in *",$1,"*) return 0 ;; *) return 1 ;; esac; }
  write_forge_helper
  mkdir -p "$base"

  # Stage once; every HOME and project below is a copy of this template.
  local tpl="$base/tpl" tproj
  tproj="$(python3 "$TMP/forge_helper.py" stage "$src" "$tpl/root" "$tpl/home" "$DEPS_FROM" 2>"$base/stage.err")" \
    || { cat "$base/stage.err" >&2; SETUP_FAILED="$SETUP_FAILED
$name/stage"; return; }
  local rel="${tproj#"$tpl/root"}"     # the project's path inside a root
  fresh() { rm -rf "$1"; mkdir -p "$1"; cp -R "$tpl/root" "$1/root"; mkdir -p "$tpl/home"; cp -R "$tpl/home" "$1/home"; }

  # Warm state, as run_corpus builds it: a throwaway copy fills HOME's caches,
  # then the real copy is built and tested once.
  local w="$base/warm" drv
  fresh "$w"
  local h="$w/home" p="$w/root$rel" wp="$w/warmup-root"
  if has noop || has edit_body || has edit_sig || has edit_type; then
    cp -R "$w/root" "$wp"
    for drv in $DRIVER_LIST; do
      forge_quiet "$h" "$wp$rel" "$drv" "$base/warmup.$drv.log" || [ "$drv" = test ] \
        || { echo "  FAIL: forge build of $name does not succeed, see $base/warmup.build.log" >&2
             tail -n 15 "$base/warmup.build.log" >&2
             SETUP_FAILED="$SETUP_FAILED
$name/warm-up (forge build)"; return; }
    done
    [ "$KEEP" = 1 ] || rm -rf "$wp"
    for drv in $DRIVER_LIST; do
      forge_quiet "$h" "$p" "$drv" "$base/prime.$drv.log" || [ "$drv" = test ] \
        || { SETUP_FAILED="$SETUP_FAILED
$name/prime (forge build)"; return; }
    done
  fi
  local pristine="$base/pristine"; rm -rf "$pristine"; cp -R "$tpl/root$rel" "$pristine"
  export BENCH_TOUCHED="$base/touched.list"
  restore() {
    local f
    [ -f "$BENCH_TOUCHED" ] || return 0
    sort -u "$BENCH_TOUCHED" | while read -r f; do cp "$pristine/$f" "$p/$f"; done
    rm -f "$BENCH_TOUCHED"
  }

  # Two untimed edits per driver.  The prime build above asked for the
  # dependency typecheck layer and found none; the first edit makes it, and
  # the second is the first build in the state every timed one is in.
  local r scen k=0 u
  if has edit_body || has edit_sig || has edit_type; then
    for drv in $DRIVER_LIST; do
      for u in 1 2; do
        k=$((k + 1))
        if forgepm_edit_body "$p" "$k"; then
          forge_quiet "$h" "$p" "$drv" "$base/layer.$drv.$u.log" || [ "$drv" = test ] || SETUP_FAILED="$SETUP_FAILED
$name/warm-up edit $u (forge build), see $base/layer.$drv.$u.log"
        else
          SETUP_FAILED="$SETUP_FAILED
$name/warm-up edit $u/forge-$drv (edit recipe did not apply)"
        fi
        restore
      done
    done
  fi

  # Runs outermost, then scenario, then driver: the two drivers and the edit
  # kinds are interleaved, so a slow minute of the machine lands on all of them.
  for r in $(seq 1 "$RUNS"); do
    if has cold; then
      for drv in $DRIVER_LIST; do
        local c="$base/cold-$drv-$r"
        fresh "$c"
        forge_once "$c/home" "$c/root$rel" "$drv" "$name" cold "$r"
        [ "$KEEP" = 1 ] || rm -rf "$c"
      done
    fi
    for scen in edit_body edit_sig edit_type; do
      has "$scen" || continue
      for drv in $DRIVER_LIST; do
        k=$((k + 1))
        if "forgepm_$scen" "$p" "$k"; then
          forge_once "$h" "$p" "$drv" "$name" "$scen" "$r"
        else
          echo "  FAIL: $name/$scen: the edit recipe did not apply (has the source moved?)" >&2
          SETUP_FAILED="$SETUP_FAILED
$name/$scen/forge-$drv run $r (edit recipe did not apply)"
        fi
        restore
      done
    done
    if has noop; then
      for drv in $DRIVER_LIST; do
        # The edits above left the caches holding edited programs; build the
        # pristine tree once more so the timed run really has nothing to do.
        forge_quiet "$h" "$p" "$drv" "$base/settle.$drv.log" || true
        forge_once "$h" "$p" "$drv" "$name" noop "$r"
      done
    fi
  done
}

if want forgepm; then
  if [ -z "$FORGEPM_DIR" ]; then
    [ "$CORPUS" = all ] && echo "== forgepm: skipped (no --forgepm-dir)" >&2 \
      || { echo "FATAL: --corpus forgepm needs --forgepm-dir DIR" >&2; exit 2; }
  else
    [ -f "$FORGEPM_DIR/forge.toml" ] || { echo "FATAL: $FORGEPM_DIR has no forge.toml" >&2; exit 2; }
    [ -x "$FORGE" ] || { echo "FATAL: $FORGE not built. Run: dune build --root . forge/bin/main.exe" >&2; exit 2; }
    run_forge_corpus forgepm "$FORGEPM_DIR"
  fi
fi

# ── summary ─────────────────────────────────────────────────────────────────
echo >&2
python3 - "$OUT" <<'PY'
import csv, sys, statistics
all_rows = list(csv.DictReader(open(sys.argv[1]), delimiter="\t"))
# The bucket tables are for direct compiles; forge-driven rows get their own.
rows = [r for r in all_rows if r.get("driver") in (None, "", "march")]
forge_rows = [r for r in all_rows if r.get("driver", "").startswith("forge-")]
order = ["cold", "warm", "comment", "leaf", "sig", "field", "rename_test", "add_test"]
corpora = []
for r in rows:
    if r["corpus"] not in corpora: corpora.append(r["corpus"])
def med(vals):
    vals = [float(v) for v in vals if v not in ("", None)]
    return statistics.median(vals) if vals else None
def fmt(v): return f"{'-':>6}" if v is None else f"{int(round(v)):>6}"
def num(v): return float(v) if v not in ("", None) else None
# The old (pre-2026-10-07) buckets, rebuilt from the same row: the back end
# then began at `opt`, so it also held post_opt (alloc-contract + cas-hash).
def old_view(r):
    p = num(r.get("post_opt_ms"))
    if p is None: return r
    r = dict(r)
    if num(r["tir_ms"]) is not None: r["tir_ms"] = str(num(r["tir_ms"]) - p)
    if num(r["back_ms"]) is not None: r["back_ms"] = str(num(r["back_ms"]) + p)
    return r
# back% is the back end's share of the three stamped buckets; back%w is its
# share of wall time, which also holds process start-up and the CAS copy.
def table(title, view):
    print(title)
    print(f"{'corpus':<9} {'scenario':<11} {'status':<8} {'n':>2} {'total':>6} {'front':>6} {'tir':>6} {'back':>6}  back%  back%w  {'cpu':>6}   (medians over runs, ms)")
    for c in corpora:
        for s in order:
            rs_all = [view(r) for r in rows if r["corpus"] == c and r["scenario"] == s]
            if not rs_all: continue
            if all(r["status"] == "n/a" for r in rs_all):
                print(f"{c:<9} {s:<11} {'n/a':<8}"); continue
            # One row per status: a scenario that hit the cache on some runs and
            # missed on others is two populations, not one median.
            for st in sorted(set(r["status"] for r in rs_all)):
                rs = [r for r in rs_all if r["status"] == st]
                tot, fe, tir, be, cpu = (med([r.get(k) for r in rs]) for k in ("total_ms", "front_ms", "tir_ms", "back_ms", "cpu_ms"))
                parts = [x for x in (fe, tir, be) if x is not None]
                share = f"{100*be/sum(parts):5.0f}%" if (be is not None and sum(parts)) else "      "
                wshare = f"{100*be/tot:5.0f}% " if (be is not None and tot) else "       "
                print(f"{c:<9} {s:<11} {st:<8} {len(rs):>2} {fmt(tot)} {fmt(fe)} {fmt(tir)} {fmt(be)}  {share}  {wshare} {fmt(cpu)}")
    print()
if rows: table("back end = llvm-emit + clang (t[clang] - t[cas-hash])", lambda r: r)
if any(num(r.get("post_opt_ms")) is not None for r in rows):
    table("old buckets, same runs: back end = t[clang] - t[opt] (also holds alloc-contract + cas-hash)", old_view)
# ── forge-driven corpora: the command's wall time and its compiler calls ────
def forge_runs(corpus):
    """{(scenario, driver, run): {step: row}}, in file order."""
    out = {}
    for r in forge_rows:
        if r["corpus"] == corpus:
            out.setdefault((r["scenario"], r["driver"], r["run"]), {})[r["step"]] = r
    return out
def step_ms(run, kind):
    """Wall time of one kind of compiler call in a forge command: first start
    to last end, if forge made several."""
    rs = [r for s, r in run.items() if s.split("#")[0] == kind and r["total_ms"]]
    if not rs: return None
    return max(float(r["start_ms"]) + float(r["total_ms"]) for r in rs) - min(float(r["start_ms"]) for r in rs)
def forge_table(corpus):
    runs = forge_runs(corpus)
    print(f"{corpus}: forge commands and the compiler calls inside them (medians over runs, ms)")
    print(f"{'scenario':<10} {'driver':<12} {'status':<10} {'n':>2} {'forge':>7} {'check':>7} {'compile':>7} {'other':>7}  {'compile status':<14} {'front':>6} {'tir':>6} {'back':>6} {'chk rss MB':>10} {'cmp rss MB':>10}")
    seen = []
    for (s, d, _) in runs:
        if (s, d) not in seen: seen.append((s, d))
    for s, d in seen:
        rs = [v for (s2, d2, _), v in runs.items() if (s2, d2) == (s, d)]
        for st in sorted(set(v["total"]["status"] for v in rs if "total" in v)):
            g = [v for v in rs if v.get("total", {}).get("status") == st]
            comp = [v["compile"] for v in g if "compile" in v]
            chk = [v["check"] for v in g if "check" in v]
            cst = "/".join(sorted(set(r["status"] for r in comp))) or "-"
            mb = lambda rs_: fmt(med([float(r["rss_kb"]) / 1024 for r in rs_ if r["rss_kb"]]))
            print(f"{s:<10} {d:<12} {st:<10} {len(g):>2} {fmt(med([v['total']['total_ms'] for v in g])):>7} "
                  f"{fmt(med([step_ms(v, 'check') for v in g])):>7} {fmt(med([step_ms(v, 'compile') for v in g])):>7} "
                  f"{fmt(med([v['other']['total_ms'] for v in g if 'other' in v])):>7}  {cst:<14} "
                  f"{fmt(med([r['front_ms'] for r in comp]))} {fmt(med([r['tir_ms'] for r in comp]))} {fmt(med([r['back_ms'] for r in comp]))} "
                  f"{mb(chk):>10} {mb(comp):>10}")
    print("other = summed wall of forge's remaining compiler calls (lemma tests, reflect parity); forge - compile - other")
    print("is forge itself and, for forge test, running the tests.")
    print()
# One line per corpus: which of check and compile was longer.  For a forge
# corpus the question is asked of `forge build` after an edit, where both run;
# each run contributes its own check - compile difference.
def verdict(corpus):
    runs = forge_runs(corpus)
    if not runs:
        ms = [float(r["total_ms"]) for r in rows if r["corpus"] == corpus and r["status"] == "miss"
              and r["scenario"] not in ("cold",) and r["total_ms"]]
        if not ms: return f"{corpus}: check vs compile: no successful compile to judge"
        return (f"{corpus}: check vs compile: compile only, no check runs in this corpus; "
                f"an edit's compile is {statistics.median(ms):.0f} ms (median of {len(ms)} misses)")
    pairs = [(step_ms(v, "check"), step_ms(v, "compile")) for (s, d, _), v in runs.items()
             if d == "forge-build" and s.startswith("edit_") and v.get("total", {}).get("status") == "ok"]
    pairs = [(c, m) for c, m in pairs if c is not None and m is not None]
    if not pairs:
        return f"{corpus}: check vs compile: no forge build after an edit ran both a check and a compile"
    c, m = statistics.median(p[0] for p in pairs), statistics.median(p[1] for p in pairs)
    diff = statistics.median(p[0] - p[1] for p in pairs)
    longer, shorter = ("check", "compile") if diff >= 0 else ("compile", "check")
    return (f"{corpus}: check vs compile: {longer} is longer than {shorter} by {abs(diff):.0f} ms "
            f"(check {c:.0f} ms, compile {m:.0f} ms; medians of {len(pairs)} forge build runs after an edit)")
all_corpora = []
for r in all_rows:
    if r["corpus"] not in all_corpora: all_corpora.append(r["corpus"])
for c in all_corpora:
    if any(r["corpus"] == c for r in forge_rows): forge_table(c)
for c in all_corpora: print(verdict(c))
print()
print("gate (plan §3, criterion 1): for leaf/sig/field misses at --opt 2, is back% over ~60 and")
print("the topology total over ~10 s?  Below that, B3-B5 are not where the time goes.")
print(f"rows: {sys.argv[1]}")
PY

# ── small-program target ────────────────────────────────────────────────────
if [ "$CHECK_TARGET" = 1 ]; then
  echo "load: $(uptime | sed 's/.*load averages*: //')"
  python3 - "$OUT" "$TARGET_LEAF_CPU_MS" <<'PY'
import csv, sys, statistics
rows = [r for r in csv.DictReader(open(sys.argv[1]), delimiter="\t")
        if r["corpus"] == "small" and r["scenario"] == "leaf" and r["status"] == "miss" and r["cpu_ms"]]
target = int(sys.argv[2])
if not rows:
    print("target: no successful small/leaf compile to judge"); sys.exit(1)
cpu = statistics.median(int(r["cpu_ms"]) for r in rows)
wall = statistics.median(int(r["total_ms"]) for r in rows)
ok = cpu <= target
print(f"target: small-program leaf edit, default build: median cpu {cpu:.0f} ms (wall {wall:.0f} ms) "
      f"vs target {target} ms: {'MET' if ok else 'MISSED'}")
sys.exit(0 if ok else 1)
PY
  exit $?
fi
