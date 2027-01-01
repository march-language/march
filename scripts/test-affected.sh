#!/usr/bin/env bash
# Regression test for scripts/affected.sh's path -> plan mapping.
#
# The dangerous failure of a test selector is a rule that is too narrow: a
# path that silently selects nothing.  These cases pin both directions: the
# narrow plans the script exists to produce, and the FULL fallback for paths
# it has no rule for.  Pure text, no build: runs in well under a second.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
fails=0
n=0

# expect <field> <substring|!substring> -- <paths...>
expect() {
  local field="$1" want="$2"; shift 3
  local line
  n=$((n + 1))
  line="$(MARCH_AFFECTED_QUIET=1 bash "$ROOT/scripts/affected.sh" --files "$@" | grep "^  $field:")"
  case "$want" in
    !*) if printf '%s' "$line" | grep -qF -- "${want#!}"; then
          echo "FAIL: [$*] $field should NOT contain '${want#!}': $line"; fails=$((fails + 1)); fi ;;
    *)  if ! printf '%s' "$line" | grep -qF -- "$want"; then
          echo "FAIL: [$*] $field should contain '$want': $line"; fails=$((fails + 1)); fi ;;
  esac
}

# Narrow plans.
expect checks "scripts/test-ci-evidence.sh" -- scripts/ci-evidence.sh
expect dune "@test/runtest-hcr-runtime" -- runtime/march_dispatch.c
expect suites "codegen" -- runtime/march_dispatch.c
expect suites "!ALL" -- test/test_dispatch.c test/test_hcr_migrate_order.c test/test_reload_activate4.c
expect dune "@test/runtest-hcr-runtime" -- test/test_reload_activate4.c
expect dune "@forge/test/runtest" -- test/hcr_stub_so.c
expect dune "@test/runtest-h2-codec" -- runtime/march_hpack.c test/test_h2_codec.c scripts/gen-hpack-tables.py
expect suites "stdlib" -- runtime/march_hpack.c runtime/march_h2_frame.h runtime/march_h2_conn.c
expect dune "@test/runtest-h2-conn" -- runtime/march_h2_conn.c test/test_h2_conn.c
expect dune "@test/runtest-quic-tls" -- runtime/third_party/ngtcp2/lib/ngtcp2_conn.c test/quic_sim.h test/test_quic_tls.c scripts/quic-tls-test.sh
expect dune "@test/runtest-h3-conn" -- runtime/march_h3_conn.c runtime/third_party/nghttp3/lib/nghttp3_conn.c test/test_h3_conn.c
expect checks "scripts/quic-march-test.sh" -- runtime/march_quic.c
expect checks "scripts/quic-march-test.sh" -- stdlib/quic.march
expect checks "scripts/gen-lemma-manifest.sh" -- stdlib/process.march
expect checks "scripts/gen-lemma-manifest.sh" -- stdlib/datalog.march
expect checks "scripts/quic-march-test.sh" -- runtime/march_quic_sock.c
expect checks "scripts/http3-test.sh" -- runtime/march_quic_sock.c
expect checks "scripts/http3-test.sh" -- runtime/march_h3_host.c
expect checks "scripts/http3-test.sh" -- runtime/march_h3_conn.c runtime/march_h3_ops.h
expect checks "scripts/http3-test.sh" -- runtime/march_http_evloop.c
expect checks "scripts/http3-test.sh" -- stdlib/http_server.march
expect checks "scripts/http3-test.sh" -- test/h3/client.py scripts/http3-test.sh
expect checks "scripts/h3spec.sh" -- runtime/march_h3_host.c runtime/march_h3_conn.c runtime/march_quic_engine.c
expect checks "scripts/h3spec.sh" -- test/h3/server.march scripts/h3spec.sh
expect suites "stdlib" -- runtime/march_h3_host.c
expect checks "scripts/quic-march-test.sh" -- runtime/march_quic_engine.c
expect checks "scripts/quic-march-test.sh" -- test/quic/closing.march scripts/quic-march-test.sh
expect suites "stdlib" -- stdlib/quic.march runtime/march_quic.h
expect checks "scripts/h2spec.sh" -- runtime/march_h2_conn.c
expect checks "scripts/h2spec.sh" -- runtime/march_http_evloop.c
expect checks "scripts/h2spec.sh" -- runtime/march_tls_session.c
expect checks "scripts/h2spec.sh" -- scripts/h2spec.sh
expect checks "scripts/h2spec.sh" -- test/h2spec/server.march
expect checks "test/test_h2_floods.sh" -- runtime/march_h2_conn.c
expect checks "test/test_h2_floods.sh" -- runtime/march_http_evloop.c
expect checks "test/test_h2_floods.sh" -- test/h2_floods_client.py
expect dune "@test/runtest-h2-fuzz" -- runtime/march_hpack.c test/fuzz_h2.c scripts/fuzz-h2.sh
expect suites "stdlib" -- runtime/march_http.c
expect checks "!scripts/h2spec.sh" -- runtime/march_runtime.c
expect checks "scripts/test-wasm-islands.sh" -- runtime/march_runtime_wasm.c
expect checks "scripts/test-wasm-islands.sh" -- runtime/march_html_hole.h
expect checks "scripts/test-wasm-islands.sh" -- runtime/march_digest.h runtime/march_wasm_crypto.c bin/wasm_report.ml
expect suites "stdlib" -- runtime/march_ctx_escape.c
expect suites "!ALL" -- test/wasm/holes.march runtime/wasm-missing.list scripts/test-wasm-islands.sh
expect suites "!ALL" -- runtime/march_hpack.c runtime/march_h2_conn.h test/hpack_rfc7541_vectors.h test/test_h2_conn.c
expect checks "scripts/test-two-node.sh" -- scripts/two-node.sh
expect checks "scripts/test-two-node.sh" -- scripts/test-two-node.sh
expect checks "scripts/test-release-gate.sh" -- scripts/release-gate.sh
expect suites "lsp utf16 jsonrpc incremental query_cli" -- lsp/lib/analysis.ml
expect suites "!codegen" -- lsp/lib/analysis.ml
expect oracles "(none)" -- lsp/lib/analysis.ml
expect suites "(none)" -- docs/types.md specs/todos/2026-01-01-x.md
expect checks "scripts/check-docs.sh" -- docs/types.md
expect checks "scripts/check-explainer.sh" -- examples/lab_app/src/lab_app.march
expect suites "compiler" -- examples/topology_app/src/topology_app.march
expect suites "compiler" -- test/test_unit_stability.ml
expect suites "compiler" -- lib/tir/llvm_units.ml
expect checks "scripts/check-docs.sh" -- examples/lab_app/src/lab_app.march
expect checks "scripts/check-explainer.sh" -- docs/assets/explainer/scroll.js
expect checks "scripts/check-explainer.sh" -- docs/protocol-to-cluster.md
expect checks "scripts/check-explainer.sh" -- scripts/render-explainer-fallbacks.js
expect checks "scripts/check-explainer.sh" -- docs/deploy-authority.md
expect checks "scripts/check-explainer.sh" -- scripts/gen-authority-data.py
expect checks "scripts/check-explainer.sh" -- docs/one-owner.md
expect checks "scripts/check-explainer.sh" -- scripts/gen-ownership-data.py
expect checks "scripts/check-explainer.sh" -- docs/assets/explainer/ownership/programs/owned.march
expect suites "refinecheck" -- lib/refinecheck/refine_check.ml
expect suites "!ALL" -- lib/refinecheck/refine_check.ml
expect oracles "refine" -- lib/refinecheck/refine_check.ml
expect dune "@test/runtest-test_refine" -- lib/refine/solver.ml
expect dune "@test/runtest-test_z3_lookup" -- lib/refine/solver.ml
expect oracles "ir" -- lib/tir/perceus.ml
expect dune "@test/runtest-run_snapshots" -- lib/tir/perceus.ml
expect suites "!eval" -- lib/tir/perceus.ml
expect suites "eval" -- lib/eval/eval.ml
expect oracles "!ir" -- lib/eval/eval.ml
expect checks "scripts/check-runtime-sources.sh" -- runtime/march_runtime.c
expect checks "scripts/check-emit-state.sh" -- lib/tir/llvm_case.ml
expect checks "scripts/check-emit-state.sh" -- lib/cas/unit_key.ml
expect checks "scripts/check-emit-state.sh" -- scripts/emit-state.list
expect checks "scripts/check-tree-sitter.sh" -- lib/parser/parser.mly
expect oracles "types" -- lib/typecheck/typecheck.ml
expect suites "stdlib_march" -- test/stdlib/test_list.march
expect suites "errors" -- test/errors/foo_1.expected
expect dune "@test/entry-module" -- test/entry_module/accept/names_alike/entry.march
expect dune "@test/entry-and-module" -- test/entry_and_module/same/module_lets.march
expect suites "test_reports" -- test/test_reports/assert_values.expected
expect suites "eval" -- test/doctest_cap/test_dtcap.march
expect suites "test_reports" -- test/run_test_reports.ml
expect suites "test_reports" -- lib/errors/test_report.ml
expect suites "compiler" -- lib/dlcheck/dl_check.ml
expect suites "errors" -- lib/dlcheck/dl_check.ml
expect suites "compiler" -- stdlib/datalog.march
expect suites "cap_conformance" -- test/cap_conformance/refuse_clock.march
expect suites "cap_conformance" -- test/run_cap_conformance.ml
expect suites "cap_conformance" -- stdlib/authority.march
expect dune "@forge/test/runtest" -- forge/lib/cmd_add.ml
expect dune "@forge/test/runtest" -- lib/fswalk/fswalk.ml
expect dune "@forge/test/runtest" -- forge/test/datalog/transcript.expected
expect dune "@forge/test/runtest" -- stdlib/datalog.march
expect suites "compiler" -- lib/fswalk/fswalk.ml
expect dune "@selfhost/runtest" -- selfhost/lexer.march
expect dune "@selfhost/runtest" -- lib/lexer/lexer.mll
expect dune "@selfhost/runtest" -- lib/ast/ast.ml
expect dune "@selfhost/runtest" -- lib/parser/parser.mly
expect dune "@selfhost/runtest" -- selfhost/gen/gen_tables.ml
expect dune "@selfhost/runtest" -- lib/wire/gen/gen_wire.ml
expect dune "@selfhost/runtest" -- lib/parser/selfhost_frontend.ml
expect dune "@selfhost/runtest" -- lib/format/format.ml
expect dune "@forge/test/runtest" -- lib/lint/lint.ml
expect dune "@selfhost/runtest" -- lib/errors/code.ml
expect dune "@selfhost/runtest" -- specs/lang/errors/then_keyword.md
expect dune "@forge/test/runtest" -- selfhost/format.march
expect suites "!compiler" -- selfhost/test/test_selfhost.ml
expect dune "@test/types-check" -- specs/lang/types/accept/t01_literals.march
expect checks "specs/lang/refine/check_refine.sh" -- specs/lang/refine/reject/k01_precondition.march
expect oracles "refine" -- specs/lang/refine/known-accepted.txt
expect suites "!ALL" -- specs/lang/refine/reject/k01_precondition.march
expect checks "specs/lang/refine/check_refine.sh" -- lib/refinecheck/refine_check.ml
expect dune "@test/bench_gate" -- bench/list_ops.march
expect dune "@test/bench_gate" -- test/test_bench_gate.ml

