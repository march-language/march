#!/usr/bin/env bash
# Determinism oracle — proves the compiler's output depends only on the source
# and the compiler, not on the environment it ran in.
#
# For every program in ir-oracle's corpus it runs `--emit-llvm
# --dump-impl-hashes` under FOUR conditions and demands byte-identical `.ll`
# and `.hashes` output across all of them:
#
#   1  cold HOME A, cwd X    (no ~/.cache/march: stdlib is parsed+typechecked fresh)
#   2  warm HOME A, cwd X    (the stdlib_ast/stdlib_tcenv cache files 1 wrote)
#   3  cold HOME B, cwd Y
#   4  warm HOME B, cwd Y
#
# The pair (1,2) is the cache-warmth axis that produced different TIR for the
# same source until PR #805/#807 (specs/todos/2026-10-01-cold-stdlib-cache-
# changes-specializations.md, specs/todos/2026-10-05-post-tir-hash-depends-on-
# home-cache.md); the pair (1,3) is the cwd axis (the CAS store lives under
# <cwd>/.march/cas and ~/.cache/march blobs carry absolute paths).  Every
# condition sees the SAME compiler and the SAME source text; the only things
# that may differ are HOME and cwd.
#
# What is normalised: NOTHING.  The emitted IR embeds no path (verified
# 2026-10-06: `grep` for the cwd and the source path in a `.ll` written from
# both a relative and an absolute source path finds nothing), the .hashes file
# is symbol+hex only, and the CAS store location differs by cwd but is not an
# output.  Any difference, including one introduced by a future path-embedding
# change, is therefore a finding, not noise; if a legitimate difference ever
# appears, add the smallest sed here and list it in this header.
#
# --self-test forces a red by compiling conditions 3/4 against a stdlib copy
# in which a function the program reaches (List.map) is changed.  An extra
# UNREACHABLE function no longer works: fresh local names are numbered per
# function and unreached stdlib bodies are not lowered
# (specs/progress/2026-11-26-function-local-fresh-counters.md,
# 2026-11-26-lazy-stdlib-lowering.md), so it changes nothing emitted.
#
# A second leg covers diagnostics: every test/errors program is run with
# `--check` under the same four conditions, and the rendered text (stdout and
# stderr) and exit status must be identical.  It found type-variable letters
# that depended on cache warmth (`Pid(b)` cold, `Pid(a)` warm; specs/progress/
# 2026-11-04-type-var-letters-cold-vs-warm-cache.md).
#
# A third leg, `--split UNITS`, covers split builds and the object store
# (lib/cas/object_store.ml; package B5 of
# specs/plans/2026-12-21-compiler-speed-parallel-plan.md).  Instead of
# `--emit-llvm` it runs a real `--compile` with MARCH_UNITS=UNITS under the
# same four conditions: 1 and 3 fill an empty store, 2 and 4 build again from
# the warm one with MARCH_OBJECT_STORE_VERIFY=1 (which also bypasses the
# binary caches).  It demands that
#   - every unit's IR text is identical across the four conditions;
#   - a warm build finds every unit stored, and each stored object is
#     byte-identical to a fresh compile (the verify switch; a difference
#     fails that build);
#   - the object keys are identical between the two HOMEs and cwds (a key
#     that held a path would miss in every other checkout);
#   - a warm build finds a pre-emit record for every unit but the shared one
#     (lib/cas/unit_key.ml), each naming the text and unit record that
#     emitting the unit gives now (the verify switch again);
#   - a fifth build, warm and without the verify switch, leaves every unit
#     but the shared one out of emission;
#   - the five binaries print the same (a program whose first binary prints
#     differently on two runs, or runs past 5 s, is not compared on output).
#
# The corpus is ir-oracle's (test/native, test/snapshots/src, bench) plus
# examples/topology_app compiled with its `--topology` digest.  topology_app is
# the program the known drift (#805) showed on: the ir-oracle corpus alone was
# GREEN on a pre-#805 compiler, topology_app was RED (cold kept an extra mono
# clone of `Topology.offer_actor_role` and every later `$apply$N` shifted).
# Its digest is written by `forge topology check` (MARCH_ORACLE_FORGE, default
# _build/default/forge/bin/main.exe); without a forge exe that leg is skipped
# LOUDLY, since a run without it cannot see that drift class.
#
#   scripts/determinism-oracle.sh                    # --corpus small (snapshots + topology_app, ~30 programs)
#   scripts/determinism-oracle.sh --corpus all       # + test/native + bench + test/errors (~1260 programs; CI)
#   scripts/determinism-oracle.sh --corpus errors    # the --check leg alone (test/errors, ~345 programs)
#   scripts/determinism-oracle.sh --corpus all --shard 1/4   # shard K of N (1-based), CI runs four
#   scripts/determinism-oracle.sh --split 4          # the split-build leg over the same corpus (no --check leg)
#   scripts/determinism-oracle.sh --split 4 --self-test   # must print RED for that leg
#   scripts/determinism-oracle.sh --self-test        # must print RED: proves the oracle can fail
#   scripts/determinism-oracle.sh -j 8 -w /tmp/det   # parallelism / keep the work dir
#
# Exit 0: every program identical across all four conditions.  Exit 1: at
# least one difference (each is reported as program, condition pair, file and
# first differing line).  Exit 2: setup error or a vacuous run (too few
# programs emitted).
#
# Prove the oracle RED before trusting a GREEN (CLAUDE.md, "Refactor oracles"):
# `--self-test` does that in ~20 s and CI runs it before the real sweep.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# Like ir-oracle: MARCH_ORACLE_EXE freezes the compiler so a rebuild mid-run
# cannot mix two compilers into one verdict.
EXE="${MARCH_ORACLE_EXE:-$ROOT/_build/default/bin/main.exe}"
FORGE="${MARCH_ORACLE_FORGE:-$ROOT/_build/default/forge/bin/main.exe}"

