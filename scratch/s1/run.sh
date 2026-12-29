#!/bin/bash
# run.sh LOG [VAR=val...] : typecheck stage only
log=$1; shift
rm -rf .march/cas/artifacts-v2 /root/.march/cas/artifacts-v2
env MARCH_TYPECHECK_LAYERS=eager MARCH_TYPECHECK_LAYERS_DEBUG=1 S1_EXIT=1 S1_TIMES=1 "$@" timeout 100 /tmp/claude-0/s/414901877777/scratchpad/tc.sh > $log 2>&1; echo "exit $?" >> $log
