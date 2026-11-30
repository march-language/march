# Pointer-free allocations in the WASM tracing heap

The WASM tracing heap can keep unrelated objects alive when a scalar in a
numeric buffer happens to equal an allocation address. An embedder can use
`march_wasm_heap_alloc_atomic` for a block whose payload contains no references.
Host roots and ordinary traced objects can keep the block alive. Marking an
atomic block skips its payload, and sweep reclaims it when it is unreachable.

The allocator smoke test roots an atomic block through an ordinary object.
A numeric word matches another object's address, and that object is reclaimed
while the atomic block and an ordinary child survive.
