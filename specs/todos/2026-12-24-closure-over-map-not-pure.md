# A closure that captures a `Map` cannot be passed as a pure function

Found while writing `forge/march/graph.march`.

```march
mod G do
  fn deps_of(m : Map(String, List(String))) : String -> List(String) do
    fn name ->
      match Map.get(m, name, fn a -> fn b -> a < b) do
        Some(ds) -> ds
        None -> Nil
      end
  end
end
```

`march --check` rejects it with `capture_exceeds_signature`: "the value it
returns reaches `IO`. Part of what it reaches is not tracked, so it is treated
as any authority." The module has no `needs`, and nothing in the closure does
I/O. The same closure over a `List((String, List(String)))` is accepted.

So the untracked part is the `Map` value, or the `cmp : k -> k -> Bool needs c`
parameter of `Map.get`. Which one is not yet known.

## Why it matters

Pure code that takes a lookup function (`deps_of : String -> List(String)`)
cannot be given one backed by a `Map`. `ForgeGraph` uses a list of pairs
because of it.

## To do

- Find which part is untracked (the abstract `Map` type, its refinement, or
  the capability variable on `cmp`).
- Either track it, or make the message name the value that is not tracked.
- Then move `ForgeGraph` back to a `Map`.
