#!/usr/bin/env bash
# Units oracle: a program split into several LLVM units (MARCH_UNITS, package
# B3 of specs/plans/2026-12-21-compiler-speed-parallel-plan.md) must link and
# behave as the one-unit build does.
#
# For every bench/*.march and test/native/*.march it builds the program with
# MARCH_UNITS=1 (one unit, the reference) and once per requested setting, runs
# each binary, and compares exit status and stdout.  The setting `auto` is the
# switch unset: the default a dev build gets, which splits a program by its
# size and leaves a small one whole (so over these corpora it mostly builds
# one unit; a fixed count is what crosses unit boundaries in every program).  A program whose one-unit build prints
# different text on two runs (scheduling order, timings, addresses) is
# compared on exit status only and counted as "status-only".  A program the
# one-unit build cannot compile is skipped: both builds must then fail.
#
#   scripts/units-oracle.sh                       # MARCH_UNITS=2 over both corpora
#   scripts/units-oracle.sh --units "2 4 module"  # several settings
#   scripts/units-oracle.sh --units "auto 8"      # the default, and its largest count
#   scripts/units-oracle.sh --corpus bench        # bench | native | all
#   scripts/units-oracle.sh --only 'atom|panic'   # programs whose path matches
#   scripts/units-oracle.sh --extra "--hot-reload X"  # extra compiler flags, both sides
#
# Exit 0 only when no program differs.  Runs MARCH_ORACLE_JOBS programs at
# once (default: CPU count) under a private HOME, and bypasses the binary
# caches (each program is compiled in its own fresh directory under that HOME).
#
# Prove it red before trusting a green, by breaking the split on purpose in
# lib/tir/llvm_units.ml (for example: leave the other units' atoms out of the
# shared atom table) and seeing the atom fixtures differ.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
EXE="${MARCH_ORACLE_EXE:-$ROOT/_build/default/bin/main.exe}"
UNITS="2"
CORPUS="all"
ONLY=""
EXTRA=""
WORK="${MARCH_UNITS_ORACLE_DIR:-}"
while [ $# -gt 0 ]; do
  case "$1" in
    --units)  UNITS="$2"; shift 2 ;;
    --corpus) CORPUS="$2"; shift 2 ;;
    --only)   ONLY="$2"; shift 2 ;;
    --extra)  EXTRA="$2"; shift 2 ;;
    --dir)    WORK="$2"; shift 2 ;;
    *) echo "usage: units-oracle.sh [--units \"2 4 module auto\"] [--corpus bench|native|all] [--only REGEX] [--extra FLAGS] [--dir DIR]"; exit 2 ;;
  esac
done
[ -x "$EXE" ] || { echo "FATAL: $EXE not built. Run: dune build --root . bin/main.exe"; exit 2; }
[ -n "$WORK" ] || WORK="$(mktemp -d "${TMPDIR:-/tmp}/units-oracle.XXXXXX")"
mkdir -p "$WORK/home" "$WORK/res"
rm -f "$WORK"/res/*
JOBS="${MARCH_ORACLE_JOBS:-$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)}"
RUN_TIMEOUT="${MARCH_UNITS_ORACLE_TIMEOUT:-60}"
export HOME="$WORK/home"
export MARCH_STDLIB="${MARCH_STDLIB:-$ROOT/stdlib}"
export MARCH_RUNTIME_DIR="${MARCH_RUNTIME_DIR:-$ROOT/_build/default/runtime}"
export EXE WORK UNITS EXTRA RUN_TIMEOUT ROOT

files=()
case "$CORPUS" in
  bench)  files+=("$ROOT"/bench/*.march) ;;
  native) files+=("$ROOT"/test/native/*.march) ;;
  all)    files+=("$ROOT"/bench/*.march "$ROOT"/test/native/*.march) ;;
  *) echo "unknown corpus $CORPUS"; exit 2 ;;
esac
if [ -n "$ONLY" ]; then
  kept=()
  for f in "${files[@]}"; do if echo "$f" | grep -qE "$ONLY"; then kept+=("$f"); fi; done
  files=("${kept[@]+"${kept[@]}"}")
fi

# The flags a fixture asks for in its first five lines (`-- compile-flags: …`).
header_flags() {
  head -5 "$1" | sed -n 's/^-- compile-flags: *//p' | head -1
}
export -f header_flags

