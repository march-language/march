#!/usr/bin/env bash
# Fuzz the HTTP/2 codec and engine (test/fuzz_h2.c) with libFuzzer under ASAN
# and UBSan.
#
#   scripts/fuzz-h2.sh [SECONDS]            # default 60
#   FUZZ_CC=/path/to/clang scripts/fuzz-h2.sh
#   FUZZ_CORPUS=DIR scripts/fuzz-h2.sh      # keep and grow a corpus there
#   FUZZ_OUT=DIR                            # where a crashing input is written
#
# Needs a clang that ships libFuzzer: any LLVM release (Homebrew's `llvm` on a
# Mac; Apple's clang has none).  A crash prints its report and the input's
# path; replay it with
#   cc -DFUZZ_H2_STANDALONE -Iruntime -o fuzz_h2 test/fuzz_h2.c \
#      runtime/march_h2_conn.c runtime/march_hpack.c runtime/march_h2_frame.c
#   ./fuzz_h2 INPUT
# CI: the nightly `fuzz-h2` job.
set -euo pipefail
secs=${1:-60}
root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/march-fuzz-h2.XXXXXX")
trap 'rm -rf "$work"' EXIT
corpus=${FUZZ_CORPUS:-$work/corpus}
out=${FUZZ_OUT:-$root/_build/fuzz-h2}
mkdir -p "$corpus" "$out"

build() { "$1" -std=gnu11 -g -O1 -fsanitize=fuzzer,address,undefined -fno-sanitize-recover=undefined \
  -I"$root/runtime" -o "$work/fuzz_h2" "$root/test/fuzz_h2.c" "$root/runtime/march_h2_conn.c" \
  "$root/runtime/march_hpack.c" "$root/runtime/march_h2_frame.c"; }
built=
for cc in ${FUZZ_CC:-clang clang-20 clang-19 clang-18 /opt/homebrew/opt/llvm/bin/clang /usr/local/opt/llvm/bin/clang}; do
  command -v "$cc" >/dev/null || continue
  if build "$cc" 2>"$work/build.log"; then built=$cc; break; fi
done
if [ -z "$built" ]; then
  cat "$work/build.log" >&2 2>/dev/null || true
  echo "fuzz-h2.sh: no clang here builds with -fsanitize=fuzzer (set FUZZ_CC)" >&2; exit 2
fi
echo "fuzz-h2: $secs s with $built"
"$work/fuzz_h2" -max_total_time="$secs" -max_len=2048 -timeout=10 -rss_limit_mb=1024 \
  -print_final_stats=1 -artifact_prefix="$out/" "$corpus" 2>"$work/log" || {
    tail -n 60 "$work/log" >&2; echo "fuzz-h2: FAILED (the input is in $out)" >&2; exit 1; }
grep -E '^(Done|stat::(number_of_executed_units|peak_rss_mb))|DONE' "$work/log" | tail -n 4
echo "fuzz-h2: no failure"
