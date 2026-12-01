# Freeing a >1 GiB object on Linux reaches mimalloc, not libc free

**Symptom.** A compiled program on Linux aborted with glibc's
`free(): invalid pointer` (exit 134) when it freed a March object larger than
1 GiB. Found through augur's Model verification workflow: Qwen3-0.6B generation
crashed on `ubuntu-24.04-arm` while every model passed on macOS. Same crash with
the v0.8.0 release and with v0.8.0 built from source.

**Cause.** `free()` in the runtime and in FFI shims is `march_free_any`
(`runtime/march_alloc.h`), which routes by provenance: arena bounds first, then
`mi_is_in_heap_region`. That function checks mimalloc's arenas, then its segment
map. An object over 1 GiB gets its own segment straight from the OS, and
`_mi_os_get_aligned_hint` gives no address hint above 1 GiB, so the kernel
places it near the top of the user address space: about 128 TiB on x86-64
Linux, about 256 TiB on arm64 Linux. The vendored mimalloc v2.2.4 segment map
stops at 48 TiB (`MI_SEGMENT_MAP_MAX_ADDRESS`), so the segment was never entered,
`mi_is_in_heap_region` returned false, and the block went to libc `free`.
macOS places such mappings far below 48 TiB, so it never failed there.

March PR #1308 (2026-11-21, free's provenance test caches every arena) is a
speed-up of the same test and did not change this.

**Fix.** `runtime/third_party/mimalloc/src/segment-map.c`: the 64-bit limit is
256 TiB, the whole 48-bit user address space. Map parts are allocated on demand,
so the cost is a static table of about 130 pointers. Recorded as a local
modification in `runtime/third_party/mimalloc/UPSTREAM.md`.

**Verified.** In an arm64 `ubuntu:24.04` container on Apple Silicon (Docker,
native speed): a program that frees a 1.1 GiB `NativeF32Arr` aborts on the
v0.8.0 release and exits 0 with the patched `segment-map.c`; augur's
`examples/generate.march --qwen3` aborts on v0.8.0 and generates
"Two plus two is **four**." with the patch.

**Test.** `run_codegen` `string_allocator` "a >1 GiB object frees through
mimalloc, not libc" (`Slow`): the same program, required to print `freed both`.
It can fail only on Linux, which places the block high.
