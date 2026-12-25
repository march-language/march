#!/usr/bin/env bash
# Back-end oracle: proves a change to the emit, clang and link region of the
# driver (bin/stage_backend.ml) moved no behaviour.
#
# No other oracle reaches that region: ir-oracle stops at --emit-llvm, before
# any clang command is built, and the units oracle compares one compiler with
# itself.  This one records, per program and per build mode, what a real
# `--compile` does, and compares two compilers on it:
#
#   - the compiler's exit status and its stderr with MARCH_ECHO_CC=1, which
#     prints every clang command (unit compiles, the link) in order.  Paths
#     and the process id are replaced, nothing else;
#   - the same for a second build in the same directory (a warm CAS: it must
#     be served from the cache and print what the baseline's hit printed);
#   - the C runtime objects each mode compiled into its cache, by name and
#     content (the flags they were compiled under are not echoed, and the
#     cache directory's name cannot be compared: it is a key that includes
#     the compiler's own digest);
#   - the built program's exit status and stdout.
#
#   scripts/backend-oracle.sh baseline /tmp/be     # record (old compiler)
#   scripts/backend-oracle.sh check    /tmp/be     # compare (new compiler)
#
# Options (after the directory; a baseline and its check must agree on them,
# the manifest's first line records them and a check with others is refused):
#   --corpus bench|native|all   which programs (default all: bench/ and test/native/)
#   --only REGEX                programs whose path matches
#   --modes "dev units ..."     build modes, default "dev units release hot san so dbg rct"
#
# Modes.  dev: the default dev build (splits a large program).  units:
# MARCH_UNITS=4, so every program crosses the split path.  Both run over the
# whole corpus.  release (--opt 2) and hot (--hot-reload Oracle, a server
# build) run over bench/ and every fourth test/native program: they differ
# from dev in flags, not per program.  The remaining modes cover the other
# arms of the region and run over bench/ only: san (MARCH_SANITIZE=1), so
# (--compile-so --hot-reload Oracle, a patch; not run), dbg (--debug-info),
# rct (--rc-trace).
#
# Each mode starts from an empty private HOME.  Its first program is built
# serially: that build compiles the C runtime (a cold runtime-object cache),
# and its command lines are recorded like any other.  The rest then fan out
# over MARCH_ORACLE_JOBS processes with a warm runtime cache.
#
# A program whose own output differs between two runs of the baseline binary
# is compared on exit status only, and one that runs past the time limit on
# its build only; the manifest says which, and the check follows the baseline.
#
# MARCH_ORACLE_EXE points at a frozen copy of the compiler (the baseline's
# usual case: the old compiler, saved before the tree was rebuilt).  Both
# sides read the stdlib and the runtime from this tree.
#
# Prove it red before trusting a green: perturb the region on purpose (drop a
# flag from the unit compile command, reorder the link inputs) and see the
# check fail.
set -uo pipefail

USAGE='usage: backend-oracle.sh baseline|check <dir> [--corpus bench|native|all] [--only REGEX] [--modes "dev units ..."]'
MODE="${1:?$USAGE}"
DIR="${2:?$USAGE}"
shift 2
CORPUS="all"
ONLY=""
MODES="dev units release hot san so dbg rct"
while [ $# -gt 0 ]; do
  case "$1" in
    --corpus) CORPUS="$2"; shift 2 ;;
    --only)   ONLY="$2"; shift 2 ;;
    --modes)  MODES="$2"; shift 2 ;;
    *) echo "$USAGE"; exit 2 ;;
  esac
