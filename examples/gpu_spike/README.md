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
