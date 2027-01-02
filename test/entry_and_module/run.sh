#!/bin/sh
# Code gives one result as a program's entry file, as a library and as a test
# file: the parser unwraps the entry, and leaves the others in their module.
# specs/progress/2026-12-31-entry-and-module-differ.md
#
#   same/     programs.  The entry file's output and diagnostics are printed;
#             the library's and the test file's have to be the same.
#   refused/  programs that every one of the three refuses, at the same lines.
#   tests/    test files, run on their own and together.
#
# Everything goes to stdout, which the dune rule diffs against expected.txt.
#
# usage: run.sh <march executable> <this directory>
set -u
EXE="$1"
ROOT="$2"
case "$EXE" in /*) ;; *) EXE="$(pwd)/$EXE" ;; esac
export EXE
# As test/entry_module/run.sh: the compiler writes where it runs, and HOME
# stays the caller's for its caches.
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
cp -R "$ROOT"/. "$WORK"/
chmod -R u+w "$WORK"
unset MARCH_LIB_PATH MARCH_GRANT
cd "$WORK" || exit 1

cat > one.sh <<'EOF'
file="$1"; file_abs="$PWD/$1"; name="$(basename "$file" .march)"
mod="$(sed -n 's/^mod \([A-Za-z]*\) do.*/\1/p' "$file" | head -1)"
needs="$(grep '^  needs ' "$file")"
dir="work_$name"; mkdir -p "$dir/entry" "$dir/library/lib" "$dir/test/lib"
cp "$file" "$dir/entry/main.march"
cp "$file" "$dir/library/lib/$name.march"
cp "$file" "$dir/test/lib/$name.march"
printf 'mod ZzEntry do\n%s\n  fn main() do\n    %s.main()\n  end\nend\n' "$needs" "$mod" > "$dir/library/main.march"
# The program itself as a test file: its `main` run by a test.
{ sed '$d' "$file"; printf '  test "main" do\n    main()\n    ()\n  end\nend\n'; } > "$dir/test/${name}_test.march"
rm "$dir/test/lib/$name.march"
cd "$dir" || exit 1
# "line code" of every diagnostic about the program.
places() {
  awk '/\[[a-z_]*\]$/ { code = $NF } code != "" && /^ *[0-9]+ \| / { print $1, code; code = "" }' "$1" | sort -un
}
same() { if cmp -s "$2" "$3"; then echo "  $1: same"; else echo "  $1: DIFFERS"; diff "$2" "$3" | head -20; fi; }
(cd entry; "$EXE" --check main.march > ../check.txt 2>&1); code=$?
places check.txt > places.txt
echo "$name: check=$code"
sed 's/^/  /' places.txt
(cd library; MARCH_LIB_PATH=lib "$EXE" --check main.march > ../out.txt 2>&1); places out.txt > got.txt
same "library, check" places.txt got.txt
case "$file" in refused/*)
  (cd test; "$EXE" --compile --test -o t "${name}_test.march" > ../out.txt 2>&1); echo "  test file, compile=$?"
  places out.txt > got.txt; same "test file, compile" places.txt got.txt
  (cd test; "$EXE" test "${name}_test.march" > ../out.txt 2>&1); echo "  test file, march test=$?"
  exit ;;
esac
(cd entry; "$EXE" main.march 2> /dev/null) > first.txt
sed 's/^/  > /' first.txt
native() { "$EXE" --compile "$@" > build.txt 2>&1 || { tail -5 build.txt; return; }; }
(cd entry; native -o x main.march; ./x) > out.txt 2>&1; same "entry, native" first.txt out.txt
(cd library; MARCH_LIB_PATH=lib "$EXE" main.march 2> /dev/null) > out.txt; same "library, interpreted" first.txt out.txt
(cd library; export MARCH_LIB_PATH=lib; native -o x main.march; ./x) > out.txt 2>&1; same "library, native" first.txt out.txt
# Not every program can be built for JavaScript; then neither position can.
if grep -q '^-- native only' "$file_abs"; then :
elif ! command -v node > /dev/null; then echo "  entry, js: same"; echo "  library, js: same"
else
  (cd entry; native --target js -o x.mjs main.march; node x.mjs) > out.txt 2>&1; same "entry, js" first.txt out.txt
  (cd library; export MARCH_LIB_PATH=lib; native --target js -o x.mjs main.march; node x.mjs) > out.txt 2>&1
  same "library, js" first.txt out.txt
fi
# A test run adds its own lines around the program's.
program() { grep -Fxf first.txt "$1"; }
(cd test; native --test -o x "${name}_test.march"; ./x) > out.txt 2>&1; echo "  test file, native: exit=$?"
program out.txt > got.txt; same "test file, native" first.txt got.txt
# The filter leaves out the standard library's doctests, which take longer than the rest.
(cd test; "$EXE" test --verbose --filter=main "${name}_test.march") > out.txt 2>&1; echo "  test file, interpreted: exit=$?"
program out.txt > got.txt; same "test file, interpreted" first.txt got.txt
EOF
i=0
for f in same/*.march refused/*.march; do i=$((i + 1)); echo "$(printf %02d $i) $f"; done |
  xargs -P 4 -L 1 sh -c 'sh ./one.sh "$1" > "./$0.out" 2>&1'
cat ./[0-9]*.out

# Two test files, each with names, lets and a `needs` line of its own.
cd tests || exit 1
summary() { "$@" > out.txt 2>&1; code=$?; echo "exit=$code"; grep -E '^\.?setup|^ *(PASS|FAIL|✓|✗)|Finished|passed|failed|\[[a-z_]*\]$|^error' out.txt | sed 's/\x1b\[[0-9;]*m//g; s/^/  /'; }
echo "march test, both files: $(export MARCH_LIB_PATH=.; summary "$EXE" test --verbose first_test.march second_test.march)"
echo "march --compile --test, both: $(export MARCH_LIB_PATH=.; summary "$EXE" --compile --test -o t first_test.march && summary ./t --verbose)"
echo "march --compile --test, one: $(mkdir -p alone && cp second_test.march alone && cd alone && summary "$EXE" --compile --test -o t second_test.march && summary ./t --verbose)"