done
case "$MODE" in baseline|check) ;; *) echo "$USAGE"; exit 2 ;; esac
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
EXE="${MARCH_ORACLE_EXE:-$ROOT/_build/default/bin/main.exe}"
[ -x "$EXE" ] || { echo "FATAL: $EXE not built. Run: dune build --root . bin/main.exe"; exit 2; }
mkdir -p "$DIR"
DIR="$(cd "$DIR" && pwd)"
WORK="$DIR/work-$MODE"
MANIFEST="$DIR/backend.manifest"
if [ -n "${MARCH_BACKEND_ORACLE_RESUME:-}" ] && [ -d "$WORK/parts" ]; then
  rm -f "$WORK"/parts/*.new
else
  rm -rf "$WORK"; mkdir -p "$WORK/parts"
fi
JOBS="${MARCH_ORACLE_JOBS:-$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)}"
RUN_TIMEOUT="${MARCH_BACKEND_ORACLE_TIMEOUT:-5}"
export MARCH_STDLIB="${MARCH_STDLIB:-$ROOT/stdlib}"
export MARCH_RUNTIME_DIR="${MARCH_RUNTIME_DIR:-$ROOT/_build/default/runtime}"
[ -f "$MARCH_RUNTIME_DIR/march_runtime.c" ] || { echo "FATAL: no runtime at $MARCH_RUNTIME_DIR"; exit 2; }
HEADER="OPTIONS corpus=$CORPUS only=$ONLY modes=$MODES timeout=$RUN_TIMEOUT"
if [ "$MODE" = check ]; then
  [ -f "$MANIFEST" ] || { echo "FATAL: no baseline at $MANIFEST"; exit 2; }
  if [ "$(head -1 "$MANIFEST")" != "$HEADER" ]; then
    echo "FATAL: the baseline was recorded with other options:"
    echo "  baseline: $(head -1 "$MANIFEST")"
    echo "  check:    $HEADER"
    exit 2
  fi
fi
export EXE WORK ROOT MODE MANIFEST RUN_TIMEOUT

sha() { shasum -a 256 | cut -d' ' -f1; }
export -f sha

# The flags a fixture asks for in its first five lines (`-- compile-flags: …`).
header_flags() {
  head -5 "$1" | sed -n 's/^-- compile-flags: *//p' | head -1
}
export -f header_flags

# $1 = build mode: prints the compiler flags; the environment is set by env_of.
flags_of() {
  case "$1" in
    dev|units|san) echo "" ;;
    release) echo "--opt 2" ;;
    hot)     echo "--hot-reload Oracle" ;;
    so)      echo "--compile-so --hot-reload Oracle" ;;
    dbg)     echo "--debug-info" ;;
    rct)     echo "--rc-trace" ;;
    *) echo "unknown mode $1" >&2; exit 2 ;;
  esac
}
export -f flags_of

# $1 = build directory, $2 = build mode, $3 = cold|warm: <label>.raw to
# <label>.log.  Paths and the process id are replaced, and the directory of
# the cached runtime objects: its name is a key that includes the compiler's
# own digest, so it differs between any two compilers.  What that key stands
# for is compared through the objects themselves (runtime_digest).
normalise() {
  sed -E -e "s#$1#<dir>#g" -e "s#$WORK/$2/home#<home>#g" \
         -e "s#$MARCH_RUNTIME_DIR#<runtime>#g" -e "s#$ROOT#<root>#g" \
         -e 's#(prog|prog\.so)\.[0-9]+\.#\1.<pid>.#g' \
         -e 's#runtime-objs/[0-9a-f]{2}/[0-9a-f]{62}#runtime-objs/<key>#g' "$1/$3.raw" >"$1/$3.log"
}
export -f normalise

# $1 = build mode: one line for the runtime objects the mode's builds
# compiled into its HOME, by name and content.  The same sources under the
# same flags give the same objects, so a changed runtime flag shows here.
# All but mimalloc's static.o, which holds its own compile time (__TIME__ in
# third_party/mimalloc/src/options.c) and so differs on every compile.  Not
# for dbg: with -g an object records the directory it was compiled in, and
# that directory is the cache key.
runtime_digest() {
  local root="$WORK/$1/home/.march/cache/runtime-objs"
  local objs
  if [ "$1" = dbg ]; then
    echo "runtime dbg objects=$(find "$root" -name '*.o' 2>/dev/null | wc -l | tr -d ' '):(names only) $(find "$root" -name '*.o' 2>/dev/null | xargs -n 1 basename | LC_ALL=C sort | sha)"
    return 0
  fi
  objs="$(find "$root" -name '*.o' ! -name static.o 2>/dev/null | LC_ALL=C sort)"
  echo "runtime $1 objects=$(printf '%s\n' "$objs" | grep -c .):$(printf '%s\n' "$objs" | while read -r o; do
      [ -n "$o" ] && printf '%s %s\n' "$(basename "$o")" "$(sha <"$o")"; done | sha)"
}

