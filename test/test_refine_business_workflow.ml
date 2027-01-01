module U = Test_refine_unfold

type sources = { policy : string; issuance : string; workflow : string; adapter : string; caller : string }

let sources () =
  let dir = "examples/verified_purchase_request/src" in
  let staged = Filename.concat (Filename.dirname Sys.executable_name) ("../" ^ dir) in
  let dir = if Sys.file_exists staged then staged else dir in
  let read file = In_channel.with_open_bin (Filename.concat dir file) In_channel.input_all in
  { policy = read "approval_policy.march"; issuance = read "issuance_policy.march"; workflow = read "workflow.march";
    adapter = read "approval.march"; caller = read "main.march" }

let run ?args { policy; issuance; workflow; adapter; caller } =
  U.run_lib ?args ~lib:[("approval_policy.march", policy); ("issuance_policy.march", issuance); ("workflow.march", workflow);
                      ("approval.march", adapter)] caller

let expect_fragment out fragment =
  if not (U.contains out fragment) then Alcotest.failf "expected %S in:\n%s" fragment out

let proved out obligation =
  let rows = U.lines out |> List.filter (fun line ->
    U.contains line ("\tpostcondition\t" ^ obligation ^ "\t")) in
  if rows = [] || List.exists (fun row -> not (String.starts_with ~prefix:"proved\tuser\t" row)) rows then
    Alcotest.failf "expected all return paths for %s to prove:\n%s" obligation out

let violated out obligation =
  if not (List.exists (fun line -> String.starts_with ~prefix:"violated\tuser\t" line &&
    U.contains line ("\tpostcondition\t" ^ obligation ^ "\t")) (U.lines out)) then
    Alcotest.failf "expected %s to be violated:\n%s" obligation out

let refuted_lemma out lemma =
  if not (List.exists (fun line ->
    U.contains line ("the lemma `" ^ lemma ^ "` is false:") &&
    U.contains line "[refinement_violated]") (U.lines out)) then
    Alcotest.failf "expected a replayed counterexample for %s:\n%s" lemma out

let rejected out obligation =
  let unchecked = List.exists (fun line ->
    (U.contains line "\treflect-fuel\t" || U.contains line "\tsolver-undecided\t") &&
    String.starts_with ~prefix:"skip\tuser\t" line &&
    U.contains line ("\tpostcondition\t" ^ obligation ^ "\t")) (U.lines out) in
  if unchecked then expect_fragment out "[refinement_unverified]"
  else violated out obligation

let replace_once ~target ~replacement source =
  let lines = String.split_on_char '\n' source in
  match List.filter (String.equal target) lines with
  | [_] ->
      lines
      |> List.map (fun line -> if line = target then replacement else line)
      |> String.concat "\n"
  | _ -> Alcotest.failf "expected one mutation site for %S" target

let proof_rows out =
  U.lines out |> List.filter_map (fun line ->
    if String.starts_with ~prefix:"{\"selector\":" line then Some (Yojson.Safe.from_string line)
    else None)

let proof_string key row = Yojson.Safe.Util.(row |> member key |> to_string)

let check_reported_command command =
  let output = Filename.temp_file "proof-recheck" ".log" in
  Fun.protect ~finally:(fun () -> Sys.remove output) (fun () ->
    let rc = Test_helpers.Sys.command (Printf.sprintf "HOME=%s sh -c %s > %s 2>&1"
      (Filename.quote (Lazy.force U.home)) (Filename.quote command) (Filename.quote output)) in
    rc, In_channel.with_open_bin output In_channel.input_all)

let guard = "    status == 1 && is_approver && who != requester && amount > 0 && amount <= limit"
let over_limit_row = "      over_limit: positive && amount > limit,"
let approved_row = "      approved: positive && amount <= limit }"
let table_obligations = ["approval_table_coverage"; "approval_table_exclusivity"; "approval_table_agrees"]
let approval_step_obligations =
  ["approval_step_matches_table"; "approval_step_matches_next_state"; "approval_step_has_no_intents"]
let approval_caller_obligations =
  ["checked_approval_decision"; "checked_approval_next"; "checked_eligible_approval"; "checked_self_approval"]
