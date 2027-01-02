#!/bin/sh
# `--bisect-pass` builds at the optimisation level given with it.  A `clang` in
# front of the real one on PATH notes the level of each command that reads the
# program's IR.
# usage: bisect_pass_opt.sh <march executable>
set -u
case "$1" in /*) EXE="$1" ;; *) EXE="$PWD/$1" ;; esac
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK:?}"' EXIT
cd "$WORK" || exit 1
mkdir bin
REAL="$(command -v clang)"
printf '#!/bin/sh\necho "$*" >> "%s/log"\nexec "%s" "$@"\n' "$WORK" "$REAL" > bin/clang
chmod +x bin/clang
PATH="$WORK/bin:$PATH"; export PATH
unset MARCH_LIB_PATH MARCH_DISABLE_PASS
n=0
for flags in "" "--opt 1" "--release"; do
  n=$((n + 1))
  # A program of its own each time: a cached one runs no clang.
  printf 'mod P do\n  needs IO.Console\n  fn main() do println("run %s") end\nend\n' "$n" > "p$n.march"
  : > log
  # shellcheck disable=SC2086
  "$EXE" $flags --bisect-pass "p$n.march" 2> /dev/null
  grep '\.ll' log | grep -oE '(^| )-O[0-3]' | tr -d ' ' | sort -u
done
