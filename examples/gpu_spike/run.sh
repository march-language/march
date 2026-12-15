#!/bin/sh
set -eu

watchdog() (
    status=0
    # The alarm survives exec, so the deadline kills the actual test process.
    /usr/bin/perl -e 'alarm shift; exec {$ARGV[0]} @ARGV or die "exec: $!\n"' -- "$@" || status=$?
    if [ "$status" -eq 142 ]; then
        printf '%s\n' 'GPU smoke process timed out' >&2
        return 124
    fi
    return "$status"
)

require_metal=0
llvm_probe=0
march_kernel=0
async_buffers=0
gpu_authority=0
verified_launch=0
case "${1:-}" in
    --require-metal) require_metal=1; shift ;;
    --llvm-probe) require_metal=1; llvm_probe=1; shift ;;
    --march-kernel) require_metal=1; march_kernel=1; shift ;;
    --async-buffers) require_metal=1; async_buffers=1; shift ;;
    --gpu-authority) require_metal=1; async_buffers=1; gpu_authority=1; shift ;;
    --verified-launch) require_metal=1; async_buffers=1; verified_launch=1; shift ;;
    --check-watchdog)
        status=0
        watchdog 1 /bin/sleep 30 || status=$?
        [ "$status" -eq 124 ]
        exit ;;
esac
if [ "$#" -ne 0 ]; then
    printf '%s\n' 'usage: run.sh [--require-metal | --llvm-probe | --march-kernel | --async-buffers | --gpu-authority | --verified-launch | --check-watchdog]' >&2
    exit 2
fi

skip() {
    printf 'SKIP: %s\n' "$1" >&2
    exit "$require_metal"
}

shell_quote() {
    printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
}

