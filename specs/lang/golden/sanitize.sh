#!/usr/bin/env bash
# AddressSanitizer gate over two corpora (see ../core-march.md §5).
# Compiles each program with MARCH_SANITIZE=1 and asserts a clean exit plus no
# sanitizer report — the standing guard against RC/UAF regressions.
# Exit 0 iff every program in every corpus runs clean under ASAN.
#
#   MARCH_BIN=/path/to/main.exe specs/lang/golden/sanitize.sh
# (defaults MARCH_BIN to _build/default/bin/main.exe relative to the repo root)
#
# The two corpora, kept SEPARATE in the output so a failure names its source:
#
#   golden — every specs/lang/golden/*.march. The RC-heavy core-language
#            programs; swept wholesale because the whole directory is, by
#            construction, deterministic and terminating.
#
#   native — a CURATED, EXPLICITLY-NAMED subset of test/native/*.march covering
#            the SIMD / NativeArray-narrow-width / array-backed-Bytes lowerings.
#            These have real CI coverage via `dune runtest` on both OSes, but
#            until 2026-08-20 no sanitizer had ever compiled them: the golden
#            corpus contains zero SIMD/NativeArray/Bytes programs, so every
#            raw-memory path in that area (native <4 x float> loads/stores,
#            narrow-width i8/i16/i32 element access, Bytes' array backing) was
#            outside the only ASAN gate the project runs.
#
# WHY A CURATED LIST AND NOT NEW GOLDENS
# --------------------------------------
# The obvious fix — drop a few SIMD programs into specs/lang/golden/ and let the
# existing glob pick them up — has blast radius well beyond ASAN, because this
# directory is NOT just the ASAN corpus:
#
#   * specs/lang/golden IS the cross-compile oracle corpus. In cross mode
#     test/test_oracle.ml narrows its sweep to examples/ + specs/lang/golden/,
#     so anything landing here is also cross-compiled to linux/amd64 and
#     differentially compared against the native run. A SIMD program would drag
#     arm64-vs-x86_64 vector codegen differences into that diff — a separate
#     project, not a sanitizer change.
#   * specs/lang/golden/INDEX.md pins the corpus count and scripts/check-docs.sh
#     Check C enforces it, so an addition here reddens doc-lint until the count
#     is updated in lockstep.
#
# So the SIMD/NativeArray programs stay where they are and this gate reaches out
# to them by name. The repo already has this exact pattern: test/test_oracle.ml
# pulls a `test_native_allowlist` of individually-named test/native/ programs
# into its sweep for the same reason. An explicit list, NOT a glob over
# test/native — that directory holds 165 fixtures including deliberately
# non-terminating, panic-asserting, FFI-shim and --target js programs.
#
# Please do not "simplify" either corpus back into a single glob.
#
# TIMEOUTS. The per-program wall-clock guard is a HANG backstop, not a
# performance budget — it exists so a non-terminating program fails loudly
# instead of eating the job's 30-minute ceiling. Both corpora use 25s, which is
# enormous headroom: measured 2026-08-20 under ASAN on linux/arm64, the slowest
# curated native program runs in 0.06s and the whole sweep's cost is COMPILE
# time, not run time. That headroom is only true because the two multi-million-
# iteration leak probes are excluded (see below) — re-add one and this bound
# becomes the thing that fails, so exclude heavy probes rather than raising it.
#
# WHAT THIS GATE DOES NOT CATCH. ASAN_OPTIONS sets detect_leaks=0 below, so this
# is a use-after-free / out-of-bounds / UBSan gate, NOT leak coverage. Leaks in
# this area are guarded separately by the live_allocs() probes in test/native
# (simd_leak_probe.march, native_arr_fold_leak_probe.march), which assert an
# exact live-object count and need no sanitizer.

set -u
here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/../../.." && pwd)"
bin="${MARCH_BIN:-$root/_build/default/bin/main.exe}"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# keep <path>...: copy a failure's files (the ASan binary, its output, its
# compile log) to $MARCH_EVIDENCE_DIR/sanitize/ before $work is removed. CI
# sets the variable (scripts/ci-evidence.sh) and uploads the directory when the
# job fails; unset, this does nothing.
keep() {
  [ -n "${MARCH_EVIDENCE_DIR:-}" ] || return 0
  mkdir -p "$MARCH_EVIDENCE_DIR/sanitize"
  local p
  for p in "$@"; do
    if [ -e "$p" ]; then cp -R "$p" "$MARCH_EVIDENCE_DIR/sanitize/" 2>/dev/null || true; fi
  done
}