# The compiler resolves its stdlib exe-relatively, and from _build/default/bin
# that is _build/default/stdlib FIRST: a copy dune restages on every build.  A
# `dune build` or test run in the same worktree while the oracle runs rewrites
# it under the compiler, and one condition then parses different stdlib bytes
# than the others (seen 2026-10-06: condition 4 of bench/dataframe_bench got
# a second stdlib_ast_* cache key and +5 on every $apply$ counter while a
# concurrent `run-tests.sh -q compiler` restaged the tree).  Pin the source
# tree, which only a checkout can change; the worker also fails a program
# whose HOME ends up with more than one stdlib cache key, naming this cause.
export MARCH_STDLIB="${MARCH_STDLIB:-$ROOT/stdlib}"

# ── internal per-program worker (invoked via xargs; not for users) ───────────
# usage: determinism-oracle.sh --one <workdir> <argsfile>
# The args file has three lines: tag, source path, extra compiler flags
# (possibly empty), and an optional fourth, `check` for the diagnostic leg.  One file per program keeps xargs' whitespace splitting
# away from paths and flags.
if [ "${1:-}" = "--one" ]; then
  WORK="$2"; args="$3"
  tag="$(sed -n 1p "$args")"; src="$(sed -n 2p "$args")"; flags="$(sed -n 3p "$args")"
  mode="$(sed -n 4p "$args")"
  base="$(basename "$src" .march)"
  out="$WORK/out/$tag"
  rm -rf "$out"; mkdir -p "$out"
  # Two cwds and two HOMEs, all private to this program so workers never
  # share cache state (a shared HOME would make "cold" depend on scheduling).
  cwdX="$WORK/cwdX/$tag"; cwdY="$WORK/cwdY/$tag"
  homeA="$WORK/homeA/$tag"; homeB="$WORK/homeB/$tag"
  rm -rf "$cwdX" "$cwdY" "$homeA" "$homeB"
  mkdir -p "$cwdX" "$cwdY" "$homeA" "$homeB"
  cp "$src" "$cwdX/$base.march"; cp "$src" "$cwdY/$base.march"
  # The self-test (and anyone reproducing a red by hand) points conditions
  # 3/4 at a different stdlib tree; the real oracle leaves this unset.
  stdlib_b="${MARCH_DET_PERTURB_STDLIB:-}"
  if [ "${mode%% *}" = split ]; then
    units="${mode#split }"
    run_split() { # <n> <cwd> <home> <stdlib-override-or-empty> <verify: 0|1|again>
      local n="$1" cwd="$2" home="$3" sl="$4" verify="$5" rc
      rm -f "$cwd"/"$base".ll "$cwd"/"$base".u*.ll "$cwd/prog"
      # `again`: the same build once more without the verify switch, with the
      # binary caches removed so that it reaches the back end.  Every unit
      # but the shared one has a record and an object by now, so none of
      # them is emitted.
      [ "$verify" = again ] && rm -rf "$cwd/.march/cas/artifacts-v2" "$home/.march/cas/artifacts-v2"
      # shellcheck disable=SC2086
      (cd "$cwd" && env HOME="$home" MARCH_UNITS="$units" MARCH_ECHO_CC=1 \
          ${sl:+"MARCH_STDLIB=$sl"} $( [ "$verify" = 1 ] && echo MARCH_OBJECT_STORE_VERIFY=1 ) \
          "$EXE" --compile $flags "$base.march" -o prog) >"$out/$n.log" 2>&1
      rc=$?
      if [ "$rc" -ne 0 ] || [ ! -x "$cwd/prog" ]; then echo "fail($rc)" > "$out/$n.status"; return; fi
      echo ok > "$out/$n.status"
      # Every unit's text, in unit order.
      { cat "$cwd/$base.ll"
        k=1; while [ -f "$cwd/$base.u$k.ll" ]; do echo "; ---- unit $k"; cat "$cwd/$base.u$k.ll"; k=$((k + 1)); done
      } > "$out/$n.units"
      sed -n 's/^MARCH_OBJ_HIT: \(unit [0-9]* of [0-9]* [0-9a-f]*\)$/\1/p' "$out/$n.log" > "$out/$n.keys"
      sed -n 's/^MARCH_OBJ_VERIFY: \([0-9]* of [0-9]*\) units.*/\1/p' "$out/$n.log" > "$out/$n.verified"
      sed -n 's/^MARCH_EMIT_SKIP_VERIFY: \([0-9]* of [0-9]*\) units.*/\1/p' "$out/$n.log" > "$out/$n.records"
      grep -c '^MARCH_EMIT_SKIP: unit ' "$out/$n.log" > "$out/$n.left_out"
      (cd "$cwd" && timeout 5 ./prog </dev/null 2>/dev/null | sed "s#$cwd/#<cwd>/#g" > "$out/$n.run"; echo "exit ${PIPESTATUS[0]}" >> "$out/$n.run")
    }
    # The C runtime's object cache is copied into both HOMEs: it is keyed on
    # the runtime sources and the flags, not on HOME, and compiling it twice
    # per program would be most of the run.  Everything else starts empty.
    if [ -d "$WORK/seed-home/.march/cache/runtime-objs" ]; then
      for hh in "$homeA" "$homeB"; do
        mkdir -p "$hh/.march/cache"
        cp -R "$WORK/seed-home/.march/cache/runtime-objs" "$hh/.march/cache/"
      done
    fi
    stdlib_b="${MARCH_DET_PERTURB_STDLIB:-}"
    run_split 1 "$cwdX" "$homeA" "" 0
    run_split 2 "$cwdX" "$homeA" "" 1
    run_split 3 "$cwdY" "$homeB" "$stdlib_b" 0
    run_split 4 "$cwdY" "$homeB" "$stdlib_b" 1
    run_split 5 "$cwdX" "$homeA" "" again
    s1="$(cat "$out/1.status")"; s2="$(cat "$out/2.status")"
    s3="$(cat "$out/3.status")"; s4="$(cat "$out/4.status")"
    if [ "$s1" != ok ] && [ "$s3" != ok ]; then
      # Not a program that builds (a negative fixture, or one with no main).
      echo "SKIP  $tag" > "$out/result"; exit 0
    fi
    if [ "$s1" != ok ] || [ "$s2" != ok ] || [ "$s3" != ok ] || [ "$s4" != ok ]; then
      why=""
      for n in 2 4; do
        if grep -q 'object store verify FAILED' "$out/$n.log" 2>/dev/null; then
          why="; condition $n: $(grep -m1 'object store verify FAILED' "$out/$n.log")"
        fi
      done
      echo "FAIL  $tag  build status differs: 1=$s1 2=$s2 3=$s3 4=$s4$why" > "$out/result"; exit 0
    fi
    for n in 2 3 4; do
      if ! cmp -s "$out/1.units" "$out/$n.units"; then
        first="$(diff "$out/1.units" "$out/$n.units" | grep '^[<>]' | head -1)"
        echo "FAIL  $tag  conditions (1,$n) unit IR differs; first: $first" > "$out/result"; exit 0
      fi
    done
    n_units="$(( $(grep -c '^; ---- unit ' "$out/1.units") + 1 ))"
    for n in 2 4; do
      # A program too small to split is one unit whatever MARCH_UNITS says,
      # and a one-unit build does not use the store.
      [ "$n_units" -gt 1 ] || continue
      if [ "$(cat "$out/$n.verified")" != "$n_units of $n_units" ]; then
        echo "FAIL  $tag  condition $n: a warm build found '$(cat "$out/$n.verified")' units stored, expected $n_units of $n_units" > "$out/result"; exit 0
      fi
      # ... and a pre-emit record for every unit but the shared one, each
      # naming the text and the unit record that emitting the unit gives
      # (a wrong one fails the build above).
      if [ "$(cat "$out/$n.records")" != "$((n_units - 1)) of $n_units" ]; then
        echo "FAIL  $tag  condition $n: a warm build found pre-emit records for '$(cat "$out/$n.records")' units, expected $((n_units - 1)) of $n_units" > "$out/result"; exit 0
      fi
    done
    # Condition 5: the build that leaves those units out.
    if [ "$n_units" -gt 1 ]; then
      if [ "$(cat "$out/5.status" 2>/dev/null)" != ok ]; then
        echo "FAIL  $tag  condition 5 (units left out of emission): $(cat "$out/5.status" 2>/dev/null)" > "$out/result"; exit 0
      fi
      if [ "$(cat "$out/5.left_out")" != "$((n_units - 1))" ]; then
        echo "FAIL  $tag  condition 5: $(cat "$out/5.left_out") units were left out of emission, expected $((n_units - 1))" > "$out/result"; exit 0
      fi
    fi
    if ! cmp -s "$out/2.keys" "$out/4.keys"; then
      echo "FAIL  $tag  object keys depend on HOME or cwd: $(diff "$out/2.keys" "$out/4.keys" | grep '^[<>]' | head -1)" > "$out/result"; exit 0
    fi
    # Output: only when the first binary is itself stable and in time.
    (cd "$cwdX" && timeout 5 ./prog </dev/null 2>/dev/null | sed "s#$cwdX/#<cwd>/#g" > "$out/1b.run"; echo "exit ${PIPESTATUS[0]}" >> "$out/1b.run")
    if cmp -s "$out/1.run" "$out/1b.run" && ! grep -qx 'exit 124' "$out/1.run"; then
      for n in 2 3 4 5; do
        [ "$n" != 5 ] || [ "$n_units" -gt 1 ] || continue
        if ! cmp -s "$out/1.run" "$out/$n.run"; then
          echo "FAIL  $tag  conditions (1,$n) the program prints differently" > "$out/result"; exit 0
        fi
      done
    fi
    if [ "$n_units" -gt 1 ]; then echo "OK    $tag  units=$n_units" > "$out/result"
    else echo "OK    $tag  units=1 (one unit: no store)" > "$out/result"; fi
    exit 0
  fi
  run_cond() { # <n> <cwd> <home> <stdlib-override-or-empty>
    local n="$1" cwd="$2" home="$3" sl="$4" rc
    if [ "$mode" = check ]; then
      # A rejected program exits 1; the status is part of the output compared.
      (cd "$cwd" && env HOME="$home" ${sl:+"MARCH_STDLIB=$sl"} "$EXE" --check "$base.march") >"$out/$n.txt" 2>&1
      echo "exit $?" >> "$out/$n.txt"
      echo ok > "$out/$n.status"
      return
    fi
    rm -f "$cwd/$base.ll" "$cwd/$base.hashes"
    # $flags is deliberately unquoted: it is a space-separated flag list
    # (e.g. `--topology /abs/path.json`), never a user path with spaces.
    if [ -n "$sl" ]; then
      # shellcheck disable=SC2086
      (cd "$cwd" && HOME="$home" MARCH_STDLIB="$sl" "$EXE" --emit-llvm --dump-impl-hashes $flags "$base.march") >"$out/$n.log" 2>&1
    else
      # shellcheck disable=SC2086
      (cd "$cwd" && HOME="$home" "$EXE" --emit-llvm --dump-impl-hashes $flags "$base.march") >"$out/$n.log" 2>&1
    fi
    rc=$?
    if [ "$rc" -eq 0 ] && [ -f "$cwd/$base.ll" ] && [ -f "$cwd/$base.hashes" ]; then
      mv "$cwd/$base.ll" "$out/$n.ll"; mv "$cwd/$base.hashes" "$out/$n.hashes"
      echo ok > "$out/$n.status"
    else
      echo "fail($rc)" > "$out/$n.status"
    fi
  }
  # "cold" = the HOME has no ~/.cache/march at all; it was just created.
  run_cond 1 "$cwdX" "$homeA" ""
  # A compile that succeeded must have populated the stdlib cache, or
  # condition 2 is not "warm" and the (1,2) comparison is vacuous.
  if [ "$(cat "$out/1.status")" = ok ] && [ ! -d "$homeA/.cache/march" ]; then
    echo "warn: $tag: condition 1 compiled but left no ~/.cache/march; (1,2) did not test cold vs warm" > "$out/warn"
  fi
  run_cond 2 "$cwdX" "$homeA" ""
  run_cond 3 "$cwdY" "$homeB" "$stdlib_b"
  run_cond 4 "$cwdY" "$homeB" "$stdlib_b"

  # Keys are stdlib_ast_<compiler>_<dir>_<source-hash>: with one compiler and
  # one directory, a second key in one HOME means the stdlib bytes changed
  # between its cold and warm compile.  That is the apparatus, not the
  # compiler, and any .ll difference it produces would be misread as drift.
  for hh in "$homeA" "$homeB"; do
    if [ "$(ls "$hh/.cache/march" 2>/dev/null | grep -c '^stdlib_ast_')" -gt 1 ]; then
      echo "FAIL  $tag  stdlib source changed under the oracle ($(ls "$hh/.cache/march" | grep -c '^stdlib_ast_') stdlib_ast keys in one HOME): a concurrent build or checkout rewrote $MARCH_STDLIB; rerun with nothing else touching the tree" > "$out/result"
      exit 0
    fi
  done
  s1="$(cat "$out/1.status")"; s2="$(cat "$out/2.status")"
  s3="$(cat "$out/3.status")"; s4="$(cat "$out/4.status")"
  if [ "$s1" != ok ] && [ "$s2" != ok ] && [ "$s3" != ok ] && [ "$s4" != ok ]; then
    # Ill-typed negative fixtures are expected in the corpus; record them so
    # a run that skips everything is visibly vacuous.
    echo "SKIP  $tag" > "$out/result"; exit 0
  fi
  if [ "$s1" != ok ] || [ "$s2" != ok ] || [ "$s3" != ok ] || [ "$s4" != ok ]; then
    echo "FAIL  $tag  exit status differs: 1=$s1 2=$s2 3=$s3 4=$s4" > "$out/result"; exit 0
  fi
  # Condition 1 is the reference; a program is OK only if 2, 3 and 4 all
  # match it in both files.  Report the first mismatch with its first line.
  exts="ll hashes"; [ "$mode" = check ] && exts=txt
  for n in 2 3 4; do
    for ext in $exts; do
      if ! cmp -s "$out/1.$ext" "$out/$n.$ext"; then
        first="$(diff "$out/1.$ext" "$out/$n.$ext" | grep '^[<>]' | head -1)"
        echo "FAIL  $tag  conditions (1,$n) .$ext differ; first: $first" > "$out/result"
        exit 0
      fi
    done
  done
  echo "OK    $tag" > "$out/result"
  exit 0
