(** The march driver's command-line flag cells.

    Hoisted verbatim out of [bin/main.ml] (Target A, task A2 of
    [specs/plans/2026-08-27-remaining-decomposition-targets.md]).  They sat
    below the helper bands and above [compile], so any extraction out of
    [compile] into a sibling [bin/] module would otherwise have had to thread
    them through as parameters.  Every initialiser is a literal or a library
    constant -- none references a [main.ml] local -- so they hoist with no
    reordering, and [main.ml] reaches them through [open Flags] unchanged.

    [caps_env] is NOT here: it is not a flag, and it is defined after
    [compile] on purpose. *)

let dump_tir       = ref false
(* --dump-role-authority: the per-role effective-authority report; a
   typecheck-only mode like --check (bin/main.ml sets do_check from it). *)
let dump_role_authority = ref false
(* --dump-captures: every function value's inferred capture set (ocap phase
   8a); a typecheck-only mode like --check. *)
let dump_captures = ref false
let dump_phases    = ref false
let do_timings     = ref false
let emit_llvm      = ref false
(* `march --shell <socket> app.march`: a remote shell on the node serving
   that `<reload socket>.shell` (bin/shell_cmd.ml). *)
let shell_socket   : string option ref = ref None
let shell_timeout_ms = ref 10_000
let shell_inputs   : string option ref = ref None
(* --shell-force: run a read-only input that reaches declarations differing
   from the node's build (observe plan R5.4; Shell_ident.not_read_only). *)
let shell_force = ref false
(* --dump-impl-hashes: write <basename>.hashes beside the .ll, one line per
   post-TIR definition `symbol<TAB>impl_hash<TAB>sig_hash<TAB>logic_hash`
   (`-` for a function that is not reflected), sorted by symbol.
   Read-only view of the CAS hashing (Pipeline.hash_module); consumed by
   scripts/determinism-oracle.sh. *)
let dump_impl_hashes = ref false
let do_compile     = ref false
(* --jit: run a whole program through the in-process ORC JIT (the REPL's
   backend) instead of the tree-walking interpreter.  Experimental; see the
   [jit_run] guard in [compile] for what falls back to the interpreter. *)
let jit_mode       = ref false
(* FFI Phase 5: extra C sources / linker flags from forge.toml [[ffi]] blocks,
   compiled + linked into the native binary alongside the runtime. *)
let ffi_c_files    : string list ref = ref []      (* C source paths, in declaration order (reversed) *)
let ffi_inputs     : string list ref = ref []      (* additional files that affect the compiled shim *)
let ffi_link_flags : string list ref = ref []      (* extra linker flags, e.g. "-lz" *)

let do_check       = ref false   (* --check: typecheck only, no codegen or eval *)
let topology_file  : string option ref = ref None
(* --topology <json>: a forge topology digest (.forge/topology.json, schema
   version 1). The compiler validates the digest's version and names (step 7),
   checks each binding against its expected shape and each pool's written caps
   (step 3), generates `main` when the entry module has none
   (lib/desugar/desugar_topology.ml), and derives each pool's caps and
   initiated roles, which --emit-core-ast reports as a `topology` object. *)
let topology_pools : string list option ref = ref None
(* --topology-pools a,b: the pools this build contains (an isolated pool's own
   build, or the shared build without the isolated ones). Default: every pool. *)
let protocol_baselines : string list ref = ref []
(* --protocol-baseline <file> (repeatable): a protocol's previous version, as
   `--emit-protocols` wrote it (.forge/protocols/<P>.json). `<P>_Msg.compat()`
   is computed against it (plan II.5, build step 9). *)
let emit_protocols_dir : string option ref = ref None
(* --emit-protocols <dir>: after a clean typecheck, write <dir>/<P>.json for
   every `@[endpoints]` protocol: this build's version, and the previous one
   when the protocol changed. forge passes .forge/protocols on every build. *)
let protocol_baseline_tag : string option ref = ref None
(* A --hot-reload native build's shell identity (lib/jit/shell_ident.ml): its
   declaration table, computed after desugaring and embedded at emit as
   `__march_shell_ident`.  Its digest is part of the CAS key, since a comment
   edit changes the table without changing the TIR. *)
let shell_ident_decls : (string, string) Hashtbl.t option ref = ref None
let shell_ident_tag : string option ref = ref None
(* A digest of the --protocol-baseline files, for the CAS key: the baseline
   changes the generated `compat()`, so it changes the binary. *)
let topology_isolate_foreign = ref false
(* The program has no roots (it declares nothing, or only tests in a build without
   --test), so codegen keeps the whole stdlib.  What the emitted code then calls
   says nothing of what the program uses. *)
let keeps_whole_stdlib = ref false
(* --topology-isolate-foreign: reject an IO.Foreign role or hook in a pool
   that is not `isolate = true` (the opt-in check of plan section 4). *)

let cap_sandbox    = ref false   (* --cap-sandbox: embed a self-imposed capability sandbox profile *)
(* --static: a self-contained executable (static-output design, Stages 4 and 6:
   specs/2026-09-23-static-compile-output-design.md).  Linux: musl only, a
   fully static ELF.  macOS: no load command outside /usr/lib and /System.
   See Static_link. *)
let static_build   = ref false
(* `needs` is a hard ceiling, checked against attributed use.  ON by default
   since 2026-08-08; `--no-cap-strict` opts out.

   It was opt-in from the day it shipped because its false-positive rate made
   it unusable as a default: capabilities reached through a trampoline-lowered
   builtin could not be attributed at all (fixed 2026-08-07,
   specs/progress/2026-08-07-cap-attrib-table-agreement.md), and a module with
   no entry point was charged for the whole prepended stdlib (fixed with it —
   see [Dce.prune_unreachable]'s [extra_root]).  With both closed, the check
   is the only one that sees a stdlib-MEDIATED capability use; leaving it
   opt-in meant the default build enforced nothing on that route. *)
let cap_strict     = ref true
(* `--library`: the listed files are a library package's (forge passes it for
   `type = "lib"`); turns on the library-only lint [capture_bare_callback]. *)
let library        = ref false
(* `--stdlib-source`: the entry file(s) ARE standard-library sources, checked
   under a spelling that is not under the resolved stdlib root (the CI
   ratchet's `march --check --stdlib-source stdlib/list.march` from the repo
   root, while the compiler loads its staged `_build/default/stdlib` copy).
   Exempts them from the stdlib-only builtin gate and puts their diagnostics
   at stdlib severity. Never inferred from a file's name: a user's own
   `json.march` used to get this for free. *)
let stdlib_source  = ref false
let check_json     = ref false   (* --check-json: emit diagnostics as NDJSON to stdout *)
(* --fix-verify-source PATH (internal): read the entry's text from PATH while
   keeping its file name, for the child run that re-checks a fix
   (bin/fix_verify.ml). *)
let fix_verify_source : string option ref = ref None
(* `--check-json F1 F2 ...`: every input file, the entry (F1) first.  One run
   checks the program F1 loads and prints the diagnostics of all of them,
   each file's fixes verified against that file ([Fix_verify.verify_files]),
   so `forge fix` asks once per project instead of once per file.  Empty for
   an ordinary single-file run. *)
let check_json_files : string list ref = ref []
let topology_derived = ref false  (* --topology-derived <file>: with --topology, print what each pool's code reaches, and stop *)
let emit_core_ast_file : string option ref = ref None  (* --emit-core-ast <file>: dump desugared core AST + verdict + diagnostics as JSON to stdout *)
let measure_axioms = ref true    (* --no-measure-axioms: reflect @[measure]s symbolically *)
let refine_report  = ref false   (* --refine-report: print obligation-ledger proved/violated/skipped counts *)
let validate_projections = ref false   (* --validate-projections: M6, both projectors against Session.Theory.project (bin/session_validate.ml) *)
let guarantees     = ref false   (* --guarantees: per actor and protocol, what this build established (bin/guarantees.ml) *)
(* --termination-report: one line per recursive unit with its termination
   class (Refine_term, specs/2026-10-26-termination-checking-design.md).
   Report-only: nothing else reads the analysis. *)
let termination_report = ref false
(* --refine-report-sites: one line per SKIPPED obligation — file:line:col, the
   reason slug, the callee and predicate, and the reason's detail sentence.
   [refine_report]'s per-reason counts answer "how many", which is the wrong
   question when deciding what to build next: a bucket of 42 says nothing
   about whether those 42 share a cause.  Attributing them needs the sites,
   and reading them out of the hint text is not a substitute — the hints are
   throttled per module, so most skips never print one. *)
let refine_report_sites = ref false
(* --refine-report-sites=all: one line per obligation of ANY verdict (proved,
   skip, violated, trusted), the listing `scripts/refine-oracle.sh monotone`
   compares (reflection design §6.1).  The bare flag's output is unchanged. *)
let refine_report_sites_all = ref false
let proof_diagnostics = ref false
let proof_diagnostics_json = ref false
let recheck_proof : string option ref = ref None
let proof_trust_probe = ref false
let dep_grants_flag : string option ref = ref None
(* --reflect-report: one row per user function, reflected or the first R-rule
   blocking it (lib/refinecheck/refine_reflect.ml, reflection design §2.4).
   Report-only: nothing else reads the analysis. *)
let reflect_report = ref false
(* --reflect-deps: after the check, one `reflect-def` line per reflected
   function of user code with its D17 logic hash, and one `reflect-dep` line
   per reflected function in the frontier of any stage-2 query the check ran
   (reflection §7.2, I8); then one `reflect-cdef` line per user function with
   its contract hash and one `reflect-cdep` line per function of another
   user file the file reaches through calls.  The LSP keys a file's refinement diagnostics on the
   `reflect-dep` and `reflect-cdep` lines (lsp/lib/refine_diag.ml).
   Report-only. *)
let reflect_deps = ref false

(* --emit-lemma-manifest (reflection phase 3): prove every lemma, ignoring
   stdlib/lemmas.verified, and print the manifest of the stdlib ones that
   proved. *)
let emit_lemma_manifest = ref false
(* --reflect-parity: the parity net (reflection §9.2, D16): each reflected
   function of user code is evaluated by its logic definition and by the
   interpreter on generated inputs, boundary Ints included
   (lib/refinecheck/reflect_parity.ml).  Exit 1 on a mismatch or an
   interpreter failure.  Changes no verdict. *)
let reflect_parity = ref false
let lemma_test = ref false
(* --law-coverage: after the check, one block per user module listing its pure
   (reflected) functions by whether an admitted law's theorem calls them
   (lib/refinecheck/law_coverage.ml, specs/2026-11-04-law-coverage-design.md).
   Report-only. *)
let law_coverage = ref false
(* --law-coverage-json: the same entries as JSON lines on stdout (implies --law-coverage). *)
let law_coverage_json = ref false
(* --law-strength: with the coverage report, the body edits each covered function's
   laws still accept (lib/refinecheck/law_strength.ml; implies --law-coverage). *)
let law_strength = ref false
(* --law-coverage-all: report every user file the check loaded, not only the entry
   file (forge audit --laws checks a package through one entry that uses each module). *)
let law_coverage_all = ref false
let law_coverage_stdlib = ref false
let law_coverage_core = ref false
(* --refine-audit: print every declared refinement occurrence the checker
   never enforces (Unenforced) or only warns about (Inert_warned), plus a
   three-bucket summary. Read-only: changes no verdict, emits no diagnostic.
   See lib/refinecheck/refine_audit.ml for the classification itself; this
   flag only decides whether it runs and whether its result gets printed. *)
let refine_audit   = ref false

(* --report-contracts / --contract-scope <globs>: emit one --check-json-shaped
   line, with an `insert` fix, per function the @[no_alloc] checker verified
   allocation-free and that is in the generation scope.  Consumed by
   `forge fix --contracts`.  See lib/tir/alloc_contract.ml. *)
let report_contracts = ref false
(* --why-copies / --why-copies-json: report where an update copies instead of
    reusing in place (specs/2026-11-05-why-copies-design.md). *)
let why_copies = ref false
let why_copies_json = ref false
let contract_scope   = ref ""    (* comma-separated globs, e.g. "Dsp.*,Audio.mix" *)

(* --refine-suggest <FN> / --refine-suggest-all: propose the parameter
   refinement that discharges what a function's body leaves unproven.
   See lib/refinecheck/precond_infer.ml for the inference itself; this is
   only the reporting surface (`forge refine` consumes the JSON form). *)
let refine_suggest_target : string option ref = ref None   (* Some fn-name (possibly qualified) *)
let refine_suggest_all    = ref false
let refine_suggest_json   = ref false
let refine_suggest_budget = ref March_refinecheck.Precond_infer.default_budget
(* --refine-suggest-post: propose the RETURN refinement that lets a function's
   CALLERS discharge obligations.  Separate from the precondition flags because
   it answers a different question — see lib/refinecheck/postcond_infer.ml. *)
(* --refine-infer (design specs/2026-10-20-refinement-suggest-lite-design.md
   §4.1): every candidate kind, module-wide fixpoint; see
   lib/refinecheck/refine_infer.ml. *)
let refine_infer           = ref false
let refine_infer_json      = ref false
let refine_infer_kinds     : string option ref = ref None
let refine_infer_budget    = ref March_refinecheck.Refine_infer.default_budget
let refine_infer_stdlib    = ref false
(* --refine-infer-module NAME (repeatable): target only the files declaring NAME. *)
let refine_infer_modules   : string list ref = ref []
let allow_caller_violations = ref false
let apply_public           = ref false
let refine_infer_apply     = ref false
let refine_infer_diff      = ref false
let refine_suggest_post : string option ref = ref None
let refine_suggest_post_all = ref false

let do_test        = ref false   (* --test: compile test blocks into a test-runner binary *)
let test_facts     = ref false   (* --test-facts: write the test program's facts beside the binary *)
let emit_io_ops    = ref false   (* --emit-io-ops: print the generated stdlib/io_ops.march *)

(** Capability MOCKING: the dictionary types resolve for IO capabilities, the
    dispatch wrappers are injected, and operations are rewritten to route
    through them.  ONE predicate for all three, because they must agree: the
    wrappers were once injected only under --test while the rewrite was gated
    separately, so a build with the rewrite on and the injection off emitted
    calls to `__march_dispatch_print_line` and failed at link with an
    undefined symbol. *)
let cap_mocking () =
  !do_test || Sys.getenv_opt "MARCH_CAP_DISPATCH" = Some "1"

let output_file    = ref ""
let debug_mode     = ref false
let debug_tui_mode = ref false
(* --debug-info: function-granularity DWARF (DISubprogram per March fn) in
   the emitted IR plus `-g` on the clang link, so lldb/gdb, ASan and perf
   name March functions.  Distinct from --debug (the interpreter's
   time-travel debugger).  Own CAS tag: see [codegen_cas_tags]. *)
let debug_info     = ref false
(* --dump-provenance: print the fn-name -> origin side table after the TIR
   pipeline (specs/plans/incremental-codegen-cas-plan.md §7). *)
let dump_provenance = ref false

(* `march query <sub> ...` (A7, lib/query/query.ml): the request, the
   pipeline snapshot collector it installs, the compiler arguments left after
   its own are stripped, and the cache-key inputs the compile path records
   (every build, so a successful one can write them for a later why-miss). *)
let query_req : March_query.Query.request option ref = ref None
let query_collector : March_query.Query.Collector.t option ref = ref None
let query_argv : string array option ref = ref None
let key_capture : March_query.Query.Key.t option ref = ref None
let opt_enabled    = ref true
(* A4: --bisect-pass / --expect / --reduce / --oracle (bin/pass_tools.ml). *)
let bisect_pass_file = ref ""
let bisect_expect    = ref ""
let reduce_file      = ref ""
let reduce_oracle    = ref ""
let fast_math      = ref false
(* --rc-trace: store a site id before every refcount/alloc/free call and emit
   the site table (lib/tir/llvm_rc_trace.ml).  MARCH_RC_TRACE=1 is the same
   switch for build paths that cannot pass a flag (forge, the IR oracle). *)
let rc_trace       = ref false
let pmap_threshold = ref 1024    (* --pmap-threshold: List.pmap sequential-fallback cutoff *)
let js_int_check = ref false     (* --js-int-check: range-check Int + - * on the JS target *)
let no_copy_runtime = ref false    (* --no-copy-runtime: skip auto-copy of march_runtime.mjs *)
(* --hot-reload=<Prefix>: compile boundary modules (under <Prefix>) with the
   versioned dispatch table so their functions can be hot-swapped at runtime. *)
let hot_reload_prefix : string option ref = ref None
let compile_so = ref false   (* --compile-so: emit a shared library patch (no @main) *)
(* --export NAME[=SYMBOL], with --compile: build a C shared library whose
   functions are these March functions (bin/c_exports.ml).  Reversed. *)
let c_exports : string list ref = ref []
let signing_pubkey = ref ""  (* --signing-pubkey: base64 ed25519 public key (with --hot-reload) *)

(* --target-cpu <cpu>: CPU passed to clang (-march= on x86, -mcpu= on arm64).
   "" = the built-in baseline (-msse4.2 on x86, none on arm64). *)
let target_cpu     = ref ""
let opt_level      = ref (-1)   (* -1 = not set; 0..3 = explicit clang -ON *)
let release        = ref false  (* --release: -O2 when --opt is not given (the default is -O0) *)
let do_fmt         = ref false   (* --fmt: format source before compiling *)
let target_str     = ref "native"  (* --target: native | wasm64-wasi | wasm32-wasi | wasm32-unknown-unknown *)
let wasm_tracing_heap = ref false  (* --wasm-tracing-heap: opt in to the browser tracing heap *)
(* Gap #3: --check-migration mode — verify migrate_state soundness via SMT *)
let check_migration   = ref false
let prior_schema_path = ref ""
let new_schema_path   = ref ""
(* --hcr-baseline: the deployed build's .schemas.json, whose contracts every
   build's migrate_state / migrate_msg is checked against (H1/H2).  Empty =
   look for forge's `.march/<name>_hot.so.schemas.json.prev`. *)
let hcr_baseline_path = ref ""
(* --accept-unproved: the deploy-gate laws ("Actor.state", "Actor.Handler")
   a --check-migration may leave unproved without failing. *)
let accept_unproved : string list ref = ref []