# $1 = fixture, $2 = build mode.  Writes $WORK/parts/<mode>.<tag>: one
# manifest line, and keeps the normalised logs beside the build for the diff.
one() {
  f="$1"; m="$2"
  tag="$(basename "$(dirname "$f")")_$(basename "$f" .march)"
  d="$WORK/$m/p/$tag"
  # A resumed run: this build is done.
  [ ! -e "$WORK/parts/$m.$tag" ] || return 0
  rm -rf "$d"; mkdir -p "$d"
  cp "$f" "$d/prog.march"
  flags="$(header_flags "$f") $(flags_of "$m")"
  out=prog; [ "$m" = so ] && out=prog.so
  build() { # $1 = label
    # `|| exit`: never run the compiler in the caller's directory.
    ( cd "$d" || exit 1
      export HOME="$WORK/$m/home" MARCH_ECHO_CC=1
      unset MARCH_UNITS MARCH_SANITIZE
      case "$m" in units) export MARCH_UNITS=4 ;; san) export MARCH_SANITIZE=1 ;; esac
      # shellcheck disable=SC2086
      timeout 900 "$EXE" --compile $flags prog.march -o $out >"$1.raw" 2>&1; echo $? >"$1.rc" )
    normalise "$d" "$m" "$1"
  }
  build cold
  build warm
  line="$m $tag cold=$(cat "$d/cold.rc"):$(sha <"$d/cold.log") warm=$(cat "$d/warm.rc"):$(sha <"$d/warm.log")"
  if [ "$(cat "$d/cold.rc")" != 0 ] || [ "$m" = so ]; then
    echo "$line run=none" >"$WORK/parts/$m.$tag"; return 0
  fi
  run() { # $1 = index
    # From the fixture's directory (some read sibling files).
    ( cd "$(dirname "$f")" || exit 1
      timeout "$RUN_TIMEOUT" "$d/prog" </dev/null 2>/dev/null \
        | sed "s#$d/#<dir>/#g" >"$d/out$1"; echo "${PIPESTATUS[0]}" >"$d/rc$1" )
  }
  # What the baseline decided for this program: full, status or build.
  if [ "$MODE" = check ]; then
    kind="$(grep -m1 "^$m $tag " "$MANIFEST" | sed -n 's/.* run=\([a-z]*\).*/\1/p')"
    [ -n "$kind" ] || kind=full
  else
    kind=full
  fi
  if [ "$kind" = build ]; then echo "$line run=build" >"$WORK/parts/$m.$tag"; return 0; fi
  run 1
  if [ "$MODE" = baseline ]; then
    if [ "$(cat "$d/rc1")" = 124 ]; then kind=build
    else
      run 2
      if ! cmp -s "$d/out1" "$d/out2" || ! cmp -s "$d/rc1" "$d/rc2"; then kind=status; fi
    fi
  fi
  case "$kind" in
    build)  echo "$line run=build" ;;
    # Scheduling-sensitive output: the status of a run is not stable either
    # for a few of these, so only "it built and started" is compared.
    status) echo "$line run=status" ;;
    *)      echo "$line run=full:$(cat "$d/rc1"):$(sha <"$d/out1")" ;;
  esac >"$WORK/parts/$m.$tag"
}
export -f one

