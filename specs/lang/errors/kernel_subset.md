---
layout: docs
title: "kernel_subset"
permalink: /docs/errors/kernel_subset/
---

# `kernel_subset`

The experimental `@[kernel]` attribute checks a straight-line scalar function.
Write one or two named `Float` arguments and an explicit `Float` return type.
Use local scalar bindings, nonnegative literals, addition, subtraction, and
multiplication. Write `0.0 -. x` to negate a value. The checker rejects calls,
references to values outside the function, allocations, closures, and authority
requirements.

```march
mod Example do
  @[kernel]
  fn affine(x : Float, scale : Float) : Float do
    let scaled = x *. scale
    scaled +. 0.5
  end
end
```

Pass a value as a kernel argument when the body needs it. An unannotated
function can still use the full language. `march gpu` compiles the annotated
function to SPIR-V with FP32 arithmetic. An ordinary CPU call still uses
March's binary64 `Float` arithmetic.
