#!/bin/sh
set -eu

watchdog() {
    status=0
    # The alarm survives exec, so the deadline kills the actual test process.
    /usr/bin/perl -e 'alarm shift; exec {$ARGV[0]} @ARGV or die "exec: $!\n"' -- "$@" || status=$?
    if [ "$status" -eq 142 ]; then
        printf '%s\n' 'GPU smoke process timed out' >&2
        return 124
    fi
    return "$status"
}

require_metal=0
case "${1:-}" in
    --require-metal) require_metal=1; shift ;;
    --check-watchdog)
        status=0
        watchdog 1 /bin/sleep 30 || status=$?
        [ "$status" -eq 124 ]
        exit ;;
esac
if [ "$#" -ne 0 ]; then
    printf '%s\n' 'usage: run.sh [--require-metal | --check-watchdog]' >&2
    exit 2
fi

skip() {
    printf 'SKIP: %s\n' "$1" >&2
    exit "$require_metal"
}

shell_quote() {
    printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
}

if [ "$(uname -s)-$(uname -m)" != Darwin-arm64 ]; then
    skip 'Metal spike requires Apple Silicon macOS'
fi

example_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd -P)
wgpu_dir=$(CDPATH='' cd -- "${WGPU_NATIVE_DIR:?set WGPU_NATIVE_DIR to the extracted wgpu-native v29.0.1.1 archive}" && pwd -P)
if [ ! -r "$wgpu_dir/include/webgpu/wgpu.h" ] || [ ! -r "$wgpu_dir/lib/libwgpu_native.dylib" ]; then
    printf '%s\n' 'WGPU_NATIVE_DIR must contain include/webgpu/wgpu.h and lib/libwgpu_native.dylib' >&2
    exit 2
fi

build_dir=$(mktemp -d "${TMPDIR:-/tmp}/march-gpu-spike.XXXXXXXX")
trap 'rm -rf -- "$build_dir"' EXIT
"${MARCH_BIN:-march}" --compile -o "$build_dir/vector_add" \
    --ffi-c "$example_dir/vector_add.c" \
    --ffi-link "-I$(shell_quote "$wgpu_dir/include")" \
    --ffi-link "$wgpu_dir/lib/libwgpu_native.dylib" \
    --ffi-link "-Xlinker -rpath -Xlinker $(shell_quote "$wgpu_dir/lib")" \
    "$example_dir/vector_add.march"

status=0
watchdog 60 "$build_dir/vector_add" "$example_dir/fixtures/vector_add.spv" || status=$?
if [ "$status" -eq 77 ]; then
    skip 'no hardware Metal adapter found'
fi
exit "$status"
