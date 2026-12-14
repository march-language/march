# March GPU compute implementation plan

**Goal.** Run native FP32 vector addition on Apple Silicon through March’s C FFI, then validate an experimental CPU combinator API in `cube_forge`.

Phase 0 is a standalone example with an opt-in hardware test. Phase 1 is a CPU-only stdlib module with no wgpu build or runtime dependency. The exit tests are independent. Later work adds a kernel compiler, device-resident buffers and completion, and GPU-specific authority before exposing hardware execution through the stdlib.

See the [implementation checkpoints](../progress/2026-12-14-gpu-compute-phases-0-1.md) for verified runs and remaining work on `codex/gpu-compute`.

## Decisions and constraints

- Start with `aarch64-apple-darwin` and a hardware Metal adapter. Use the existing FFI and `NativeF32Arr` ABI. Limit compiler edits to stdlib registration and test wiring. Keep existing public stdlib signatures, capability enforcement, and sandbox policies intact.
- Use the current `needs` model. The standalone example declares a local extern namespace and the existing `IO.Foreign` and `IO.Foreign.Blocking` authority. March retired `Cap(IO.*)` value parameters, the authority lattice has no GPU operations, and the macOS sandbox denies IOKit by default. The hardware test runs as a standalone executable under the same conditions as the BLAS example. Dedicated dispatch and readback authority, audit attribution, and sandbox policy belong to Phase 5. [Authority migration](../progress/2026-11-26-ocap-p7b-retire-cap-values.md), [lattice](../../lib/caps/cap_lattice.ml#L15), [sandbox profile](../../forge/lib/cap_sandbox.ml#L199), [BLAS example](../../examples/blas_spike/README.md).
- Phase 1 takes `NativeF32Arr` and exposes four synchronous functions. Defer `i32`, `u32`, and vector elements until there is a caller and a matching CPU/GPU representation. `F32x4` remains available as a CPU implementation detail. `F32x8` is still on the language roadmap. [Native array contract](../../stdlib/native_array.march#L505), [SIMD roadmap](../todos/2026-06-19-p3-language-features.md#L5).
- Call the CPU implementation directly in Phase 1. The fixed vector-add shader has one operation and stays behind the example’s FFI. A future backend selector will need a compiled kernel identity, supported type and operation metadata, and an explicit distinction between unavailable hardware and execution failure.
- Use separate, small changes for the standalone spike, CPU module, and application integration. Record the March and `cube_forge` revisions in the final implementation report. Keep the wgpu archive external. The checked-in test fixture is the shader and its source, with a reproducible generation command.

## File layout

| Location | Responsibility |
| --- | --- |
| `examples/gpu_spike/vector_add.march`, `vector_add.c`, `run.sh`, `README.md` | March test driver, private C shim, opt-in launcher, dependency and run instructions |
| `examples/gpu_spike/fixtures/vector_add.spvasm`, `vector_add.spv` | Vulkan-compatible vector-add shader source and assembled fixture |
| `stdlib/gpu.march`, `lib/modules/stdlib_manifest.ml` | Experimental CPU API and eager stdlib registration after `native_array.march` |
| `test/stdlib/test_gpu.march`, `test/test_stdlib_march.ml`, `test/native/gpu_cpu.march`, `test/native/gpu_cpu.expected`, `test/dune` | Stdlib examples and native/interpreter regression coverage |
| `specs/progress/2026-12-14-gpu-compute-phases-0-1.md` | Verified commands and outcomes from implementation, open design decisions, and benchmark results |

## Phase 0. Standalone Metal vector-add spike

Reuse the compiled FP32 borrowing and allocation boundary in the BLAS example. Expose one private `blocking fn vector_add(a : NativeF32Arr, b : NativeF32Arr, shader : String) : Result(NativeF32Arr, String)` from the demo’s extern block. The length-prefixed string carries the fixture bytes without the `Bytes` ADT wrapper. The C shim owns every wgpu handle within the call. Revisit March `resource` and `consume` when native handles need to outlive a call. [FFI ownership and blocking calls](../../docs/ffi.md#ownership-borrow-vs-consume).

- [ ] Pin `wgpu-native` `v29.0.1.1` and use the headers and library from `wgpu-macos-aarch64-release.zip`. Verify the archive SHA-256 `a5797a37b1adf720bcd5dcffb291edbbd5b7b14be0a3874c28e6393a655a7a3e`. `run.sh` accepts `WGPU_NATIVE_DIR` pointing to the extracted archive and `MARCH_BIN` defaulting to `march`. Build with the existing `--ffi-c` and `--ffi-link` flags, link to the supplied library with an explicit runtime search path, and run from any working directory. [Pinned upstream release assets](https://github.com/gfx-rs/wgpu-native/releases/expanded_assets/v29.0.1.1).
- [ ] Assemble and validate `vector_add.spvasm` for Vulkan 1.1 using `spirv-as --target-env vulkan1.1` and `spirv-val --target-env vulkan1.1`. Record the tool version and exact commands in the README. The tools are only for regenerating the fixture. Use a 64-invocation workgroup, two read-only FP32 storage bindings, one writable FP32 storage binding, and a guard against invocations past the logical length. Load through the pinned release’s validated SPIR-V module path. [Pinned shader-module implementation](https://github.com/gfx-rs/wgpu-native/blob/v29.0.1.1/src/lib.rs#L2280-L2339).
- [ ] Add the March driver first. Test lengths `0`, `1`, `65`, `1_000_000`, and `1_000_003`. For index `i`, use `int_to_float(i % 4096 - 2048)` and `int_to_float(i % 257 - 128)` as inputs. Compare every output element with a CPU result for these exactly representable sums. Require an error for a length mismatch and a malformed SPIR-V fixture. Require a successful repeat after the malformed-shader case. Empty equal-length input returns an empty array without a submission.
- [ ] Implement the shim. Check lengths, byte-size arithmetic, and workgroup and buffer limits before dispatch. Require and report the Metal adapter and distinguish absence from initialization failure. Use a storage output and a separate `COPY_DST | MAP_READ` staging buffer. Submit, wait for mapping on the blocking FFI worker, check the callback status, copy into a fresh March array, and unmap before release. Keep callback state and borrowed data live for their uses, and release every acquired handle on success and partial failure. Surface shader validation and device failures as errors, with a native fatal exit counted as a failed smoke test. Put a 60-second process watchdog in the launcher using macOS system commands, including for waits stuck in native code, and test its nonzero timeout exit with a deliberately sleeping child. [Pinned compute example](https://github.com/gfx-rs/wgpu-native/blob/v29.0.1.1/examples/compute/main.c#L636-L815), [WebGPU mapping rules](https://www.w3.org/TR/webgpu/#buffer-creation).
- [ ] Run `WGPU_NATIVE_DIR=/path/to/wgpu examples/gpu_spike/run.sh --require-metal` on Apple Silicon. Record the adapter, OS, wgpu revision, and output proving both large cases match. In optional mode, an unsupported host or confirmed absence of a hardware Metal adapter produces an explicit skip. A missing or incompatible dependency, failed initialization, timeout, or wrong output fails the run. Routine CI stays independent of the GPU. Only a passing hardware run satisfies the Phase 0 exit test.

## Phase 1. Experimental CPU combinators

These are the intended March signatures. Check the declarations against the compiler when implementing and record the verified signatures in the report.

```march
fn map(input : NativeF32Arr, f : Float -> Float) : NativeF32Arr
fn map2(left : NativeF32Arr, right : NativeF32Arr,
        f : Float -> Float -> Float) : Result(NativeF32Arr, String)
fn reduce(input : NativeF32Arr, initial : Float,
          combine : Float -> Float -> Float) : Float
fn scan(input : NativeF32Arr, initial : Float,
        combine : Float -> Float -> Float) : NativeF32Arr
```

- `map` and `map2` preserve element order and round each stored result to binary32. Use March’s widened `Float` at the callback boundary. For unequal lengths, `map2` returns `Err("length mismatch")` before calling `NativeArray.map2_f32`, which would panic.
- `reduce` is a seeded left fold. `scan` stores each inclusive prefix, starting with `combine(initial, input[0])`. Both keep the running accumulator as `Float`. Scan rounds only values written to its output. Empty reduce returns `initial` and empty scan returns an empty array. These CPU semantics allow non-associative operations. A future tree reduction or scan needs a separately specified associative contract or a lowering that preserves the left fold.
- Start with the existing contiguous `NativeArray.map_f32`, `map2_f32`, and `fold_f32` paths. Fill one fresh output array for scan. Use an optimized native path where it preserves the contract. Avoid converting whole arrays through lists to force `pmap`, whose parallel reduction requires an associative operator and an identity. Evaluate chunking or SIMD changes against the same benchmark only where the operation permits them. [Native array semantics](../../stdlib/native_array.march#L505), [parallel reduction contract](../../stdlib/parallel.march#L94).

### 1A. Land and verify the CPU module

- [ ] Add stdlib tests and a compiled smoke case. Test all four operations on lengths `0`, `1`, `3`, `4`, `5`, and `65`. Use `map2([8, 5], [1, 3], subtract)` → `Ok([7, 2])` to catch swapped arguments. Cover lengths `0/1` and `2/1` for the exact mismatch error. Require `reduce([3, 1, 2], 10, subtract)` → `4` and `scan([3, 1, 2], 10, subtract)` → `[7, 6, 4]`. For `[16777216, 1, -16777216]` with `+` and seed `0`, require reduce `1` and scan `[16777216, 16777216, 1]` to verify that scan stores rounded prefixes while retaining the widened accumulator.
- [ ] Use the existing `Gen`/`Check` library for an independent scalar oracle over deterministic, bounded integer-valued inputs converted to FP32. Compare maps and all scan prefixes, including empty arrays and tails. Reuse the stdlib test pattern in `test/stdlib/test_properties.march`. Compare results after the same output rounding.
- [ ] Implement `Gpu` and register it in the eager manifest. Wire both test paths. Run `dune exec ./bin/main.exe -- test test/stdlib/test_gpu.march`, run the native fixture through the existing golden runner, and run `dune runtest`. The installed stdlib must load `Gpu` without wgpu headers or libraries. Use `march fmt` on changed March files and the repository formatter on changed OCaml files. [Stdlib registration](../../lib/modules/stdlib_manifest.ml#L1), [property test example](../../test/stdlib/test_properties.march).

### 1B. Validate in `cube_forge`

- [ ] Pin a `cube_forge` baseline commit and run a deterministic workload under the newly built March toolchain. Profile before choosing the loop. Look for an independent contiguous FP32 pass that matches `map` or `map2`, with representative data and a meaningful share of the workload. Terrain noise is a profiling lead. Its `height_x4` path mixes scalar coordinate/hash work with SIMD, so port only a compatible batch whose data and callback fit the API. See `lib/cube_forge/noise.march` and `test/terrain_test.march` in the application checkout examined at `34d663c57d3fbbb084b78581108fe55b58096ccd`.
- [ ] Port one measured loop, retain its original reference in the test or benchmark, and compare the full output on the same inputs. Confirm the existing app tests pass and exercise the new path in the real workload. Keep any input packing, conversion, and output placement in the end-to-end measurement.
- [ ] Use the same machine, compiler revision, native flags, worker count, seed, and workload in both runs. Report the exact commands, input sizes, and median and range from at least five timed runs after one warm-up per path. Record kernel-loop and end-to-end timings separately. A slowdown is acceptable. If profiling finds no suitable loop, record the candidate and why it fails the interface fit. The stdlib tests can still complete, with the application exit test pending.

## Later phases and their entry criteria

| Phase | Decision and exit evidence |
| --- | --- |
| 2. Kernel subset | Specify the kernel callable form, legal types, scalar captures or explicit uniforms, purity, and the check for allocation/refcount actions. Validate source locations for rejected kernels. Keep Phase 1’s ordinary callbacks available for the CPU path. |
| 3. Shader compilation | Prove a tiny LLVM-generated Vulkan compute shader on the pinned validated SPIR-V path before fixing the LLVM version, target triple, and kernel ABI. Validate the module, verify Metal execution, and agree on FP32 intermediate rounding, subnormals and fast-math, plus cache keys for the specialization, ABI, and compiler version. The hand-assembled fixture gives the runtime a known input while diagnosing compiler outputs. [LLVM SPIR-V target guide](https://llvm.org/docs/SPIRVUsage.html). |
| 4. Buffers and completion | Design opaque linear device buffers and a single-consumption completion handle. Specify which inputs are borrowed or returned, which output is returned on completion, and who owns resources after timeout, cancellation, and device loss. Start with an owning actor that exchanges host arrays and commands. March’s native arrays are sendable copy-on-write values. Test the chosen device-handle representation through the compiler before claiming actor confinement, and use a dedicated completion handle because `Task.await` and `Task.poll` can replay a result. Demonstrate two outstanding submissions with distinct buffers while the host continues, then recover each output exactly once. Account for staging and check for extra host copies. [Native array sendability](../progress/2026-10-06-native-arrays-sendable.md), [Task completion semantics](../../stdlib/task.march#L123). |
| 5. GPU authority | Decide how checked dispatch and readback operations fit the current `needs` lattice and how a sandboxed process gets the minimal device permissions. Gate production GPU selection and exercise refusal, audit and package attribution, and sandbox allow/deny behavior. |
| 6. Refinements | Add proofs of index and launch bounds against actual device limits, retain checks where the proof is absent, and inspect the generated shader to verify which checks were eliminated. |

## Implementation report

Record which exit tests passed, skipped, failed, or remain pending. Include the actual March signatures, test and benchmark commands, adapter information, shader tool version, application baseline and migrated revisions, output parity, and timings. Document any choices that change the proposed contract or constrain later ownership, numerical, or authority decisions.
