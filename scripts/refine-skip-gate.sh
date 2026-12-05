#!/usr/bin/env bash
# Refinement-skip identity gate: skipping the refinement pass on a program that
# gives it nothing to check must not change one byte of what `march --check`
# prints.
#
# `Refine_check.check_module` skips its stdlib-wide phases (termination graph,
# reflection, lemma gating, the induction-hypothesis walk, the final walk) when
# `nothing_to_check` finds no refinement, proof, assertion, `cap` or proof
# attribute in the user's own declarations and no mention of a stdlib name
# whose declaration carries a precondition or a proof attribute
# (specs/progress/2026-12-05-refine-skip-when-nothing-to-check.md).  Its whole
# claim is that such a program's check prints what the full pass prints.  This
# script checks that claim: each program is checked with `--check`, once as
# is and once with MARCH_REFINE_SKIP=0, and the two must agree on the exit
# code and every diagnostic (REFINE_SKIP_GATE_JSON=1 compares `--check-json`
# too).  A program the skip did not engage on runs the same code either way,
# so its second check is not run.
#
# Every run gets a fresh HOME (only the warmed stdlib type-environment cache,
# hard-linked) and a fresh cwd: the --check source cache does not key on the
# switch, and a warm VC cache replays a stored z3 counterexample, so either
# would let one side answer for the other.
#
# Not vacuous: each run sets MARCH_REFINE_SKIP_DEBUG, which prints one
# `refine-skip:` line (dropped before comparing); the gate demands the skip
# engaged on at least 300 programs (a shard of N: 300/N).  `--self-test`
# demands that a real difference turns it red: it forces the skip
# (MARCH_REFINE_SKIP=force) on a
# program whose refinement check fails, which must then differ.
#
#   scripts/refine-skip-gate.sh                 # whole corpus (~1,900 programs, ~1 h on 4 cores)
#   scripts/refine-skip-gate.sh FILE...         # just these programs
#   scripts/refine-skip-gate.sh --self-test     # must report RED and exit 0
#   scripts/refine-skip-gate.sh -j 8 -w DIR     # parallelism / keep the work dir
#   scripts/refine-skip-gate.sh --shard 1/2     # shard K of N (1-based)
#
# Exit 0: every program identical.  Exit 1: a difference (program and first
# differing lines printed; files kept under the work dir).  Exit 2: harness
# failure (no compiler, no z3, too few programs engaged).
#
# The skip is on only with a healthy, pinned z3 (as the stdlib-body skip is),
# so z3 must be on PATH or every program reports "not engaged".
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
EXE="${MARCH_ORACLE_EXE:-$ROOT/_build/default/bin/main.exe}"
JOBS="${MARCH_ORACLE_JOBS:-$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 8)}"
WORK=""
SELF_TEST=0
SHARD=""
FILES=()
while [ $# -gt 0 ]; do
  case "$1" in
    -j) JOBS="$2"; shift 2 ;;
    -w) WORK="$2"; shift 2 ;;
    --self-test) SELF_TEST=1; shift ;;
    --shard) SHARD="$2"; shift 2 ;;
    -h|--help) sed -n '2,40p' "$0"; exit 0 ;;
    -*) echo "unknown option: $1" >&2; exit 2 ;;
    *) FILES+=("$1"); shift ;;
  esac
done

[ -x "$EXE" ] || { echo "FATAL: $EXE not built. Run: dune build --root . bin/main.exe"; exit 2; }
command -v z3 >/dev/null || { echo "FATAL: z3 not on PATH: the skip never engages without it"; exit 2; }
KEEP=1
if [ -z "$WORK" ]; then WORK="$(mktemp -d "${TMPDIR:-/tmp}/refine-skip-gate.XXXXXX")"; KEEP=0; fi
mkdir -p "$WORK"
rm -rf "$WORK/parts" "$WORK/cmp"
mkdir -p "$WORK/parts" "$WORK/cmp" "$WORK/home/.cache"
export HOME="$WORK/home"
export MARCH_STDLIB="${MARCH_STDLIB:-$ROOT/stdlib}"
# The switches must come from this script alone.
unset MARCH_REFINE_SKIP MARCH_REFINE_SKIP_DEBUG
SKIP_SIDE="${REFINE_SKIP_GATE_SIDE:-}"
FORMS=check
[ "${REFINE_SKIP_GATE_JSON:-0}" = 1 ] && FORMS="check json"
export EXE WORK SKIP_SIDE FORMS

run_side() { # <out-prefix> <MARCH_REFINE_SKIP value or empty>
  out="$1"; sw="$2"
  for form in $FORMS; do
    h="$(mktemp -d "$WORK/run.XXXXXX")"
    mkdir -p "$h/home" "$h/cwd"
    cp -al "$WORK/home/.cache" "$h/home/.cache"
    if [ "$form" = check ]; then flag=--check; else flag=--check-json; fi
    (cd "$h/cwd" && HOME="$h/home" MARCH_REFINE_SKIP="$sw" MARCH_REFINE_SKIP_DEBUG=1 "$EXE" "$flag" "$f") \
      > "$out.$form" 2>&1
    echo "exit $?" >> "$out.$form"
    rm -rf "$h"
  done
  for form in $FORMS; do grep -v '^refine-skip:' "$out.$form"; done > "$out.cmp"
}
export -f run_side

