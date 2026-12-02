#!/usr/bin/env bash
# split_run.sh DIR NAME OPT
# Expects in DIR: NAME.ll (from a --compile with MARCH_ECHO_CC=1 --dump-provenance),
# prov.out, err.txt (holding MARCH_CC_CMD), NAME.march.
# Classifies, splits into stdlib/user units, compiles both, links like the
# compiler did, runs mono and split binaries, and diffs their output.
set -uo pipefail
D="$1"; N="$2"; OPT="${3:-0}"
S="$(cd "$(dirname "$0")" && pwd)"; ROOT="$(cd "$S/../../.." && pwd)"
cd "$D"
awk -F'\t' 'NF>=5' prov.out > prov.tsv
grep -h -o -E '^\s*(type|ptype)\s+[A-Z][A-Za-z0-9_]*' *.march | awk '{print $2}' | sort -u > usertypes
grep -h -o -E '^mod [A-Z][A-Za-z0-9_]*' $ROOT/stdlib/*.march | awk '{print $2}' | sort -u > stdmods
python3 "$S/split_ll.py" classify prov.tsv usertypes > classes.tsv
python3 "$S/split_ll.py" fnbodies "$N.ll" | cut -f1 | sort -u > llfns
python3 "$S/refine_classes.py" classes.tsv llfns stdmods usertypes > classes2.tsv
awk -F'\t' '{c=$2; if(c=="shared") c="user"; print $1"\t"c}' classes2.tsv > cls.tsv
python3 "$S/split_ll.py" split "$N.ll" cls.tsv split
F="-msse4.2 -ffunction-sections -fdata-sections -Wno-override-module -fno-strict-aliasing -fwrapv"
for u in stdlib user; do clang -c -O"$OPT" $F split/$u.ll -o split/$u.o 2> split/$u.cc.err || { echo "clang failed on $u"; head split/$u.cc.err; exit 1; }; done
clang -c -O"$OPT" $F "$N.ll" -o split/whole.o 2>/dev/null
CC=$(grep '^MARCH_CC_CMD' err.txt | sed 's/^MARCH_CC_CMD: //')
mono=$(echo "$CC" | sed -E "s#'[^']*\.tmp\.ll'#$PWD/split/whole.o#; s#-o '[^']*'#-o $PWD/split/mono.bin#")
spl=$(echo "$CC" | sed -E "s#'[^']*\.tmp\.ll'#$PWD/split/stdlib.o $PWD/split/user.o#; s#-o '[^']*'#-o $PWD/split/split.bin#")
bash -c "$mono" > split/link_mono.log 2>&1 || { echo "mono link failed"; grep -v warning split/link_mono.log | head; exit 1; }
bash -c "$spl" > split/link_split.log 2>&1 || { echo "split link failed"; grep -v warning split/link_split.log | head; exit 1; }
timeout 20 ./split/mono.bin > split/mono.out 2>&1; echo "rc=$?" >> split/mono.out
timeout 20 ./split/split.bin > split/split.out 2>&1; echo "rc=$?" >> split/split.out
cat split/stats
if diff split/mono.out split/split.out > split/diff.txt; then echo "OUTPUT SAME"; else echo "OUTPUT DIFFERS"; cat split/diff.txt; fi
