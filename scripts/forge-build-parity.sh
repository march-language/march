#!/usr/bin/env bash
# Prove two forge binaries print the same diagnostics for `forge build`.
#
#   scripts/forge-build-parity.sh [--self-test] OLD_FORGE NEW_FORGE PROJECT_DIR...
#
# Each project is copied to a scratch directory (twice: one copy per forge, so
# neither sees the other's .forge/check-cache) and built with each forge under
# the same environment.  For each project the script compares
#   - the exit status,
#   - stderr with ANSI colour and timing removed: as text, and as a sorted
#     multiset of diagnostic lines (so a reordering is reported separately
#     from a lost or duplicated diagnostic),
#   - that each build that succeeded left its binary at the output path.
# Each build runs under a private HOME with no project .march/, so both
# compile cold.  (Binaries are not compared byte for byte: two cold links
# differ on macOS by LC_UUID.  That the output path cannot reach the artifact
# is shown instead by the compile's CAS: a second build with another -o hits
# the first build's entry.)
# Exit 0 when every project matches, 1 otherwise.  `march` is whatever is first
# on PATH; MARCH_LIB_PATH etc. come from each project's forge.toml as usual.
#
# --self-test: a parity check that cannot fail proves nothing.  Runs NEW against
# itself on the first project, then against a copy of the first project with
# one extra lib/ file holding a warning (a deliberate perturbation) and expects
# a mismatch.  Exits 0 only if the identical run matches and the perturbed one
# does not.
set -uo pipefail

self_test=0
if [ "${1:-}" = "--self-test" ]; then self_test=1; shift; fi
if [ $# -lt 3 ]; then
  echo "usage: $0 [--self-test] OLD_FORGE NEW_FORGE PROJECT_DIR..." >&2
  exit 2
fi
old_forge=$(cd "$(dirname "$1")" && pwd)/$(basename "$1"); shift
new_forge=$(cd "$(dirname "$1")" && pwd)/$(basename "$1"); shift

work=$(mktemp -d "${TMPDIR:-/tmp}/forge-parity.XXXXXX")
trap 'rm -rf "$work"' EXIT
work_real=$(cd "$work" && pwd -P)

normalise() {
  # ANSI escapes, the summary line's elapsed time, and the scratch prefix.
  perl -pe 's/\e\[[0-9;]*m//g; s/ — [0-9.]+s$//; s/^  [0-9.]+s$/  <time>/;' \
    | sed -e "s|$work_real/[ab]/|<proj>/|g" -e "s|$work/[ab]/|<proj>/|g"
}

diag_lines() {
  grep -E '(: (error|warning|hint): |^-- [A-Z :]+ --)' "$1" | sort
}

# build FORGE SRC DEST_SIDE -> sets rc, err file, binary digest
build_one() {
  local forge=$1 src=$2 side=$3 name
  name=$(basename "$src")
  mkdir -p "$work/$side"
  rm -rf "${work:?}/$side/$name"
  cp -R "$src" "$work/$side/$name"
  rm -rf "$work/$side/$name/.forge/check-cache" "$work/$side/$name/.march"
  # A relative `path = "..."` dependency must still point at the original.
  local abs_src
  abs_src=$(cd "$src" && pwd)
  ABS_SRC="$abs_src" perl -pi -e 's{(path\s*=\s*")(?!/)([^"]+)"}{$1$ENV{ABS_SRC}/$2"}g' \
    "$work/$side/$name/forge.toml"
  # A private HOME per build: no compile CAS hit (and no global-store hit)
  # from the other side's build, so both compile cold and print the same.
  mkdir -p "$work/home-$side-$name"
  (cd "$work/$side/$name" && HOME="$work/home-$side-$name" "$forge" build \
     >"$work/$side/$name.out" 2>"$work/$side/$name.err.raw")
  echo $? >"$work/$side/$name.rc"
  normalise <"$work/$side/$name.err.raw" >"$work/$side/$name.err"
  local bin
  bin=$(find "$work/$side/$name/.march/build" -maxdepth 2 -type f -perm -u+x 2>/dev/null | head -1)
  if [ -n "$bin" ]; then echo "binary"; else echo "none"; fi >"$work/$side/$name.bin"
  if find "$work/$side/$name/.march/build" -name '.forge-compile.*' 2>/dev/null | grep -q .; then
    echo "staging-left" >"$work/$side/$name.bin"
  fi
}

# compare OLD NEW PROJECT -> 0 match / 1 mismatch
compare() {
  local a=$1 b=$2 proj=$3 name ok=0
  name=$(basename "$proj")
  build_one "$a" "$proj" a
  build_one "$b" "$proj" b
  local ra rb
  ra=$(cat "$work/a/$name.rc"); rb=$(cat "$work/b/$name.rc")
  if [ "$ra" != "$rb" ]; then echo "  exit status differs: $ra vs $rb"; ok=1; fi
  if ! diff -q <(diag_lines "$work/a/$name.err") <(diag_lines "$work/b/$name.err") >/dev/null; then
    echo "  diagnostics differ (as a multiset):"
    diff <(diag_lines "$work/a/$name.err") <(diag_lines "$work/b/$name.err") | head -20 | sed 's/^/    /'
    ok=1
  elif ! diff -q "$work/a/$name.err" "$work/b/$name.err" >/dev/null; then
    echo "  stderr differs (same diagnostics, other text or order):"
    diff "$work/a/$name.err" "$work/b/$name.err" | head -20 | sed 's/^/    /'
    ok=1
  fi
  local ba bb
  ba=$(cat "$work/a/$name.bin"); bb=$(cat "$work/b/$name.bin")
  if [ "$ba" != "$bb" ]; then echo "  output differs: $ba vs $bb"; ok=1; fi
  local nd
  nd=$(diag_lines "$work/a/$name.err" | wc -l | tr -d ' ')
  if [ $ok = 0 ]; then
    echo "match  $proj (exit $ra, $nd diagnostic lines, output: $ba)"
  else
    echo "DIFFER $proj"
  fi
  return $ok
}

if [ $self_test = 1 ]; then
  proj=$1
  echo "self-test: identical forge on $proj"
  compare "$new_forge" "$new_forge" "$proj" || { echo "self-test FAILED: identical builds differ"; exit 1; }
  pert="$work/perturbed/$(basename "$proj")"
  mkdir -p "$work/perturbed"; cp -R "$proj" "$pert"
  printf 'mod ParityPerturbation do\n  fn f(x : Int, unused_param : Int) : Int do\n    x\n  end\nend\n' \
    >"$pert/lib/parity_perturbation.march"
  echo "self-test: perturbed copy (one extra warning) must differ"
  # Old side builds the original, new side the perturbed copy (same basename).
  build_one "$new_forge" "$proj" a
  build_one "$new_forge" "$pert" b
  name=$(basename "$proj")
  if diff -q <(diag_lines "$work/a/$name.err") <(diag_lines "$work/b/$name.err") >/dev/null; then
    echo "self-test FAILED: the perturbation was not detected"; exit 1
  fi
  echo "self-test passed: identical builds match, the perturbation is detected"
  exit 0
fi

status=0
for proj in "$@"; do
  compare "$old_forge" "$new_forge" "$proj" || status=1
done
exit $status
