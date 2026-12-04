# A capture-set result fix carries to the wrappers that return the result (2026-12-03)

Found checking `forge fix` on bastion at 1c915ba (parent of its 0.9.0 migration), after
`specs/progress/2026-12-03-ocap-capture-fix-narrow-form.md`.

`Static.serve_with_config(cfg) : Conn -> Conn` got the right `capture_exceeds_signature` fix,
`((Conn needs ()) -> (Conn needs ()) needs IO.FileRead)`, but `Static.serve` and
`Static.serve_with_prefix` return its result through their own bare `Conn -> Conn`. A caller
sees a public function as its signature writes it, so the wrappers were clean while
`serve_with_config`'s result was bare and reported the same code once the fix was applied. The
fix verifier (`bin/fix_verify.ml`) counted one `capture_exceeds_signature` becoming two and
downgraded the fix to maybe-incorrect, so `forge fix` skipped it and the three signatures had
to be written by hand.

## Which option, and why

The todo offered two: (a) a result fix carries the same edit for every public function in the
file whose result is the fixed function's result, or (b) the verifier accepts a fix whose new
same-code diagnostics each carry a machine fix that verifies in the batch.

(a) was taken. The fix the verifier checks is then the whole edit that is applied: the set on
the plug and on its wrappers, judged by the same "fewer of this code, no more of any other"
rule as before. Nothing about the verifier is relaxed, so it never marks an edit
machine-applicable that it has not checked as one edit. (b) would mark a fix machine-applicable
on the strength of other diagnostics' fixes that only exist after it is applied. Whether a
batch applies them together depends on the caller (`forge fix` re-runs, an editor applies one
quick fix), and the verifier would have to model that cascade to be sure. A fix applied on its
own would leave the file with more errors than before.

## What changed

`lib/typecheck/capture.ml`:

- `store.sig_calls`: `call_named` records every call of a function with a written signature,
  as (callee, caller, the call's result type).
- `result_fix` records, in `result_fixed`, each bare-result fix that writes a set of scopes
  alone, with its result type as written, the text and the edit. A set naming a parameter's
  capture variable is not carried: a wrapper has no such variable.
- `carry_result_fixes` runs over the findings before they are returned. For each
  `capture_exceeds_signature` whose fix holds a recorded result edit, it collects the wrappers:
  the public functions (any nesting depth, so a wrapper of a wrapper too) whose result some
  recorded call's result reaches in the flow graph. A wrapper must also meet these conditions:
  - it is in the same file;
  - its bare result type is written the same (whitespace aside);
  - it has no `capture_exceeds_signature` of its own (its own fix would edit the same span).
  The fix then gets an `FMulti` with the same replace on each wrapper's result type, and a
  note naming the wrappers. The walk does not continue past a wrapper that does not qualify.

## Evidence

- `test/test_captures.ml`: "forge fix carries a plug's result fix to the wrappers that return
  it" runs `forge fix` on a plug, a wrapper returning its result directly (`serve`), one
  returning a closure that calls it (`serve_with_prefix`), a wrapper of a wrapper
  (`serve_default`) and a caller passing the result to a bare `halt(conn : Conn)`. It requires
  all four signatures in the narrow form and a clean check. Red with `lib/typecheck/capture.ml`
  reverted (`forge fix` leaves the source unchanged: the plug's fix is a guess), green with it.
- bastion at 1c915ba, `march --check-json lib/assets/static.march` with `lib` and depot on
  `MARCH_LIB_PATH`: `serve_with_config`'s fix is now one machine-applicable edit of all three
  `Static.serve*` result types (the migration's hand-written text). With it applied, the file
  has no diagnostic left, and the program's other capture findings are unchanged (5
  `capture_exceeds_signature` become 4; 2 `capture_into_pure` stay 2). `forge check` there
  runs the project's pinned 0.8.0 toolchain, so it cannot show this.
