# Checked purchase workflow

The example edits, submits, approves or declines, and issues one purchase request using integer minor units in one currency. Only the requester can edit or submit a draft, and the new or submitted amount must be positive. Submission freezes the amount, active policy version, and active limit. A different approver can decline a submitted request, or approve it when the amount is at or below the frozen limit. Rejection is terminal. Only a caller with the issuer role can issue an approved request. Issuance preserves the frozen fields and emits one intent with the request ID. Each denial preserves the request and emits zero intents.

The local demo provisions the requester, approver, and issuer authority before creating the actor. Edit, submit, approve, decline, and issue messages carry no identity, role, or limit fields. The adapter supplies live policy updates. Every request actor starts with a draft whose input contains only a request ID, requester, and amount. A real application supplies the authenticated principals and live policy at that boundary.

## Checked approval decision table

Each row starts after the preceding checks pass. When several checks fail, the first failed check determines the row. The table uses the frozen limit from the submitted request.

| Matching row | Outcome | Example |
| --- | --- | --- |
| Status is anything other than submitted | Denied | Draft with a missing role and an amount over the limit |
| Caller lacks the approver role | Denied | Submitted at the limit, called by a viewer |
| Caller is the requester | Denied | Requester with the approver role |
| Amount is zero or negative | Denied | Submitted zero amount supplied directly to the policy |
| Amount exceeds the frozen limit | Denied | Independent approver, one unit over the limit |
| All checks pass | Approved | Independent approver, exactly at the limit |

`approval_table_coverage` and `approval_table_exclusivity` prove that at least one and at most one row match for every combination of integer status, requester, amount, limit, and caller identity, and either value of the approver flag. `approval_table_agrees` proves that the approval row matches exactly when `can_approve`, the predicate used by `Workflow.step`, allows approval. The demo exercises all six rows. Regression tests require replayed counterexamples for a missing range, an overlap at the limit, and swapped outcomes. [Policy and proofs](src/approval_policy.march).

`approval_step_matches_table` proves that the `decision` field returned by `Workflow.step(before, principal, ApproveRequest)` equals the matching row's decision for every `WorkflowRequest` and `WorkflowPrincipal`. The table gives `1` for the approval row and `0` for every denial row. Two regressions overwrite only the returned decision with an unconditional denial or approval. The checker replays a counterexample for each, while the approval handler's state and effect proofs still pass. [Workflow proof](src/workflow.march).

`approval_step_matches_next_state` proves equality of the entire returned request with the table's expected request. The approval row sets the status to Approved and records the approver's identity and the frozen amount, limit, and policy version in the approval witness. It preserves the request ID, requester, and frozen fields. Every denial row returns the whole incoming request. `approval_step_has_no_intents` proves that the intent list is empty for all six rows. Regressions replay counterexamples for changing the request ID on either outcome and for returning an intent on either outcome. The other result guarantees still prove in each regression. [Workflow proofs](src/workflow.march).

`Workflow.approve` exposes those three guarantees on one opaque `WorkflowResult`. The strict client proves that `result.decision` equals the table decision and `result.next` equals the entire request prescribed by the table. It also proves that an eligible approval returns `1` and a self-approval attempt leaves the request unchanged. These client proofs use the checked contract and the table definitions. The runnable demo calls the same entry point and checks both outcomes, the entire next request, and the empty intent list. [Approval entry point](src/workflow.march), [strict client](src/main.march).

All six one-path lemmas proved with Z3 4.16.0 at March's default per-query limits of 3,000,000 steps for the initial query and 50,000 for the reflection retry. The proofs unfold the table, the approval predicate, and the real workflow step without relying on a trusted policy assumption. To inspect the named verdicts, run this from the repository root after building the compiler.

```sh
_build/default/bin/main.exe --check --refine-report-sites=all examples/verified_purchase_request/src/main.march
```

## Workflow witnesses

