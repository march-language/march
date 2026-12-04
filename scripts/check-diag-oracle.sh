#!/usr/bin/env bash
# check-diag-oracle.sh: record `march check` and `march --check` output (stderr,
# stdout and exit status) over a fixed corpus, so a change to the check paths
# can be shown to move no diagnostic.
#
#   scripts/check-diag-oracle.sh record <march-exe> <out-dir>
#   scripts/check-diag-oracle.sh diff   <dir-a> <dir-b>
#
# Corpus: the repo's forge projects (demo_app/*, examples/lab_app,
# examples/topology_app, forge/test/fixtures/*), test/imports/, the
# test/errors corpus, and any extra project roots in CHECK_ORACLE_EXTRA
# (colon-separated; e.g. a depot checkout's root, whose lib/ is checked).
# A forge project is checked as `forge build` checks it: every non-test
# .march file under src/ and lib/ in one `march check`, with those
# directories on MARCH_LIB_PATH; `--check` runs on each such file.
#
# Each run gets a private HOME and a fresh cwd, so neither the global CAS nor
# a warm cache from another worktree changes what is printed.  Absolute paths
# of the corpus and the run's scratch dirs are rewritten to placeholders so two
# recordings from different trees compare.
set -euo pipefail

mode="${1:-}"
case "$mode" in
  record)
    exe="${2:?usage: check-diag-oracle.sh record EXE OUT}"
    out="${3:?usage: check-diag-oracle.sh record EXE OUT}" ;;
  diff)
    a="${2:?usage: check-diag-oracle.sh diff A B}"
    b="${3:?usage: check-diag-oracle.sh diff A B}"
    if diff -r "$a" "$b"; then
      echo "check-diag-oracle: identical ($(find "$a" -type f | wc -l | tr -d ' ') recordings)"
      exit 0
    else
      echo "check-diag-oracle: DIFFERENT" >&2
      exit 1
    fi ;;
  *) echo "usage: check-diag-oracle.sh record EXE OUT | diff A B" >&2; exit 2 ;;
esac

root="$(cd "$(dirname "$0")/.." && pwd)"
exe="$(cd "$(dirname "$exe")" && pwd)/$(basename "$exe")"
mkdir -p "$out"
out="$(cd "$out" && pwd)"
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
export HOME="$scratch/home"
mkdir -p "$HOME"

# One recording: run the compiler from a fresh cwd, keep exit status + output.
run() {
  local name="$1" lib="$2"; shift 2
  local cwd="$scratch/cwd.$RANDOM$RANDOM"
  mkdir -p "$cwd"
  local rc=0
  (cd "$cwd" && MARCH_LIB_PATH="$lib" "$exe" "$@") >"$scratch/o" 2>&1 || rc=$?
  { echo "exit=$rc"
    sed -e "s#$root#<ROOT>#g" -e "s#$scratch#<SCRATCH>#g" \
        ${EXTRA_SED:+-e "$EXTRA_SED"} "$scratch/o"; } >"$out/$name"
  rm -rf "$cwd"
}

slug() { echo "$1" | sed -e "s#^$root/##" -e 's#[/ ]#_#g'; }

project() {
  local p="$1" dirs="" files=()
  for d in src lib; do [ -d "$p/$d" ] && dirs="${dirs:+$dirs:}$p/$d"; done
  [ -n "$dirs" ] || return 0
  while IFS= read -r f; do files+=("$f"); done < <(
    for d in src lib; do [ -d "$p/$d" ] && find "$p/$d" -name '*.march' ! -name '*_test.march'; done | LC_ALL=C sort)
  [ "${#files[@]}" -gt 0 ] || return 0
  local s; s="$(slug "$p")"
  run "proj.$s.check" "$dirs" check "${files[@]}"
  for f in "${files[@]}"; do
    run "proj.$s.$(slug "$f").--check" "$dirs" --check "$f"
  done
}

for p in "$root"/demo_app/* "$root/examples/lab_app" "$root/examples/topology_app" \
         "$root"/forge/test/fixtures/*; do
  [ -d "$p" ] && project "$p"
done
IFS=: read -r -a extra <<<"${CHECK_ORACLE_EXTRA:-}"
for p in "${extra[@]}"; do
  [ -n "$p" ] || continue
  EXTRA_SED="s#$p#<EXTRA>#g" project "$p"
done

# test/imports: each top-level file alone, each directory's .march files
# together (with the directory on MARCH_LIB_PATH, as its tests run them).
for f in "$root"/test/imports/*.march; do
  run "imports.$(basename "$f").check" "" check "$f"
  run "imports.$(basename "$f").--check" "" --check "$f"
done
for d in "$root"/test/imports/*/; do
  d="${d%/}"
  files=()
  while IFS= read -r f; do files+=("$f"); done < <(find "$d" -name '*.march' | LC_ALL=C sort)
  [ "${#files[@]}" -gt 0 ] || continue
  run "imports.$(basename "$d").check" "$d" check "${files[@]}"
  for f in "${files[@]}"; do
    run "imports.$(basename "$d").$(basename "$f").--check" "$d" --check "$f"
  done
done

# The rendered-diagnostic corpus.
for f in "$root"/test/errors/*.march; do
  run "errors.$(basename "$f").check" "" check "$f"
  run "errors.$(basename "$f").--check" "" --check "$f"
done

echo "check-diag-oracle: recorded $(find "$out" -type f | wc -l | tr -d ' ') runs into $out"
