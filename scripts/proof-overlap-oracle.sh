#!/usr/bin/env bash
# proof-overlap-oracle.sh — a build that runs its proofs beside code generation
# must differ from one that proves first in nothing but time
# (specs/features/proof-overlap.md).
#
#   scripts/proof-overlap-oracle.sh [--corpus errors|native|refine|all] [--only REGEX]
#
# For every program it runs `--compile` and `march check` with
# MARCH_PROOF_OVERLAP=0 and =1, and requires the same exit status, stdout and
# stderr and, for the compile, the same IR.  test/errors alone does not show
# this: its suite runs `--check`, which never overlaps.
#
# errors  test/errors/*.march: programs that are rejected, most of them early
# native  test/native, bench and test/snapshots/src: programs that compile
# refine  specs/lang/refine/reject: programs only the proofs reject
#
# The overlapped run goes first and leaves a file if it started a proof child.
# If it did not (a type error, say), both modes run the same code and the other
# run is left out.  The summary says how many runs did overlap.
#
# Every run has its own directory and HOME, sharing only the stdlib and runtime
# caches, so neither mode is answered from the other's artifacts or proofs.
# MARCH_ORACLE_JOBS programs at once (default: CPU count).  MARCH_ORACLE_EXE_B
# is the compiler for the overlapped runs, to show that a broken one turns this
# red.  Exit 1 and the differing programs' names on a difference.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
EXE="${MARCH_ORACLE_EXE:-$ROOT/_build/default/bin/main.exe}"
EXE_B="${MARCH_ORACLE_EXE_B:-$EXE}"
CORPUS=all ONLY=.
while [ $# -gt 0 ]; do
  case "$1" in
    --corpus) CORPUS="$2"; shift 2 ;;
    --only) ONLY="$2"; shift 2 ;;
    -h|--help) awk 'NR==1{next} /^#/{sub(/^# ?/,""); print; next} {exit}' "$0"; exit 0 ;;
    *) echo "unknown argument: $1 (try --help)" >&2; exit 2 ;;
  esac
done
[ -x "$EXE" ] || { echo "FATAL: $EXE not built. Run: dune build --root . bin/main.exe" >&2; exit 2; }
[ -x "$EXE_B" ] || { echo "FATAL: $EXE_B is not executable" >&2; exit 2; }
W="$(mktemp -d "${TMPDIR:-/tmp}/march-overlap-oracle.XXXXXX")"
trap 'rm -rf "$W"' EXIT
export ROOT EXE EXE_B W MARCH_VC_GLOBAL=0

errors() { ls "$ROOT"/test/errors/*.march; }
native() { ls "$ROOT"/test/native/*.march "$ROOT"/bench/*.march "$ROOT"/test/snapshots/src/*.march; }
refine() { ls "$ROOT"/specs/lang/refine/reject/*.march; }
case "$CORPUS" in
  errors) errors ;; native) native ;; refine) refine ;; all) errors; native; refine ;;
  *) echo "unknown corpus: $CORPUS" >&2; exit 2 ;;
esac | grep -E -- "$ONLY" > "$W/list"
[ -s "$W/list" ] || { echo "FATAL: no program matches" >&2; exit 2; }

# The shared caches, filled once by each compiler.
mkdir -p "$W/warm/.cache/march" "$W/warm/.march/cache"
printf 'mod Warm do\n  needs IO.Console\n  fn main() needs IO.Console do println("warm") end\nend\n' > "$W/warm/warm.march"
for exe in "$EXE" "$EXE_B"; do
  ( cd "$W/warm" && HOME="$W/warm" "$exe" --compile -o warm warm.march ) > "$W/warm.log" 2>&1 \
    || { cat "$W/warm.log"; echo "FATAL: the warm-up build failed" >&2; exit 2; }
done

# run <tag> <exe> <mode> <step> <file>: what a user sees, in $W/runs/<tag>.<step><mode>
run() {
  local d="$W/dirs/$1/prog" out="$W/runs/$1.$4$3" base; base="$(basename "$5" .march)"
  rm -rf "$d"; mkdir -p "$d/home/.march" "$d/home/.cache"
  ln -s "$W/warm/.cache/march" "$d/home/.cache/march"; ln -s "$W/warm/.march/cache" "$d/home/.march/cache"
  cp "$5" "$d/"
  local args=(check "$base.march")
  [ "$4" = check ] || args=(--compile -o out.bin "$base.march")
  ( cd "$d" && HOME="$d/home" TMPDIR="$d" MARCH_PROOF_OVERLAP="$3" \
      MARCH_PROOF_OVERLAP_TEST="trace:$W/overlapped/$1.$4" "$2" "${args[@]}" < /dev/null \
      > "$out" 2> "$out.err" ); local rc=$?
  # A temporary file's name (clang prints it) has the process id in it, and
  # the object clang hands to the linker a random suffix.
  { echo "== exit $rc"; sed -E -e 's/\.[0-9]+(\.u[0-9]+)?\.tmp\./.PID\1.tmp./g' -e 's/-[0-9a-f]{6}\.o/-TMP.o/g' "$out.err"; } >> "$out"
  [ ! -f "$d/$base.ll" ] || { echo "== IR"; cksum < "$d/$base.ll"; } >> "$out"
  ( cd "$d" && ls -d ./*.tmp.* march-proofs* 2>/dev/null | sed 's/^/== left behind: /' ) >> "$out"
  rm -rf "$out.err" "$W/dirs/$1"
}
one() {
  local tag; tag="$(basename "$(dirname "$1")")_$(basename "$1" .march)"
  for step in compile check; do
    run "$tag" "$EXE_B" 1 "$step" "$1"
    [ -e "$W/overlapped/$tag.$step" ] || continue
    run "$tag" "$EXE" 0 "$step" "$1"
    cmp -s "$W/runs/$tag.${step}0" "$W/runs/$tag.${step}1" \
      || diff -u "$W/runs/$tag.${step}0" "$W/runs/$tag.${step}1" | sed "s|$W/runs/||" > "$W/diffs/$tag.$step"
  done
}
export -f run one
mkdir -p "$W/runs" "$W/diffs" "$W/overlapped"
JOBS="${MARCH_ORACLE_JOBS:-$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)}"
start=$(date +%s)
tr '\n' '\0' < "$W/list" | xargs -0 -P "$JOBS" -n 1 bash -c 'one "$1"' _ || { echo "FATAL: xargs failed" >&2; exit 2; }
n=$(wc -l < "$W/list" | tr -d ' ')
got=$(ls "$W/runs" | wc -l | tr -d ' ')
c=$(ls "$W/overlapped" | grep -c '\.compile$'); k=$(ls "$W/overlapped" | grep -c '\.check$')
want=$((n * 2 + c + k))
[ "$got" -eq "$want" ] || { echo "FATAL: $got of $want runs produced a result" >&2; exit 2; }
[ $((c + k)) -gt 0 ] || { echo "FATAL: no program overlapped (no z3?): nothing was compared" >&2; exit 2; }
echo "programs=$n overlapped: compile=$c check=$k jobs=$JOBS elapsed=$(( $(date +%s) - start ))s"
bad=$(ls "$W/diffs" | wc -l | tr -d ' ')
if [ "$bad" -ne 0 ]; then
  echo "DIFFERENT with the proofs beside code generation: $bad"
  ls "$W/diffs"
  for f in $(ls "$W"/diffs/* | head -3); do head -40 "$f"; done
  exit 1
fi
echo "IDENTICAL in both modes"
