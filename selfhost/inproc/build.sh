#!/usr/bin/env bash
# EXPERIMENT: build the March frontend as a shared library.
#
#   selfhost/inproc/build.sh OUTDIR RUNTIME.so [SOURCE.march]
#   MARCH_FRONTEND=OUTDIR/libfront.so march app.march
#
# RUNTIME.so is the runtime library the REPL builds
# (~/.cache/march/libmarch_runtime_<hash>.so).  The compiler has no way to
# export a March function from a library yet, so this replaces the emitted
# `main` with the two functions lib/inproc/inproc_stubs.c calls.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd); root=$(cd "$here/../.." && pwd)
mkdir -p "$1"; out=$(cd "$1" && pwd)
cp "$2" "$out/libmarch_runtime.so"
cp "${3:-$here/frontlib.march}" "$out/frontlib.march"
cd "$out"
MARCH_FRONTEND= MARCH_LIB_PATH="$root/selfhost" "$root/_build/default/bin/main.exe" --opt 2 --emit-llvm frontlib.march >/dev/null
python3 - <<'P'
s = open('frontlib.ll').read()
i = s.index('define i32 @main('); j = s.index('\n}\n', i) + 3
s = s[:i] + """define void @march_frontend_init() {
entry:
  call void @march_clo_drops_register()
  call void @march_fn_table_register(ptr @march_fn_table, ptr @march_fn_table_len, ptr @march_text_end)
  ret void
}
define ptr @march_frontend_answer(ptr %a, ptr %b) {
entry:
  %r = call ptr @answer(ptr %a, ptr %b)
  ret ptr %r
}
""" + s[j:]
open('libfront.ll', 'w').write(s)
P
clang -O2 -fPIC -shared -Wno-override-module -Wl,-Bsymbolic -Wl,-rpath,'$ORIGIN' \
  libfront.ll -L. -lmarch_runtime -o libfront.so
echo "$out/libfront.so"