if [ ! -x "$bin" ]; then
  echo "march binary not found at $bin — build it (dune build bin/main.exe) or set MARCH_BIN" >&2
  exit 2
fi

if [ "$(uname -s)" = "Darwin" ] && pgrep -qf 'com\.crowdstrike\.falcon\.Agent' 2>/dev/null; then
  echo "SKIP: CrowdStrike Falcon (EndpointSecurity system extension) detected on this Mac." >&2
  echo "Falcon's syscall interception hangs ASAN's shadow-memory mmap setup on every binary," >&2
  echo "even a no-op 'printf' program — this is environmental, not a golden regression." >&2
  echo "Run this gate on a host without Falcon (e.g. CI, or ci/Dockerfile.ubuntu) instead." >&2
  echo "*** 0 programs compiled, 0 run — this is a SKIP, not a pass. ***" >&2
  exit 0
fi

export ASAN_OPTIONS="detect_leaks=0:halt_on_error=1"
export MARCH_STDLIB="${MARCH_STDLIB:-$root/stdlib}"

# ── Curated test/native subset ────────────────────────────────────────────
# Every program here is deterministic, terminating, self-contained (no
# MARCH_LIB_PATH, no capability grant beyond what it declares itself) and exits
# 0 — all four are required by the runner below, which treats any non-zero exit
# as a failure. Each was confirmed to compile and run clean uninstrumented
# before being added.
#
# DELIBERATELY EXCLUDED from test/native's SIMD/NativeArray/Bytes fixtures, so
# the next person does not re-add them and get a red gate:
#   * simd_bounds_panic, simd_lane_panic, native_arr_map2_inline_length_panic —
#     these assert a runtime panic, i.e. a NON-ZERO exit by design. The runner
#     below cannot express "expected to abort", and weakening it to accept
#     non-zero exits would blind it to the crashes it exists to catch.
#   * simd_leak_probe (~2,000,000 calls), native_arr_fold_leak_probe
#     (2 x 4,000,000-element folds) — multi-million-iteration probes that blow
#     the wall-clock budget under ASAN's 2-20x slowdown. They are live_allocs()
#     LEAK probes, and detect_leaks=0 is set above, so ASAN would add nothing
#     to what they already assert. They keep their own `dune runtest` coverage.
#   * peak_rss — allocates a 64,000,000-element u8 array and asserts an RSS
#     band. ASAN's shadow memory and redzones invalidate that band by
#     construction.
native_curated=(
  # actor record ownership: a running actor holds its own reference, and
  # every pid-producing builtin returns an owned one. Both were use-after-frees
  # only ASAN saw (specs/progress/2026-09-14-live-actor-freed-by-dropping-its-last-pid.md,
  # …/2026-09-14-pid-ownership-settled-send-borrows-self-owned.md).
  actor_enumeration
  # array-backed Bytes
  bytes_u8_bridge
  closure_param_shadows_import
  # closure environments: who releases a lambda's captures, and when. Every one
  # of these guarded a release that was wrong in one direction or the other
  # (specs/progress/2026-09-13-closure-environment-released.md,
  # …/2026-09-14-closure-calls-consume-their-arguments.md,
  # …/2026-09-15-closure-captures-released-by-the-hof-loop.md). They are
  # 5,000-iteration probes, not the multi-million ones excluded above.
  closure_capture_release_probe
  # a closure matching a captured value and handing the pattern's fields to a
  # borrowing builtin in tail position: the capture was released before the
  # builtin read them (HttpServer.tls, str_dup). macOS printed the right
  # values; only ASAN saw it
  # (specs/progress/2026-11-06-closure-borrowed-tail-call-uaf.md).
  closure_borrowed_tail_call_probe
  # RingBuf's reference-count contract on its one unrestricted path, a user
  # record's field: the owned, rc-neutral ring_buf_* builtins must leave
  # live_allocs() flat and free every pair shell exactly once (Part C, Phase
  # C2, specs/progress/2026-10-06-ring-buf-always-linear.md).
  ring_buf_record_leak_probe
  closure_capture_hof_loop_probe
  closure_call_arg_ownership_probe
  # `fn _ -> e` called as a `() -> R` thunk: the apply function released its
  # unset unit parameter
  # (specs/progress/2026-12-22-unit-lambda-param-released.md).
  unit_lambda_param
  # an `if` whose two sides disagree about a heap value: the release on the dead
  # side was missing entirely until 2026-09-16
  # (specs/progress/2026-09-16-if-else-drops-the-dead-side.md). It is here for
  # the OTHER direction — a release that fires on a path where the value is
  # still owned elsewhere is a use-after-free, and detect_leaks=0 means the
  # probe's own flat assertions are what cover the leak half.
  if_branch_dead_value_probe
  # a sorted insert into a list of pairs: the else arm released the list cell
  # ahead of dup'ing a string borrowed from inside it. ASAN is what named this
  # use-after-free, so it is the gate the fix has to keep passing
  # (specs/2026-09-18-perceus-releases-a-parent-before-its-borrowed-child.md).
  perceus_borrowed_child_release
  # the Msgpack/actor/socket program whose guard-page crash is why the
  # closure deep-drop gate exists at all
  node_discovery
  # an erased `record_get` read is niche-encoded, but the Option('a) drop
  # assumed a boxed Some cell and released the payload twice. Only ASAN saw
  # it: the golden kept passing because the freed cell was not reused in time
  # (specs/progress/2026-10-06-record-get-erased-option-drop.md,
  # …/2026-10-04-record-erased-field-repr-uaf.md)
  record_erased_field_repr
  erased_option_read
  # NativeArray: narrow widths, fold, map/map2, and the inline-loop lowerings
  native_arr_fold
  # the two length-independent Float boxes at a fold_float call boundary,
  # released 2026-09-16; here for the double-free direction, since the release
  # is new on paths that never had one
  native_arr_fold_boundary_box_probe
  native_arr_map2
  native_arr_map2_inline
  native_arr_map_closure_abi
  native_arr_map_inline_capture
  native_arr_map_inline_float_box_reuse
  native_arr_map_inline_reuse
  native_arr_map_inline_unboxed
  native_arr_map_inline_vectorize
  native_arr_narrow
  native_arr_narrow_inline
  float_arr_list_boxing
  # SIMD
  simd_actor_msg
  simd_fma_fuzz
  simd_mutual_tco
  simd_nested_closure_acc
  simd_poly_eq
  simd_residency
  simd_to_string
  simd_vector_core
  simd_vector_escape_arg
  simd_vector_mem
)

