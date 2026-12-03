#!/usr/bin/env bash
# Stage topology_app like compile-time-bench.sh, then do leaf edits and keep
# every artifact: --timings stamps, the .ll, the clang command, provenance.
# usage: exp.sh OPT OUTDIR
set -euo pipefail
OPT="$1"; OUT="$2"
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
EXE=$ROOT/_build/default/bin/main.exe
FORGE=$ROOT/_build/default/forge/bin/main.exe
mkdir -p "$OUT"; OUT="$(cd "$OUT" && pwd)"
H="$OUT/home"; P="$OUT/proj"
rm -rf "$P"; mkdir -p "$H" "$P"
cp "$ROOT/examples/topology_app/topology.toml" "$ROOT/examples/topology_app/forge.toml" "$P/"
cp -R "$ROOT/examples/topology_app/src" "$P/src"
( cd "$P" && HOME="$H" "$FORGE" topology check ) > "$OUT/topology.check.log" 2>&1
compile() {  # compile <tag> [extra flags...]
  local tag="$1"; shift
  ( cd "$P" && HOME="$H" MARCH_ECHO_CC=1 "$EXE" --compile --opt "$OPT" --timings \
      --topology .forge/topology.json "$@" src/topology_app.march -o "$P/out.bin" ) \
    > "$OUT/$tag.out" 2> "$OUT/$tag.err"
  grep '\[timings\]' "$OUT/$tag.err" > "$OUT/$tag.timings" || true
  grep '^MARCH_CC_CMD' "$OUT/$tag.err" | sed 's/^MARCH_CC_CMD: //' > "$OUT/$tag.cc" || true
  cp "$P/src/topology_app.ll" "$OUT/$tag.ll" 2>/dev/null || cp "$P/topology_app.ll" "$OUT/$tag.ll" 2>/dev/null || true
}
edit_leaf() {  # same recipe as compile-time-bench.sh: { factor: 10 } -> { factor: 10+k }
  python3 - "$P/src/topology_app.march" "$1" <<'EOF'
import re, sys
p, k = sys.argv[1], int(sys.argv[2])
s = open(p).read()
s2, n = re.subn(r"\{ factor: \d+ \}", "{ factor: %d }" % (10 + k), s, count=1)
assert n == 1, "leaf marker not found"
open(p, "w").write(s2)
EOF
}
compile prime
for k in 1 2 3; do
  edit_leaf $k
  compile leaf$k
done
# one more edit with the provenance table (not timed)
edit_leaf 4
compile prov --dump-provenance
