#!/bin/sh
# Order-dependence fixtures of the E2 audit
# (specs/plans/audits/2026-12-21-typecheck-order-audit.md).
#
# Each directory here is one program: `entry.march` plus the modules it finds
# on MARCH_LIB_PATH.  Every program is checked three times: as the compiler
# checks it today, with MARCH_TC_DEP_ORDER=1 (sibling modules in dependency
# order, one strongly connected group at a time) and with MARCH_TC_DEP_ORDER=2
# (as 1, and a group's placeholders reconciled at its boundary).  The exit
# code and each diagnostic's headline go to stdout, which the dune rule diffs
# against expected.txt.  A line that changes there is a change in what the
# typechecker accepts: review it, do not just promote it.
#
# usage: run.sh <march executable> <directory holding the fixture directories>
set -u
EXE="$1"
ROOT="$2"
# The stdlib typecheck cache and the build cache live under HOME; keep this
# run's own.
HOME_DIR="$(mktemp -d)"
# The check writes its cache under the directory it runs in, and dune stages
# fixtures read-only: work on a copy.
WORK="$(mktemp -d)"
trap 'rm -rf "$HOME_DIR" "$WORK"' EXIT
mkdir -p "$HOME_DIR/.cache"
cp -R "$ROOT"/. "$WORK"/
chmod -R u+w "$WORK"
case "$EXE" in /*) ;; *) EXE="$(pwd)/$EXE" ;; esac
for dir in "$WORK"/*/; do
  name="$(basename "$dir")"
  for mode in 0 1 2; do
    out="$(cd "$dir" && HOME="$HOME_DIR" MARCH_LIB_PATH=. MARCH_TC_DEP_ORDER="$mode" \
             "$EXE" --check entry.march 2>&1)"
    code=$?
    echo "$name mode=$mode exit=$code"
    # A diagnostic's headline is the line that ends in its `[code]`.
    echo "$out" | grep -E '\[[a-z_]+\]$' | grep -v '^hint:' | sed 's/^/    /'
  done
done
