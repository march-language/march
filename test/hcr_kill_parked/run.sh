#!/usr/bin/env bash
# Kills of parked handlers across a hot deploy, with cleanup pads in the base,
# in the patch, in both and in neither.  See app.march.in.
#
#   test/hcr_kill_parked/run.sh MARCH_BIN OUT_DIR
#
# Prints every combination's stdout and exit status; expected: ./expected.
# MARCH_SANITIZE=1 builds everything with ASan/UBSan.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
march="$1"; out="$2"
mkdir -p "$out"; out="$(cd "$out" && pwd)"
export HOME="$out/home"; mkdir -p "$HOME"
shim="$here/../hcr_closure_pin/shim.c"

for v in v1 v2; do
  mkdir -p "$out/src-$v"
  awk -v hf="$here/handler_$v.march" '
    /^@HANDLER@$/ { while ((getline l < hf) > 0) print l; next } { print }' \
    "$here/app.march.in" > "$out/src-$v/app.march"
done
build() {  # build LOG MODE ARGS...  (never piped: a piped --compile can hang)
  local log="$1" mode="$2"; shift 2
  if ! MARCH_UNWIND="$mode" "$march" "$@" > "$log" 2>&1; then
    echo "BUILD FAILED: $*"; cat "$log"; exit 1
  fi
}
for m in stop off; do
  build "$out/base-$m.log" $m --compile --opt 2 --hot-reload App --ffi-c "$shim" \
    -o "$out/base-$m" "$out/src-v1/app.march"
  build "$out/patch-$m.log" $m --compile --compile-so --opt 2 --hot-reload App \
    --ffi-c "$shim" -o "$out/patch-$m.so" "$out/src-v2/app.march"
done
export HCRPIN_NAMES=Handler.version,Handler.hold,Handler.call
for base in stop off; do
  for patch in stop off; do
    echo "== pads in the base: $base, in the patch: $patch"
    cp "$out/patch-$patch.so" "$out/patch-$base-$patch.so"
    set +e
    HCRPIN_PATCH_1="$out/patch-$base-$patch.so" "$out/base-$base" > "$out/run.out" 2> "$out/run.err"
    rc=$?
    set -e
    cat "$out/run.out"
    echo "exit=$rc"
    if [ $rc -ne 0 ] || grep -qE "AddressSanitizer|runtime error:" "$out/run.err"; then
      echo "--- stderr ---"; head -60 "$out/run.err"
    fi
  done
done
