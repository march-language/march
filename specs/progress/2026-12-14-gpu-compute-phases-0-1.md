# March GPU compute checkpoints

Work is on `codex/gpu-compute`, based on March `b4ffc8380`. The [implementation plan](../plans/2026-12-14-gpu-compute-phases-0-1.md) covers the phase boundaries and exit criteria.

| Checkpoint | Evidence | Remaining work |
| --- | --- | --- |
| Metal spike, Phase 0 | The standalone smoke test passed on an Apple M3 Max running macOS 26.6.1 with wgpu-native `v29.0.1.1`. Every output matched for lengths 0, 1, 65, 1,000,000, and 1,000,003. Length mismatch, malformed shaders, recovery, and the watchdog were exercised. | None for the hardware spike. |
| CPU API, Phase 1A | The FP32 stdlib tests and compiled golden fixture passed. The API uses `NativeF32Arr`, a checked length error for `map2`, and a widened accumulator for ordered `reduce` and inclusive `scan`. | Full application A/B is a separate exit test. |
| Application, Phase 1B | The pinned `cube_forge` baseline built and ran headlessly. The unchanged application failed on the branch compiler before any GPU migration, reporting 203 errors. | A current-toolchain `cube_forge` revision is needed for the migration and timing comparison. |
| Kernel checker, Phase 2 | Seven tests exercise accepted Float arithmetic and source-local rejections for heap values, closures, captures, non-Float signatures, and calls. The checker starts with unary and binary straight-line scalar functions. | Additional types, captures or uniforms, and post-lowering verification belong with the kernel ABI and code generation. |
| March-to-SPIR-V, Phase 3 | `march gpu` compiled `Kernel.mix` from March source to validated SPIR-V. The Metal run used the same shader at 1, 65, and 1,000,003 elements and matched the CPU call to `Kernel.mix` at every element. | Production dispatch and numerical parity for general inputs. |
| Buffers and completion, Phase 4 | The Metal demo queued two independent FP32 submissions before either wait, awaited in reverse order, and matched all 65 and 1,000,003 results to the CPU. March checks linear use of both device buffers and completion handles. The owning actor exchanges host arrays and commands. | Per-flight deadlines and recovery from fatal wgpu-native failures are outside the demo API. |
| GPU authority, Phase 5 | March checks dispatch and readback separately. Binary inspection attributes the checks to the owning Metal module, and dependency audit detects added GPU permissions. The Apple Silicon sandbox test allows Metal with the GPU grant and blocks it without one. | Linux Vulkan execution and device-path enforcement in the embedded Linux sandbox are outside the Metal slice. |
| Refinements, Phase 6 | A `cap verified` launch planner proves the exact-grid index bound against the element count and the 32-bit shader index. The native backend checks actual device limits and shader workgroup size. Validated SPIR-V retains the branch for partial groups and omits it for exact grids. | The proof covers the fixed one-dimensional FP32 ABI and 64-invocation workgroups. |

The first `dune runtest` run found a separate interpreter harness load list. Commit `bb610ca80` registered `gpu.march` there, and the GPU interpreter cases passed on rerun. The typed CLI tests and the compiled golden test already passed through the normal stdlib manifest.

## Commands and implementation decisions

```sh
WGPU_NATIVE_DIR=/path/to/wgpu examples/gpu_spike/run.sh --require-metal
examples/gpu_spike/run.sh --check-watchdog
spirv-val --target-env vulkan1.1 examples/gpu_spike/fixtures/vector_add.spv
dune exec ./bin/main.exe -- test test/stdlib/test_gpu.march
dune build test/gpu_cpu.out
diff -u test/native/gpu_cpu.expected _build/default/test/gpu_cpu.out
dune exec ./test/test_gpu_kernel.exe -- -e
LLC=/opt/homebrew/opt/llvm/bin/llc WGPU_NATIVE_DIR=/path/to/wgpu examples/gpu_spike/run.sh --llvm-probe
LLC=/opt/homebrew/opt/llvm/bin/llc WGPU_NATIVE_DIR=/path/to/wgpu examples/gpu_spike/run.sh --march-kernel
LLC=/opt/homebrew/opt/llvm/bin/llc WGPU_NATIVE_DIR=/path/to/wgpu examples/gpu_spike/run.sh --async-buffers
```

- The March smoke fixture passes a length-prefixed `String` to the private C call. The compiled `Bytes` value is an ADT wrapping a string, while the FFI helper expects the underlying string layout. `File.read` and `march_str_borrow` preserve the file’s byte length and embedded NULs. The C shim retains ownership through readback and frees its handles before the call returns.
- The CPU API reuses packed native array operations. Both fold operations preserve the exact left-to-right evaluation order. A parallel tree operation would require a separate associativity contract.
- LLVM 22.1.8 emits SPIR-V 1.4 for `spirv-unknown-vulkan-compute`. The result is validated for Vulkan 1.2 before and after normalization for the pinned wgpu reader. The normalizer drops optional `Aligned 4` operands on scalar loads and stores and marks the read-only bindings `NonWritable`. Distinct resource names preserve the bindings. [LLVM SPIR-V target guide](https://llvm.org/docs/SPIRVUsage.html).
- The frontend and shader emitter share a restricted scalar representation. The shader's fourth binding holds the element count. GPU arithmetic uses binary32 while ordinary CPU calls use binary64. `Kernel.mix` uses exactly representable test data and operations so both modes produce identical output.
- Phase 4 uses local `Metal.Buffer` and `Metal.Flight` types and a reusable pipeline on one device. Submission consumes both input buffers and completion transfers the output once. The separate readback uses one staging buffer and one copy into a new host array. [Ownership, verification, and deadlines](../../examples/gpu_spike/README.md#linear-buffers-and-async-completion).

## `cube_forge` baseline

The application checkout was copied from `34d663c57d3fbbb084b78581108fe55b58096ccd` into a temporary directory. Its pinned compiler `watch-7eb8d76a` built the baseline with `forge build --release`. Running Forge with the branch compiler at the same pin surfaced existing incompatibilities, including operations that now return a capability `Result` and the retired `main(cap : Cap(IO))` signature.

```sh
CF_HEADLESS=1 CF_SEED=19 CF_AGE=50 CF_WORKERS=4 MARCH_NUM_SCHEDULERS=4 \
  ./.march/build/release/cube_forge
```

On the pinned build, one headless run reported 459 ms for scalar terrain, 1,168 ms for its F32x4 terrain stage, and 225 ms for greedy meshing over a 12×12 chunk world. A four-second sample identified `Noise.value2`, voxel hashing, and indexed voxel accesses among the hot paths. `Myc.scale_go` is a pointwise FP32 fit, but its `bonuses` wrapper is reached only by terrain diagnostics in this revision and did not appear in the headless sample. The migrated application and before-and-after timings remain pending.