one() {
  f="$1"
  tag="$(basename "$(dirname "$f")")_$(basename "$f" .march)"
  d="$WORK/p/$tag"
  rm -rf "$d"; mkdir -p "$d"
  flags="$(header_flags "$f") $EXTRA"
  # Compile from the fixture's own directory (some read sibling files), with
  # outputs in $d.  A fresh -o path per build; the IR goes beside the source
  # otherwise, so each build copies the source into its own directory.
  build() { # $1 = label, $2 = MARCH_UNITS value, or `auto` for unset
    mkdir -p "$d/$1"
    cp "$f" "$d/$1/prog.march"
    ( cd "$d/$1" &&
      if [ "$2" = auto ]; then unset MARCH_UNITS; else export MARCH_UNITS="$2"; fi
      # shellcheck disable=SC2086
      timeout 600 "$EXE" --compile $flags prog.march -o prog >build.log 2>&1 )
  }
  run() { # $1 = label, $2 = run index
    # The build directory is replaced in the output: a program that prints
    # its own path (argv[0]) would otherwise differ between any two builds.
    ( cd "$(dirname "$f")" && timeout "$RUN_TIMEOUT" "$d/$1/prog" </dev/null 2>"$d/$1/err$2" | sed "s#$d/$1/#<build>/#g" >"$d/$1/out$2"; echo "${PIPESTATUS[0]}" >"$d/$1/rc$2" )
  }
  # Whether three more runs of the one-unit build disagree with the first.
  unstable_ref() {
    for i in 3 4 5; do
      run ref $i
      if ! cmp -s "$d/ref/out1" "$d/ref/out$i"; then return 0; fi
    done
    return 1
  }
  if ! build ref 1; then
    # Not a program the one-unit build accepts: the split build must refuse it too.
    for u in $UNITS; do
      if build "u$u" "$u"; then echo "DIFF $tag units=$u: one unit fails to build, the split build succeeds" >"$WORK/res/$tag.$u"; fi
    done
    echo "skip-nobuild $tag" >"$WORK/res/$tag.ref"
    return 0
  fi
  run ref 1; run ref 2
  mode=full
  if ! cmp -s "$d/ref/out1" "$d/ref/out2" || ! cmp -s "$d/ref/rc1" "$d/ref/rc2"; then mode=status; fi
  if [ "$(cat "$d/ref/rc1")" = 124 ]; then mode=link; fi
  for u in $UNITS; do
    l="u$u"
    if ! build "$l" "$u"; then
      echo "DIFF $tag units=$u: split build failed: $(tail -3 "$d/$l/build.log" | tr '\n' ' ')" >"$WORK/res/$tag.$u"; continue
    fi
    if [ "$mode" = link ]; then echo "ok-link $tag units=$u" >"$WORK/res/$tag.$u"; continue; fi
    run "$l" 1
    if [ "$mode" = status ]; then
      # Scheduling-sensitive: either reference status is acceptable.
      rc="$(cat "$d/$l/rc1")"
      if [ "$rc" = "$(cat "$d/ref/rc1")" ] || [ "$rc" = "$(cat "$d/ref/rc2")" ]; then
        echo "ok-status $tag units=$u" >"$WORK/res/$tag.$u"
      else
        echo "DIFF $tag units=$u: exit $rc, one unit exits $(cat "$d/ref/rc1")" >"$WORK/res/$tag.$u"
      fi
    elif cmp -s "$d/ref/out1" "$d/$l/out1" && cmp -s "$d/ref/rc1" "$d/$l/rc1"; then
      echo "ok $tag units=$u" >"$WORK/res/$tag.$u"
    elif unstable_ref; then
      # The one-unit build's own output moves between runs (a timing line
      # that two runs happened to agree on): compare the status only.
      if cmp -s "$d/ref/rc1" "$d/$l/rc1"; then echo "ok-status $tag units=$u" >"$WORK/res/$tag.$u"
      else echo "DIFF $tag units=$u: exit $(cat "$d/$l/rc1"), one unit exits $(cat "$d/ref/rc1")" >"$WORK/res/$tag.$u"; fi
    else
      echo "DIFF $tag units=$u: exit $(cat "$d/$l/rc1") vs $(cat "$d/ref/rc1"); stdout $(cmp -s "$d/ref/out1" "$d/$l/out1" && echo same || echo differs) ($d)" >"$WORK/res/$tag.$u"
    fi
  done
}
export -f one

# Warm the private HOME's stdlib cache once, serially, so workers do not race to write it.
( cd "$WORK" && printf 'fn main() do println("warm") end\n' > warm.march && "$EXE" --compile warm.march -o warm >/dev/null 2>&1 )

printf '%s\n' "${files[@]}" | xargs -P "$JOBS" -I{} bash -c 'one "$@"' _ {}

cat "$WORK"/res/* 2>/dev/null | sort > "$WORK/summary.txt"
n_ok=$(grep -c '^ok ' "$WORK/summary.txt" || true)
n_status=$(grep -c '^ok-status ' "$WORK/summary.txt" || true)
n_link=$(grep -c '^ok-link ' "$WORK/summary.txt" || true)
n_skip=$(grep -c '^skip-nobuild ' "$WORK/summary.txt" || true)
n_diff=$(grep -c '^DIFF ' "$WORK/summary.txt" || true)
grep '^DIFF ' "$WORK/summary.txt" || true
echo "units-oracle: units=[$UNITS] programs=${#files[@]}: $n_ok same output and status, $n_status status-only, $n_link link-only (run timed out), $n_skip not buildable, $n_diff DIFFERENT  (work dir $WORK)"
[ "$n_diff" = 0 ] && [ "$n_ok" -gt 0 ]
