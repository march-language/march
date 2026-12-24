#!/usr/bin/env bash
# Units-emit oracle: the units of a split build (MARCH_UNITS) emitted by
# several processes must be, byte for byte, the units one process emits.
#
# For every bench/*.march and test/native/*.march, and each requested
# setting, it runs `--emit-llvm` twice in the same directory: once with
# MARCH_UNITS_EMIT_JOBS=1 (serial emission, the reference) and once with
# MARCH_UNITS_EMIT_JOBS=<n>, and compares every unit file.  A program that
# does not split under a setting (one unit, or it does not compile) is counted
# and skipped.  It also requires that the second run really emitted in
# children (the compiler says so under MARCH_UNITS_EMIT_DEBUG), so a build
# that quietly stayed in one process cannot pass as "identical".
#
#   scripts/units-emit-oracle.sh                        # MARCH_UNITS=4, 4 emit jobs
#   scripts/units-emit-oracle.sh --units "2 8 module"   # several settings
#   scripts/units-emit-oracle.sh --emit-jobs 3
#   scripts/units-emit-oracle.sh --corpus bench         # bench | native | all
#   scripts/units-emit-oracle.sh --only 'atom|panic'    # programs whose path matches
#   scripts/units-emit-oracle.sh --extra "--hot-reload X"
#
# Exit 0 only when no unit differs.  Runs MARCH_ORACLE_JOBS programs at once
# (default: CPU count) under a private HOME.
#
# Prove it red before trusting a green, by breaking parallel emission on
# purpose in lib/tir/llvm_units.ml (for example: do not merge the children's
# C symbols before the shared unit is built) and seeing shared units differ.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
EXE="${MARCH_ORACLE_EXE:-$ROOT/_build/default/bin/main.exe}"
UNITS="4"
EMIT_JOBS=4
CORPUS="all"
ONLY=""
EXTRA=""
WORK=""
USAGE='usage: units-emit-oracle.sh [--units "2 4 module"] [--emit-jobs N] [--corpus bench|native|all] [--only REGEX] [--extra FLAGS] [--dir DIR]'
while [ $# -gt 0 ]; do
  case "$1" in
    --units)     UNITS="$2"; shift 2 ;;
    --emit-jobs) EMIT_JOBS="$2"; shift 2 ;;
    --corpus)    CORPUS="$2"; shift 2 ;;
    --only)      ONLY="$2"; shift 2 ;;
    --extra)     EXTRA="$2"; shift 2 ;;
    --dir)       WORK="$2"; shift 2 ;;
    *) echo "$USAGE"; exit 2 ;;
  esac
done
[ -x "$EXE" ] || { echo "FATAL: $EXE not built. Run: dune build --root . bin/main.exe"; exit 2; }
[ -n "$WORK" ] || WORK="$(mktemp -d "${TMPDIR:-/tmp}/units-emit-oracle.XXXXXX")"
mkdir -p "$WORK/home" "$WORK/res"
rm -f "$WORK"/res/*
JOBS="${MARCH_ORACLE_JOBS:-$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)}"
export HOME="$WORK/home"
export MARCH_STDLIB="${MARCH_STDLIB:-$ROOT/stdlib}"
export EXE WORK UNITS EXTRA EMIT_JOBS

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
[ ${#files[@]} -gt 0 ] || { echo "FATAL: no program selected"; exit 2; }

# The flags a fixture asks for in its first five lines (`-- compile-flags: …`).
header_flags() {
  head -5 "$1" | sed -n 's/^-- compile-flags: *//p' | head -1
}
export -f header_flags

one() {
  f="$1"
  tag="$(basename "$(dirname "$f")")_$(basename "$f" .march)"
  flags="$(header_flags "$f") $EXTRA"
  for u in $UNITS; do
    d="$WORK/p/$tag.$u"
    rm -rf "$d"; mkdir -p "$d/serial" "$d/par"
    cp "$f" "$d/prog.march"
    # Both runs emit beside the same source path: the IR embeds it.
    emit() { # $1 = emit jobs, $2 = where the unit files go
      rm -f "$d"/prog.ll "$d"/prog.u*.ll
      # shellcheck disable=SC2086
      ( cd "$d" && MARCH_UNITS="$u" MARCH_UNITS_EMIT_JOBS="$1" MARCH_UNITS_EMIT_DEBUG=trace \
          timeout 600 "$EXE" --emit-llvm $flags prog.march >"$2/log" 2>&1 ) || return 1
      mv "$d"/prog.ll "$d"/prog.u*.ll "$2/" 2>/dev/null
      [ -f "$2/prog.ll" ]
    }
    if ! emit 1 "$d/serial"; then echo "skip-nobuild $tag" >"$WORK/res/$tag.$u"; continue; fi
    if [ ! -f "$d/serial/prog.u1.ll" ]; then echo "skip-one-unit $tag" >"$WORK/res/$tag.$u"; continue; fi
    if ! emit "$EMIT_JOBS" "$d/par"; then
      echo "DIFF $tag units=$u: serial emission succeeds, parallel emission fails" >"$WORK/res/$tag.$u"; continue
    fi
    if ! grep -q 'children, ok' "$d/par/log"; then
      echo "DIFF $tag units=$u: the units were not emitted in children ($(grep '\[units\]' "$d/par/log" | head -1))" >"$WORK/res/$tag.$u"; continue
    fi
    bad=""
    for s in "$d"/serial/*.ll; do
      cmp -s "$s" "$d/par/$(basename "$s")" || bad="$bad $(basename "$s")"
    done
    [ "$(ls "$d/serial" | wc -l)" = "$(ls "$d/par" | wc -l)" ] || bad="$bad (unit count)"
    if [ -n "$bad" ]; then echo "DIFF $tag units=$u:$bad" >"$WORK/res/$tag.$u"
    else echo "same $tag" >"$WORK/res/$tag.$u"; rm -rf "$d"; fi
  done
}
export -f one

printf '%s\0' "${files[@]}" | xargs -0 -P "$JOBS" -n 1 bash -c 'one "$1"' _ \
  || { echo "FATAL: xargs failed; the sweep is incomplete"; exit 2; }

want=$(( ${#files[@]} * $(echo $UNITS | wc -w) ))
got=$(ls "$WORK/res" | wc -l | tr -d ' ')
[ "$got" -eq "$want" ] || { echo "FATAL: $got of $want results"; exit 2; }
same=$(cat "$WORK"/res/* | grep -c '^same')
one_unit=$(cat "$WORK"/res/* | grep -c '^skip-one-unit')
nobuild=$(cat "$WORK"/res/* | grep -c '^skip-nobuild')
diffs=$(cat "$WORK"/res/* | grep -c '^DIFF')
echo "units=\"$UNITS\" emit-jobs=$EMIT_JOBS: $same identical, $one_unit not split (one unit), $nobuild do not compile, $diffs DIFFERENT"
if [ "$same" -lt 20 ] && [ -z "$ONLY" ]; then
  echo "FATAL: only $same programs were compared; the corpus is not being exercised"; exit 2
fi
if [ "$diffs" -gt 0 ]; then
  cat "$WORK"/res/* | grep '^DIFF' | head -40
  echo "(work dir: $WORK)"
  exit 1
fi
rm -rf "$WORK/p"
exit 0
