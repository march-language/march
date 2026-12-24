#!/usr/bin/env bash
# Fuzz the QUIC engine and ngtcp2 (test/fuzz_quic.c) with libFuzzer under ASAN
# and UBSan.
#
#   scripts/fuzz-quic.sh [SECONDS]          # default 60
#   FUZZ_CC=/path/to/clang                  # one that ships libFuzzer
#   FUZZ_CORPUS=DIR                         # keep and grow a corpus there
#   FUZZ_OUT=DIR                            # where a crashing input is written
#
# Needs what scripts/quic-tls-test.sh needs, and any LLVM release's clang
# (Apple's has no libFuzzer).  Replay a crash with
#   scripts/quic-tls-test.sh --fuzz --sanitize -- INPUT
# Keys and IDs are random, so a crash that depends on them may need a few tries.
# CI: the nightly `fuzz-quic` job.
set -euo pipefail
secs=${1:-60}
root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/march-fuzz-quic.XXXXXX")
trap 'rm -rf "$work"' EXIT
corpus=${FUZZ_CORPUS:-$work/corpus}
out=${FUZZ_OUT:-$root/_build/fuzz-quic}
mkdir -p "$corpus" "$out"
echo 'int LLVMFuzzerTestOneInput(const unsigned char *p, unsigned long n); int LLVMFuzzerTestOneInput(const unsigned char *p, unsigned long n) { (void)p; (void)n; return 0; }' > "$work/probe.c"
found=
for cc in ${FUZZ_CC:-clang clang-21 clang-20 clang-19 clang-18 /opt/homebrew/opt/llvm/bin/clang /usr/local/opt/llvm/bin/clang}; do
  command -v "$cc" >/dev/null || continue
  if "$cc" -fsanitize=fuzzer,address,undefined -o "$work/probe" "$work/probe.c" 2>/dev/null; then found=$cc; break; fi
done
[ -n "$found" ] || { echo "fuzz-quic.sh: no clang here builds with -fsanitize=fuzzer (set FUZZ_CC)" >&2; exit 2; }
echo "fuzz-quic: $secs s with $found"
CC=$found QUIC_REQUIRE=1 "$root/scripts/quic-tls-test.sh" --libfuzzer -- -max_total_time="$secs" -max_len=4096 \
  -timeout=20 -rss_limit_mb=2048 -print_final_stats=1 -artifact_prefix="$out/" "$corpus" >"$work/log" 2>&1 || {
    tail -n 60 "$work/log" >&2; echo "fuzz-quic: FAILED (the input is in $out)" >&2; exit 1; }
grep -E '^(Done|stat::(number_of_executed_units|peak_rss_mb))|DONE' "$work/log" | tail -n 4
echo "fuzz-quic: no failure"
