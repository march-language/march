# Metal vector-add spike

This example compiles a March program that calls a blocking C shim, dispatches
a fixed SPIR-V shader on a hardware Metal adapter, and compares every result
with the CPU. It builds independently of the stdlib GPU reference module.

Use Apple Silicon macOS, a March compiler with the native FP32 FFI, and the
headers and library from the [wgpu-native v29.0.1.1 arm64 release](https://github.com/gfx-rs/wgpu-native/releases/download/v29.0.1.1/wgpu-macos-aarch64-release.zip).
Verify the archive before unpacking it.

```sh
printf '%s  %s\n' a5797a37b1adf720bcd5dcffb291edbbd5b7b14be0a3874c28e6393a655a7a3e \
  wgpu-macos-aarch64-release.zip | shasum -a 256 -c
unzip wgpu-macos-aarch64-release.zip -d /tmp/march-wgpu-native
WGPU_NATIVE_DIR=/tmp/march-wgpu-native examples/gpu_spike/run.sh --require-metal
```

Set `MARCH_BIN` to use a different compiler. The runner links against the
supplied dylib and supplies its runtime search path. It builds a temporary
executable and gives it 60 seconds to finish. The runner without `--require-metal`
allows an unsupported host or missing hardware adapter to skip. Use
`--check-watchdog` to exercise the timeout with a sleeping child.

The output lists each matching length, including 1,000,003 elements, which
exercises the partial final workgroup. It also checks mismatched lengths and
rejects malformed SPIR-V before attempting another successful dispatch. The
shim owns the wgpu handles through mapping and cleanup. Readback uses a separate
staging buffer and copies into a fresh March array.

The checked-in shader was assembled with SPIRV-Tools v2026.4. Regeneration
requires SPIRV-Tools. The normal spike build uses the checked-in bytes.

```sh
cd examples/gpu_spike/fixtures
spirv-as --target-env vulkan1.1 vector_add.spvasm -o vector_add.spv
spirv-val --target-env vulkan1.1 vector_add.spv
```

## LLVM-generated shader probe

`--llvm-probe` requires a hardware Metal adapter, `llc` with the LLVM SPIR-V
backend, and SPIRV-Tools. It lowers the handwritten LLVM IR, validates Vulkan
1.2 SPIR-V, and compares all 65 outputs with the same CPU reference. This
isolates the toolchain and runtime before March kernel lowering is added.

```sh
LLC=/opt/homebrew/opt/llvm/bin/llc WGPU_NATIVE_DIR=/tmp/march-wgpu-native \
  examples/gpu_spike/run.sh --llvm-probe
```

With LLVM 22.1.8, the logical Vulkan compute triple emits SPIR-V 1.4. Resource
names must be distinct for each binding. In the tested wgpu-native release the
SPIR-V reader rejects LLVM's optional `Aligned 4` operands on scalar loads and
stores and needs `NonWritable` on the read-only bindings themselves. The script
normalizes those instructions and validates the result before loading it.

## Compile and run a March kernel

`march gpu` parses one `@[kernel]` function and emits Vulkan SPIR-V. It accepts
the straight-line `Float` subset documented by `march --explain kernel_subset`.
Use `--emit-llvm` to inspect the scalar LLVM IR without calling the shader tools.
SPIR-V emission uses LLVM `llc` and SPIRV-Tools through `PATH`. Set `LLC` to
select a particular LLVM installation.

```sh
LLC=/opt/homebrew/opt/llvm/bin/llc march gpu examples/gpu_spike/kernel.march -o /tmp/kernel.spv
spirv-val --target-env vulkan1.2 /tmp/kernel.spv
LLC=/opt/homebrew/opt/llvm/bin/llc WGPU_NATIVE_DIR=/tmp/march-wgpu-native \
  examples/gpu_spike/run.sh --march-kernel
```

The shader uses packed FP32 inputs at bindings 0 and 1, an FP32 output at
binding 2, and a read-only `u32` element count at binding 3. A unary kernel
uses only the first input. The adapter can reuse the same SPIR-V for different
lengths because each invocation checks the supplied element count before
accessing the arrays. The demo compares every result at lengths 1, 65, and
1,000,003 against a CPU call to the same March function.

Shader arithmetic uses binary32 operands and results. Ordinary CPU calls use
March `Float` semantics with binary64 intermediates. The demo inputs and
intermediates are exactly representable in both formats. A production GPU
dispatch API and a numerical parity policy for general inputs remain future
work.
