#!/bin/bash
P="$(cat /tmp/claude-0/s/414901877777/scratchpad/deps.path)"; for d in $(find lib config -name '*.march' -printf '%h\n' | sort -u); do P="$P:$PWD/$d"; done
export MARCH_LIB_PATH="$P" MARCH_DEP_GRANTS=/tmp/claude-0/s/414901877777/scratchpad/grants MARCH_TYPECHECK_LAYERS=eager MARCH_TYPECHECK_LAYERS_DEBUG=1 S1_EXIT=1 S1_TIMES=1
exec timeout 120 /tmp/claude-0/s/414901877777/scratchpad/exe/bin/main.exe --compile -o .march/x --ffi-c $PWD/native/oidc_rs256.c $PWD/lib/forgepm.march
