`[P2]` **Every build solves the capabilities of 11,900 functions that did not change**

Found while measuring the interface cutoff
(`specs/plans/audits/2026-12-29-interface-cutoff.md`, "What costs the time that is left").

At the end of a typecheck, `fn_capability_rows_tbl` (`lib/typecheck/typecheck_caps.ml`) works out
which capabilities each function reaches, over the whole program. On forgepm that is 13,493
functions, about 0.60 s of a 3.85 s typecheck on the machine measured. 11,887 of them belong to the
stdlib and the dependencies, and are already in the dependency typecheck layer
(`specs/features/typecheck-layer.md`) with everything they reach.

An experiment solved those 11,887 with only the layer's tables, then solved the project's 1,606
functions on top with the existing on-demand solver (`closure_view`). The second part takes about
45 ms, copying the tables included, and all 13,493 answers equal the full solve's.

**Do:** store the layer's solved answers in the layer and start the end-of-check solve from them.
This helps every build that hits the layer. It needs no per-module caching and no server.

**Watch for:** the experiment compared one program (forgepm at `0ace563`). A reference is resolved
against the set of known function names, so a project function could in principle change what a
dependency's reference resolves to; compare against the full solve in `MARCH_TYPECHECK_LAYERS=verify`.
The time to read the stored answers was not measured.