fi

# ── driver ───────────────────────────────────────────────────────────────────
CORPUS=small; JOBS=""; WORK=""; SELF_TEST=0; SHARD=""; SPLIT=""
while [ $# -gt 0 ]; do
  case "$1" in
    --corpus) CORPUS="${2:?--corpus needs small or all}"; shift 2 ;;
    --shard) SHARD="${2:?--shard needs K/N}"; shift 2 ;;
    --split) SPLIT="${2:?--split needs a MARCH_UNITS value}"; shift 2 ;;
    -j) JOBS="${2:?-j needs a number}"; shift 2 ;;
    -w) WORK="${2:?-w needs a directory}"; shift 2 ;;
    --self-test) SELF_TEST=1; shift ;;
    -h|--help) sed -n '2,62p' "$0"; exit 0 ;;
    *) echo "unknown argument: $1 (see --help)"; exit 2 ;;
  esac
done
case "$CORPUS" in small|all|errors) ;; *) echo "FATAL: --corpus must be small, all or errors, got: $CORPUS"; exit 2 ;; esac
if [ -n "$SHARD" ]; then
  [[ $SHARD =~ ^([1-9][0-9]*)/([1-9][0-9]*)$ ]] && [ "${BASH_REMATCH[1]}" -le "${BASH_REMATCH[2]}" ] \
    || { echo "FATAL: --shard takes K/N with 1 <= K <= N, got: $SHARD"; exit 2; }
  SHARD_K="${BASH_REMATCH[1]}"; SHARD_N="${BASH_REMATCH[2]}"
