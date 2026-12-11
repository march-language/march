#!/usr/bin/env bash
# The runtime must use _setjmp/_longjmp: see runtime/march_scheduler.h.
# usage: test_no_plain_setjmp.sh RUNTIME_DIR
if grep -nE '(^|[^_[:alnum:]])(setjmp|longjmp|sigsetjmp|siglongjmp) ?\(' "$1"/*.c "$1"/*.h \
     | grep -vE '^[^:]+:[0-9]+:[[:space:]]*(/\*|\*)'; then
  echo "FAIL: plain setjmp/longjmp in the runtime; use _setjmp/_longjmp (see march_scheduler.h)"
  exit 1
fi
echo "no plain setjmp/longjmp in the runtime"
