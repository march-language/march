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
# The sweep is parallel and each mode shares one HOME, so a few builds can
# differ between two runs of the same compiler: of two programs with the same
# TIR the second is a cache hit, whichever that is, and a program near the
# time limit passes it on a loaded machine.  Give a check the baseline's
# compiler as MARCH_ORACLE_BASE_EXE and it rebuilds each differing build with
# both compilers, alone, from an empty HOME, and reports what still differs.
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
# <label>.log.  Paths and the process id are replaced, the random name of
# clang's own temporary object (a link error names it), and the directory of
# the cached runtime objects: its name is a key that includes the compiler's
# own digest, so it differs between any two compilers.  What that key stands
# for is compared through the objects themselves (runtime_digest).
# The object store's names are replaced the same way (2026-12-26): a unit is
# compiled in `objects-v1/tmp/<pid>.<n>.u<k>.<key>/`, and a stored unit is
# reported as `MARCH_OBJ_HIT: unit K of N <key>`.  The key holds the
# compiler's digest too, and the directory the process id, so before this
# every split build differed between any two runs.  The unit number stays.
normalise() {
  sed -E -e "s#$1#<dir>#g" -e "s#$WORK/$2/home#<home>#g" \
         -e "s#$MARCH_RUNTIME_DIR#<runtime>#g" -e "s#$ROOT#<root>#g" \
         -e 's#(prog|prog\.so)\.[0-9]+\.#\1.<pid>.#g' \
         -e 's#runtime-objs/[0-9a-f]{2}/[0-9a-f]{62}#runtime-objs/<key>#g' \
         -e 's#objects-v1/tmp/[0-9]+\.[0-9]+\.(u[0-9]+)\.[0-9a-f]+/#objects-v1/tmp/<pid>.<n>.\1.<key>/#g' \
         -e 's#^(MARCH_OBJ_HIT: unit [0-9]+ of [0-9]+) [0-9a-f]+$#\1 <key>#' \
         -e 's#/[^ :()]*/(prog|march_unit)-[0-9a-f]{6}\.o#<cc-tmp>.o#g' "$1/$3.raw" >"$1/$3.log"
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
  objs="$(find "$root" -name '*.o' ! -name static.o 2>/dev/null)"
  # Sorted by name and content, not by path: a mode can hold several sets
  # (programs that reach cleanup pads compile the runtime with one more -D),
  # and their directories are keys again.
  echo "runtime $1 objects=$(printf '%s\n' "$objs" | grep -c .):$(printf '%s\n' "$objs" | while read -r o; do
      [ -n "$o" ] && printf '%s %s\n' "$(basename "$o")" "$(sha <"$o")"; done | LC_ALL=C sort | sha)"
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

