#!/bin/sh
set -eu

march=$1
kernel=$2
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT

"$march" gpu --emit-llvm "$kernel" -o "$work/kernel.ll"
grep -Fq 'fmul float %input0_value, 0x3FE0000000000000' "$work/kernel.ll"
grep -Fq 'fsub float %v0, %input1_value' "$work/kernel.ll"
grep -Fq 'fadd float %v1, 0x4000000000000000' "$work/kernel.ll"
grep -Fq 'icmp ult i32 %index, %extent_value' "$work/kernel.ll"

"$march" gpu --emit-llvm --full-workgroups "$kernel" -o "$work/exact.ll"
grep -Fq 'define void @march_full()' "$work/exact.ll"
grep -Fq 'store float %v2, ptr addrspace(11) %output_ptr' "$work/exact.ll"
if grep -E 'icmp|br i1|extent_' "$work/exact.ll"; then
    printf '%s\n' 'exact-grid kernel emitted an extent check' >&2
    exit 1
fi

cat > "$work/unary.march" <<'EOF'
mod Unary do
  @[kernel]
  fn scale(x : Float) : Float do
    let x = x *. 0.1
    x +. 1.0
  end
end
EOF
"$march" gpu --emit-llvm "$work/unary.march" -o "$work/unary.ll"
grep -Fq 'fmul float %input0_value, 0x3FB99999A0000000' "$work/unary.ll"
grep -Fq 'fadd float %v0, 0x3FF0000000000000' "$work/unary.ll"
if grep -Fq '%input1_value' "$work/unary.ll"; then
    printf '%s\n' 'unary kernel unexpectedly loaded a second input' >&2
    exit 1
fi

cat > "$work/invalid.march" <<'EOF'
mod Invalid do
  @[kernel]
  fn recurse(x : Float) : Float do recurse(x) end
end
EOF
if "$march" gpu --emit-llvm "$work/invalid.march" -o "$work/kernel.ll" 2> "$work/error"; then
    printf '%s\n' 'GPU compiler accepted a recursive kernel' >&2
    exit 1
fi
grep -Fq '[kernel_subset]' "$work/error"
grep -Fq 'calls are forbidden' "$work/error"
grep -Fq 'fadd float %v1, 0x4000000000000000' "$work/kernel.ll"

cat > "$work/shadowed.march" <<'EOF'
mod Shadowed do
  type Float = Box(Int)
  @[kernel]
  fn identity(x : Float) : Float do x end
end
EOF
if "$march" gpu --emit-llvm "$work/shadowed.march" -o "$work/shadowed.ll" 2> "$work/error"; then
    printf '%s\n' 'GPU compiler accepted a shadowed Float type' >&2
    exit 1
fi
grep -Fq '[kernel_subset]' "$work/error"
grep -Fq 'built-in Float' "$work/error"
[ ! -e "$work/shadowed.ll" ]
