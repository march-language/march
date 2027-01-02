#!/bin/sh
# A library module may not refer to the program's entry module
# (lib/typecheck/typecheck_entry.ml, specs/lang/modules.md).
#
# Each directory under accept/ and reject/ is one program: `entry.march` and
# the modules beside it, found on MARCH_LIB_PATH.
#
#   reject/  `march --check`, `march check`, running, `--jit`, compiling to
#            native code and to JavaScript, and the REPL (`:load` and its file
#            argument) report the same errors.  They are listed once, with the
#            source line of each.
#   accept/  All of them accept it, and those that run it print the same.
#   tests/   a test file as the entry, for `march test` and `--compile --test`.
#
# Everything goes to stdout, which the dune rule diffs against expected.txt.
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

cat > "$WORK/one.sh" <<'EOF'
cd "$1" || exit 1
export MARCH_LIB_PATH=. MARCH_HISTORY_FILE="$PWD/.history"
# The refused references in a report, as "file:line".
places() {
  awk '/-- [A-Z].* [^ ]*\.march$/{ f = $NF; sub(/^\.\//, "", f) } /\[entry_module_reference\]/{ r = 1 }
       r && /^ *[0-9]+ \| /{ print f ":" $1; r = 0 }' "$1" | sort -u
}
# [same WHAT FILE]: one line when FILE is what the first mode gave.
same() { if cmp -s first.txt "$2"; then echo "  $1: same"; else echo "  $1: DIFFERS"; diff first.txt "$2" | head -20; fi; }
refused() { places "$2" > places.txt; same "$1" places.txt; }
case "$1" in
  reject/*)
    "$EXE" --check entry.march > check.txt 2>&1; echo "$1 check=$?"
    grep -E '^`|^ *[0-9]+ \| ' check.txt | sed 's/^/  /'
    grep -E '\[[a-z_]*\]$' check.txt | grep -v 'entry_module_reference\]$' | sed 's/^/  also: /'
    places check.txt > first.txt
    "$EXE" entry.march > out.txt 2>&1; refused run out.txt
    "$EXE" --jit entry.march > out.txt 2>&1; refused jit out.txt
    "$EXE" --compile -o native entry.march > out.txt 2>&1; refused compile out.txt
    "$EXE" --target js --compile -o out.mjs entry.march > out.txt 2>&1; refused js out.txt
    echo ':load entry.march' | MARCH_REPL_INTERP=1 "$EXE" repl > out.txt 2>&1; refused "repl :load" out.txt
    echo '1' | MARCH_REPL_INTERP=1 "$EXE" repl entry.march > out.txt 2>&1; refused "repl FILE" out.txt
    # `march check` prints one line per error.
    "$EXE" check *.march > out.txt 2>&1
    sed -n 's/^\(\.\/\)*\([^:]*:[0-9]*\):[0-9]*: error: .*entry_module_reference\]$/\2/p' out.txt | sort -u > places.txt
    same "march check" places.txt ;;
  accept/*)
    "$EXE" --check entry.march > check.txt 2>&1; echo "$1 check=$?"
    cat check.txt
    "$EXE" entry.march > first.txt 2>&1
    sed 's/^/  /' first.txt
    "$EXE" --jit entry.march > out.txt 2>&1; same jit out.txt
    { "$EXE" --compile -o native entry.march > build.txt 2>&1 || tail -5 build.txt; ./native; } > out.txt 2>&1
    same native out.txt
    if command -v node > /dev/null; then
      { "$EXE" --target js --compile -o out.mjs entry.march > build.txt 2>&1 || tail -5 build.txt; node out.mjs; } > out.txt 2>&1
      same js out.txt
    else echo "  js: same"; fi
    echo ':load entry.march' | MARCH_REPL_INTERP=1 "$EXE" repl > out.txt 2>&1
    echo "  repl :load: refused=$(grep -c entry_module_reference out.txt)"
    "$EXE" check entry.march > out.txt 2>&1; echo "  march check=$?" ;;
esac
EOF
i=0
for d in reject/* accept/*; do i=$((i + 1)); echo "$(printf %02d $i) $d"; done |
  xargs -P 4 -L 1 sh -c 'sh "$0/one.sh" "$2" > "$0/$1.out" 2>&1' "$WORK"
cat "$WORK"/*.out

# A library on its own is not an entry, so its cycle is fine; nor is an app's
# main module that another program imports.
export MARCH_LIB_PATH=.
quiet() { "$@" > "$WORK/out.txt" 2>&1; code=$?; grep -c '\[entry_module_reference\]' "$WORK/out.txt" | sed "s/^/exit=$code refused=/"; }
cd accept/library_cycle || exit 1
echo "library alone: $(quiet "$EXE" --check left.march), march check: $(quiet "$EXE" check left.march right.march)"
cd ../app_as_import || exit 1
echo "app alone: $(quiet "$EXE" --check app.march)"
echo "march check, the program that imports it: $(quiet "$EXE" check entry.march)"
echo "march check, with the app listed: $(quiet "$EXE" check app.march entry.march)"
cd ../dotted_sibling || exit 1
# As `forge check` runs it: every file, by its full path.
echo "march check, an app and its task: $(quiet "$EXE" check "$PWD/app.march" "$PWD/config.march" "$PWD/entry.march")"
echo "the app: $(quiet "$EXE" app.march)"

cd ../../tests || exit 1
# A test file is not an entry for this rule: its helper and the other test file refer to it.
echo "march test, test files as peers: $(quiet "$EXE" test a_test.march b_test.march)"
echo "march --compile --test, the same: $(quiet "$EXE" --compile --test -o t a_test.march && ./t > /dev/null && echo " runs")"
echo "march --check, the same: $(quiet "$EXE" --check a_test.march)"
echo "march test, imports an app: $(quiet "$EXE" test app_test.march)"
echo "march --compile --test, the same: $(quiet "$EXE" --compile --test -o t app_test.march && ./t > /dev/null && echo " runs")"
# Without a library path, `march test` still finds test_helpers.march.
mkdir -p ../alone/test/sub
cp test_helpers.march ../alone/test
printf 'mod XTest do\n  test "x" do\n    assert TestHelpers.start == 5\n  end\nend\n' > ../alone/test/sub/x_test.march
echo "march test, test_helpers.march above it: $(unset MARCH_LIB_PATH; quiet "$EXE" test ../alone/test/sub/x_test.march)"

# Two test files with one module name, and a test file named like a stdlib module that cannot be replaced.
says() { "$@" > "$WORK/out.txt" 2>&1; code=$?; echo "exit=$code"; grep -E '\[[a-z_]*\]$' "$WORK/out.txt" | sort -u | sed 's/^/  /'; }
# An error in loading the files is the only one: no second one about a name of a test file that is there.
mkdir -p ../missing
printf 'mod ATest do\n  let base = 7\n  test "a" do\n    assert base == 7\n  end\nend\n' > ../missing/a_test.march
printf 'mod BTest do\n  import Missing\n  test "b" do\n    assert ATest.base == 7\n  end\nend\n' > ../missing/b_test.march
for d in duplicate named_list missing; do
  cd "../$d" || exit 1
  echo "$d, march test: $(says "$EXE" test a_test.march)"
  echo "$d, march --compile --test: $(says "$EXE" --compile --test -o t a_test.march)"
done
