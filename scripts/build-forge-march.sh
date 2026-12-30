#!/bin/sh
# build-forge-march.sh -- compile forge-march (forge/march/, and the
# formatter and parser it uses from selfhost/) with a PACKAGED
# toolchain and put it in that toolchain's libexec/.
#
# Usage: scripts/build-forge-march.sh DIST
#
# DIST is a release archive's tree: bin/march, stdlib/, runtime/. The compiler,
# stdlib and runtime used are DIST's own, so an archive missing a file fails
# here. The program is built --static: on Linux it then runs on any
# distribution (build inside Alpine: march refuses --static on glibc), and on
# macOS it loads nothing outside /usr/lib and /System.
#
# forge finds the program at ../libexec/forge-march from its own real path
# (forge/lib/march_program.ml).
set -eu

[ $# -eq 1 ] || { sed -n '2,16p' "$0" >&2; exit 2; }
root="$(cd "$(dirname "$0")/.." && pwd)"
dist="$(cd "$1" && pwd)"
mkdir -p "$dist/libexec"
# A private HOME and cwd: neither the compile cache of the person building nor
# one left in the checkout can answer for this build.
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
cd "$work"
HOME="$work" MARCH_STDLIB="$dist/stdlib" MARCH_RUNTIME_DIR="$dist/runtime" \
  MARCH_LIB_PATH="$root/forge/march:$root/selfhost" \
  "$dist/bin/march" --compile --opt 2 --static -o "$work/forge-march" \
  "$root/forge/march/forge.march" > "$work/log" 2>&1 || {
    echo "build-forge-march: the packaged compiler could not build forge/march/forge.march:" >&2
    cat "$work/log" >&2
    exit 1; }
cp "$work/forge-march" "$dist/libexec/forge-march"
chmod 755 "$dist/libexec/forge-march"
echo "built $dist/libexec/forge-march ($(wc -c < "$dist/libexec/forge-march") bytes)"