files=()
bench_files=("$ROOT"/bench/*.march)
case "$CORPUS" in
  bench)  files+=("${bench_files[@]}") ;;
  native) files+=("$ROOT"/test/native/*.march) ;;
  all)    files+=("${bench_files[@]}" "$ROOT"/test/native/*.march) ;;
  *) echo "unknown corpus $CORPUS"; exit 2 ;;
esac
filter() { # reads paths, keeps those matching --only
  if [ -n "$ONLY" ]; then grep -E "$ONLY" || true; else cat; fi
}

start_s=$(date +%s)
want=0
# MARCH_BACKEND_ORACLE_RESUME=1: keep what an interrupted run of this mode
# left in <dir>.  A build that has its result is not built again; its logs
# are normalised again (so a change to what `normalise` replaces applies to
# them) and it keeps its run= field.
if [ -n "${MARCH_BACKEND_ORACLE_RESUME:-}" ]; then
  for part in "$WORK"/parts/*; do
    [ -e "$part" ] || continue
    name="$(basename "$part")"; m="${name%%.*}"; tag="${name#*.}"
    d="$WORK/$m/p/$tag"
    normalise "$d" "$m" cold; normalise "$d" "$m" warm
    echo "$m $tag cold=$(cat "$d/cold.rc"):$(sha <"$d/cold.log") warm=$(cat "$d/warm.rc"):$(sha <"$d/warm.log") $(sed 's/.* run=/run=/' "$part")" >"$part.new"
    mv "$part.new" "$part"
  done
fi
for m in $MODES; do
  flags_of "$m" >/dev/null || exit 2
  mkdir -p "$WORK/$m/home"
  case "$m" in
    dev|units) printf '%s\n' "${files[@]}" ;;
    # bench/ whole, and every fourth test/native program.
    release|hot) printf '%s\n' "${files[@]}" | awk '/\/test\/native\// { n++; if (n % 4 != 1) next } { print }' ;;
    *) if [ "$CORPUS" = native ]; then printf '%s\n' "${files[@]}" | head -40; else printf '%s\n' "${bench_files[@]}"; fi ;;
  esac | filter >"$WORK/$m.fixtures"
  n=$(wc -l <"$WORK/$m.fixtures" | tr -d ' ')
  [ "$n" -gt 0 ] || continue
  want=$((want + n))
  # The first program alone: it compiles the C runtime into the empty HOME.
  one "$(head -1 "$WORK/$m.fixtures")" "$m"
  # xargs appends the path after the fixed argument: $1 = mode, $2 = path.
  tail -n +2 "$WORK/$m.fixtures" | tr '\n' '\0' \
    | xargs -0 -P "$JOBS" -n 1 bash -c 'one "$2" "$1"' _ "$m" \
    || { echo "FATAL: xargs failed in mode $m; the sweep is incomplete"; exit 2; }
done
got=$(ls "$WORK/parts" | wc -l | tr -d ' ')
echo "jobs=$JOBS elapsed=$(( $(date +%s) - start_s ))s results=$got"
[ "$got" -eq "$want" ] || { echo "FATAL: $got of $want builds produced a result"; exit 2; }

{ echo "$HEADER"
  for m in $MODES; do runtime_digest "$m"; done
  cat "$WORK"/parts/* 2>/dev/null | LC_ALL=C sort; } >"$WORK/manifest"
built=$(grep -c ' cold=0:' "$WORK/manifest" || true)
ran=$(grep -c ' run=full:' "$WORK/manifest" || true)
echo "programs x modes: $got, built: $built, output compared: $ran"
if [ "$built" -lt 1 ] || [ "$ran" -lt 1 ]; then
  echo "FATAL: nothing was built and run; refusing a vacuous result"; exit 2
fi

case "$MODE" in
  baseline)
    cp "$WORK/manifest" "$MANIFEST"
    echo "baseline recorded: $MANIFEST"
    ;;
  check)
    if diff -u "$MANIFEST" "$WORK/manifest" >"$DIR/backend.diff"; then
      echo "BACK END IDENTICAL: $got builds ($built built, $ran with output compared) over modes [$MODES]"
    else
      echo "BACK END DIFFERS: $(grep -c '^+[a-z]' "$DIR/backend.diff") of $got builds; see $DIR/backend.diff"
      # Show the first differing log, which is what a reader needs.
      grep '^[-+]runtime ' "$DIR/backend.diff" || true
      first="$(grep '^+[a-z]' "$DIR/backend.diff" | grep -v '^+runtime ' | head -1 | cut -c2- | cut -d' ' -f1,2)"
      fm="${first%% *}"; ft="${first##* }"
      for l in cold warm; do
        a="$DIR/work-baseline/$fm/p/$ft/$l.log"; b="$WORK/$fm/p/$ft/$l.log"
        if [ -f "$a" ] && [ -f "$b" ] && ! cmp -s "$a" "$b"; then
          echo "--- first difference: $fm $ft ($l build) ---"
          diff "$a" "$b" | head -20
        fi
      done
      exit 1
    fi
    ;;
esac
