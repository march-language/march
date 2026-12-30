#!/bin/sh
# Programs whose library modules call back into the entry module
# (specs/progress/2026-12-30-library-module-calls-the-entry-module.md).
#
# Each directory under accept/ and reject/ is one program: `entry.march` and
# the modules beside it, found on MARCH_LIB_PATH.
#
#   accept/  `march --check` accepts it, and the interpreter, native code,
#            `--jit` and JavaScript (when node is there) all print the same.
#   reject/  `march --check`, running and compiling all refuse it.  The
#            diagnostic's text up to its caret is pinned.
#   tests/   test files that call each other through a helper, run by
#            `march test` and compiled with `--compile --test`.
#
# The REPL loads accept/calls too, by `:load` and as its file argument, in the
# interpreter and with the JIT.  Everything goes to stdout, which the dune rule
# diffs against expected.txt.
#
# usage: run.sh <march executable> <this directory>
set -u
EXE="$1"
ROOT="$2"
case "$EXE" in /*) ;; *) EXE="$(pwd)/$EXE" ;; esac
export EXE
# The compiler writes a cache in the directory it runs in, and dune stages
# fixtures read-only: work on a copy.  HOME stays the caller's: the stdlib and
# JIT caches there are keyed by content, and building them costs minutes.
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/src"
cp -R "$ROOT"/. "$WORK/src"/
chmod -R u+w "$WORK"
unset MARCH_LIB_PATH MARCH_REPL_INTERP MARCH_GRANT
cd "$WORK/src" || exit 1

# [same WHAT]: "WHAT: same as interpreted", or the difference.
cat > "$WORK/one.sh" <<'EOF'
same() {
  if cmp -s interp.txt "$2"; then echo "  $1: same as interpreted"
  else echo "  $1: DIFFERS"; diff interp.txt "$2" | head -20; fi
}
cd "$1" || exit 1
export MARCH_LIB_PATH=.
case "$1" in
  accept/*)
    "$EXE" --check entry.march > check.txt 2>&1; code=$?
    "$EXE" entry.march > interp.txt 2>&1
    { "$EXE" --compile -o native entry.march > build.txt 2>&1 || tail -5 build.txt; ./native; } > native.txt 2>&1
    "$EXE" --jit entry.march > jit.txt 2>&1
    echo "$1 check=$code"
    cat check.txt
    sed 's/^/  /' interp.txt
    same native native.txt
    same jit jit.txt
    if command -v node > /dev/null; then
      { "$EXE" --target js --compile -o out.mjs entry.march > build.txt 2>&1 || tail -5 build.txt; node out.mjs; } > js.txt 2>&1
      same js js.txt
    else echo "  js: same as interpreted"; fi ;;
  reject/*)
    "$EXE" --check entry.march > check.txt 2>&1; code=$?
    "$EXE" entry.march > run.txt 2>&1; run=$?
    "$EXE" --compile -o native entry.march > build.txt 2>&1; build=$?
    echo "$1 check=$code run=$run compile=$build"
    grep -v '^$' check.txt | sed -e 1d -e '/^ *\^/,$d' -e 's/^/  /' ;;
esac
EOF
cat > "$WORK/repl.sh" <<'EOF'
# repl.sh MODE INTERP: accept/calls in the REPL.
cp -R accept/calls "repl-$1-$2"; cd "repl-$1-$2" || exit 1
input='Helper.qualified(5)
Imported.f(5)
Aliased.inner(5)
Helper.string_same("s")
App.Inner.up(5)'
export MARCH_LIB_PATH=. MARCH_REPL_INTERP=$2 MARCH_HISTORY_FILE="$PWD/history"
if [ "$1" = load ]; then printf ':load entry.march\n%s\n' "$input" | "$EXE" repl
else printf '%s\n' "$input" | "$EXE" repl entry.march; fi > out.txt 2>&1
echo "repl $1 $([ "$2" = 1 ] && echo interpreted || echo jit)"
grep -vE '^(\[timing\]|March REPL|$)' out.txt | sed -E 's/^march\([0-9]+\)> //; /^$/d; /^loaded/d; s/^/  /'
EOF
{ ls -d accept/*/ reject/*/ | sed 's,/$,,; s,^,one.sh ,'
  echo "repl.sh load 1"; echo "repl.sh load 0"; echo "repl.sh file 1"; echo "repl.sh file 0"; } > "$WORK/jobs"
export WORK
xargs -P "${MARCH_ENTRY_JOBS:-2}" -I{} sh -c 'set -- {}; s=$1; shift; sh "$WORK/$s" "$@" > "$WORK/$s-$(echo "$*" | tr "/ " "--").out" 2>&1' < "$WORK/jobs"
while read -r s args; do cat "$WORK/$s-$(echo "$args" | tr '/ ' '--').out"; done < "$WORK/jobs"

cd tests || exit 1
echo "march test"
MARCH_LIB_PATH=. "$EXE" test a_test.march b_test.march 2>&1 | grep -E 'passed|failed|error' | sed 's/^/  /'
echo "march --compile --test"
MARCH_LIB_PATH=. "$EXE" --compile --test -o t a_test.march > build.txt 2>&1 || tail -5 build.txt
./t 2>&1 | grep -E 'tests,|failed' | sed 's/^/  /'
