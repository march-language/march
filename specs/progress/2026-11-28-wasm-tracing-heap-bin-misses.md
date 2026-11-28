# Reuse failed free-bin searches in the WASM tracing heap

Small allocations can repeatedly traverse the same free blocks when a bin
contains only blocks below the requested size. Record the smallest failed
request in each bin. A later request at or above that size skips the bin.
Splitting a larger block invalidates the recorded miss if the remainder is
large enough to fit. Collection rebuilds the bins and clears their misses.

This preserves the allocator's existing block choice and memory limit.
The WASM allocator smoke test exercises a miss, reuse of a split remainder
inserted into that bin, and a smaller request that still fits.