wrong_workgroup() {
    sed '/OpExecutionMode .* LocalSize /s/64 1 1/32 1 1/' "$1.spvasm" > "$2.spvasm"
    grep -Fq 'LocalSize 32 1 1' "$2.spvasm"
    spirv-as --target-env vulkan1.2 "$2.spvasm" -o "$2.spv"
    spirv-val --target-env vulkan1.2 "$2.spv"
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
source_file=vector_add.march
set -- "$example_dir/fixtures/vector_add.spv"
if [ "$llvm_probe" -eq 1 ]; then
    "${LLC:-llc}" -O2 -mtriple=spirv-unknown-vulkan-compute -filetype=obj \
        "$example_dir/fixtures/vector_add_llvm.ll" -o "$build_dir/llvm.spv"
    spirv-val --target-env vulkan1.2 "$build_dir/llvm.spv"
    spirv-opt -O "$build_dir/llvm.spv" -o "$build_dir/optimized.spv"
    spirv-dis "$build_dir/optimized.spv" -o "$build_dir/optimized.spvasm"
    # Match the pinned reader's scalar access syntax and read-only layout.
    awk '/Op(Load|Store) / { sub(/ Aligned 4$/, "") }
         { print }
         $1 == "OpDecorate" && $3 == "Binding" && ($4 == 0 || $4 == 1) {
             print "OpDecorate " $2 " NonWritable"
         }' "$build_dir/optimized.spvasm" > "$build_dir/metal.spvasm"
    spirv-as --target-env vulkan1.2 "$build_dir/metal.spvasm" -o "$build_dir/metal.spv"
    spirv-val --target-env vulkan1.2 "$build_dir/metal.spv"
    set -- "$build_dir/metal.spv" --fixed-65
elif [ "$march_kernel" -eq 1 ] || [ "$async_buffers" -eq 1 ]; then
    "${MARCH_BIN:-march}" gpu "$example_dir/kernel.march" -o "$build_dir/march.spv"
    if [ "$async_buffers" -eq 1 ]; then
        source_file=async_buffers.march
        set -- "$build_dir/march.spv"
        if [ "$verified_launch" -eq 1 ]; then
            "${MARCH_BIN:-march}" gpu --full-workgroups "$example_dir/kernel.march" -o "$build_dir/exact.spv"
            spirv-dis "$build_dir/march.spv" -o "$build_dir/guarded.spvasm"
            spirv-dis "$build_dir/exact.spv" -o "$build_dir/exact.spvasm"
            grep -Fq OpBranchConditional "$build_dir/guarded.spvasm"
            if grep -E 'OpBranchConditional|OpULessThan' "$build_dir/exact.spvasm"; then
                printf '%s\n' 'Exact shader retained a bounds check' >&2
                exit 1
            fi
            wrong_workgroup "$build_dir/exact" "$build_dir/wrong-exact"
            wrong_workgroup "$build_dir/guarded" "$build_dir/wrong-guarded"
            set -- "$@" "$build_dir/exact.spv"
        fi
    else
        set -- "$build_dir/march.spv" --march-kernel
    fi
fi

"${MARCH_BIN:-march}" --compile -o "$build_dir/spike" \
    --ffi-c "$example_dir/vector_add.c" \
    --ffi-link "-I$(shell_quote "$wgpu_dir/include")" \
    --ffi-link "$wgpu_dir/lib/libwgpu_native.dylib" \
    --ffi-link "-Xlinker -rpath -Xlinker $(shell_quote "$wgpu_dir/lib")" \
    "$example_dir/$source_file"

if [ "$gpu_authority" -eq 1 ]; then
    forge=${FORGE_BIN:-forge}
    caps=IO.Console,IO.FileRead,IO.Process,IO.Foreign
    "$forge" cap inspect --strict --allow-foreign --allow-only="$caps,IO.Gpu" "$build_dir/spike"
    watchdog 60 env -u MARCH_GRANT "$forge" cap run --allow-only="$caps,IO.Gpu" "$build_dir/spike" -- "$@"
    if watchdog 60 env -u MARCH_GRANT "$forge" cap run --allow-only="$caps" "$build_dir/spike" -- "$@" \
        > "$build_dir/denied" 2>&1; then
        printf '%s\n' 'Metal ran without the sandbox GPU grant' >&2
        exit 1
    fi
    cat "$build_dir/denied"
    grep -Fq 'process exited 77' "$build_dir/denied"
    if MARCH_GRANT="$caps" watchdog 60 "$build_dir/spike" "$@" > "$build_dir/refused" 2>&1; then
        printf '%s\n' 'Metal ran without the March GPU grant' >&2
        exit 1
    fi
    grep -Fq 'IO.Gpu.Dispatch refused by the launch grant' "$build_dir/refused"
    printf '%s\n' 'GPU audit, sandbox allow/deny, and March launch refusal passed'
    exit 0
fi

status=0
if [ "$verified_launch" -eq 1 ]; then
    watchdog 60 "$build_dir/spike" "$@" > "$build_dir/verified" 2>&1 || status=$?
    cat "$build_dir/verified"
    if [ "$status" -eq 0 ]; then
        grep -Fq 'Metal exact grid: 1000000 elements, 15625 workgroups' "$build_dir/verified"
        grep -Fq 'Metal guarded grid: 65 elements, 2 workgroups' "$build_dir/verified"
        if watchdog 60 "$build_dir/spike" "$1" "$build_dir/wrong-exact.spv" > "$build_dir/invalid" 2>&1; then
            printf '%s\n' 'The exact pipeline accepted a shader with the wrong workgroup size' >&2
            exit 1
        fi
        if ! grep -Fq 'exact shader must use march_full' "$build_dir/invalid"; then
            cat "$build_dir/invalid" >&2
            exit 1
        fi
        if watchdog 60 "$build_dir/spike" "$build_dir/wrong-guarded.spv" "$2" > "$build_dir/invalid" 2>&1; then
            printf '%s\n' 'The guarded pipeline accepted a shader with the wrong workgroup size' >&2
            exit 1
        fi
        if ! grep -Fq 'guarded shader must use main' "$build_dir/invalid"; then
            cat "$build_dir/invalid" >&2
            exit 1
        fi
    fi
else
    watchdog 60 "$build_dir/spike" "$@" || status=$?
fi
if [ "$status" -eq 77 ]; then
    skip 'no hardware Metal adapter found'
fi
exit "$status"
