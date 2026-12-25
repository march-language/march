# Msgpack.encode overflows the stack on a large Array or Map in a compiled program

Logged 2026-12-25. Not new: the build before the Msgpack lemmas does the same.

`Msgpack.encode(Msgpack.array(xs))` with 65,535 elements stops a program compiled with
`--compile --opt 2` with `fatal SIGSEGV ... fault in its stack guard page (overflow)`. The
interpreter encodes it. `encode_vals` and `encode_pairs` are not tail-recursive
(`list_append(encode_val(h), encode_vals(t))`), so they use one stack frame per element.
A Bin or Str of 70,000 bytes is fine (`bytes_of` is a constructor-tail call).

```march
mod So do
  needs IO.Console
  pfn rep(n, x, acc) do if n <= 0 do acc else rep(n - 1, x, Cons(x, acc)) end end
  fn main() do
    let e = Msgpack.encode(Msgpack.array(rep(65535, Msgpack.int(7), Nil)))
    println(int_to_string(List.length(e)))
  end
end
```

Fix: an accumulator (encode the elements in reverse onto the output), keeping the bytes equal.