let approval_reply = "      Actor.reply(reply_to, approval.decision)"
let approval_casts = "      List.each(approval.intents, fn id -> Actor.cast(state.effects, RecordIssue(id)))"
let issue_casts = "      List.each(issuance.intents, fn id -> Actor.cast(state.effects, RecordIssue(id)))"
let success = "purchase workflow replies, state, and effects passed"

let replayed out ~returned =
  let suffix = Printf.sprintf ") returns %d." returned in
  if not (List.exists (fun line -> String.starts_with ~prefix:"but approval_status_decision(" line &&
    String.ends_with ~suffix line) (U.lines out)) then
    Alcotest.failf "expected the replayed approval decision to return %d:\n%s" returned out

let policy_rejects name replacement ~returned =
  U.gated name (fun () ->
    let src = sources () in
    let policy = replace_once ~target:guard ~replacement src.policy in
    let out = U.run policy in
    violated out "approval_status_decision";
    replayed out ~returned)

let table_rejects name ~mutate ~failing_lemma =
  U.gated name (fun () ->
    let out = U.run (mutate (sources ()).policy) in
    refuted_lemma out failing_lemma;
    table_obligations
    |> List.filter (fun lemma -> lemma <> failing_lemma)
    |> List.iter (proved out))

let approval_step_rejects ?(also_proved = []) name ~replacement ~failing_lemma =
  U.gated name (fun () ->
    let src = sources () in
    let workflow = replace_once ~target:"        outcome(allowed, before, accepted, Nil)"
      ~replacement src.workflow in
    let out = run { src with workflow } in
    refuted_lemma out failing_lemma;
    List.iter (proved out) (table_obligations @ also_proved);
    approval_step_obligations
    |> List.filter (fun lemma -> lemma <> failing_lemma)
    |> List.iter (proved out))

let approval_decision_rejects name ~decision =
  approval_step_rejects name ~failing_lemma:"approval_step_matches_table"
    ~also_proved:["PurchaseRequest.ApplyApproval.ensures"; "PurchaseRequest.ApplyApproval.effects"]
    ~replacement:(Printf.sprintf
      "        let result = outcome(allowed, before, accepted, Nil)\n        { result with decision: %d }" decision)

let adapter_rejects name ~target ~handler ~replacement diagnostic =
  U.gated name (fun () ->
    let src = sources () in
    let adapter = replace_once ~target ~replacement src.adapter in
    let checked = run { src with adapter } in
    let name = "PurchaseRequest." ^ handler in
    proved checked (name ^ ".ensures");
    expect_fragment checked ("cannot verify actor_effects on `" ^ name ^ "`: " ^ diagnostic);
    expect_fragment checked ("\tactor-effect-unproved\tpostcondition\t" ^ name ^ ".effects\t"))

let workflow_rejects name ~target ~replacement obligation =
  U.gated name (fun () ->
    let src = sources () in
    let workflow = replace_once ~target ~replacement src.workflow in
    rejected (run { src with workflow }) obligation)

let opaque_caller_rejects name ~target ~replacement obligation =
  U.gated name (fun () ->
    let src = sources () in
    let caller = replace_once ~target ~replacement src.caller in
    let out = run { src with caller } in
    proved out "approve";
    List.iter (proved out) (List.filter ((<>) obligation) approval_caller_obligations);
    rejected out obligation)

let delivery_rejects name ~target ~replacement diagnostic =
  U.gated name (fun () ->
    let src = sources () in
    let adapter = replace_once ~target ~replacement src.adapter in
    let checked = run { src with adapter } in
    proved checked "PurchaseRequest.ApplyIssue.effects";
    proved checked "EffectSink.RecordIssue.effects";
    expect_fragment checked ("cannot verify local_delivery on `receive_workflow`: " ^ diagnostic);
    expect_fragment checked ("\tactor-effect-unproved\tpostcondition\treceive_workflow.delivery\t"))