| Witness | Reply | Resulting request | Issuance intents |
| --- | --- | --- | --- |
| Eligible approver at the saved limit, with a lower limit in the live policy | Approved | Approved | 0 |
| Requester has the approver role and attempts self-approval | Denied | Submitted | 0 |
| Caller lacks the approver role | Denied | Submitted | 0 |
| Amount exceeds the saved limit by one unit | Denied | Submitted | 0 |
| Requester attempts to submit a zero amount | Denied | Draft | 0 |
| Request is still a draft | Denied | Draft | 0 |
| Draft, missing role, and amount over the limit | Denied | Draft | 0 |
| Repeat an approval that already succeeded | Denied | Approved | 0 |
| Requester submits a draft under version 1 with a 50,000 limit | Submitted | Submitted with version 1 and limit 50,000 | 0 |
| Anyone else submits the draft | Denied | Draft | 0 |
| Requester edits a positive draft from 49,000 to 50,000 | State changes | Draft with 50,000 | 0 |
| Requester tries to edit a submitted amount | State unchanged | Submitted with frozen amount | 0 |
| Requester tries to submit again after version 2 lowers the limit to 40,000 | Denied | Submitted with version 1 and limit 50,000 | 0 |
| Independent approver declines a submitted request | Rejected | Rejected, with no approval witness | 0 |
| Requester with the approver role tries to decline their own request | Denied | Submitted | 0 |
| Caller tries to approve or issue a rejected request | Denied | Rejected | 0 |
| Issuer tries to issue a submitted request | Denied | Submitted | 0 |
| Caller lacks the issuer role and tries to issue an approved request | Denied | Approved | 0 |
| Issuer issues approved request 7001 after the limit changed | Issued | Issued with version 1 and limit 50,000 | `[7001]` |
| Issuer retries request 7001 after issuance | Denied | Issued | 0 additional |

## Run from the repository root

```sh
dune build bin/main.exe
_build/default/bin/main.exe --check --guarantees examples/verified_purchase_request/src/main.march
_build/default/bin/main.exe examples/verified_purchase_request/src/main.march
dune exec test/test_refinecheck.exe -- test '^business-workflow$'
```

With the updated compiler on the Forge toolchain, run `(cd examples/verified_purchase_request && forge build && forge run)` for the native demo.

`approval_decision` has a checked result refinement in both directions. Its opaque body keeps the strict client in `src/main.march` dependent on the published contract. The actor proves the exact approval state transition. Submission copies the live version and limit into the snapshot. Policy updates preserve that snapshot, and approval reads it. The conformance cases send real actor messages and check the replies, resulting state, and effect sink.

The actor also checks an inductive approval invariant. Initialization starts a draft with no approval. Every handler preserves the rule that an approved or issued request carries an approval witness from an authorized independent approver for the same amount, policy version, and limit. The issued-request case reads that witness back after a policy change and a rejected retry. The proof tests reject booting directly into `Approved`, writing the live version into the approval witness, amending a submitted amount, and self-decline.

`issue_intents` proves that the successful result has length one and that its only element is the request ID. Every denial has length zero. A separate strict caller uses that contract. The actor proves the exact transition to issued and preserves the request ID and the frozen fields. The runtime decision table checks the caller's reply and the sink's received intents for early issuance, missing issuer authority, and retry. The effect sink is local and in memory. End-to-end retry safety for an external receiver would require durable storage and receiver idempotency.

`Workflow.step(request, principal, command)` is the pure entry point for edit, submit, approve, decline, and issue. Each mutating handler calls it once and stores `result.next`. Its `actor_effects` guarantee recomputes the expected step from the incoming state and specifies the exact ordered reply and cast attempts. For approval and issuance, the actor attempts one `RecordIssue` cast per intent in list order, then replies with the decision. The checker compares destinations, payloads, message constructors, and the original list. A wrong reply, dropped list, extra cast, duplicate batch, or wrong request ID fails this check independently of the state proof.

The workflow witnesses and pure replay exercise the runtime adapter and its local sink. Dropping the intent inside the shared pure step still satisfies the handler's effect guarantee and fails the independent issuance witness.

`receive_workflow` adds the caller-side proof. Its `@[local_delivery]`
specification compares the four caller replies and the sink's receipt log
against the corresponding `Workflow.step` results. The checker composes
correlated replies with the sink's actual one-item update and its FIFO
readback after a drain. The local model uses fresh, isolated actors with
default unbounded mailboxes and normally completing handlers. Each call
propagates `Err` with `let?`, so the proof covers the successful observation.
The demo exercises both a single received issuance intent and an empty log
when the issuer lacks authority.

## Recheck the approval rule

