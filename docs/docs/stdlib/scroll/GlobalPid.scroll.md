# GlobalPid

GlobalPid: a serializable, cluster-wide process handle (P1 L4 prerequisite).

Location-transparent `send`/`cast`/`call` need a process identity that
survives the wire. A global Pid is {NodeId, local_pid, creation}: the owning
node, the node-local scheduler pid (the runtime's integer PID), and a creation
counter that distinguishes a *restarted* node's reused local pids from the
originals (so a stale Pid from before a restart is detectably stale). It
round-trips through MessagePack to ride inside a NetFrame.

Round-trip a process identifier through its wire representation.

```march native
mod ExampleGlobalPid do
  needs IO.Console

  fn main() do
    let pid = GlobalPid.make("worker", 7, 2)
    match GlobalPid.decode(GlobalPid.encode(pid)) do
      Ok(decoded) -> println(to_string(GlobalPid.eq(pid, decoded)))
      Err(message) -> panic(message)
    end
  end
end
```

```output
true
```

## fn encode(p : Pid) : List(Int) do Msgpack.encode(to_value(p)) end

The pid's MessagePack wire bytes (`Msgpack.encode(to_value(p))`).

## Examples


```output
true
```

```march
mod ExamplePidEncode do
  needs IO.Console

  fn main() do
    let pid = GlobalPid.make("n1", 7, 1)
    println(to_string(GlobalPid.decode(GlobalPid.encode(pid)) == Ok(pid)))
  end
end
```

## fn decode(bytes : List(Int)) : Result(Pid, String)

Decode bytes produced by `encode`. Invalid MessagePack returns the decoder's
error. A valid MessagePack value of the wrong shape returns a malformed-pid
error.

## Examples


```output
true
```

```march
mod ExamplePidDecode do
  needs IO.Console

  fn main() do
    let bytes = Msgpack.encode(Msgpack.int(7))
    println(to_string(Result.is_err(GlobalPid.decode(bytes))))
  end
end
```