# Test modules resolve to the stanza that lists them in test/dune.
expect suites "codegen" -- test/test_trmc.ml
expect suites "compiler" -- test/test_cap_scope.ml
expect suites "authority" -- test/test_auth_rt.ml
expect suites "authority" -- test/run_authority.ml
expect suites "authority" -- runtime/march_runtime.c
expect suites "test_jit" -- test/test_jit.ml
expect suites "dep_grants" -- test/test_dep_grants.ml
expect suites "dep_grants" -- test/run_dep_grants.ml
expect suites "dep_grants" -- lib/caps/dep_grants.ml
expect suites "dep_grants" -- lib/parser/parse.ml
expect suites "dep_grants" -- bin/main.ml
expect suites "dep_grants" -- lib/typecheck/scoped_literal_check.ml
expect suites "dep_grants" -- test/dep_grants/apps/kind/main.march
expect suites "dep_grants" -- forge/lib/cmd_build.ml
expect suites "dep_grants" -- test/dep_grants/forge_e2e/forge.toml
expect suites "captures" -- lib/caps/capture_set.ml
expect suites "captures" -- test/test_capture_set.ml
expect suites "captures" -- test/run_captures.ml
expect suites "captures" -- test/captures/lambda_basic.march
expect suites "captures" -- lib/typecheck/capture.ml
expect suites "captures" -- lib/typecheck/capture_ty.ml
expect suites "captures" -- bin/capture_oracle.ml
expect suites "captures" -- lib/eval/eval_prim.ml
expect suites "captures" -- test/test_capture_oracle.ml
expect suites "captures" -- test/cap_conformance/capture_named_fn_value.march

# The FULL fallback: no rule, shared helpers, test wiring, the language corpus.
expect suites "ALL" -- lib/some_new_library/x.ml
expect suites "ALL" -- test/test_helpers.ml
expect suites "ALL" -- test/test_properties.ml
expect suites "ALL" -- test/dune
expect suites "ALL" -- dune-project
expect suites "ALL" -- specs/lang/golden/foo.march
expect oracles "ir refine types" -- dune-project
# One FULL file makes the whole plan FULL, however narrow the others are.
expect suites "ALL" -- lsp/lib/analysis.ml lib/some_new_library/x.ml

if [ "$fails" -eq 0 ]; then
  echo "test-affected: all $n cases passed."
  exit 0
fi
echo "test-affected: $fails of $n cases FAILED."
exit 1