```sh
sh examples/verified_purchase_request/check-policy.sh
sh examples/verified_purchase_request/check-policy.sh --self-approval
sh examples/verified_purchase_request/check-policy.sh --always-deny
sh examples/verified_purchase_request/check-policy.sh --issuance
sh examples/verified_purchase_request/check-policy.sh --early-issue
```

The first command checks the standalone approval policy module. The second removes the self-approval check from a temporary copy of `can_approve`. Find `approval_status_decision` in the proof report and compare the requester and reviewer inputs. The interpreter replay shows that the mutated guard returns `1` when they match. The script keeps the copy at the printed path so you can paste the selected obligation's `Recheck` command. Set `MARCH_APPROVAL_COMPILER` to the absolute path of the compiler from this checkout to test local checker changes.

Use `march --proof-diagnostics src/main.march` when checking the application. Each failed proof report identifies the source span, path selector, expected condition, available source facts, and interpreter replay when one was confirmed. The printed `--recheck-proof` command focuses the proof report on that selector and repeats the full check from the same entry, with its imports and solver budget. The exit status still describes the full check. Run with `--proof-diagnostics-json` for NDJSON, including proved sites and per-query cache and solver details when available.

For a proved obligation, `trusted_dependencies` gives a set of named assumed contracts or cached stdlib lemmas sufficient to recheck it. Withholding these facts at admission also tests the proofs of intermediate contracts. `[]` means the obligation proved with all of those trust boundaries withheld. `null` means the report could not establish attribution. A focused `--recheck-proof` prints the same information with the trusted declarations' locations.

The always-deny control replays an eligible request whose mutated decision is `0`. This checks the other direction of the approval rule.

The last two commands check `IssuancePolicy.issue_intents` and exercise a mutation that ignores the approval status. In the measured run, that mutation made the solver undecided and the strict check rejected it. The actor effect regressions independently reject early or duplicate cast attempts introduced in the handler.

### Initial timing baseline

One checkout-compiler run on December 15, 2026 measured the workflow before the actor began storing the aggregate step result. It used a fresh temporary project with the shared stdlib verdict cache disabled. Each edit reused the same project's local cache.

| Check | Wall time |
| --- | ---: |
| First check | 6.24 s |
| Unchanged recheck | 0.22 s |
| Comment-only edit | 5.79 s |
| Self-approval edit through the replayed violation | 16.74 s |

The same isolated setup with `march --check --timings src/issuance_policy.march` gave the following issuance results. Phase times are the intervals from stdlib loading to inference and from inference to refinement.

| Issuance check | Wall time | Inference | Refinement |
| --- | ---: | ---: | ---: |
| First check | 4.57 s | 1.55 s | 0.76 s |
| Unchanged recheck, cache hit | 0.08 s | — | — |
| Comment-only edit | 4.35 s | 1.60 s | 0.47 s |
| Early-issue edit through the strict rejection | 6.32 s | 1.60 s | 2.05 s |

On December 19, the current aggregate workflow was checked from a fresh project with Z3 4.16.0 and the shared verdict cache disabled. Rechecks reused the project's local cache.

| Current workflow check | Wall time |
| --- | --- |
| Cold check | 7.52 s |
| Unchanged recheck | 0.31 s |
| Unrelated comment in the issuance policy | 4.52 s |
| Equivalent approval rule edit from `amount > 0` to `amount >= 1` | 3.93 s |
| Self-approval edit through the replayed violation | 7.34 s |

With per-site reporting enabled, the opaque approval contract and all four caller obligations proved in a 5.48 s cold check and a 2.86 s warm recheck. An edit that made the underlying step always deny invalidated the callee and caller proofs in 3.08 s. The step's decision lemma replayed the eligible request as a counterexample.

### Solver stability

```sh
python3 examples/verified_purchase_request/check-stability.py --stability 10
```

The runner checks the strict application with Z3 seeds 0 through 9 by default. Each run uses a fresh project and solver, with the shared verdict cache disabled. The runner compares the proved user obligations and reports the maximum sampled solver resource count for each stage. Those resource counts include the stdlib checks.

On Z3 4.16.0, all ten runs proved the same 48 user obligations, including the opaque approval contract and its caller proofs. The largest sampled resource counts were 251,975 in the main stage and 4,613 in the reflection stage, against limits of 3,000,000 and 50,000 respectively. A regression checks that a one-step solver budget leaves the approval rule unverified.
