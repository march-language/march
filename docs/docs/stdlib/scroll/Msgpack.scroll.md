# Msgpack

Msgpack module: MessagePack binary serialization.

Encodes and decodes the MessagePack format (https://msgpack.org/).
Compact binary alternative to JSON; supported by most languages.

Types:
  Value = Null
        | Bool(Bool)
        | Int(Int)         -- 63-bit signed; see plan for range details
        | Str(String)      -- UTF-8 bytes
        | Bin(List(Int))   -- raw bytes (values 0-255)
        | Array(List(Value))
        | Map(List((Value, Value)))

Functions:
  encode(Value)                  -> List(Int)
  decode(List(Int))              -> Result(Value, String)
  decode_all(List(Int))          -> Result(List(Value), String)
  null/bool/int/str/bin/array/map -- convenience constructors

Note: Float is not supported in v1 (requires float_bits builtin).
Note: encode returns List(Int); wrap with Bytes.from_list if needed.

Format byte constants (decimal):
  192 = nil        194 = false    195 = true
  196..198 = bin8/16/32          202..203 = float32/64 (unsupported)
  204..207 = uint8/16/32/64      208..211 = int8/16/32/64
  217..219 = str8/16/32          220..221 = array16/32
  222..223 = map16/32
  128..143 = fixmap              144..159 = fixarray
  160..191 = fixstr              0..127 = pos fixint
  224..255 = neg fixint

Encode two values, then decode them from a single buffer.

```march native
mod ExampleMsgpack do
  needs IO.Console

  fn main() do
    let first = Msgpack.encode(Msgpack.int(42))
    let second = Msgpack.encode(Msgpack.str("hi"))
    match Msgpack.decode_all(List.append(first, second)) do
      Ok([Msgpack.Int(n), Msgpack.Str(message)]) ->
        println(int_to_string(n))
        println(message)
      _ -> panic("expected an integer followed by a string")
    end
  end
end
```

```output
42
hi
```

## fn encode(v : Value) : List(Int)

Encode a `Value` to a list of bytes (0-255) in MessagePack format.
Always picks the smallest encoding: integers use fixint, then the
narrowest int8/16/32 (negative) or uint8/16/32/64 (non-negative) form;
strings (UTF-8 byte length), binaries, arrays and maps use the fix/8/16/32
header for their length. Map pairs are written in list order. Each `Bin`
element is written as its low 8 bits (`300` as `44`, `-1` as `255`).

    Msgpack.encode(Msgpack.null())        -- [192]
    Msgpack.encode(Msgpack.bool(true))    -- [195]
    Msgpack.encode(Msgpack.int(42))       -- [42]
    Msgpack.encode(Msgpack.int(-1))       -- [255]
    Msgpack.encode(Msgpack.int(300))      -- [205, 1, 44]


```output
[162, 104, 105]
[162, 195, 169]
```

```march
mod ExampleMsgpackStrings do
  needs IO.Console

  fn main() do
    println(to_string(Msgpack.encode(Msgpack.str("hi"))))
    println(to_string(Msgpack.encode(Msgpack.str("é"))))
  end
end
```

## fn decode(bs : List(Int)) : Result(Value, String)

Decode a MessagePack byte list to a `Value`.
Returns `Err` if the input is empty, truncated, has trailing bytes,
contains an unsupported format byte (float, ext), or contains an integer
outside March's 63-bit `Int` range. Every input produced by `encode`
round-trips.


```output
true
true
true
true
```

```march
mod ExampleMsgpackDecode do
  needs IO.Console

  fn main() do
    println(to_string(Msgpack.decode([205, 1, 44]) == Ok(Msgpack.int(300))))
    println(to_string(Msgpack.decode([42, 1]) == Err("trailing bytes after value")))
    println(to_string(Msgpack.decode([]) == Err("unexpected end of input")))
    println(to_string(Msgpack.decode([202, 0, 0, 0, 0]) == Err("float32 is not supported")))
  end
end
```

## fn decode_all(bs : List(Int)) : Result(List(Value), String)

Decode zero or more concatenated MessagePack values from `bs`.
Returns `Ok([])` on empty input, or the first error (a truncated final
value is an error, not a partial result). Useful for framing protocols.


```output
true
true
```

```march
mod ExampleMsgpackStream do
  needs IO.Console

  fn main() do
    let values = [Msgpack.bool(true), Msgpack.int(42), Msgpack.bool(false)]
    println(to_string(Msgpack.decode_all([195, 42, 194]) == Ok(values)))
    println(to_string(Result.is_err(Msgpack.decode_all([42, 205, 1]))))
  end
end
```

