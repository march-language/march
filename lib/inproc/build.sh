#!/usr/bin/env bash
# EXPERIMENT: build the March frontend as one shared library.
#
#   lib/inproc/build.sh OUTDIR [SOURCE.march]
#   MARCH_FRONTEND=OUTDIR/libfront.so march app.march
#
# The runtime is linked in, with the allocator compiled programs use and
# direct thread-local access, and only the four functions
# lib/inproc/inproc_stubs.c calls are exported.  That is a third faster than
# using the REPL's runtime library, where each of those is a call.
#
# The compiler has no way to export a March function from a library yet, so
# this replaces the emitted `main` with the functions the stubs call.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd); root=$(cd "$here/../.." && pwd)
bin=$root/_build/default
mkdir -p "$1/gen" "$1/obj/third_party/blake3" "$1/obj/third_party/mimalloc/src"; out=$(cd "$1" && pwd)
"$bin/lib/wire/gen/gen_wire.exe" march-bytes "$root/lib/ast/ast.ml" > "$out/gen/ast_bytes.march"
cp "${2:-$here/frontlib.march}" "$out/frontlib.march"

cflags=(-O2 -fPIC -ftls-model=initial-exec -ffunction-sections -fdata-sections -fno-strict-aliasing -fwrapv
        -I"$root/runtime" -I"$root/runtime/third_party/mimalloc/include" -Wno-unused-command-line-argument)
[ "$(uname -m)" = x86_64 ] && cflags+=(-msse4.2)
# Not linked: TLS, compression codecs and image identity.  Each needs a library
# or a compiler-made file, and the parser reaches none of them.
srcs=$(awk '!/^#/ && ($2=="core" || $2=="http" || $2=="hcr") {print $1}' "$root/runtime/sources.list" \
       | grep -v -x -e march_tls.c -e march_compress.c -e march_hcr_identity.c)
(
  cd "$root/runtime"
  for f in $srcs pqc.c tweetnacl.c third_party/blake3/blake3.c third_party/blake3/blake3_dispatch.c \
           third_party/blake3/blake3_portable.c third_party/mimalloc/src/static.c; do [ ! -f "$f" ] || [ "$out/obj/$f.o" -nt "$f" ] || echo "$f"; done | sort -u
) | xargs -r -P4 -I{} clang "${cflags[@]}" -DMARCH_USE_MIMALLOC -DMI_DEBUG=0 -Dfree=march_free_any -Drealloc=march_realloc_any \
      -c "$root/runtime/{}" -o "$out/obj/{}.o" 2>&1 | grep -i "error" || true
clang "${cflags[@]}" -c "$here/wire_buf.c" -o "$out/obj/wire_buf.o"

cd "$out"
MARCH_FRONTEND= MARCH_LIB_PATH="$root/selfhost:$out/gen" "$bin/bin/main.exe" --opt 2 --emit-llvm frontlib.march > emit.log 2>&1 \
  || { cat emit.log; exit 1; }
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
echo '{ global: march_frontend_*; march_string_lit; march_decrc; march_wire_take; local: *; };' > exports
clang -O2 -fPIC -shared -Wno-override-module -ftls-model=initial-exec -Wl,-Bsymbolic -Wl,--gc-sections \
  -Wl,--version-script=exports libfront.ll $(find obj -name '*.o') -lm -lpthread -ldl -o libfront.so
echo "$out/libfront.so"
