#!/usr/bin/env bash
# Pick the test suites, oracles and checks a change actually needs.
#
# Every alcotest runner links nearly every march_* library (test/dune), so dune
# cannot say which suites a change can reach: any lib edit relinks them all.
# This script maps changed PATHS to suites by hand instead, and treats any path
# it has no rule for as "run everything".  It is a dev-loop tool: CI still runs
# the whole matrix, and the full suite still runs before merge (CLAUDE.md).
#
#   scripts/affected.sh                  # print the plan for this branch
#   scripts/affected.sh --run            # ... and run it (quick suites, -q)
#   scripts/affected.sh --run --full     # ... without -q (Slow tests too)
#   scripts/affected.sh --run --no-oracles
#   scripts/affected.sh --base REF       # diff against merge-base(HEAD, REF); default origin/main
#   scripts/affected.sh --files a b ...  # plan for an explicit path list (scripts/test-affected.sh)
#
# Changed files = everything differing from the merge-base, committed or not,
# plus untracked files.  The plan is the UNION over files.
#
# Oracles run through scripts/oracle-base.sh, which caches the base baseline
# by commit, so only the check half runs on each iteration.
#
# Keep the rules below in step with what the suites test.  A rule that is too
# narrow is a silent hole, so when in doubt route the path to FULL.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BASE_REF=origin/main
RUN=0
QUICK=-q
ORACLES_ON=1
FILES=()
EXPLICIT=0
BASE_SHA=""

while [ $# -gt 0 ]; do
  case "$1" in
    --run) RUN=1; shift ;;
    --full) QUICK=""; shift ;;
    --no-oracles) ORACLES_ON=0; shift ;;
    --base) BASE_REF="${2:?--base needs a ref}"; shift 2 ;;
    --files) EXPLICIT=1; shift; while [ $# -gt 0 ]; do FILES+=("$1"); shift; done ;;
    -h|--help) sed -n '2,/^set -uo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

if [ "$EXPLICIT" -eq 0 ]; then
  BASE_SHA="$(git -C "$ROOT" merge-base HEAD "$BASE_REF" 2>/dev/null)" \
    || { echo "FATAL: no merge-base between HEAD and $BASE_REF (git fetch?)" >&2; exit 2; }
  while IFS= read -r f; do [ -n "$f" ] && FILES+=("$f"); done < <(
    { git -C "$ROOT" diff --name-only "$BASE_SHA"
      git -C "$ROOT" ls-files --others --exclude-standard; } | sort -u)
fi

SUITES=""   # run-tests.sh suite names
DUNE=""     # dune aliases
ORACLES=""  # oracle-base.sh oracle names
CHECKS=""   # standalone check scripts
NOTES=""    # things this script will not run, said out loud
FULL=0
REASONS=""

add() { # <var> <words...>
  local var="$1"; shift
  eval "$var=\"\${$var} $*\""
}
note() { NOTES="${NOTES}$1"$'\n'; }
reason() { REASONS="${REASONS}  $1 -> $2"$'\n'; }

ALL_LSP="lsp utf16 jsonrpc incremental query_cli"

# Runner owning a test/<module>.ml: the (name ...) of the test/dune stanza whose
# (modules ...) lists it.  Prints a run-tests.sh suite name, a dune alias
# prefixed with @, or nothing.
owner_of_test_module() {
  local m="$1" stanza
  stanza="$(awk -v m="$m" '
    /^\((test|tests|executable|executables|library|rule)[ )]*/ { k = $1; sub(/^\(/, "", k) }
    /\(name [A-Za-z0-9_]+\)/ { match($0, /\(name [A-Za-z0-9_]+\)/); n = substr($0, RSTART + 6, RLENGTH - 7) }
    /\(modules / { line = " " $0 " "; gsub(/[()]/, " ", line); if (index(line, " " m " ") > 0) { print (k == "executable" ? "exe:" : "") n; exit } }
  ' "$ROOT/test/dune")"
  case "$stanza" in
    exe:test_bench_gate) echo @test/bench_gate ;;   # a plain executable, run by its own rule
    # Other plain executables are driven by rules and aliases this script does
    # not model (no runtest-<name> alias exists): run everything.
    exe:*) echo FULL ;;
    march_test_compiler) echo compiler ;;
    march_test_eval) echo eval ;;
    march_test_codegen) echo codegen ;;
    march_test_stdlib_suite) echo stdlib ;;
    march_test_snapshots|run_snapshots) echo @test/runtest-run_snapshots ;;
    march_test_helpers) echo FULL ;;
    run_compiler|run_eval|run_codegen|run_stdlib|run_errors|run_test_reports|run_cap_conformance|run_authority|run_dep_grants|run_captures|test_stdlib_march|test_jit|test_refinecheck)
      echo "${stanza#run_}" ;;
    "") ;;
    *) echo "@test/runtest-$stanza" ;;
  esac
}