fi
[ -x "$EXE" ] || { echo "FATAL: $EXE not built. Run: dune build --root . bin/main.exe"; exit 2; }
"$EXE" --help 2>&1 | grep -q -- '--dump-impl-hashes' \
  || { echo "FATAL: $EXE has no --dump-impl-hashes (stale build?)"; exit 2; }

if [ -z "$JOBS" ]; then
  JOBS="$( (nproc 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 4) )"
fi
if [ -z "$WORK" ]; then
  WORK="$(mktemp -d "${TMPDIR:-/tmp}/det-oracle.XXXXXX")"
  KEEP=0
else
  mkdir -p "$WORK"; KEEP=1
fi
WORK="$(cd "$WORK" && pwd)"
rm -rf "$WORK/out" "$WORK/cwdX" "$WORK/cwdY" "$WORK/homeA" "$WORK/homeB" "$WORK/seed-home"
mkdir -p "$WORK/out"

# ── --self-test: the oracle must go RED on a deliberate perturbation ────────
# Conditions 3/4 compile against a copy of stdlib in which List.map's
# recursive call passes `fn y -> f(y)` instead of `f`: a closure more in a
# function the program reaches, so .ll and .hashes must differ from
# conditions 1/2.  The copy sits in a directory named `stdlib`, as the real
# one does, so the stdlib file names embedded in the fn table read
# `stdlib/list.march` either way and only the edit can make a difference.  A
# GREEN here means the oracle is broken (compare the two shipped-broken
# oracles in CLAUDE.md), and the script exits 1.
if [ "$SELF_TEST" -eq 1 ]; then
  rm -rf "$WORK/stdlib_perturbed"
  mkdir -p "$WORK/stdlib_perturbed"
  cp -R "$ROOT/stdlib" "$WORK/stdlib_perturbed/stdlib"
  lst="$WORK/stdlib_perturbed/stdlib/list.march"
  rec='    Cons(h, t) -> Cons(f(h), map(t, f))'
  grep -qxF "$rec" "$lst" || { echo "FATAL: stdlib/list.march's map has no '$rec' to perturb"; exit 2; }
  awk -v rec="$rec" 'BEGIN{done=0} $0 == rec && !done {print "    Cons(h, t) -> Cons(f(h), map(t, fn y -> f(y)))"; done=1; next} {print}' \
    "$lst" > "$lst.tmp" && mv "$lst.tmp" "$lst"
  grep -qF 'map(t, fn y -> f(y))' "$lst" || { echo "FATAL: perturbation did not land in $lst"; exit 2; }
  # A program that reaches List.map (closure_hof, used before, reaches no
  # stdlib body at all).
  prog="$ROOT/test/native/closure_scalar_abi.march"
  [ -f "$prog" ] || { echo "FATAL: self-test program $prog missing"; exit 2; }
  mkdir -p "$WORK/args"
  printf '%s\n%s\n%s\n%s\n' native_closure_scalar_abi "$prog" "" "${SPLIT:+split $SPLIT}" > "$WORK/args/native_closure_scalar_abi"
  MARCH_DET_PERTURB_STDLIB="$WORK/stdlib_perturbed/stdlib" "$0" --one "$WORK" "$WORK/args/native_closure_scalar_abi"
  res="$(cat "$WORK/out/native_closure_scalar_abi/result")"
  echo "self-test: $res"
  case "$res" in
    FAIL*) echo "self-test RED as required: the oracle detects a perturbed stdlib."; rc=0 ;;
    *)     echo "self-test did NOT go red — the oracle is vacuous; refusing to trust it."; rc=1 ;;
  esac
  [ "$KEEP" -eq 1 ] || rm -rf "$WORK"
  exit "$rc"