let reply_fixture body =
  {|mod CheckReply do
  cap verified
  pfn also_reply(reply_to: Reply(Int)) : Unit do
    Actor.reply(reply_to, 0)
    ()
  end
  actor Mail do
    state { count: Int }
    init { count: 0 }
    on Read(_forwarded: Int, primary: Reply(Int), alternate: Reply(Int))
      ensures actor_effects(do
        Actor.reply(primary, state.count)
        Actor.reply(alternate, state.count)
      end)
    do
|} ^ body ^ {|      state
    end
  end
end
|}

let ordered_delivery_fixture =
  {|mod BatchDelivery do
  cap verified
  needs IO.Console
  type BatchObservation = { decision: Int, received: List(Int) }

  actor BatchSink do
    state { received: List(Int) }
    init { received: Nil }
    on ReadReceipt(reply_to: Reply(List(Int)))
      ensures actor_effects(Actor.reply(reply_to, List.reverse(state.received)))
    do
      Actor.reply(reply_to, List.reverse(state.received))
      state
    end
    on CaptureIntent(item: Int) ensures actor_effects(()) do
      { received: Cons(item, state.received) }
    end
  end

  actor BatchProducer do
    state { items: List(Int), sink: Pid({ received: List(Int) }) }
    init(items: List(Int), sink: Pid({ received: List(Int) })) { items: items, sink: sink }
    on Deliver(reply_to: Reply(Int))
      ensures actor_effects(do
        List.each(state.items, fn item -> Actor.cast(state.sink, CaptureIntent(item)))
        Actor.reply(reply_to, 7)
      end)
    do
      List.each(state.items, fn item -> Actor.cast(state.sink, CaptureIntent(item)))
      Actor.reply(reply_to, 7)
      state
    end
  end

  @[local_delivery({ decision: 7, received: items })]
  fn deliver(items: List(Int)) : Result(BatchObservation, Actor.CallFailure) do
    let sink = spawn(BatchSink)
    let producer = spawn(BatchProducer, items, sink)
    let? decision = Actor.call(producer, Deliver, 5000)
    run_until_idle()
    let? received = Actor.call(sink, ReadReceipt, 5000)
    Ok({ decision: decision, received: received })
  end

  fn main() : Unit needs IO.Console do
    match deliver([2, 1, 2]) do
      Ok(r) ->
        Test.assert_true(r.decision == 7 && r.received == [2, 1, 2], "ordered repeated intents")
        println("ordered batch received")
        ()
      Err(_) -> Test.assert_true(false, "batch delivery failed")
    end
  end
end
|}

