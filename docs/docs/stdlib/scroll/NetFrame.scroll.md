# NetFrame

NetFrame: length-prefixed framing for the distributed net-kernel transport.

A frame is a 4-byte big-endian length header followed by exactly that many
payload bytes. Bytes are represented as List(Int) (each 0..255), matching
Msgpack.encode's output, so a framed MessagePack value is
NetFrame.encode(Msgpack.encode(value)).

decode pulls one complete frame off the front of a (possibly partial) buffer,
returning the payload and the unconsumed remainder; None means "need more
bytes" (the header or body has not fully arrived yet).

Decode a complete frame and retain the bytes of a partial next header.

```march native
mod ExampleNetFrame do
  needs IO.Console

  fn main() do
    let frame = NetFrame.encode([7, 8])
    match NetFrame.decode(List.append(frame, [0, 0])) do
      Some((payload, remaining)) ->
        println(int_to_string(List.length(payload)))
        println(int_to_string(List.length(remaining)))
      None -> panic("expected one complete frame")
    end
  end
end
```

```output
2
2
```

## fn encode(payload : List(Int)) : List(Int)

Prepend a 4-byte big-endian length header to [payload] (bytes 0..255).
The length must be below 2^32; it is not checked.


```output
[0, 0, 0, 3, 1, 2, 3]
```

```march
mod ExampleFrameEncode do
  needs IO.Console

  fn main() do
    println(to_string(NetFrame.encode([1, 2, 3])))
  end
end
```

## fn body_length(buf : List(Int)) : Int

The body length the first four bytes of [buf] announce (big-endian), or 0
when [buf] has fewer than four bytes (the caller checks there are four).


```output
258
0
```

```march
mod ExampleFrameLength do
  needs IO.Console

  fn main() do
    println(int_to_string(NetFrame.body_length([0, 0, 1, 2, 99])))
    println(int_to_string(NetFrame.body_length([0, 0, 1])))
  end
end
```

## fn decode(buf : List(Int)) : Option((List(Int), List(Int)))

Pull one complete frame off the front of [buf]: `Some((payload, rest))`
when a full header and body have arrived, `rest` the bytes after the
frame; None when more bytes are needed (fewer than four, or a body still
short). Linear in the buffer length.


```output
true
true
true
```

```march
mod ExampleFrameDecode do
  needs IO.Console

  fn main() do
    println(to_string(NetFrame.decode([0, 0, 0, 2, 7, 8, 9]) == Some(([7, 8], [9]))))
    println(to_string(Option.is_none(NetFrame.decode([0, 0, 0, 2, 7]))))
    println(to_string(NetFrame.decode([0, 0, 0, 0]) == Some(([], []))))
  end
end
```

