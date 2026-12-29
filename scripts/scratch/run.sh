#!/bin/bash
# run.sh LABEL [MODE] : one `march --compile` of the scratch forgepm copy
S=/tmp/claude-0/s/754996973918/scratchpad
. $S/env.sh; export HOME=$S/home PATH=$S/bin:/root/.cache/march-z3:/usr/local/bin:/usr/bin:/bin
[ -n "$2" ] && [ "$2" != off ] && export REUSE_PROBE=$2 REUSE_PROBE_OUT=$S/out/$1.probe
cd $S/w/forgepm; rm -rf .march/cas/artifacts-v2 $HOME/.march/cas/artifacts-v2
export TMPDIR=/tmp
export OUTBIN=$S/out/app
MARCH=${MARCH_EXE:-/home/user/march/_build/default/bin/main.exe}
a=$(date +%s.%N); eval "$MARCH --timings $CMD" > $S/out/$1.log 2>&1; rc=$?; b=$(date +%s.%N)
echo "$1 rc=$rc $(echo "$b - $a" | bc)"
