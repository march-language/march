# Reduced duplicate work in reflection tests and native library checks

Reflection reports and law coverage can reuse termination certificates from
the refinement walk. Report-only metric probes use the current path facts in
scratch state. The report falls back to its scratch check when a metric changes
the reflection frontier or the probe cannot reproduce the normal walk's facts.
Diagnostic fix verification omits report generation, and the test verdict seed
explicitly requests the full standard-library refinement walk.

For optimized native capability-only file checks, the capability ceiling's
user-function roots feed lazy lowering and pre-monomorphization pruning when
there is no ordinary entry point. Capability attribution also reuses one list
of standard-library source files across its classification passes. On the
recursive `cat` and `rev` library fixture, early pruning reduced the pre-opt
snapshot from 11,548 functions to 122.

In paired local runs with Z3 4.16.0, early rooting reduced CPU time from
273.83 s to 177.96 s for `reflect-report` and from 368.40 s to 272.55 s for
`reflect-unfold`. Six sampled `reflect-lemma` cases went from 36.04 s to
21.48 s. The baseline for those figures already included the report and
verdict-seed changes. Rendered output, NDJSON, and exit statuses matched on all
26 checked-in reflection fixtures. Targeted checks covered capability
violations and the lazy-versus-eager pre-opt snapshot.