fi

# ── corpus (shared with ir-oracle.sh; keep the globs in step) ───────────────
ARGS="$WORK/args"; rm -rf "$ARGS"; mkdir -p "$ARGS"
add_program() { # <tag> <src> <flags> [check]
  # With --split the --check leg is left out: it is the same with or
  # without units.
  if [ -n "$SPLIT" ]; then
    [ -z "${4:-}" ] || return 0
    printf '%s\n%s\n%s\n%s\n' "$1" "$2" "$3" "split $SPLIT" > "$ARGS/$1"
  else
    printf '%s\n%s\n%s\n%s\n' "$1" "$2" "$3" "${4:-}" > "$ARGS/$1"
  fi
}
if [ "$CORPUS" = all ]; then
  globs="$ROOT/test/native/*.march $ROOT/test/snapshots/src/*.march $ROOT/bench/*.march"
elif [ "$CORPUS" = errors ]; then
  globs=""
else
  globs="$ROOT/test/snapshots/src/*.march"
fi
if [ "$CORPUS" = all ] || [ "$CORPUS" = errors ]; then
  for f in "$ROOT"/test/errors/*.march; do
    [ -e "$f" ] || continue
    add_program "errors_$(basename "$f" .march)" "$f" "" check
  done
fi
for f in $globs; do
  [ -e "$f" ] || continue
  # Namespace by parent dir, as ir-oracle does: basenames collide across corpora.
  add_program "$(basename "$(dirname "$f")")_$(basename "$f" .march)" "$f" ""
done
# examples/topology_app: no `main`; forge generates it from topology.toml via
# the digest `forge topology check` writes (it holds no absolute paths), and
# the compiler takes it as --topology.  Stage the project once; the four
# conditions share the digest path exactly as they share the stdlib path.
if [ "$CORPUS" = errors ]; then
  :  # the diagnostic leg alone
elif [ -x "$FORGE" ]; then
  d="$WORK/topology_app"; rm -rf "$d"; mkdir -p "$d"
  cp "$ROOT/examples/topology_app/topology.toml" "$ROOT/examples/topology_app/forge.toml" "$d/"
  cp -R "$ROOT/examples/topology_app/src" "$d/src"
  if (cd "$d" && "$FORGE" topology check) > "$d/topology.check.log" 2>&1 && [ -f "$d/.forge/topology.json" ]; then
    add_program examples_topology_app "$d/src/topology_app.march" "--topology $d/.forge/topology.json"
  else
    echo "FATAL: forge topology check failed; see $d/topology.check.log"; exit 2
  fi
else
  echo "WARNING: no forge exe at $FORGE; skipping examples/topology_app, the program"
  echo "         the known cold/warm drift (#805) showed on.  Build it: dune build --root . forge/bin/main.exe"
fi
# --shard K/N keeps every Nth program of the sorted list, dealt round-robin
# (the way scripts/two-node.sh --list does), so each shard gets a mix of the
# cheap and the heavy programs.  examples_topology_app is kept in EVERY shard:
# it is the program the known drift showed on (see above) and costs one compile.
if [ -n "$SHARD" ]; then
  i=0
  for t in $(LC_ALL=C ls "$ARGS"); do
    i=$((i + 1))
    [ "$t" = examples_topology_app ] && continue
    [ $(( (i - 1) % SHARD_N + 1 )) -eq "$SHARD_K" ] || rm -f "$ARGS/$t"
  done
fi
if [ -n "$SPLIT" ]; then
  # One build to compile the C runtime's objects, which every program's two
  # HOMEs then start with (see the worker).
  rm -rf "$WORK/seed-home" "$WORK/seed"; mkdir -p "$WORK/seed-home" "$WORK/seed"
  printf 'mod Seed do\n  needs IO.Console\n  fn main() do println("seed") end\nend\n' > "$WORK/seed/seed.march"
  (cd "$WORK/seed" && HOME="$WORK/seed-home" "$EXE" --compile seed.march -o seed) > "$WORK/seed/build.log" 2>&1 \
    || { echo "FATAL: the seed build failed; see $WORK/seed/build.log"; exit 2; }
fi
total="$(ls "$ARGS" | wc -l | tr -d ' ')"
echo "determinism-oracle: corpus=$CORPUS${SPLIT:+ split=$SPLIT}${SHARD:+ shard=$SHARD} programs=$total jobs=$JOBS work=$WORK"
start="$(date +%s)"
# xargs -P fans the per-program worker out; each worker writes only under
# its own $WORK/out/<tag>, so there is no shared state to race on.
ls "$ARGS" | sed "s|^|$ARGS/|" | xargs -n 1 -P "$JOBS" "$0" --one "$WORK"
cat "$WORK"/out/*/result | sort > "$WORK/results.txt"
cat "$WORK"/out/*/warn 2>/dev/null | sort -u | head -3
ok="$(grep -c '^OK' "$WORK/results.txt")"
skip="$(grep -c '^SKIP' "$WORK/results.txt")"
fail="$(grep -c '^FAIL' "$WORK/results.txt")"
echo "ok=$ok skipped=$skip failed=$fail elapsed=$(( $(date +%s) - start ))s"
if [ -n "$SPLIT" ]; then
  split_ok="$(grep -c '^OK .*units=[2-9]' "$WORK/results.txt")"
  echo "split builds checked against the object store: $split_ok (the rest built as one unit)"
  [ "$split_ok" -gt 0 ] || { echo "FATAL: no program was split; the store was not exercised"; exit 2; }
fi

min=10; [ "$CORPUS" = all ] && min=100
if [ $((ok + fail)) -lt "$min" ]; then
  echo "FATAL: only $((ok + fail)) programs emitted IR — the corpus is not being"
  echo "exercised (stale build? wrong exe?).  Refusing to report a vacuous verdict."
  [ "$KEEP" -eq 1 ] || rm -rf "$WORK"
  exit 2
fi
if [ "$fail" -gt 0 ]; then
  echo "NONDETERMINISTIC — $fail program(s) differ across HOME/cwd conditions:"
  grep '^FAIL' "$WORK/results.txt"
  echo "(work dir kept: $WORK; compare out/<tag>/{1,2,3,4}.{ll,hashes})"
  exit 1
fi
echo "DETERMINISTIC across $ok programs × 4 conditions (cold/warm HOME × cwd)"
[ "$KEEP" -eq 1 ] || rm -rf "$WORK"
exit 0
