`[P4]` **A dependency typecheck layer stores the stdlib's environment and type map again**

`specs/features/typecheck-layer.md`. A layer is one `Marshal` value of the whole environment
after the dependencies, so it repeats everything the stdlib seed holds: 18 MB for a two-module
dependency, 24 MB for forgepm's. Reading it is 0.2 s of the 0.35 s a hit costs.

A layer could hold only what the dependencies added: the new and changed bindings of each
environment map, the type-map entries at dependency spans, and the side tables. The stdlib seed
would then have to be loaded on a hit too (0.4 s today), unless the seed's own file is changed to
load faster (it stores the environment and the type map as two values, so every type is written
twice). Measure both before choosing.

Related: the store is trimmed by size only (`MARCH_TYPECHECK_LAYER_MAX_MB`, default 1024); a
project whose key changes often (below) keeps about 40 layers.