# ── recheck: a differing build, again, with both compilers, alone ───────────
# The sweep shares one HOME per mode among parallel builds, so two things can
# differ between two runs of ONE compiler: which of two programs with the same
# TIR is built first (the other is then a cache hit), and a program near the
# time limit on a loaded machine.  With MARCH_ORACLE_BASE_EXE set to the
# baseline's compiler, a check rebuilds every differing build with both
# compilers, serially, each from an empty HOME that holds only that
# compiler's runtime objects, and reports the builds that still differ.
# $1 = mode, $2 = tag, $3 = fixture.  Prints nothing when the two agree.
recheck_one() {
  local m="$1" tag="$2" f="$3" side exe d home flags out
  flags="$(header_flags "$f") $(flags_of "$m")"
  out=prog; [ "$m" = so ] && out=prog.so
  for side in base new; do
    if [ "$side" = base ]; then exe="$MARCH_ORACLE_BASE_EXE"; else exe="$EXE"; fi
    d="$DIR/recheck/$m/$tag/$side"; home="$DIR/recheck/$m/$tag/home-$side"
    rm -rf "$d" "$home"; mkdir -p "$d" "$home/.march/cache"
    cp "$f" "$d/prog.march"
    # The runtime objects this compiler built in the sweep (its own key).
    if [ "$side" = base ]; then cp -R "$DIR/work-baseline/$m/home/.march/cache/runtime-objs" "$home/.march/cache/" 2>/dev/null
    else cp -R "$WORK/$m/home/.march/cache/runtime-objs" "$home/.march/cache/" 2>/dev/null; fi
    for l in cold warm; do
      ( cd "$d" || exit 1
        export HOME="$home" MARCH_ECHO_CC=1
        unset MARCH_UNITS MARCH_SANITIZE
        case "$m" in units) export MARCH_UNITS=4 ;; san) export MARCH_SANITIZE=1 ;; esac
        # shellcheck disable=SC2086
        timeout 900 "$exe" --compile $flags prog.march -o $out >"$l.raw" 2>&1; echo $? >"$l.rc" )
      sed -E -e "s#$d#<dir>#g" -e "s#$home#<home>#g" \
             -e "s#$MARCH_RUNTIME_DIR#<runtime>#g" -e "s#$ROOT#<root>#g" \
             -e 's#(prog|prog\.so)\.[0-9]+\.#\1.<pid>.#g' \
             -e 's#runtime-objs/[0-9a-f]{2}/[0-9a-f]{62}#runtime-objs/<key>#g' \
             -e 's#objects-v1/tmp/[0-9]+\.[0-9]+\.(u[0-9]+)\.[0-9a-f]+/#objects-v1/tmp/<pid>.<n>.\1.<key>/#g' \
             -e 's#^(MARCH_OBJ_HIT: unit [0-9]+ of [0-9]+) [0-9a-f]+$#\1 <key>#' \
             -e 's#/[^ :()]*/(prog|march_unit)-[0-9a-f]{6}\.o#<cc-tmp>.o#g' "$d/$l.raw" >"$d/$l.log"
    done
    if [ "$(cat "$d/cold.rc")" = 0 ] && [ "$m" != so ]; then
      for i in 1 2; do
        ( cd "$(dirname "$f")" || exit 1
          timeout "$RUN_TIMEOUT" "$d/prog" </dev/null 2>/dev/null | sed "s#$d/#<dir>/#g" >"$d/out$i"
          echo "${PIPESTATUS[0]}" >"$d/rc$i" )
      done
    fi
  done
  local b="$DIR/recheck/$m/$tag/base" n="$DIR/recheck/$m/$tag/new" l
  for l in cold warm; do
    if ! cmp -s "$b/$l.rc" "$n/$l.rc" || ! cmp -s "$b/$l.log" "$n/$l.log"; then
      echo "$m $tag: the $l build differs ($(diff "$b/$l.log" "$n/$l.log" | grep -c '^[<>]') lines; $b/$l.log $n/$l.log)"; return 0
    fi
  done
  [ -f "$b/rc1" ] || return 0
  # Output: only when the baseline binary agrees with itself and is in time.
  if cmp -s "$b/out1" "$b/out2" && cmp -s "$b/rc1" "$b/rc2" && [ "$(cat "$b/rc1")" != 124 ]; then
    if { cmp -s "$b/out1" "$n/out1" && cmp -s "$b/rc1" "$n/rc1"; } \
       || { cmp -s "$b/out1" "$n/out2" && cmp -s "$b/rc1" "$n/rc2"; }; then :; else
      # Two equal runs do not make a program deterministic (a line of
      # timings that happened to agree): five more runs of the baseline's
      # binary decide.
      local i stable=1
      for i in 3 4 5 6 7; do
        ( cd "$(dirname "$f")" || exit 1
          timeout "$RUN_TIMEOUT" "$b/prog" </dev/null 2>/dev/null | sed "s#$b/#<dir>/#g" >"$b/out$i"
          echo "${PIPESTATUS[0]}" >"$b/rc$i" )
        if ! cmp -s "$b/out1" "$b/out$i" || ! cmp -s "$b/rc1" "$b/rc$i"; then stable=0; break; fi
      done
      [ "$stable" = 0 ] || echo "$m $tag: the program differs (exit $(cat "$b/rc1") vs $(cat "$n/rc1"); $b/out1 $n/out1)"
    fi
  fi
}

case "$MODE" in
  baseline)
    cp "$WORK/manifest" "$MANIFEST"
    echo "baseline recorded: $MANIFEST"
    ;;
  check)
    if diff -u "$MANIFEST" "$WORK/manifest" >"$DIR/backend.diff"; then
      echo "BACK END IDENTICAL: $got builds ($built built, $ran with output compared) over modes [$MODES]"
    else
      if [ -n "${MARCH_ORACLE_BASE_EXE:-}" ] && ! grep -q '^[-+]runtime ' "$DIR/backend.diff"; then
        [ -x "$MARCH_ORACLE_BASE_EXE" ] || { echo "FATAL: MARCH_ORACLE_BASE_EXE is not an executable"; exit 2; }
        rm -rf "$DIR/recheck"; : >"$DIR/backend.recheck"
        n_re=0
        while read -r m tag; do
          f="$(grep -h -m1 -E "/$(printf '%s' "$tag" | sed -E 's/^(bench|native)_/\1\//; s#^native/#test/native/#')\.march\$" "$WORK"/*.fixtures | head -1)"
          [ -n "$f" ] || { echo "$m $tag: fixture not found" >>"$DIR/backend.recheck"; continue; }
          n_re=$((n_re + 1))
          recheck_one "$m" "$tag" "$f" >>"$DIR/backend.recheck"
        done < <(grep '^+[a-z]' "$DIR/backend.diff" | cut -c2- | cut -d' ' -f1,2)
        if [ -s "$DIR/backend.recheck" ]; then
          echo "BACK END DIFFERS: $(wc -l <"$DIR/backend.recheck" | tr -d ' ') of $got builds, after $n_re were rebuilt alone with both compilers:"
          cat "$DIR/backend.recheck"
          exit 1
        fi
        echo "BACK END IDENTICAL: $got builds ($built built, $ran with output compared) over modes [$MODES]"
        echo "  $n_re builds differed in the parallel sweep and are identical when rebuilt alone with both compilers (see the header: shared-cache order, time limit)"
        exit 0
      fi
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