# Resolve the curated names to paths. A name that no longer resolves is a HARD
# ERROR, not a silent skip: a fixture rename must not quietly shrink this gate
# to nothing while it keeps reporting green. (test/test_oracle.ml's sibling
# allowlist filters missing entries instead — correct for a differential sweep
# that reports per-file verdicts, wrong for a pass/fail gate.)
native_files=()
missing=()
for b in "${native_curated[@]}"; do
  p="$root/test/native/$b.march"
  if [ -f "$p" ]; then native_files+=("$p"); else missing+=("$b"); fi
done
if [ ${#missing[@]} -ne 0 ]; then
  echo "ERROR: curated test/native fixtures no longer exist: ${missing[*]}" >&2
  echo "Update native_curated in $0 (a rename must not silently shrink this gate)." >&2
  exit 2
fi

unwind_files=()
for b in handler_unwind kill_shapes kill_replies; do
  unwind_files+=("$root/test/native/$b.march")
  [ -f "$root/test/native/$b.march" ] || { echo "ERROR: test/native/$b.march is gone; update $0" >&2; exit 2; }
done

# ── Curated test/cap_conformance subset: caught panics under a frame ──────
# A panic caught inside scoped functions is the one place the authority
# slot's counts are adjusted by the runtime alone (march_cap_unwind): the
# catcher puts back the cell it was entered under while the frames above it
# never ran their restores. A count one too low there frees a cell the code
# after the catch still runs under. test/run_cap_conformance.ml pins these
# programs' output on every engine; this leg is what would see the free.
# Same rules as native_curated: exits 0, needs no header (GRANT, DEP).
cap_curated=(
  panic_caught_mortal_mark
  panic_caught_restores_authority
  restrict_panic_caught_restores
  panic_caught_try_call
  on_stop_panic_in_frame
  observer_panic_in_frame_restores
)
cap_files=()
missing=()
for b in "${cap_curated[@]}"; do
  p="$root/test/cap_conformance/$b.march"
  if [ -f "$p" ]; then cap_files+=("$p"); else missing+=("$b"); fi
done
if [ ${#missing[@]} -ne 0 ]; then
  echo "ERROR: curated test/cap_conformance fixtures no longer exist: ${missing[*]}" >&2
  echo "Update cap_curated in $0 (a rename must not silently shrink this gate)." >&2
  exit 2
fi

total_pass=0; total_fail=0; total_ran=0

# sweep <label> <timeout-seconds> <file>...
# Compiles and runs each file under ASAN. Every result line is prefixed with the
# corpus label so a failure says which corpus it came from.
sweep() {
  local label="$1" tmo="$2"; shift 2
  local pass=0 fail=0 f b tag rc
  for f in "$@"; do
    b="$(basename "$f" .march)"
    tag="$label/$b"
    # A fixture whose header says `-- compile-flags: --stdlib-source` (it drives
    # the @[stdlib_internal] cluster plumbing, ocap phase 2 task 9) compiles as
    # a stdlib source, like test/dune's rule for it.
    local sflag
    sflag="$(sed -n '1,5s/^-- compile-flags: \(--stdlib-source\)\( .*\)\{0,1\}$/\1/p' "$f" | head -1)"
    if ! MARCH_SANITIZE=1 "$bin" --compile $sflag "$f" -o "$work/$label-$b.bin" \
         >"$work/$label-$b.clog" 2>&1; then
      echo "  [$tag] COMPILE FAIL"; sed 's/^/    /' "$work/$label-$b.clog"
      keep "$work/$label-$b.clog"
      fail=$((fail+1)); continue
    fi
    perl -e 'alarm shift; exec @ARGV' "$tmo" "$work/$label-$b.bin" \
      >"$work/$label-$b.out" 2>"$work/$label-$b.err"; rc=$?
    if [ $rc -ne 0 ] || grep -qiE "AddressSanitizer|runtime error:|LeakSanitizer" "$work/$label-$b.err"; then
      echo "  [$tag] SANITIZER FAIL (rc=$rc)"; sed 's/^/    /' "$work/$label-$b.err"
      keep "$work/$label-$b.bin" "$work/$label-$b.out" "$work/$label-$b.err" "$work/$label-$b.clog"
      fail=$((fail+1))
    else
      echo "  [$tag] CLEAN"; pass=$((pass+1))
    fi
  done
  echo "=== $label sanitize: $pass clean, $fail failed (of $# programs) ==="
  total_pass=$((total_pass+pass)); total_fail=$((total_fail+fail)); total_ran=$((total_ran+$#))
}

# ── Hot reload: a reclaimed version's closures (test/hcr_closure_pin) ─────
# A --hot-reload base plus four --compile-so patches deployed in process, then
# a call of closures the first patch built after the 3-version ring reclaimed
# it. Not a single-file program, so the sweep above cannot build it; the
# fixture's own script does, with MARCH_SANITIZE=1 for the base and every
# patch. Its stdout must still match the plain test/dune rule's expected file.
# specs/progress/2026-10-13-hcr-reclaimed-patch-unmaps-live-closure-code.md
# test/hcr_kill_parked is the same kind of fixture: handlers killed while
# parked in a patch's code, with cleanup pads in the base, the patch, both and
# neither.
hcr_leg() {
  local n="$1" d="$root/test/$1" o="$work/$1"
  if MARCH_SANITIZE=1 bash "$d/run.sh" "$bin" "$o" >"$work/$n.log" 2>&1 \
     && diff -q "$work/$n.log" "$d/expected" >/dev/null \
     && ! grep -qiE "AddressSanitizer|runtime error:|LeakSanitizer" "$work/$n.log" "$o/run.err"; then
    echo "  [hcr/$n] CLEAN"; total_pass=$((total_pass+1))
  else
    echo "  [hcr/$n] SANITIZER FAIL"; sed 's/^/    /' "$work/$n.log"
    keep "$work/$n.log" "$o"
    total_fail=$((total_fail+1))
  fi
  total_ran=$((total_ran+1))
}

# SANITIZE_TWO_NODE_ONLY=1 skips the golden and native sweeps, for the CI
# shards after the first: shard 1 runs them plus its two-node slice, the
# others only their slice (see SANITIZE_TWO_NODE_SHARD below).
if [ "${SANITIZE_TWO_NODE_ONLY:-0}" = 1 ]; then
  echo "golden + native + cap sweeps skipped (SANITIZE_TWO_NODE_ONLY=1)"
else
  sweep golden 25 "$here"/*.march
  echo
  sweep native 25 "${native_files[@]}"
  echo
  sweep cap 25 "${cap_files[@]}"
  echo
  # Handlers killed while parked, and caught panics: what the cleanup pads
  # release (lib/tir/unwind.ml). A pad that releases a reference its frame no
  # longer holds is a use-after-free that the plain runs can miss: the bundled
  # allocator hid one. Both modes that emit pads; kill_replies kills 4000
  # actors, hence the longer limit.
  MARCH_UNWIND=stop sweep unwind-stop 120 "${unwind_files[@]}"
  MARCH_UNWIND=all sweep unwind-all 120 "${unwind_files[@]}"
  echo
  hcr_leg hcr_closure_pin
  hcr_leg hcr_kill_parked
fi

# ── Corpus 3: the two-node scenarios ──────────────────────────────────────
# Two compiled programs as two OS processes over a real socket, with a fault
# applied from outside (scripts/two-node.sh). They are the ONLY fixtures that
# exercise ownership across the actor plane and a live connection, and that is
# not a theoretical distinction: on 2026-09-16 a closure deep drop released a
# node id that the members Map still owned, and BOTH corpora above swept clean
# while `two-node[skew]` died. This corpus is that gate
# (specs/progress/2026-09-15-closure-captures-released-by-the-hof-loop.md).
#
# Slower than the per-program sweeps (two processes, real timeouts, ASAN's
# 2-20x), so each scenario gets its own generous deadline via the harness's own
# TWO_NODE_TIMEOUT rather than the `perl alarm` the sweep() helper uses.
# A scenario may exit 3 when a required host capability is absent (partition,
# iptables) or when it explicitly declines an ASan run. That is reported as a
# reasoned SKIP, not as a pass — the count at the end is what says whether this
# gate ran.
#
# SANITIZE_TWO_NODE_SHARD=K/N sweeps only shard K of N (scripts/two-node.sh
# --list K/N), for splitting this corpus across CI jobs; unset, all of it.
two_node_sweep() {
  local pass=0 fail=0 skip=0 s rc list skip_reason
  # Captured, not looped over inline: `for s in $(...)` ignores a failing
  # --list and the sweep would quietly cover zero scenarios.
  list=$("$root/scripts/two-node.sh" --list "${SANITIZE_TWO_NODE_SHARD:-1/1}") \
    || { echo "ERROR: scripts/two-node.sh --list failed" >&2; exit 2; }
  # Compile every node up front, TWO_NODE_JOBS at a time, so the serial loop
  # below only runs scenarios. Compiling is most of a scenario's time, and the
  # parallel part ends before any scenario's deadline starts. A node that
  # fails here is compiled again by its scenario, which reports the error.
  # MARCH_SANITIZE=1 is part of the prebuilt stamp, so these are ASan builds.
  # $list unquoted: one word per scenario.
  # shellcheck disable=SC2086
  MARCH_BIN="$bin" MARCH_SANITIZE=1 \
    "$root/scripts/two-node.sh" --precompile "$work/two-node-prebuilt" $list
  for s in $list; do
    MARCH_BIN="$bin" MARCH_SANITIZE=1 TWO_NODE_TIMEOUT="${TWO_NODE_ASAN_TIMEOUT:-240}" \
    TWO_NODE_PREBUILT="$work/two-node-prebuilt" \
      "$root/scripts/two-node.sh" "$s" >"$work/two-node-$s.log" 2>&1; rc=$?
    if [ $rc -eq 3 ]; then
      skip_reason=$(sed -n '/[^[:space:]]/h; ${g;p;}' "$work/two-node-$s.log")
      if [ -n "$skip_reason" ]; then
        echo "  [two-node/$s] SKIP ($skip_reason)"
      else
        echo "  [two-node/$s] SKIP (scenario exited 3 without a reason)"
      fi
      skip=$((skip+1))
    elif [ $rc -ne 0 ] || grep -qiE "AddressSanitizer|runtime error:" "$work/two-node-$s.log"; then
      echo "  [two-node/$s] SANITIZER FAIL (rc=$rc)"; sed 's/^/    /' "$work/two-node-$s.log"
      # The scenario's own work directory (node binaries and output) is left
      # in $TMPDIR by two-node.sh; `ci-evidence.sh collect` picks it up.
      keep "$work/two-node-$s.log"
      fail=$((fail+1))
    else
      echo "  [two-node/$s] CLEAN"; pass=$((pass+1))
    fi
  done
  echo "=== two-node sanitize: $pass clean, $fail failed, $skip skipped ==="
  total_pass=$((total_pass+pass)); total_fail=$((total_fail+fail))
  total_ran=$((total_ran+pass+fail))
}

echo
two_node_sweep

# Report the program count explicitly. A green exit code alone is NOT evidence
# this gate ran: the Darwin/Falcon branch above exits 0 having compiled nothing,
# and a glob that matches no files would too. Judge by the count, not the code.
echo
echo "=== sanitize TOTAL: $total_ran programs swept — $total_pass clean, $total_fail failed ==="
[ $total_ran -gt 0 ] || { echo "ERROR: swept 0 programs — the gate is vacuous." >&2; exit 2; }
[ $total_fail -eq 0 ]