check_one() {
  # Absolute: every run starts in its own fresh cwd.
  f="$(cd "$(dirname "$1")" 2>/dev/null && pwd)/$(basename "$1")"
  [ -f "$f" ] || { printf 'DIFF %s no such program\n' "$1" > "$WORK/parts/$(basename "$1" .march)"; return; }
  base="$(basename "$f" .march)"
  tag="$(basename "$(dirname "$f")")_$base"
  libdir="$(cd "$(dirname "$f")" && pwd)/lib"
  if [ "$base" = entry ] && [ -d "$libdir" ]; then export MARCH_LIB_PATH="$libdir"; else unset MARCH_LIB_PATH; fi
  d="$WORK/cmp/$tag"; mkdir -p "$d"
  run_side "$d/skip" "$SKIP_SIDE"
  if [ -z "$SKIP_SIDE" ] && ! grep -q '^refine-skip: on' "$d/skip.check"; then
    printf 'SAME %s 0\n' "$tag" > "$WORK/parts/$tag"
    rm -rf "$d"
    return
  fi
  run_side "$d/full" 0
  if cmp -s "$d/skip.cmp" "$d/full.cmp"; then
    engaged=0; grep -q '^refine-skip: on' "$d/skip.check" && engaged=1
    printf 'SAME %s %s\n' "$tag" "$engaged" > "$WORK/parts/$tag"
    rm -rf "$d"
  else
    printf 'DIFF %s --check output differs: %s\n' "$tag" \
      "$(diff "$d/skip.cmp" "$d/full.cmp" | head -3 | tr '\n' ' ' | cut -c1-240)" > "$WORK/parts/$tag"
  fi
}
export -f check_one

warm() {
  W0="$(mktemp -d "$WORK/warm.XXXXXX")"
  printf 'mod Warm do\n  fn main() : Int do 0 end\nend\n' > "$W0/w.march"
  (cd "$W0" && "$EXE" --check w.march >/dev/null 2>&1)
  [ -d "$WORK/home/.cache/march" ] || { echo "FATAL: warming wrote no stdlib cache under $WORK/home/.cache"; exit 2; }
}

if [ $SELF_TEST -eq 1 ]; then
  # A program whose refinement check reports a violation: forcing the skip
  # drops that diagnostic, so a gate that stays green cannot see the pass.
  warm
  SKIP_SIDE=force check_one "$ROOT/specs/lang/refine/reject/k01_precondition.march"
  res="$(cat "$WORK/parts/"*)"
  [ $KEEP -eq 0 ] && rm -rf "$WORK"
  case "$res" in
    DIFF*) echo "self-test: RED as required ($res)"; exit 0 ;;
    *) echo "self-test FAILED: the gate did not see a real difference: $res"; exit 1 ;;
  esac
fi

if [ ${#FILES[@]} -gt 0 ]; then
  printf '%s\n' "${FILES[@]}" > "$WORK/fixtures.txt"
else
  ls "$ROOT"/test/native/*.march "$ROOT"/test/native/*/entry.march \
    "$ROOT"/test/snapshots/src/*.march "$ROOT"/bench/*.march \
    "$ROOT"/test/cap_conformance/*.march "$ROOT"/test/stdlib/*.march \
    "$ROOT"/test/refine/reflect/*.march "$ROOT"/test/session/*.march \
    "$ROOT"/specs/lang/refine/reject/*.march "$ROOT"/specs/lang/golden/*.march \
    "$ROOT"/specs/lang/types/accept/*.march "$ROOT"/specs/lang/types/reject/*.march \
    "$ROOT"/test/errors/*.march 2>/dev/null > "$WORK/fixtures.txt"
fi
if [ -n "$SHARD" ]; then
  k="${SHARD%/*}"; n="${SHARD#*/}"
  awk -v k="$k" -v n="$n" '(NR - 1) % n == k - 1' "$WORK/fixtures.txt" > "$WORK/fixtures.shard"
  mv "$WORK/fixtures.shard" "$WORK/fixtures.txt"
fi
want=$(wc -l < "$WORK/fixtures.txt" | tr -d ' ')
warm
start_s=$(date +%s)
tr '\n' '\0' < "$WORK/fixtures.txt" | xargs -0 -P "$JOBS" -n 1 bash -c 'check_one "$1"' _ \
  || { echo "FATAL: xargs failed; the sweep is incomplete"; exit 2; }
got=$(ls "$WORK/parts" | wc -l | tr -d ' ')
[ "$got" -eq "$want" ] || { echo "FATAL: $got of $want programs produced a result"; exit 2; }
cat "$WORK"/parts/* | sort > "$WORK/results.txt"
same=$(grep -c '^SAME' "$WORK/results.txt")
diffs=$(grep -c '^DIFF' "$WORK/results.txt")
engaged=$(grep -c '^SAME .* 1$' "$WORK/results.txt")
echo "jobs=$JOBS elapsed=$(( $(date +%s) - start_s ))s programs=$want identical=$same different=$diffs (skip engaged on $engaged)"
if [ "$diffs" -gt 0 ]; then
  grep '^DIFF' "$WORK/results.txt"
  echo "RED: the refinement skip changed the output of $diffs program(s); work dir kept: $WORK"
  exit 1
fi
# A shard of N must carry its share of the 300.
need=300; [ -n "$SHARD" ] && need=$(( 300 / ${SHARD#*/} ))
if [ ${#FILES[@]} -eq 0 ] && [ "$engaged" -lt "$need" ]; then
  echo "FATAL: the skip engaged on only $engaged programs (want $need): the gate is not exercising it"
  exit 2
fi
echo "GREEN: identical --check output with and without the refinement skip across $same programs"
[ $KEEP -eq 0 ] && rm -rf "$WORK"
exit 0