let tests =
  [ U.gated "strict caller and actor prove their guarantees over the shared step" (fun () ->
      let src = sources () in
      let out = run src in
      List.iter (proved out) (table_obligations @ approval_step_obligations);
      proved out "approve";
      List.iter (fun name ->
        proved out name;
        List.iter (fun row ->
          if U.contains row ("\tpostcondition\t" ^ name ^ "\t") &&
             (U.contains row "Workflow.step" || U.contains row "Workflow.approve") then
            Alcotest.failf "caller unfolded the approval implementation: %s" row) (U.lines out))
        approval_caller_obligations;
      List.iter (proved out)
        ["approval_decision"; "eligible"; "self_approval"; "zero_amount"; "issue_intents";
         "eligible_issuance"; "blocked_issuance"; "approval_status_decision"; "PurchaseRequest.init";
         "receive_workflow.delivery"];
      List.iter (fun handler ->
        let name = "PurchaseRequest." ^ handler in
        proved out name;
        proved out (name ^ ".ensures"))
        ["ApplyApproval"; "InspectStatus"; "ApplySubmission"; "InspectSnapshot"; "ApplyIssue";
         "InspectApprovalWitness"; "ApplyDecline"; "AmendDraft"; "UpdateLivePolicy"];
      List.iter (fun handler -> proved out ("PurchaseRequest." ^ handler ^ ".effects"))
        ["ApplyApproval"; "ApplySubmission"; "ApplyIssue"; "ApplyDecline"; "AmendDraft"];
      expect_fragment (run ~args:"" src) success);
    opaque_caller_rejects "projecting the opaque decision cannot prove the opposite outcome"
      ~target:"    : {Int | _ == 1} do"
      ~replacement:"    : {Int | _ == 0} do"
      "checked_eligible_approval";
    opaque_caller_rejects "projecting the opaque next state cannot always prove the request is unchanged"
      ~target:"    : {WorkflowRequest | _ == Workflow.next_from_approval_table(before, principal)} do"
      ~replacement:"    : {WorkflowRequest | _ == before} do"
      "checked_approval_next";
    U.gated "a failed approval names one path and its printed command rechecks it" (fun () ->
      let src = sources () in
      let dir = Filename.temp_dir "approval proof's " "" in
      Fun.protect ~finally:(fun () -> U.remove_tree dir) (fun () ->
        let write file source = Out_channel.with_open_bin (Filename.concat dir file) (fun oc -> output_string oc source) in
        let entry = "entry.march" and policy = "approval_policy.march" in
        let check args = U.run_in ~dir ("--proof-diagnostics-json " ^ args) entry in
        Test_helpers.seed_vc_cache dir;
        write entry {|mod Entry do
  import ApprovalPolicy
  fn decide(who: Int) : Int do ApprovalPolicy.approval_status_decision(1, 17, 1, 1, who, 1) end
end
|};
        write policy (replace_once ~target:guard
          ~replacement:"    status == 1 && is_approver && amount > 0 && amount <= limit" src.policy);
        let full = check "" in
        let failure = proof_rows full |> List.find_opt (fun row ->
          proof_string "name" row = "approval_status_decision" && proof_string "verdict" row = "violated") in
        let row = match failure with Some row -> row | None -> Alcotest.failf "missing approval failure:\n%s" full in
        let id = proof_string "selector" row and command = proof_string "recheck" row in
        Alcotest.(check string) "failure classification" "refuted" (proof_string "failure" row);
        expect_fragment (proof_string "interpreter_replay" row) "returns 1";
        let facts = Yojson.Safe.Util.(row |> member "source_facts" |> to_list |> List.map to_string) in
        if not (List.exists (fun fact -> U.contains fact "who" && U.contains fact "requester") facts) then
          Alcotest.failf "approval path facts were missing:\n%s" full;
        let rc, report = check_reported_command command in
        Alcotest.(check int) "copied command rejects" 1 rc;
        expect_fragment report ("Proof obligation " ^ id);
        let subject = Yojson.Safe.Util.member "subject_span" row in
        if not (String.ends_with ~suffix:policy (proof_string "file" subject)) then
          Alcotest.failf "expected the imported policy as the return path:\n%s" full;
        Alcotest.(check int) "failing branch" 14 Yojson.Safe.Util.(subject |> member "line" |> to_int);
        expect_fragment report "Scope: full check of entry.march";
        Alcotest.(check int) "only the selected proof was reported" 1
          (List.length (List.filter (String.starts_with ~prefix:"Proof obligation ") (U.lines report)));
        let focused = check ("--recheck-proof " ^ Filename.quote id) in
        (match proof_rows focused with
         | [selected] ->
           List.iter (fun field ->
             Alcotest.(check string) field (proof_string field row) (proof_string field selected))
             ["selector"; "condition"; "verdict"; "failure"]
         | _ -> Alcotest.failf "expected exactly one rechecked obligation:\n%s" focused);
        write policy src.policy;
        let rc, repaired = check_reported_command command in
        Alcotest.(check int) "the same command accepts the repaired rule" 0 rc;
        expect_fragment repaired "Verdict: proved"));
    U.gated "an exhausted solver budget leaves the approval rule unverified" (fun () ->
      let out = U.run ~args:"--proof-diagnostics-json --refine-report-sites=all --refine-rlimit 1" (sources ()).policy in
      let rows = List.filter (fun row -> U.contains row "\tpostcondition\tapproval_status_decision\t") (U.lines out) in
      let undecided = String.starts_with ~prefix:"skip\tuser\t" in
      if rows = [] || not (List.for_all (fun row -> undecided row && U.contains row "\tsolver-undecided\t") rows) then
        Alcotest.failf "expected a solver-undecided verdict for the approval rule:\n%s" out;
      expect_fragment out "on `approval_status_decision` (solver-undecided:";
      expect_fragment out "[refinement_unverified]";
      if not (List.exists (fun row -> proof_string "name" row = "approval_status_decision"
           && Yojson.Safe.Util.member "failure" row = `String "solver-budget-exhausted") (proof_rows out)) then
        Alcotest.failf "expected Z3 to report budget exhaustion:\n%s" out);
    U.gated "proof diagnostics identify an unsupported return encoding" (fun () ->
      let out = U.run ~args:"--proof-diagnostics-json" {|mod OpaqueResult do
  cap verified
  @[opaque]
  fn identity(n: Int) : Int do n end
  fn checked_identity(n: Int) : {Int | _ == n} do identity(n) end
end
|} in
      if not (List.exists (fun row -> proof_string "name" row = "checked_identity"
           && Yojson.Safe.Util.member "failure" row = `String "unsupported-encoding") (proof_rows out)) then
        Alcotest.failf "expected the unsupported return to be identified:\n%s" out);
    U.gated "approval proof attribution follows opaque contracts and omits an unused assumption" (fun () ->
      let dir = Filename.temp_dir "approval-trust" "" in
      Fun.protect ~finally:(fun () -> U.remove_tree dir) (fun () ->
        let write file source = Out_channel.with_open_bin (Filename.concat dir file) (fun oc -> output_string oc source) in
        write "limits.march" {|mod Limits do
  cap verified
  @[assume]
  fn bank_limit(amount: Int) : {Int | _ >= amount} do 0 end

  @[assume]
  fn backup_limit(amount: Int) : {Int | _ >= amount} do 0 end

  @[opaque]
  fn validated_limit(amount: Int) : {Int | _ >= amount} do bank_limit(amount) end

  @[opaque]
  fn approval_limit(amount: Int) : {Int | _ >= amount} do validated_limit(amount) end
end
|};
        write "entry.march" {|mod Entry do
  import Limits
  cap verified

  fn checked_limit(amount: Int) : {Int | _ >= amount} do Limits.approval_limit(amount) end

  fn original_amount(amount: Int) : {Int | _ == amount} do
    let recorded = Limits.backup_limit(amount)
    if recorded > 0 do amount else amount end
  end
end
|};
        Test_helpers.seed_vc_cache dir;
        let out = U.run_in ~dir "--proof-diagnostics-json" "entry.march" in
        let rows name = proof_rows out |> List.filter (fun row -> proof_string "name" row = name) in
        let dependency = function
          | [row] ->
            Alcotest.(check string) "proof" "proved" (proof_string "verdict" row);
            (match Yojson.Safe.Util.member "trusted_dependencies" row with
             | `List [entry] ->
               Alcotest.(check string) "trusted root" "Limits.bank_limit" (proof_string "name" entry);
               Alcotest.(check string) "trust boundary" "assumed-return" (proof_string "kind" entry);
               row
             | _ -> Alcotest.failf "expected precisely one trusted root:\n%s" out)
          | _ -> Alcotest.failf "expected a single proof row:\n%s" out
        in
        List.iter (fun name -> ignore (dependency (rows name))) ["validated_limit"; "approval_limit"];
        let selected = dependency (rows "checked_limit") in
        Alcotest.(check int) "both return paths checked" 2 (List.length (rows "original_amount"));
        List.iter (fun row ->
          Alcotest.(check string) "independent proof" "proved" (proof_string "verdict" row);
          if Yojson.Safe.Util.member "trusted_dependencies" row <> `List [] then
            Alcotest.failf "unused trust must be omitted:\n%s" out) (rows "original_amount");
        let rc, focused = check_reported_command (proof_string "recheck" selected) in
        Alcotest.(check int) "focused recheck passed" 0 rc;
        expect_fragment focused "Limits.bank_limit (assumed-return)";
        if U.contains focused "Limits.backup_limit (assumed-return)" then
          Alcotest.failf "focused recheck reported unused trust:\n%s" focused));
    (* 2027-01-01.  The probe behind `trusted_dependencies` is given the ids
       it may trust.  The standard library has more lemmas than fit in one
       command-line argument (128 KiB), so a long list goes in a file.  The
       case above is the real thing (about 4000 ids); this one does not depend
       on how many lemmas the library has. *)
    U.gated "a trust probe reads a list of ids too long for one argument from a file" (fun () ->
      let dir = Filename.temp_dir "trust-probe-ids" "" in
      Fun.protect ~finally:(fun () -> U.remove_tree dir) (fun () ->
        let write file source = Out_channel.with_open_bin (Filename.concat dir file) (fun oc -> output_string oc source) in
        write "entry.march" {|mod Entry do
  fn same(n: Int) : {Int | _ == n} do n end
end
|};
        (* 5000 ids are 165 KiB: more than one argument may hold (128 KiB on
           Linux), so the probe takes the ids in a file, one per line. *)
        write "ids.txt" (String.concat "\n" (List.init 5000 (fun i -> Printf.sprintf "%032x" i)));
        let from_file = U.run_in ~dir "--proof-trust-probe ids.txt" "entry.march" in
        if not (U.contains from_file "\"proved\":[") then
          Alcotest.failf "the probe did not report:\n%s" from_file;
        (* The argument names a file: one that is not there stops the probe.
           (Read as an id, it would match nothing and the probe would report.) *)
        let missing = U.run_in ~dir "--proof-trust-probe no-such-file.txt" "entry.march" in
        if U.contains missing "\"proved\":[" then
          Alcotest.failf "`no-such-file.txt` was read as an id, not as a file:\n%s" missing));
    U.gated "local delivery preserves the order and multiplicity of a symbolic batch" (fun () ->
      proved (U.run ordered_delivery_fixture) "deliver.delivery";
      expect_fragment (U.run ~args:"" ordered_delivery_fixture) "ordered batch received");
    delivery_rejects "local delivery rejects a sink that records one cast twice"
      ~target:"      { request_ids: Cons(request_id, state.request_ids) }"
      ~replacement:"      { request_ids: Cons(request_id, Cons(request_id, state.request_ids)) }"
      "the sink must prepend the received item exactly once";
    delivery_rejects "local delivery rejects reading the sink before draining casts"
      ~target:"    run_until_idle() -- Drain this client's intent casts before reading the sink."
      ~replacement:""
      "drain the pending local casts before querying the sink";
    delivery_rejects "local delivery rejects a sink with a dropping mailbox"
      ~target:"    init { request_ids: Nil }" ~replacement:"    init { request_ids: Nil }\n    mailbox 1 drop_new"
      "use a fresh local actor with the default unbounded mailbox";
    delivery_rejects "local delivery rejects substituting the retry reply for the issuance reply"
      ~target:"    Ok({ submitted: submitted, approved: approved, issued: issued, retried: retried, received: received })"
      ~replacement:"    Ok({ submitted: submitted, approved: approved, issued: retried, retried: issued, received: received })"
      "the caller's successful observation differs from the model";
    delivery_rejects "local delivery rejects a fabricated sink receipt"
      ~target:"    Ok({ submitted: submitted, approved: approved, issued: issued, retried: retried, received: received })"
      ~replacement:"    let _received : List(Int) = received\n    Ok({ submitted: submitted, approved: approved, issued: issued, retried: retried, received: Nil })"
      "observation field received must come from a checked call";
    U.gated "a typed issuance reply cannot stand in for the list of sink receipts" (fun () ->
      let src = sources () in
      let adapter = replace_once
        ~target:"    let? received = Actor.call(sink, InspectEffects, 5000)"
        ~replacement:"    let? received = Actor.call(request, ApplyIssue, 5000)" src.adapter in
      let checked = run { src with adapter } in
      expect_fragment checked "[type_mismatch]";
      expect_fragment checked "expected `List(Int)`";
      expect_fragment checked "	actor-effect-unproved	postcondition	receive_workflow.delivery	");
    table_rejects "approval table rejects a gap at a zero limit"
      ~mutate:(replace_once ~target:over_limit_row
        ~replacement:"      over_limit: positive && amount > limit && limit > 0,")
      ~failing_lemma:"approval_table_coverage";
    table_rejects "approval table rejects overlapping rows at the limit"
      ~mutate:(replace_once ~target:over_limit_row
        ~replacement:"      over_limit: positive && amount >= limit,")
      ~failing_lemma:"approval_table_exclusivity";
    table_rejects "approval table rejects swapping approve and over-limit outcomes"
      ~mutate:(fun policy ->
        policy
        |> replace_once ~target:over_limit_row ~replacement:"      over_limit: positive && amount <= limit,"
        |> replace_once ~target:approved_row ~replacement:"      approved: positive && amount > limit }")
      ~failing_lemma:"approval_table_agrees";
    approval_decision_rejects "step cannot return denial for an eligible approval" ~decision:0;
    approval_decision_rejects "step cannot return approval for a denied request" ~decision:1;
    approval_step_rejects "approval preserves the request ID on success"
      ~replacement:"        outcome(allowed, before, { accepted with request_id: 0 }, Nil)"
      ~failing_lemma:"approval_step_matches_next_state";
    approval_step_rejects "denial preserves the whole incoming request"
      ~replacement:"        outcome(allowed, { before with request_id: 0 }, accepted, Nil)"
      ~failing_lemma:"approval_step_matches_next_state";
    approval_step_rejects "successful approval cannot emit an intent"
      ~replacement:{|        let intents = if allowed do Cons(before.request_id, Nil) else Nil end
        outcome(allowed, before, accepted, intents)|}
      ~failing_lemma:"approval_step_has_no_intents";
    approval_step_rejects "denied approval cannot emit an intent"
      ~replacement:{|        let intents = if allowed do Nil else Cons(before.request_id, Nil) end
        outcome(allowed, before, accepted, intents)|}
      ~failing_lemma:"approval_step_has_no_intents";
    policy_rejects "self-approval breaks the policy proof"
      "    status == 1 && is_approver && amount > 0 && amount <= limit" ~returned:1;
    policy_rejects "always denying breaks the policy proof" "    false" ~returned:0;
    adapter_rejects "the checker rejects a wrong reply with a correct state transition"
      ~target:approval_reply ~handler:"ApplyApproval"
      ~replacement:"      Actor.reply(reply_to, 1)"
      "reply destination or payload differs";
    adapter_rejects "the checker rejects an unexpected cast with the right reply and state"
      ~target:approval_casts ~handler:"ApplyApproval"
      ~replacement:(approval_casts ^ "\n      Actor.cast(state.effects, RecordIssue(state.request.request_id))")
      "the handler's reply and cast sequence differs";
    U.gated "the approval state proof rejects using the live policy limit" (fun () ->
      let src = sources () in
      let adapter = replace_once
        ~target:"      let approval = Workflow.step(state.request,"
        ~replacement:{|      let approval = Workflow.step(
        { request_id: state.request.request_id, requester: state.request.requester,
          amount: state.request.amount, limit: state.live_limit, policy_version: state.request.policy_version,
          status: state.request.status, approved_by: state.request.approved_by, approved_amount: state.request.approved_amount,
          approved_limit: state.request.approved_limit, approved_version: state.request.approved_version },|}
        src.adapter in
      rejected (run { src with adapter }) "PurchaseRequest.ApplyApproval.ensures");
    U.gated "the submission proof rejects storing the stale limit" (fun () ->
      let src = sources () in
      let adapter = replace_once
        ~target:"        requester_principal(state.submitter), SubmitUnder(state.live_version, state.live_limit))"
        ~replacement:"        requester_principal(state.submitter), SubmitUnder(state.live_version, state.request.limit))"
        src.adapter in
      rejected (run { src with adapter }) "PurchaseRequest.ApplySubmission.ensures");
    U.gated "the strict issuance policy check rejects a wrong request ID" (fun () ->
      let src = sources () in
      let wrong_key = replace_once ~target:"      Cons(request_id, Nil)"
        ~replacement:"      Cons(0, Nil)" src.issuance in
      let out = U.run wrong_key in
      let unchecked = U.lines out |> List.exists (fun line ->
        String.starts_with ~prefix:"skip\tuser\t" line &&
        U.contains line "\tpostcondition\tissue_intents") in
      if unchecked then (
        expect_fragment out "cannot verify return type constraint";
        expect_fragment out "on `issue_intents`")
      else
        violated out "issue_intents");
    workflow_rejects "the issuance state proof rejects issuing before approval"
      ~target:"        let allowed = IssuancePolicy.can_issue(before.status, principal.issuer)"
      ~replacement:"        let allowed = principal.issuer" "PurchaseRequest.ApplyIssue.ensures";
    adapter_rejects "the checker rejects using an unconditional intent instead of the modeled list"
      ~target:issue_casts ~handler:"ApplyIssue"
      ~replacement:"      List.each([state.request.request_id], fn id -> Actor.cast(state.effects, RecordIssue(id)))"
      "intent destination, message, or item list differs";
    adapter_rejects "the checker rejects dispatching the intents twice"
      ~target:issue_casts ~handler:"ApplyIssue" ~replacement:(issue_casts ^ "\n" ^ issue_casts)
      "the handler's reply and cast sequence differs";
    adapter_rejects "the checker rejects dropping the expected list of intents"
      ~target:issue_casts ~handler:"ApplyIssue"
      ~replacement:"      List.each(Nil, fn id -> Actor.cast(state.effects, RecordIssue(id)))"
      "intent destination, message, or item list differs";
    adapter_rejects "the checker rejects changing the key in the cast callback"
      ~target:issue_casts ~handler:"ApplyIssue"
      ~replacement:"      List.each(issuance.intents, fn id -> Actor.cast(state.effects, RecordIssue(0)))"
      "intent destination, message, or item list differs";
    U.gated "the checker compares the destination through let bindings" (fun () ->
      let fixture first second = reply_fixture
        (Printf.sprintf "      let recipient = %s\n      Actor.reply(recipient, state.count)\n      Actor.reply(%s, state.count)\n"
           first second) in
      proved (U.run (fixture "primary" "alternate")) "Mail.Read.effects";
      let out = U.run (fixture "alternate" "primary") in
      expect_fragment out "cannot verify actor_effects on `Mail.Read`: reply destination or payload differs");
    U.gated "the checker refuses an unchecked helper that can send a hidden reply" (fun () ->
      let out = U.run (reply_fixture
        "      also_reply(alternate)\n      Actor.reply(primary, state.count)\n") in
      expect_fragment out "cannot verify actor_effects on `Mail.Read`";
      expect_fragment out "also_reply is outside the checked effect model");
    U.gated "the invariant rejects booting directly into Approved without a witness" (fun () ->
      let src = sources () in
      let adapter = replace_once ~target:"                   limit: 0, policy_version: 0, status: 0,"
        ~replacement:"                   limit: 0, policy_version: 0, status: 2," src.adapter in
      violated (run { src with adapter }) "PurchaseRequest.init");
    workflow_rejects "the invariant rejects an approval witness for a different policy version"
      ~target:"                                     approved_limit: before.limit, approved_version: before.policy_version }"
      ~replacement:"                                     approved_limit: before.limit, approved_version: before.policy_version + 1 }"
      "PurchaseRequest.ApplyApproval";
    workflow_rejects "the draft amendment contract rejects editing a submitted amount"
      ~target:"        outcome(allowed, before, { before with amount: amount }, Nil)"
      ~replacement:"        outcome(true, before, { before with amount: amount }, Nil)"
      "PurchaseRequest.AmendDraft.ensures";
    workflow_rejects "the decline contract rejects a requester declining their own request"
      ~target:"    status == 1 && approver && who != requester"
      ~replacement:"    status == 1 && approver" "PurchaseRequest.ApplyDecline.ensures";
    U.gated "the decision table catches a missing intent in the shared step" (fun () ->
      let src = sources () in
      let workflow = replace_once
        ~target:"        let intents = IssuancePolicy.issue_intents(before.request_id, before.status, principal.issuer)"
        ~replacement:"        let intents = Nil" src.workflow in
      let mutated = { src with workflow } in
      let checked = run mutated in
      proved checked "PurchaseRequest.ApplyIssue.ensures";
      proved checked "PurchaseRequest.ApplyIssue.effects";
      let out = run ~args:"" mutated in
      expect_fragment out "Assertion failed: exactly one intent for request 7001";
      if U.contains out success then Alcotest.failf "the missing intent was accepted:\n%s" out) ]