classify() {
  local f="$1" o
  case "$f" in
    # ── the distributed explainer: generator, data, scripts and their tests ──
    examples/lab_app/*|scripts/gen-explainer-data.py|scripts/gen-authority-data.py|scripts/gen-ownership-data.py|scripts/render-explainer-fallbacks.js|scripts/check-explainer-budget.py|docs/_data/explainer.json|docs/_data/authority.json|docs/_data/ownership.json|docs/deploy-authority.md|docs/one-owner.md|docs/assets/explainer/*|docs/_includes/explainer.html|docs/protocol-to-cluster.md|test/explainer/*)
      add CHECKS scripts/check-docs.sh scripts/check-explainer.sh; reason "$f" "explainer data + doc-lint" ;;
    specs/lang/errors/*)
      # A `march --explain` page.  selfhost/codes.march lists which codes have one.
      add CHECKS scripts/check-docs.sh; add SUITES errors; add DUNE @selfhost/runtest
      reason "$f" "doc-lint, errors, selfhost (the generated code table)" ;;
    # ── docs and design records: lint only ───────────────────────────────
    *.md|docs/*|specs/progress/*|specs/todos/*|specs/plans/*|specs/impl/*|specs/features/*)
      add CHECKS scripts/check-docs.sh; reason "$f" "doc-lint" ;;
    specs/lang/types/*)
      add DUNE @test/types-check; add ORACLES types; reason "$f" "@types-check, types oracle" ;;
    specs/lang/refine/*)
      add CHECKS specs/lang/refine/check_refine.sh; add ORACLES refine
      reason "$f" "refine must-reject corpus, refine oracle" ;;
    specs/lang/*)
      FULL=1; reason "$f" "FULL (language corpus)" ;;

    # ── front end: reaches every suite ───────────────────────────────────
    lib/lexer/*|lib/parser/*)
      # dep_grants parses a grant's scope text with the real parser.
      # selfhost/test holds the March lexer, token filter, parser and parse errors equal to
      # these; selfhost/gen checks that selfhost/parser_tables.march matches the grammar.
      add SUITES compiler eval codegen stdlib stdlib_march errors dep_grants $ALL_LSP
      add CHECKS scripts/check-tree-sitter.sh; add ORACLES types ir; add DUNE @selfhost/runtest
      reason "$f" "front-end suites, dep_grants, tree-sitter, types+ir oracles, selfhost" ;;
    lib/ast/*)
      # selfhost/test holds MarchAst's helpers equal to ast.ml's.
      add SUITES compiler eval codegen stdlib stdlib_march errors test_reports $ALL_LSP; add ORACLES types ir
      add DUNE @selfhost/runtest
      reason "$f" "front-end suites, types+ir oracles, selfhost" ;;
    lib/desugar/*)
      add SUITES compiler eval codegen stdlib stdlib_march errors test_reports $ALL_LSP; add ORACLES types ir
      reason "$f" "front-end suites, types+ir oracles" ;;
    lib/wire/*)
      # The AST wire format: the seam between the March frontend and the
      # compiler.  selfhost/test compares both sides of it; lib/parser links it.
      add SUITES compiler errors; add DUNE @selfhost/runtest
      reason "$f" "compiler, errors, selfhost tests" ;;
    selfhost/*)
      # The frontend pieces written in March, the test that holds each equal
      # to its OCaml module, and the generators (gen/).  forge-march links the
      # formatter and the parser for `forge format`.
      add DUNE @selfhost/runtest @forge/test/runtest; reason "$f" "selfhost tests, forge tests" ;;
    lib/fswalk/*)
      # The directory-walk cycle guard: every recursive walk (resolver,
      # refactor, bin, forge, LSP workspace index).
      add SUITES compiler eval stdlib_march dep_grants $ALL_LSP; add DUNE @forge/test/runtest
      reason "$f" "compiler, eval, stdlib_march, dep_grants, lsp suites, forge tests" ;;
    lib/typecheck/*|lib/modules/*|lib/resolver/*)
      # dep_grants: the resolver's module-conflict check and the type
      # checker's grant check (ocap phase 6) are driven end to end there.
      # captures: capture inference (ocap phase 8a) lives in lib/typecheck.
      add SUITES compiler eval codegen stdlib stdlib_march errors refinecheck dep_grants captures $ALL_LSP
      add ORACLES types refine
      reason "$f" "front-end suites + refinecheck + dep_grants + captures, types+refine oracles" ;;
    lib/dlcheck/*)
      # The `~dl` literal check: its own tests (and the parity run against
      # stdlib/datalog.march) are in the compiler suite; its messages are
      # pinned by test/errors/dl_rule_*.
      add SUITES compiler errors; reason "$f" "compiler, errors" ;;
    lib/errors/*)
      # selfhost/codes.march is generated from the code table, and selfhost/render.march is held equal to the renderer.
      add SUITES compiler errors test_reports $ALL_LSP; add ORACLES types; add DUNE @selfhost/runtest
      reason "$f" "compiler, errors, test_reports, lsp; types oracle; selfhost" ;;

    # ── back end ──────────────────────────────────────────────────────────
    lib/tir/*|lib/codegen/*)
      add SUITES codegen stdlib compiler test_jit test_reports cap_conformance authority; add DUNE @test/runtest-run_snapshots
      add ORACLES ir; add CHECKS "scripts/determinism-oracle.sh" scripts/check-emit-state.sh
      reason "$f" "codegen, stdlib, compiler, jit, test_reports, snapshots; ir + determinism oracles; emit-state list" ;;
    lib/cas/unit_key.ml|scripts/check-emit-state.sh|scripts/emit-state.list)
      # The pre-emit key of the object store and the list of what it must cover.
      add SUITES compiler codegen; add CHECKS scripts/check-emit-state.sh
      reason "$f" "compiler, codegen; emit-state list" ;;
    runtime/march_dispatch.*|runtime/march_reload.*|runtime/march_hcr_identity.*)
      # The C tests of the dispatch table and hot reload, plus everything any
      # runtime file selects (the runtime/* rule below, repeated).
      add DUNE @test/runtest-hcr-runtime @forge/test/runtest
      add SUITES codegen stdlib test_jit test_reports cap_conformance authority
      add CHECKS scripts/check-runtime-sources.sh scripts/check-actor-rc-stores.sh
      note "runtime HCR: the two-node hcr_deploy / hot_new_slot scenarios not run (scripts/two-node.sh)"
      reason "$f" "@test/runtest-hcr-runtime, forge tests (test_deploy_plan uses hcr_stub.so), runtime suites" ;;
    test/test_dispatch.c|test/test_hcr_migrate_order.c|test/test_reload_activate4.c|test/reload_keys.txt)
      add DUNE @test/runtest-hcr-runtime; reason "$f" "@test/runtest-hcr-runtime" ;;
    test/hcr_stub_so.c|test/hcr_stub_long_name.h)
      # hcr_stub.so is also a dependency of forge's test_deploy_plan.
      add DUNE @test/runtest-hcr-runtime @forge/test/runtest
      reason "$f" "@test/runtest-hcr-runtime, forge tests" ;;
    runtime/march_hpack.*|runtime/march_hpack_tables.h|runtime/march_h2_*)
      # The HTTP/2 codec and engine: their C unit tests, then everything any
      # runtime file selects (the runtime/* rule below, repeated): the server
      # links them, and the stdlib suite holds its HTTP/2 end-to-end test.
      add DUNE @test/runtest-h2-codec @test/runtest-h2-conn @test/runtest-h2-fuzz
      add SUITES codegen stdlib test_jit test_reports cap_conformance authority
      add CHECKS scripts/check-runtime-sources.sh scripts/check-actor-rc-stores.sh scripts/h2spec.sh test/test_h2_floods.sh
      note "runtime: two-node and sanitizer sweeps not run (scripts/two-node.sh, specs/lang/golden/sanitize.sh)"
      reason "$f" "@test/runtest-h2-codec, -conn and -fuzz, h2spec, h2 floods, runtime suites" ;;
    runtime/march_http*|runtime/march_tls*)
      # The HTTP server and TLS: h2spec (CI's h2spec job runs on these too),
      # then everything any runtime file selects (the runtime/* rule below).
      add SUITES codegen stdlib test_jit test_reports cap_conformance authority
      add CHECKS scripts/check-runtime-sources.sh scripts/check-actor-rc-stores.sh scripts/h2spec.sh test/test_h2_floods.sh scripts/http3-test.sh scripts/h3spec.sh
      note "runtime: two-node and sanitizer sweeps not run (scripts/two-node.sh, specs/lang/golden/sanitize.sh)"
      reason "$f" "h2spec, h2 floods, http3, h3spec, runtime suites" ;;
    runtime/march_h3_host.*|runtime/march_h3_ops.h)
      # HTTP/3 on the event loop.  Then the runtime/* rule below: the REPL links
      # march_h3_host.c as a stub.
      add SUITES codegen stdlib test_jit test_reports cap_conformance authority
      add CHECKS scripts/check-runtime-sources.sh scripts/check-actor-rc-stores.sh scripts/http3-test.sh scripts/h3spec.sh
      note "http3: sanitizers not run (scripts/http3-test.sh --sanitize; CI's quic-march job runs them)"
      reason "$f" "http3, h3spec, runtime suites" ;;
    test/h3/*|scripts/http3-test.sh|scripts/h3spec.sh)
      add CHECKS scripts/http3-test.sh scripts/h3spec.sh; reason "$f" "http3, h3spec" ;;
    runtime/march_quic_sock.*|test/test_quic_sock.c)
      add DUNE @test/runtest-quic-sock
      add CHECKS scripts/check-runtime-sources.sh scripts/quic-march-test.sh scripts/http3-test.sh scripts/h3spec.sh
      reason "$f" "quic sockets, quic-march, http3, h3spec" ;;
    runtime/march_quic.*)
      # March's Quic: its own programs, then what any runtime file selects (the
      # runtime/* rule below): the REPL links march_quic.c as a stub.
      add SUITES codegen stdlib test_jit test_reports cap_conformance authority
      add CHECKS scripts/check-runtime-sources.sh scripts/check-actor-rc-stores.sh scripts/quic-march-test.sh
      note "quic: sanitizers not run (scripts/quic-march-test.sh --sanitize, --tsan; CI's quic-march job runs them)"
      reason "$f" "quic-march, runtime suites" ;;
    test/quic/*|scripts/quic-march-test.sh|scripts/install-openssl35.sh)
      add CHECKS scripts/quic-march-test.sh; reason "$f" "quic-march" ;;
    runtime/march_quic_engine.*|test/test_quic_engine.c|test/test_quic_threads.c|test/fuzz_quic.c|scripts/fuzz-quic.sh)
      add DUNE @test/runtest-quic-engine
      add CHECKS scripts/quic-march-test.sh scripts/http3-test.sh scripts/h3spec.sh
      note "quic: sanitizers and libFuzzer not run (scripts/quic-tls-test.sh --engine --sanitize; scripts/fuzz-quic.sh)"
      reason "$f" "@test/runtest-quic-engine" ;;
    runtime/march_h3_conn.*|runtime/third_party/nghttp3/*|test/test_h3_conn.c)
      # Only a program that calls HttpServer.http3 links these.
      add DUNE @test/runtest-h3-conn
      add CHECKS scripts/check-runtime-sources.sh scripts/http3-test.sh scripts/h3spec.sh
      note "h3: sanitizers not run (scripts/quic-tls-test.sh --h3 --sanitize; CI's quic-tls job runs them)"
      reason "$f" "@test/runtest-h3-conn" ;;
    runtime/third_party/ngtcp2/*|test/test_quic_tls.c|test/quic_sim.*|scripts/quic-tls-test.sh)
      # Only a program that uses Quic links ngtcp2, and no suite holds one.
      add CHECKS scripts/quic-march-test.sh
      add DUNE @test/runtest-quic-tls
      add DUNE @test/runtest-quic-engine
      note "quic: sanitizers not run (scripts/quic-tls-test.sh --sanitize; CI's quic-tls job runs them)"
      reason "$f" "@test/runtest-quic-tls" ;;
    test/test_h2_codec.c|test/hpack_rfc7541_vectors.h|scripts/gen-hpack-tables.py)
      add DUNE @test/runtest-h2-codec; reason "$f" "@test/runtest-h2-codec" ;;
    test/test_h2_conn.c)
      add DUNE @test/runtest-h2-conn; reason "$f" "@test/runtest-h2-conn" ;;
    scripts/h2spec.sh|test/h2spec/*)
      add CHECKS scripts/h2spec.sh; reason "$f" "h2spec" ;;
    test/test_h2_floods.sh|test/h2_floods_*)
      add CHECKS test/test_h2_floods.sh; reason "$f" "test/test_h2_floods.sh" ;;
    test/fuzz_h2.c|scripts/fuzz-h2.sh)
      add DUNE @test/runtest-h2-fuzz; reason "$f" "@test/runtest-h2-fuzz (scripts/fuzz-h2.sh runs the fuzzer)" ;;
    runtime/march_runtime_wasm.c|runtime/march_wasm_*|runtime/third_party/freestanding/*|bin/wasm_report.ml|runtime/wasm-missing.list|test/wasm/*|scripts/test-wasm-*.sh)
      # No native program links these.
      add SUITES compiler
      add CHECKS scripts/check-runtime-sources.sh scripts/test-wasm-runtime.sh scripts/test-wasm-allocator.sh scripts/test-wasm-islands.sh
      reason "$f" "the browser runtime: compiler (wasm-missing.list), scripts/test-wasm-*.sh" ;;
    runtime/march_ctx_escape.*|runtime/march_html_hole.h|runtime/march_ctor_desc.h|\
    runtime/march_portable.h|runtime/march_values.h|runtime/march_text.h|runtime/march_json_text.h|\
    runtime/march_arrays.h|runtime/march_records.h|runtime/march_digest.h|runtime/march_random.h|\
    runtime/march_logger.h|runtime/sha1.c|runtime/base64.c|runtime/march_nacl.c|runtime/march_pqc.c|\
    runtime/tweetnacl.c)
      # Shared with the browser runtime; then everything any runtime file
      # selects (the runtime/* rule below, repeated).
      add SUITES codegen stdlib test_jit test_reports cap_conformance authority compiler
      add CHECKS scripts/check-runtime-sources.sh scripts/check-actor-rc-stores.sh scripts/test-wasm-islands.sh
      note "runtime: two-node and sanitizer sweeps not run (scripts/two-node.sh, specs/lang/golden/sanitize.sh)"
      reason "$f" "runtime suites, and the browser islands that compile it too" ;;
    runtime/*)
      add SUITES codegen stdlib test_jit test_reports cap_conformance authority
      add CHECKS scripts/check-runtime-sources.sh scripts/check-actor-rc-stores.sh
      note "runtime: two-node and sanitizer sweeps not run (scripts/two-node.sh, specs/lang/golden/sanitize.sh)"
      reason "$f" "codegen, stdlib, jit, test_reports; runtime manifest + actor-rc checks" ;;
    lib/jit/*|lib/repl/*)
      add SUITES test_jit compiler eval; reason "$f" "jit, compiler, eval" ;;
    lib/eval/*)
      # captures: the soundness oracle's hooks are in the interpreter.
      add SUITES eval stdlib stdlib_march compiler test_reports cap_conformance authority captures
      note "lib/eval: the ir oracle cannot see the interpreter; bench/run_interp_bench.sh --modes interp for perf"
      reason "$f" "eval, stdlib, stdlib_march, compiler, test_reports" ;;

    # ── checkers and tooling libraries ────────────────────────────────────
    lib/refine/*)
      # The solver driver and its z3 lookup have their own suites
      # (test/test_refine.ml, test/test_z3_lookup.ml) besides refinecheck's.
      add SUITES refinecheck compiler errors; add ORACLES refine
      add DUNE @test/runtest-test_refine @test/runtest-test_z3_lookup
      add CHECKS specs/lang/refine/check_refine.sh
      reason "$f" "refinecheck, compiler, errors, test_refine, test_z3_lookup; must-reject corpus; refine oracle" ;;
    lib/refinecheck/*)
      add SUITES refinecheck compiler errors; add ORACLES refine
      add CHECKS specs/lang/refine/check_refine.sh
      reason "$f" "refinecheck, compiler, errors; must-reject corpus; refine oracle" ;;
    lib/caps/*)
      # dep_grants.ml (ocap phase 6) and capture_set.ml (phase 8a) have their
      # own runners.
      add SUITES compiler codegen dep_grants captures; reason "$f" "compiler, codegen, dep_grants, captures" ;;
    lib/driver/test_facts.ml)
      # `forge test --affected`: forge/test/test_affected.ml is what tests it.
      add SUITES compiler codegen; add DUNE @forge/test/runtest; reason "$f" "compiler, codegen, forge tests" ;;
    lib/driver/api_facts.ml)
      # `forge impact`: forge/test/test_impact.ml is what tests it.
      add SUITES compiler codegen; add DUNE @forge/test/runtest; reason "$f" "compiler, codegen, forge tests" ;;
    lib/driver/reach_report.ml)
      # `march caps --reach`: forge/test/test_audit_narrow.ml is what tests it.
      add SUITES compiler codegen; add DUNE @forge/test/runtest; reason "$f" "compiler, codegen, forge tests" ;;
    lib/ctxesc/*|lib/effects/*|lib/cas/*|lib/driver/*)
      add SUITES compiler codegen; reason "$f" "compiler, codegen" ;;
    lib/search/*)
      # `march search`: forge/test/test_forge_march.ml runs `forge search` through it.
      add SUITES compiler query_cli lsp; add DUNE @forge/test/runtest; reason "$f" "compiler, query_cli, lsp, forge tests" ;;
    lib/query/*)
      add SUITES compiler query_cli lsp; reason "$f" "compiler, query_cli, lsp" ;;
    lib/lint/*)
      # forge/march/lint_rules.march is held equal to it (test_lint_march.ml).
      add SUITES compiler stdlib lsp; add DUNE @forge/test/runtest
      reason "$f" "compiler, stdlib, lsp, forge tests" ;;
    lib/refactor/*)
      # `march refactor`: forge/test/test_forge_march.ml runs `forge refactor` through it.
      add SUITES compiler lsp; add DUNE @forge/test/runtest; reason "$f" "compiler, lsp, forge tests" ;;
    lib/format/*)
      # selfhost/format.march is held equal to it; forge format has both.
      add SUITES compiler lsp; add DUNE @selfhost/runtest @forge/test/runtest
      reason "$f" "compiler, lsp, selfhost and forge tests" ;;
    lib/forge/*|forge/*)
      # dep_grants: its "forge" group runs `forge build` on a granted project.
      add DUNE @forge/test/runtest; add SUITES compiler dep_grants
      reason "$f" "forge tests, compiler, dep_grants" ;;
    lsp/*)
      add SUITES $ALL_LSP; reason "$f" "lsp suites" ;;
    bin/*)
      add SUITES compiler codegen errors test_jit test_reports dep_grants captures
      reason "$f" "compiler, codegen, errors, jit, test_reports, dep_grants, captures" ;;

    # ── stdlib: every program reads it ────────────────────────────────────
    stdlib/datalog.march)
      # Also forge/test/test_datalog_golden.ml: it holds this engine to a
      # recorded transcript and checks its lemmas.
      add SUITES stdlib stdlib_march eval codegen compiler errors test_reports cap_conformance authority
      add ORACLES refine ir; add CHECKS scripts/check-docs.sh scripts/gen-lemma-manifest.sh
      add DUNE @forge/test/runtest
      reason "$f" "stdlib suites; refine+ir oracles; forge tests (Datalog golden test)" ;;
    stdlib/*)
      case "$f" in
        stdlib/quic.march) add CHECKS scripts/quic-march-test.sh ;;
        stdlib/http_server.march) add CHECKS scripts/http3-test.sh scripts/h3spec.sh ;;
      esac
      add SUITES stdlib stdlib_march eval codegen compiler errors test_reports cap_conformance authority
      # A stale stdlib/lemmas.verified makes every check of every program prove
      # the changed lemmas again (twice the time), and no suite above fails.
      add ORACLES refine ir; add CHECKS scripts/check-docs.sh scripts/gen-lemma-manifest.sh
      reason "$f" "stdlib, stdlib_march, eval, codegen, compiler, errors, test_reports; refine+ir oracles" ;;

    # ── tests and fixtures: the runner that owns them ─────────────────────
    test/native/*|test/snapshots/*)
      add SUITES codegen; add DUNE @test/runtest-run_snapshots; add ORACLES ir
      reason "$f" "codegen, snapshots; ir oracle" ;;
    test/stdlib/*) add SUITES stdlib_march; reason "$f" "stdlib_march" ;;
    test/entry_and_module/*) add DUNE @test/entry-and-module; reason "$f" "@test/entry-and-module" ;;
    test/entry_module/*) add DUNE @test/entry-module; reason "$f" "@test/entry-module" ;;
    test/errors/*) add SUITES errors; reason "$f" "errors" ;;
    test/dep_grants/*) add SUITES dep_grants; reason "$f" "dep_grants" ;;
    test/captures/*) add SUITES captures; reason "$f" "captures" ;;
    test/test_reports/*) add SUITES test_reports; reason "$f" "test_reports" ;;
    # Read by test_eval.ml's "doctests run under their module's needs".
    test/doctest_cap/*) add SUITES eval; reason "$f" "eval" ;;
    # The capture oracle runs over the conformance fixtures too.
    test/cap_conformance/*) add SUITES cap_conformance captures; reason "$f" "cap_conformance, captures" ;;
    test/two_node/*)
      note "two-node: scripts/two-node.sh <scenario> (not run here)"; reason "$f" "two-node (note only)" ;;
    test/dune) FULL=1; reason "$f" "FULL (test wiring)" ;;
    test/*.ml)
      o="$(owner_of_test_module "$(basename "$f" .ml)")"
      case "$o" in
        "") FULL=1; reason "$f" "FULL (no owning stanza found)" ;;
        FULL) FULL=1; reason "$f" "FULL (shared test helper)" ;;
        @*) add DUNE "$o"; reason "$f" "$o" ;;
        *) add SUITES "$o"; reason "$f" "$o" ;;
      esac ;;
    bench/*)
      add DUNE @test/bench_gate
      note "bench: timing not checked; run it compiled (specs/benchmarks.md)"
      reason "$f" "bench gate" ;;

    # ── everything with its own check ─────────────────────────────────────
    tree-sitter-march/*|zed-march/*)
      add CHECKS scripts/check-tree-sitter.sh; reason "$f" "tree-sitter" ;;
    scripts/run-tests.sh|scripts/test-run-tests.sh)
      add CHECKS scripts/test-run-tests.sh; reason "$f" "test-run-tests.sh" ;;
    scripts/two-node.sh|scripts/test-two-node.sh)
      add CHECKS scripts/test-two-node.sh; reason "$f" "test-two-node.sh" ;;
    scripts/release-gate.sh|scripts/test-release-gate.sh)
      add CHECKS scripts/test-release-gate.sh; reason "$f" "test-release-gate.sh" ;;
    scripts/bot-pr.sh|scripts/test-bot-pr.sh)
      add CHECKS scripts/test-bot-pr.sh; reason "$f" "test-bot-pr.sh" ;;
    scripts/affected.sh|scripts/test-affected.sh)
      add CHECKS scripts/test-affected.sh; reason "$f" "test-affected.sh" ;;
    scripts/determinism-oracle.sh)
      add CHECKS "scripts/determinism-oracle.sh"; reason "$f" "determinism oracle" ;;
    scripts/ci-evidence.sh|scripts/test-ci-evidence.sh)
      add CHECKS scripts/test-ci-evidence.sh; reason "$f" "test-ci-evidence.sh" ;;
    scripts/ir-oracle.sh) add ORACLES ir; reason "$f" "ir oracle" ;;
    scripts/oracle-base.sh) add ORACLES ir; reason "$f" "ir oracle (exercises oracle-base.sh)" ;;
    scripts/refine-oracle.sh) add ORACLES refine; reason "$f" "refine oracle" ;;
    scripts/types-oracle.sh) add ORACLES types; reason "$f" "types oracle" ;;
    scripts/check-*.sh) add CHECKS "$f"; reason "$f" "itself" ;;
    # The unit-stability test's fixture (test/test_unit_stability.ml, package M2).
    # `forge topology export` runs on it too (forge/test/test_forge_march.ml).
    examples/topology_app/*)
      add SUITES compiler; add DUNE @forge/test/runtest
      reason "$f" "compiler (unit-stability fixture), forge tests" ;;
    scripts/*|.github/*|.claude/*|editors/*|tools/*|share/*|examples/*|demo/*|demo_app/*)
      note "$f: no local suite covers it; review by hand (CI covers .github/demo/examples)"
      reason "$f" "none (note)" ;;

    # ── anything else: run everything ─────────────────────────────────────
    *) FULL=1; reason "$f" "FULL (no rule)" ;;
  esac
}

for f in ${FILES[@]+"${FILES[@]}"}; do classify "$f"; done

uniq_words() { printf '%s\n' $1 | sed '/^$/d' | awk '!seen[$0]++' | tr '\n' ' ' | sed 's/ $//'; }

if [ "$FULL" -eq 1 ]; then
  SUITES="ALL"
  ORACLES="ir refine types"
fi
SUITES="$(uniq_words "$SUITES")"
DUNE="$(uniq_words "$DUNE")"
ORACLES="$(uniq_words "$ORACLES")"
CHECKS="$(uniq_words "$CHECKS")"

echo "affected: ${#FILES[@]} changed file(s)${BASE_SHA:+ vs merge-base ${BASE_SHA:0:10} ($BASE_REF)}"
echo "  suites:  ${SUITES:-(none)}"
echo "  dune:    ${DUNE:-(none)}"
echo "  oracles: ${ORACLES:-(none)}"
echo "  checks:  ${CHECKS:-(none)}"
if [ -n "$NOTES" ]; then
  echo "  not run:"
  printf '%s' "$NOTES" | sed '/^$/d' | awk '!seen[$0]++' | sed 's/^/    - /'
fi
if [ -n "$REASONS" ] && [ "${MARCH_AFFECTED_QUIET:-}" = "" ]; then
  echo "why:"
  printf '%s' "$REASONS" | head -40
  n=$(printf '%s' "$REASONS" | wc -l | tr -d ' ')
  [ "$n" -gt 40 ] && echo "  ... ($((n - 40)) more)"
fi

[ "$RUN" -eq 1 ] || exit 0

rc=0
step() { # <label> <cmd...>
  echo ""; echo "######## $1"
  shift
  "$@" || { echo "!! FAILED: $*" >&2; rc=1; }
}
cd "$ROOT" || exit 2
for c in $CHECKS; do
  case "$c" in
    scripts/determinism-oracle.sh) step "$c --corpus small" bash "$c" --corpus small ;;
    # Without --check it rewrites the manifest.
    scripts/gen-lemma-manifest.sh) step "$c --check" bash "$c" --check ;;
    scripts/h2spec.sh|test/test_h2_floods.sh)
      # Runs the compiler (it reads runtime/ itself, so no restaging needed).
      step "dune build bin/main.exe" dune build --root . bin/main.exe
      step "$c" bash "$c" ;;
    specs/lang/refine/check_refine.sh)
      # Checks run before the suites build anything, and this one runs the compiler.
      step "dune build bin/main.exe" dune build --root . bin/main.exe
      step "$c" bash "$c" ;;
    *) step "$c" bash "$c" ;;
  esac
done
if [ "$SUITES" = ALL ]; then
  step "run-tests.sh ${QUICK}" bash scripts/run-tests.sh $QUICK
elif [ -n "$SUITES" ]; then
  # shellcheck disable=SC2086
  step "run-tests.sh ${QUICK} $SUITES" bash scripts/run-tests.sh $QUICK $SUITES
fi
for a in $DUNE; do
  if [ "$a" = @test/types-check ]; then
    # Without --force this alias is an empty check that exits 0 (CLAUDE.md).
    step "dune build $a --force" dune build --root . "$a" --force
  else
    step "dune build $a" dune build --root . "$a"
  fi
done
if [ -n "$ORACLES" ] && [ "$ORACLES_ON" -eq 1 ]; then
  # shellcheck disable=SC2086
  step "oracle-base.sh $ORACLES" bash scripts/oracle-base.sh --base "$BASE_REF" $ORACLES
fi
echo ""
[ "$rc" -eq 0 ] && echo "affected: all selected steps passed." || echo "affected: one or more steps FAILED."
exit "$rc"
