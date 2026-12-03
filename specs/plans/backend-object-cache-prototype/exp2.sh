#!/usr/bin/env bash
# exp2.sh OUTDIR : stdlib-unit stability under different kinds of user edits.
set -uo pipefail
OUT="$1"; S="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"; EXE=$ROOT/_build/default/bin/main.exe; FORGE=$ROOT/_build/default/forge/bin/main.exe
mkdir -p "$OUT"; OUT="$(cd "$OUT" && pwd)"; H="$OUT/home"; mkdir -p "$H"
ORIG=$ROOT/examples/topology_app/src/topology_app.march

run_scenario() {  # name python-edit-code
  local name="$1"; local code="$2"; local d="$OUT/$1"
  rm -rf "$d" "$H/.march/cas/artifacts-v2"; mkdir -p "$d/proj"
  cp "$ROOT/examples/topology_app/topology.toml" "$ROOT/examples/topology_app/forge.toml" "$d/proj/"
  cp -R "$ROOT/examples/topology_app/src" "$d/proj/src"
  python3 - "$d/proj/src/topology_app.march" "$code" <<'EOF'
import sys
p, code = sys.argv[1], sys.argv[2]
s = open(p).read()
ns = {"s": s}
exec(code, ns)
assert ns["s"] != s or code == "pass", "edit did not apply"
open(p, "w").write(ns["s"])
EOF
  ( cd "$d/proj" && HOME="$H" "$FORGE" topology check ) > "$d/check.log" 2>&1
  ( cd "$d/proj" && HOME="$H" MARCH_ECHO_CC=1 "$EXE" --compile --opt 0 --dump-provenance \
      --topology .forge/topology.json src/topology_app.march -o "$d/proj/out.bin" ) > "$d/prov.out" 2> "$d/err.txt" \
    || { echo "$name: COMPILE FAILED"; grep -v MARCH_CC "$d/err.txt" | head -20; return; }
  cp "$d/proj/src/topology_app.ll" "$d/topology_app.ll"
  cp "$d/proj/src/topology_app.march" "$d/"
  ( cd "$d" && awk -F'\t' 'NF>=5' prov.out > prov.tsv
    grep -h -o -E '^\s*(type|ptype)\s+[A-Z][A-Za-z0-9_]*' topology_app.march | awk '{print $2}' | sort -u > usertypes
    grep -h -o -E '^mod [A-Z][A-Za-z0-9_]*' $ROOT/stdlib/*.march | awk '{print $2}' | sort -u > stdmods
    python3 "$S/split_ll.py" classify prov.tsv usertypes > classes.tsv
    python3 "$S/split_ll.py" fnbodies topology_app.ll | cut -f1 | sort -u > llfns
    python3 "$S/refine_classes.py" classes.tsv llfns stdmods usertypes > classes2.tsv
    awk -F'\t' '{c=$2; if(c=="shared") c="user"; print $1"\t"c}' classes2.tsv > cls.tsv
    python3 "$S/split_ll.py" split topology_app.ll cls.tsv split )
  echo "$name: stdlib=$(sha1sum < "$d/split/stdlib.ll" | cut -c1-12) user=$(sha1sum < "$d/split/user.ll" | cut -c1-12) $(grep -E '^(stdlib|user)' "$d/split/stats" | awk '{printf "%s:%s ", $1, $2}')"
}

run_scenario base 'pass'
run_scenario leaf 's = s.replace("{ factor: 10 }", "{ factor: 77 }", 1)'
run_scenario string 's = s.replace("println(\"back: hook ran\")", "println(\"back: hook ran\")\n      println(\"back: a brand new string\")", 1)'
run_scenario newfn 's = s.replace("    type Env = { factor : Int }", "    type Env = { factor : Int }\n\n    fn twice(n : Int) : Int do\n      n * 2\n    end", 1).replace("{ factor: 10 }", "{ factor: twice(5) }", 1)'
run_scenario atom 's = s.replace("println(\"back: hook ran\")", "println(\"back: hook ran\")\n      println(show(:fresh_user_atom))", 1)'
run_scenario lambda 's = s.replace("println(\"back: hook ran\")", "println(\"back: hook ran\")\n      println(show(List.map([1, 2, 3], fn x -> x + 1)))", 1)'
run_scenario newspec 's = s.replace("println(\"back: hook ran\")", "println(\"back: hook ran\")\n      println(show(List.map([1.5, 2.5], fn x -> x * 2.0)))", 1)'
run_scenario collide 's = s.replace("    type Env = { factor : Int }", "    type Env = { factor : Int }\n    type MemberStatus = Up | Down", 1)'
