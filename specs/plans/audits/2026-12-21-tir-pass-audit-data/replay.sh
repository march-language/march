#!/bin/bash
# usage: replay.sh <label> <hr|nohr> [VAR=val ...]   -- one forgepm compile, stamps to runs/<label>.err
S=$S
W=$W
H=$S/home; P=$S/forgepm
label=$1; mode=$2; shift 2
mkdir -p $S/runs $S/out
LIBP=$(grep '^MARCH_LIB_PATH=' $S/inv2.txt | sed 's/^MARCH_LIB_PATH=//')
GR=$(grep '^MARCH_DEP_GRANTS=' $S/inv2.txt | sed 's/^MARCH_DEP_GRANTS=//')
HR=(); [ "$mode" = hr ] && HR=(--hot-reload Forgepm --signing-pubkey 0tejYa3jYClYLK1lvbG7CGIkfU3M4nwnCjbk/ZfvoWQ=)
rm -rf $P/.march/cas/artifacts-v2 $H/.march/cas/artifacts-v2
cd $P
la=$(sysctl -n vm.loadavg)
env HOME=$H TMPDIR=$H/tmp MARCH_SANITIZE_TIMEOUT=5 MARCH_STDLIB=$H/.march/versions/audit/stdlib \
  MARCH_DEP_GRANTS=$GR MARCH_LIB_PATH=$LIBP MARCH_AUDIT=1 "$@" \
  $W/_build/default/bin/main.exe --timings --compile -o $S/out/forgepm-$label --opt 0 "${HR[@]}" \
  --ffi-c $P/native/oidc_rs256.c $P/lib/forgepm.march > $S/runs/$label.out 2> $S/runs/$label.err
rc=$?
echo "$label exit=$rc load=$la" | tee -a $S/runs/index.txt
