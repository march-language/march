---
layout: docs
title: GPU Compute
nav_order: 11.8
permalink: /docs/gpu/
description: Compile a March kernel to SPIR-V, try it on Apple Silicon with Metal, and compare its output with the Gpu CPU reference operations.
---

# GPU Compute

March has experimental support for compiling pointwise FP32 kernels to SPIR-V. From a source checkout, you can run a kernel on Apple Silicon with the Metal example. The standard library's `Gpu` module provides CPU reference operations over packed FP32 arrays.

## Compile a kernel

Mark a function with `@[kernel]`. A kernel takes one or two named `Float` arguments and returns `Float`. Each invocation computes one output element from the corresponding input elements.

```march
mod Kernel do
  @[kernel]
  fn mix(a : Float, b : Float) : Float do
    let scaled = a *. 0.5
    let mixed = scaled -. b
    mixed +. 2.0
  end
end
```

The supported body uses local scalar bindings, nonnegative float literals, addition, subtraction, and multiplication. See [`kernel_subset`]({{ site.baseurl }}/docs/errors/kernel_subset/) for the restrictions and examples.

From the checkout root, build March, then compile the example above and validate the shader:

```sh
dune build bin/main.exe
_build/default/bin/main.exe gpu examples/gpu_spike/kernel.march -o kernel.spv
spirv-val --target-env vulkan1.2 kernel.spv
```

SPIR-V emission needs an LLVM `llc` with the SPIR-V backend and SPIRV-Tools on `PATH`. Set `LLC` to select a specific `llc` binary. To inspect the generated LLVM IR without the shader tools or a GPU, run:

```sh
_build/default/bin/main.exe gpu --emit-llvm examples/gpu_spike/kernel.march -o kernel.ll
```

## Run the Metal example

Use Apple Silicon macOS with the `wgpu-native` release specified in the [Metal example README](https://github.com/march-language/march/blob/main/examples/gpu_spike/README.md). Set `WGPU_NATIVE_DIR` to the unpacked release and run from the checkout root:

```sh
WGPU_NATIVE_DIR=/path/to/wgpu-native MARCH_BIN="$PWD/_build/default/bin/main.exe" \
  examples/gpu_spike/run.sh --march-kernel
```

The example dispatches the same shader for 1, 65, and 1,000,003 elements and compares every result with an ordinary CPU call to the kernel function. Shader arithmetic uses binary32 and ordinary March `Float` arithmetic uses binary64. The example uses values that are exactly representable in both formats. General inputs can produce different results.

The example also demonstrates asynchronous submission with linear device buffers and completion handles. Opening a device, uploading, submitting, and awaiting require `IO.Gpu.Dispatch`. Reading a device buffer back into a host array requires `IO.Gpu.Readback`. Granting `IO.Gpu` covers both. The device API is part of the experimental Metal example.

## Use the CPU reference operations

The `Gpu` combinators run on the CPU and require no GPU capabilities. They take `NativeF32Arr` values, which you can create with `NativeArray.from_list_f32`.

| Operation | Result |
| --- | --- |
| `Gpu.map(input, f)` | Apply `f` to each element and store the results as FP32. |
| `Gpu.map2(left, right, f)` | Apply `f` to corresponding elements. Returns `Err("length mismatch")` if the arrays have different lengths. |
| `Gpu.reduce(input, initial, combine)` | Fold left with a `Float` accumulator, starting at `initial`. |
| `Gpu.scan(input, initial, combine)` | Return the inclusive prefixes of a left fold as FP32, with a `Float` running accumulator. |
