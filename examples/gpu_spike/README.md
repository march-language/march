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

## Linear buffers and async completion

```sh
dune build bin/main.exe
LLC=/opt/homebrew/opt/llvm/bin/llc WGPU_NATIVE_DIR=/tmp/march-wgpu-native \
  MARCH_BIN="$PWD/_build/default/bin/main.exe" examples/gpu_spike/run.sh --async-buffers
```

An owning actor receives two pairs of host arrays. It uploads all four arrays,
submits both jobs to one Metal queue, and observes two outstanding handles
before its first wait. It awaits the second submission first, awaits the first,
and reads back each result once. The caller checks every element against
`Kernel.mix` at lengths 65 and 1,000,003. The outstanding count tracks unclaimed
completions on the host. The queue controls GPU execution order.

| Operation | Ownership |
| --- | --- |
| `upload(device, host)` | Borrows the host array for a copy into mapped GPU storage and returns an opaque linear `Buffer`. |
| `submit(device, left, right)` | Consumes both buffers, including on validation failure, and immediately returns a linear `Flight` after enqueueing valid work. The queue retains resources needed by the dispatch. |
| `await(flight)` | Claims the flight once and waits for its submission index on an FFI worker. Returns the output as a device `Buffer` without a host transfer. |
| `readback(buffer)` | Consumes the buffer, copies device data to a staging buffer, then copies the mapped staging bytes directly into a new March array. |
| `discard(buffer)` and `cancel(flight)` | Consume a buffer or abandon a completion. Submitted GPU commands can finish and release their queue-owned resources. |

Device buffers can feed a second dispatch directly. Equal empty inputs produce
an empty result. The driver also exercises cancellation, mismatched extents,
cross-device rejection, GPU-only reuse, and a duplicate collection request.
The ordinary test suite checks the public API with no Metal dependency. It
rejects duplicate awaits, duplicate or reused input buffers, abandoned flights,
readback before awaiting, and access to raw externs.

The actor retains ownership if its caller's reply deadline expires. The demo
uses a 55-second reply deadline and a 60-second process watchdog. Await has no
separate per-flight deadline. Reported device loss consumes the claimed
completion and releases its output. Fatal submit or poll failures from the
pinned native library fail the smoke process. GPU resource handles stay within
the demo's owning actor. Host arrays sent through its mailbox are copy-on-write.

## GPU authority

Opening a device, uploading, submitting, and awaiting require
`IO.Gpu.Dispatch`. Copying a result into a host array requires
`IO.Gpu.Readback`. `IO.Gpu` grants both. The backend checks authority before
entering its blocking FFI calls. Cancelling and discarding release owned
resources. The CPU combinators require neither GPU capability.

`forge cap inspect` attributes the two GPU capabilities to `Metal`. FFI still
has partial audit coverage, and `forge audit --inferred` reports the GPU
permissions when a dependency starts using them. On Apple Silicon, both
sandbox launchers grant the `IOGPUDeviceUserClient` class for a GPU policy.
The OS gates device access as a whole, and March distinguishes dispatch from
readback. Linux device-path policy is provided by the external `forge cap run`
launcher, which controls `/dev/dri` visibility.

```sh
dune build bin/main.exe forge/bin/main.exe
LLC=/opt/homebrew/opt/llvm/bin/llc WGPU_NATIVE_DIR=/tmp/march-wgpu-native \
  MARCH_STDLIB="$PWD/stdlib" MARCH_BIN="$PWD/_build/default/bin/main.exe" \
  FORGE_BIN="$PWD/_build/default/forge/bin/main.exe" examples/gpu_spike/run.sh --gpu-authority
```

## Verified launch grids

`MetalLaunch.plan` checks the requested extent against the selected device's
buffer and workgroup limits. For a nonempty grid of whole 64-invocation groups,
March proves that every `group * 64 + lane` is below the logical extent and
fits in an unsigned 32-bit shader index. The native boundary checks the planned
group count against the real buffers, and validates the declared 64×1×1
workgroup size of both shader entry points before loading them.

`march gpu --full-workgroups` emits the `march_full` entry point with only the
input and output bindings. `Metal.open_with_exact` accepts a guarded shader and
an exact version compiled from the same kernel. It selects `march_full` for
validated whole groups and uses the guarded shader for partial or empty grids.
The guarded shader retains the runtime extent comparison.

```sh
LLC=/opt/homebrew/opt/llvm/bin/llc WGPU_NATIVE_DIR=/tmp/march-wgpu-native \
  MARCH_STDLIB="$PWD/stdlib" MARCH_BIN="$PWD/_build/default/bin/main.exe" \
  examples/gpu_spike/run.sh --verified-launch
```

The run disassembles both shaders, checks the guarded branch and its absence
from the exact shader, and exercises both on Metal. It checks the exact grid
at 1,000,000 elements, a guarded grid at 65, and refusal of either shader with
a 32×1×1 workgroup.

The launch contract covers the active extent with at most 63 extra lanes and
requires both device limits to hold. The lemmas prove the workgroup count for
empty input, full groups, and a partial final group. Metal checks SPIR-V word
counts and reports bounded device limits. Upload checks the cached buffer extent and
readback checks the completed array against it. March verifies the numeric
contracts under `cap verified`.
The native boundary validates shader contents and GPU handles, and March's
linear types enforce single consumption of buffer and completion handles.
