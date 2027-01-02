#!/usr/bin/env bash
# `march --compile --export`: build calc.march as a C library, release and dev,
# and call it from host.c; then what the flag refuses.  Output is compared with
# `expected` (test/dune).
#   run.sh MARCH WORKDIR
set -u
march=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
here=$(cd "$(dirname "$0")" && pwd)
mkdir -p "$2/home"; cd "$2" || exit 1
export HOME=$PWD/home
cp "$here/calc.march" "$here/host.c" .
ldl=; [ "$(uname)" = Linux ] && ldl=-ldl
clang -O1 host.c -o host $ldl -lpthread || exit 1

exports=(--export add=plus --export Calc.half)
for f in is_big size same join second constant hello nothing total checked give_up spawns; do exports+=(--export "$f"); done
build() { # NAME FLAGS...
  local out=$1; shift
  "$march" --compile "$@" "${exports[@]}" -o "$out" calc.march > "$out.log" 2>&1 || { echo "$out did not build"; cat "$out.log"; }
}
# Two builds at once; each has its own intermediate files in its own directory.
mkdir dev; cp calc.march dev/
build release.so --opt 2 &
(cd dev && build dev.so) &
wait
echo "release: $(./host ./release.so)"
echo "dev: $(./host ./dev/dev.so)"

refused() { "$march" --compile -o x.so calc.march "$@" 2>&1 | grep '^march:'; }
for f in pair list poly nope add=add add=march_add add=1x; do refused --export "$f"; done
refused --export add --export add
refused --export add --static
"$march" --compile --export add calc.march 2>&1 | grep '^march:'
"$march" --check --export add calc.march 2>&1 | grep '^march:'
exit 0
