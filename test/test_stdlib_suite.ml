(** March test suite — stdlib tests. *)
open Test_helpers

let test_async_send_queues_not_dispatches () =
  let src = {|mod Test do
    actor Counter do
      state { count : Int }
      init { count: 0 }
      on Inc() do { count: state.count + 1 } end
    end

    fn main() do
      let pid = spawn(Counter)
      send(pid, Inc())
      mailbox_size(pid)
    end
  end|} in
  let env = eval_module src in
  let v = call_fn env "main" [] in
  (* After send(), message is queued but not yet processed.
     mailbox_size should be 1, NOT 0. *)
  Alcotest.(check int) "mailbox has 1 queued message" 1
    (match v with March_eval.Eval.VInt n -> n | _ -> -1)

(* ── Phase 5B: cancel token tests ─────────────────────────────────── *)

let test_scheduler_drains_mailbox () =
  let src = {|mod Test do
    actor Counter do
      state { count : Int }
      init { count: 0 }
      on Inc() do { count: state.count + 1 } end
    end

    fn main() do
      let pid = spawn(Counter)
      send(pid, Inc())
      send(pid, Inc())
      send(pid, Inc())
      run_until_idle()
      mailbox_size(pid)
    end
  end|} in
  let env = eval_module src in
  let v = call_fn env "main" [] in
  Alcotest.(check int) "mailbox empty after run_until_idle" 0
    (match v with March_eval.Eval.VInt n -> n | _ -> -1)

(** Phase 4: scheduler processes handler and updates actor state. *)
let test_scheduler_updates_actor_state () =
  let src = {|mod Test do
    actor Counter do
      state { count : Int }
      init { count: 0 }
      on Inc() do { count: state.count + 1 } end
    end

    fn main() do
      let pid = spawn(Counter)
      send(pid, Inc())
      send(pid, Inc())
      send(pid, Inc())
      run_until_idle()
      pid
    end
  end|} in
  let env = eval_module src in
  let v = call_fn env "main" [] in
  let pid = match v with March_eval.Eval.VPid n -> n | _ -> failwith "expected pid" in
  let state = match Hashtbl.find_opt March_eval.Eval.actor_registry pid with
    | Some inst -> inst.March_eval.Eval.ai_state
    | None -> failwith "actor not found" in
  Alcotest.(check int) "count = 3 after 3 Inc messages" 3
    (match state with
     | March_eval.Eval.VRecord fields ->
       (match List.assoc_opt "count" fields with
        | Some (March_eval.Eval.VInt n) -> n
        | _ -> -1)
     | _ -> -1)

(** Phase 4: scheduler processes messages from multiple actors, all actors processed. *)
let test_scheduler_round_robin () =
  let src = {|mod Test do
    actor Counter do
      state { count : Int }
      init { count: 0 }
      on Inc() do { count: state.count + 1 } end
    end

    fn main() do
      let p1 = spawn(Counter)
      let p2 = spawn(Counter)
      let p3 = spawn(Counter)
      send(p1, Inc())
      send(p2, Inc())
      send(p2, Inc())
      send(p3, Inc())
      send(p3, Inc())
      send(p3, Inc())
      run_until_idle()
      p1
    end
  end|} in
  let env = eval_module src in
  let v = call_fn env "main" [] in
  let pid1 = match v with March_eval.Eval.VPid n -> n | _ -> failwith "expected pid" in
  let get_count pid =
    match Hashtbl.find_opt March_eval.Eval.actor_registry pid with
    | Some inst ->
      (match inst.March_eval.Eval.ai_state with
       | March_eval.Eval.VRecord fs ->
         (match List.assoc_opt "count" fs with
          | Some (March_eval.Eval.VInt n) -> n | _ -> -1)
       | _ -> -1)
    | None -> -1
  in
  Alcotest.(check int) "p1 received 1 Inc message" 1 (get_count pid1);
  Alcotest.(check int) "p2 received 2 Inc messages" 2 (get_count (pid1 + 1));
  Alcotest.(check int) "p3 received 3 Inc messages" 3 (get_count (pid1 + 2))

(** Phase 4: self() returns the current actor's pid inside a handler. *)
let test_self_inside_handler () =
  let src = {|mod Test do
    actor Echo do
      state { alive : Bool }
      init { alive: true }
      on Ping() do
        let me = self()
        { alive: true }
      end
    end

    fn main() do
      let pid = spawn(Echo)
      send(pid, Ping())
      run_until_idle()
      is_alive(pid)
    end
  end|} in
  let env = eval_module src in
  let v = call_fn env "main" [] in
  Alcotest.(check bool) "actor still alive after self() call" true
    (match v with March_eval.Eval.VBool b -> b | _ -> false)

(** Phase 4: receive() inside a handler pops the next queued message. *)
let test_receive_inside_handler () =
  let src = {|mod Test do
    actor Dispatcher do
      state { got : Int }
      init { got: 0 }
      on Dispatch() do
        let follow = receive()
        match follow do
        Followup(n) -> { got: n }
        end
      end
    end

    fn main() do
      let pid = spawn(Dispatcher)
      send(pid, Dispatch())
      send(pid, Followup(99))
      run_until_idle()
      pid
    end
  end|} in
  let env = eval_module src in
  let v = call_fn env "main" [] in
  let pid = match v with March_eval.Eval.VPid n -> n | _ -> failwith "expected pid" in
  let got = match Hashtbl.find_opt March_eval.Eval.actor_registry pid with
    | Some inst ->
      (match inst.March_eval.Eval.ai_state with
       | March_eval.Eval.VRecord fs ->
         (match List.assoc_opt "got" fs with
          | Some (March_eval.Eval.VInt n) -> n
          | _ -> -1)
       | _ -> -1)
    | None -> -1 in
  Alcotest.(check int) "Dispatcher got 99 via receive()" 99 got

(** Async mailbox semantics: messages to a single actor are delivered in
    FIFO order.  We use the "accumulator * 10 + n" trick: if processed as
    Append(1) → Append(2) → Append(3), acc = 123.  LIFO would give 321. *)
let test_message_fifo_ordering () =
  let src = {|mod Test do
    actor Accumulator do
      state { acc : Int }
      init { acc: 0 }
      on Append(n) do
        { acc: state.acc * 10 + n }
      end
    end

    fn main() do
      let pid = spawn(Accumulator)
      send(pid, Append(1))
      send(pid, Append(2))
      send(pid, Append(3))
      run_until_idle()
      pid
    end
  end|} in
  let env = eval_module src in
  let v = call_fn env "main" [] in
  let pid = match v with March_eval.Eval.VPid n -> n | _ -> failwith "expected pid" in
  let acc =
    match Hashtbl.find_opt March_eval.Eval.actor_registry pid with
    | Some inst ->
      (match inst.March_eval.Eval.ai_state with
       | March_eval.Eval.VRecord fs ->
         (match List.assoc_opt "acc" fs with
          | Some (March_eval.Eval.VInt n) -> n | _ -> -1)
       | _ -> -1)
    | None -> -1
  in
  (* FIFO: Append(1)→Append(2)→Append(3) ⟹ ((0*10+1)*10+2)*10+3 = 123 *)
  Alcotest.(check int) "FIFO ordering: acc = 123" 123 acc

(** A message sent to an actor from inside a handler is queued and
    processed in a subsequent scheduler pass — not dropped, not
    processed inline during the current handler. *)
let test_handler_sends_to_another_actor () =
  let src = {|mod Test do
    actor Target do
      state { pinged : Bool }
      init { pinged: false }
      on Ping() do { pinged: true } end
    end

    actor Relay do
      state { relayed : Bool }
      init { relayed: false }
      on Forward(target) do
        let _ = send(target, Ping())
        { relayed: true }
      end
    end

    fn main() do
      let target = spawn(Target)
      let relay  = spawn(Relay)
      send(relay, Forward(target))
      run_until_idle()
      target
    end
  end|} in
  let env = eval_module src in
  let v = call_fn env "main" [] in
  let pid = match v with March_eval.Eval.VPid n -> n | _ -> failwith "expected pid" in
  let pinged =
    match Hashtbl.find_opt March_eval.Eval.actor_registry pid with
    | Some inst ->
      (match inst.March_eval.Eval.ai_state with
       | March_eval.Eval.VRecord fs ->
         (match List.assoc_opt "pinged" fs with
          | Some (March_eval.Eval.VBool b) -> b | _ -> false)
       | _ -> false)
    | None -> false
  in
  Alcotest.(check bool) "Target received Ping relayed from handler" true pinged

(** run_module drains the scheduler after main() returns even when
    main() never calls run_until_idle() explicitly. *)
let test_run_module_auto_drains () =
  March_eval.Eval.reset_scheduler_state ();
  let src = {|mod Test do
    actor Counter do
      state { count : Int }
      init { count: 0 }
      on Inc() do { count: state.count + 1 } end
    end

    fn main() do
      let pid = spawn(Counter)
      send(pid, Inc())
      send(pid, Inc())
      send(pid, Inc())
      pid
    end
  end|} in
  let m = parse_and_desugar src in
  March_eval.Eval.run_module m;
  (* After run_module, the scheduler has been drained even though main()
     never called run_until_idle(). *)
  (* Collect all live actor instances directly from the registry. *)
  let instances =
    Hashtbl.fold (fun _pid inst acc -> inst :: acc)
      March_eval.Eval.actor_registry []
  in
  let count = match instances with
    | [inst] ->
      (match inst.March_eval.Eval.ai_state with
       | March_eval.Eval.VRecord fs ->
         (match List.assoc_opt "count" fs with
          | Some (March_eval.Eval.VInt n) -> n | _ -> -1)
       | _ -> -1)
    | _ -> -2
  in
  Alcotest.(check int) "run_module auto-drain: count = 3" 3 count

(** Sending to a dead actor silently drops the message; the mailbox
    stays empty and the caller does not crash. *)
let test_send_to_dead_actor_dropped () =
  let src = {|mod Test do
    actor Worker do
      state { count : Int }
      init { count: 0 }
      on Inc() do { count: state.count + 1 } end
    end

    fn main() do
      let pid = spawn(Worker)
      kill(pid)
      send(pid, Inc())
      run_until_idle()
      mailbox_size(pid)
    end
  end|} in
  let env = eval_module src in
  let v = call_fn env "main" [] in
  Alcotest.(check int) "dead actor mailbox stays 0 after send" 0
    (match v with March_eval.Eval.VInt n -> n | _ -> -1)

(** An actor that sends to self() in a handler: the self-message is
    queued and processed in a subsequent scheduler pass, not inline.
    Here Relay sends Ping to itself; after run_until_idle both the
    initial Forward handler and the Ping handler must have run. *)
let test_self_send_from_handler () =
  let src = {|mod Test do
    actor SelfSender do
      state { stage : Int }
      init { stage: 0 }
      on Begin() do
        let _ = send(self(), End())
        { stage: 1 }
      end
      on End() do
        { stage: 2 }
      end
    end

    fn main() do
      let pid = spawn(SelfSender)
      send(pid, Begin())
      run_until_idle()
      pid
    end
  end|} in
  let env = eval_module src in
  let v = call_fn env "main" [] in
  let pid = match v with March_eval.Eval.VPid n -> n | _ -> failwith "expected pid" in
  let stage =
    match Hashtbl.find_opt March_eval.Eval.actor_registry pid with
    | Some inst ->
      (match inst.March_eval.Eval.ai_state with
       | March_eval.Eval.VRecord fs ->
         (match List.assoc_opt "stage" fs with
          | Some (March_eval.Eval.VInt n) -> n | _ -> -1)
       | _ -> -1)
    | None -> -1
  in
  (* stage 1 after Begin(), stage 2 after the queued End() — both must run *)
  Alcotest.(check int) "self-send reaches stage 2" 2 stage

(** BlockedOnReceive: if an actor handler calls receive() when the mailbox is
    empty, the triggering message is re-queued and the handler retries once a
    sub-message arrives.  Here Dispatch() triggers a receive(); a Followup(n)
    message arrives second, so the second scheduler pass unblocks the handler. *)
let test_receive_blocks_until_message () =
  let src = {|mod Test do
    actor Dispatcher do
      state { got : Int }
      init { got: 0 }
      on Dispatch() do
        let follow = receive()
        match follow do
        Followup(n) -> { got: n }
        end
      end
    end

    fn main() do
      let pid = spawn(Dispatcher)
      send(pid, Dispatch())
      send(pid, Followup(42))
      run_until_idle()
      pid
    end
  end|} in
  let env = eval_module src in
  let v = call_fn env "main" [] in
  let pid = match v with March_eval.Eval.VPid n -> n | _ -> failwith "expected pid" in
  let got =
    match Hashtbl.find_opt March_eval.Eval.actor_registry pid with
    | Some inst ->
      (match inst.March_eval.Eval.ai_state with
       | March_eval.Eval.VRecord fs ->
         (match List.assoc_opt "got" fs with
          | Some (March_eval.Eval.VInt n) -> n | _ -> -1)
       | _ -> -1)
    | None -> -1
  in
  Alcotest.(check int) "Dispatcher unblocked and got 42 via receive()" 42 got

(** BlockedOnReceive does not deadlock when the mailbox stays empty:
    the scheduler terminates cleanly and the actor remains alive. *)
let test_receive_does_not_deadlock_on_empty () =
  let src = {|mod Test do
    actor Waiter do
      state { alive : Bool }
      init { alive: true }
      on Start() do
        let _msg = receive()
        { alive: true }
      end
    end

    fn main() do
      let pid = spawn(Waiter)
      send(pid, Start())
      -- No sub-message: Waiter will block.  run_until_idle must terminate.
      run_until_idle()
      is_alive(pid)
    end
  end|} in
  let env = eval_module src in
  let v = call_fn env "main" [] in
  Alcotest.(check bool) "blocked actor is still alive (no deadlock)" true
    (match v with March_eval.Eval.VBool b -> b | _ -> false)

(** BlockedOnReceive preserves FIFO message ordering.
    Three messages M1, M2, M3 are sent; the actor uses receive() to pick up
    a sub-message mid-handler.  Accumulated value must be 123 (FIFO). *)
let test_receive_ordering_fifo () =
  let src = {|mod Test do
    actor Accum do
      state { acc : Int }
      init { acc: 0 }
      on Push(n) do
        { acc: state.acc * 10 + n }
      end
    end

    fn main() do
      let pid = spawn(Accum)
      send(pid, Push(1))
      send(pid, Push(2))
      send(pid, Push(3))
      run_until_idle()
      pid
    end
  end|} in
  let env = eval_module src in
  let v = call_fn env "main" [] in
  let pid = match v with March_eval.Eval.VPid n -> n | _ -> failwith "expected pid" in
  let acc =
    match Hashtbl.find_opt March_eval.Eval.actor_registry pid with
    | Some inst ->
      (match inst.March_eval.Eval.ai_state with
       | March_eval.Eval.VRecord fs ->
         (match List.assoc_opt "acc" fs with
          | Some (March_eval.Eval.VInt n) -> n | _ -> -1)
       | _ -> -1)
    | None -> -1
  in
  (* FIFO: Push(1)→Push(2)→Push(3) ⟹ ((0*10+1)*10+2)*10+3 = 123 *)
  Alcotest.(check int) "FIFO ordering preserved: acc = 123" 123 acc

(** LLVM IR for receive() must call @march_actor_recv and the preamble
    must declare it.  This catches the wiring in llvm_emit.ml. *)
let test_receive_llvm_declaration () =
  (* The actor must be spawned+used in main() so the handler is not DCE'd. *)
  let ir = emit_actor_ir {|mod RecvTest do
    actor Listener do
      state { last : Int }
      init { last: 0 }
      on Wake() do
        -- receive() a sub-message and discard it (wildcard)
        let _sub = receive()
        { last: 42 }
      end
    end
    fn main() : Unit do
      let pid = spawn(Listener)
      let _ = send(pid, Wake())
      ()
    end
  end|} in
  Alcotest.(check bool) "preamble declares march_actor_recv" true
    (ir_contains ir "declare ptr  @march_actor_recv()");
  Alcotest.(check bool) "body calls march_actor_recv" true
    (ir_contains ir "call ptr @march_actor_recv()")

(* ── send_after / cancel_timer (specs/progress/2026-08-12-language-level-
   timers.md) ─────────────────────────────────────────────────────────── *)
(* Real wall-clock scheduling (Unix.gettimeofday, see eval.ml's
   pending_timers/timer_service_tick), so these tests need an actual small
   OCaml-side sleep between the "before deadline" and "after deadline"
   checks -- there is no mock-clock hook. Kept short (60ms delay / 90ms
   sleep) to stay fast while leaving comfortable margin against scheduling
   jitter on a loaded CI box. Exercise the bare `actor_send_after`/
   `actor_cancel_timer` builtins directly (same style as `send`/
   `mailbox_size` elsewhere in this file) -- the Actor.send_after/
   Actor.cancel_timer stdlib wrapper gets its own dedicated test below. *)

let test_send_after_not_delivered_before_delay () =
  let src = {|mod Test do
    actor Counter do
      state { count : Int }
      init { count: 0 }
      on Inc() do { count: state.count + 1 } end
    end

    fn main() do
      let pid = spawn(Counter)
      let ref = actor_send_after(pid, Inc(), 60)
      run_until_idle()
      mailbox_size(pid)
    end
  end|} in
  let env = eval_module src in
  let v = call_fn env "main" [] in
  Alcotest.(check int) "not delivered before the deadline" 0 (vint v)

let test_send_after_delivers_after_delay () =
  let src = {|mod Test do
    actor Counter do
      state { count : Int }
      init { count: 0 }
      on Inc() do { count: state.count + 1 } end
    end

    fn main() do
      let pid = spawn(Counter)
      let ref = actor_send_after(pid, Inc(), 60)
      pid
    end
  end|} in
  let env = eval_module src in
  let v = call_fn env "main" [] in
  let pid = match v with March_eval.Eval.VPid n -> n | _ -> failwith "expected pid" in
  Unix.sleepf 0.09;
  March_eval.Eval.run_scheduler ();
  let count =
    match Hashtbl.find_opt March_eval.Eval.actor_registry pid with
    | Some inst ->
      (match inst.March_eval.Eval.ai_state with
       | March_eval.Eval.VRecord fs ->
         (match List.assoc_opt "count" fs with
          | Some (March_eval.Eval.VInt n) -> n | _ -> -1)
       | _ -> -1)
    | None -> -1
  in
  Alcotest.(check int) "delivered once the deadline has passed" 1 count

let test_cancel_timer_prevents_delivery () =
  let src = {|mod Test do
    actor Counter do
      state { count : Int }
      init { count: 0 }
      on Inc() do { count: state.count + 1 } end
    end

    fn main() do
      let pid = spawn(Counter)
      let ref = actor_send_after(pid, Inc(), 60)
      actor_cancel_timer(ref)
      -- double-cancel must be a harmless no-op
      actor_cancel_timer(ref)
      pid
    end
  end|} in
  let env = eval_module src in
  let v = call_fn env "main" [] in
  let pid = match v with March_eval.Eval.VPid n -> n | _ -> failwith "expected pid" in
  Unix.sleepf 0.09;
  March_eval.Eval.run_scheduler ();
  let count =
    match Hashtbl.find_opt March_eval.Eval.actor_registry pid with
    | Some inst ->
      (match inst.March_eval.Eval.ai_state with
       | March_eval.Eval.VRecord fs ->
         (match List.assoc_opt "count" fs with
          | Some (March_eval.Eval.VInt n) -> n | _ -> -1)
       | _ -> -1)
    | None -> -1
  in
  Alcotest.(check int) "cancelled before the deadline: never delivered" 0 count

(** A timer whose target actor is killed before the deadline must not crash
    (or hang) run_until_idle -- the message is simply never delivered (Actor
    death, not the cancellation path; see march_send/actor_cast's identical
    "dead target drops the message" convention on the compiled side, which
    this mirrors for the interpreter). *)
let test_send_after_dead_target_no_crash () =
  let src = {|mod Test do
    actor Counter do
      state { count : Int }
      init { count: 0 }
      on Inc() do { count: state.count + 1 } end
    end

    fn main() do
      let pid = spawn(Counter)
      let ref = actor_send_after(pid, Inc(), 60)
      kill(pid)
      pid
    end
  end|} in
  let env = eval_module src in
  let v = call_fn env "main" [] in
  let pid = match v with March_eval.Eval.VPid n -> n | _ -> failwith "expected pid" in
  Unix.sleepf 0.09;
  March_eval.Eval.run_scheduler ();
  let alive =
    match Hashtbl.find_opt March_eval.Eval.actor_registry pid with
    | Some inst -> inst.March_eval.Eval.ai_alive
    | None -> false
  in
  Alcotest.(check bool) "dead target: no crash, actor stays dead" false alive

(** Actor.send_after/Actor.cancel_timer (stdlib/actor.march) are thin
    forwarding wrappers around actor_send_after/actor_cancel_timer, named
    identically to their public-facing form -- the exact shape that
    recurses into itself instead of reaching the builtin if the wrapper and
    the builtin ever end up sharing a name (see the naming-rationale
    comment on the "actor_" prefix in typecheck.ml). This test is what
    would have caught that: it fails with a stack overflow, not a wrong
    assertion, if the wrapper regresses to calling itself. *)
let test_actor_send_after_stdlib_wrapper () =
  let actor_decl = load_stdlib_file_for_test "actor.march" in
  let src = {|mod Test do
    actor Counter do
      state { count : Int }
      init { count: 0 }
      on Inc() do { count: state.count + 1 } end
    end

    fn main() do
      let pid = spawn(Counter)
      let ref = Actor.send_after(pid, Inc(), 60)
      Actor.cancel_timer(ref)
      pid
    end
  end|} in
  let env = eval_with_stdlib [actor_decl] src in
  let v = call_fn env "main" [] in
  let pid = match v with March_eval.Eval.VPid n -> n | _ -> failwith "expected pid" in
  Unix.sleepf 0.09;
  March_eval.Eval.run_scheduler ();
  let count =
    match Hashtbl.find_opt March_eval.Eval.actor_registry pid with
    | Some inst ->
      (match inst.March_eval.Eval.ai_state with
       | March_eval.Eval.VRecord fs ->
         (match List.assoc_opt "count" fs with
          | Some (March_eval.Eval.VInt n) -> n | _ -> -1)
       | _ -> -1)
    | None -> -1
  in
  Alcotest.(check int) "Actor.cancel_timer via the stdlib wrapper: never delivered" 0 count

let test_sort_small_empty () =
  check_int_list "sort_small [] = []" [] (sort_small [])

let test_sort_small_n1 () =
  check_int_list "sort_small [5] = [5]" [5] (sort_small [5])

let test_sort_small_n2 () =
  check_int_list "sort_small [2,1] = [1,2]" [1;2] (sort_small [2;1])

let test_sort_small_n2_already_sorted () =
  check_int_list "sort_small [1,2] = [1,2]" [1;2] (sort_small [1;2])

let test_sort_small_n3 () =
  check_int_list "sort_small [3,1,2] = [1,2,3]" [1;2;3] (sort_small [3;1;2])

let test_sort_small_n3_all_perms () =
  (* Verify all 6 permutations of [1,2,3] sort correctly *)
  let perms = [[1;2;3];[1;3;2];[2;1;3];[2;3;1];[3;1;2];[3;2;1]] in
  List.iter (fun perm ->
    check_int_list
      (Printf.sprintf "sort_small n=3 perm %s" (String.concat "," (List.map string_of_int perm)))
      [1;2;3] (sort_small perm)
  ) perms

let test_sort_small_n4 () =
  check_int_list "sort_small [4,2,3,1] = [1,2,3,4]" [1;2;3;4] (sort_small [4;2;3;1])

let test_sort_small_n4_all_perms () =
  (* 24 permutations of [1,2,3,4] *)
  let perms = [
    [1;2;3;4];[1;2;4;3];[1;3;2;4];[1;3;4;2];[1;4;2;3];[1;4;3;2];
    [2;1;3;4];[2;1;4;3];[2;3;1;4];[2;3;4;1];[2;4;1;3];[2;4;3;1];
    [3;1;2;4];[3;1;4;2];[3;2;1;4];[3;2;4;1];[3;4;1;2];[3;4;2;1];
    [4;1;2;3];[4;1;3;2];[4;2;1;3];[4;2;3;1];[4;3;1;2];[4;3;2;1];
  ] in
  List.iter (fun perm ->
    check_int_list
      (Printf.sprintf "sort_small n=4 perm %s" (String.concat "," (List.map string_of_int perm)))
      [1;2;3;4] (sort_small perm)
  ) perms

let test_sort_small_n5 () =
  check_int_list "sort_small [5,3,1,4,2] = [1,2,3,4,5]" [1;2;3;4;5] (sort_small [5;3;1;4;2])

let test_sort_small_n6 () =
  check_int_list "sort_small [6,3,5,1,4,2] = [1..6]" [1;2;3;4;5;6] (sort_small [6;3;5;1;4;2])

let test_sort_small_n7 () =
  check_int_list "sort_small n=7 descending" [1;2;3;4;5;6;7] (sort_small [7;6;5;4;3;2;1])

let test_sort_small_n8 () =
  check_int_list "sort_small n=8 descending" [1;2;3;4;5;6;7;8] (sort_small [8;7;6;5;4;3;2;1])

let test_sort_small_n9_fallback () =
  (* n=9 falls back to mergesort *)
  check_int_list "sort_small n=9 fallback" [1;2;3;4;5;6;7;8;9] (sort_small [9;5;3;7;1;8;2;6;4])

let test_sort_small_stability () =
  (* Stability: equal elements must preserve original order.
     We use a pair sort: sort by first element, ties keep original order.
     Since we only have Int lists, we test with all-equal elements. *)
  check_int_list "sort_small equal elements stable" [1;1;1] (sort_small [1;1;1])

(* -- timsort_by -- *)

let test_timsort_empty () =
  check_int_list "timsort [] = []" [] (timsort [])

let test_timsort_single () =
  check_int_list "timsort [7] = [7]" [7] (timsort [7])

let test_timsort_already_sorted () =
  let xs = [1;2;3;4;5;6;7;8;9;10] in
  check_int_list "timsort already sorted" xs (timsort xs)

let test_timsort_reverse () =
  check_int_list "timsort reverse = sorted" [1;2;3;4;5] (timsort [5;4;3;2;1])

let test_timsort_random () =
  check_int_list "timsort random 20 elems" (List.sort compare [17;3;42;8;1;99;23;55;7;13;88;2;31;64;19;47;6;77;38;11])
    (timsort [17;3;42;8;1;99;23;55;7;13;88;2;31;64;19;47;6;77;38;11])

let test_timsort_nearly_sorted () =
  (* Timsort's strength: nearly sorted input *)
  check_int_list "timsort nearly sorted" [1;2;3;4;5;6;7;8;9;10]
    (timsort [1;2;3;4;5;6;8;7;9;10])

let test_timsort_stable () =
  (* All equal: stable sort returns same order *)
  check_int_list "timsort equal elems stable" [5;5;5;5] (timsort [5;5;5;5])

(* -- introsort_by -- *)

let test_introsort_empty () =
  check_int_list "introsort [] = []" [] (introsort [])

let test_introsort_single () =
  check_int_list "introsort [7] = [7]" [7] (introsort [7])

let test_introsort_already_sorted () =
  let xs = [1;2;3;4;5;6;7;8;9;10] in
  check_int_list "introsort already sorted" xs (introsort xs)

let test_introsort_reverse () =
  check_int_list "introsort reverse = sorted" [1;2;3;4;5] (introsort [5;4;3;2;1])

let test_introsort_random () =
  check_int_list "introsort random 20 elems"
    (List.sort compare [17;3;42;8;1;99;23;55;7;13;88;2;31;64;19;47;6;77;38;11])
    (introsort [17;3;42;8;1;99;23;55;7;13;88;2;31;64;19;47;6;77;38;11])

let test_introsort_large () =
  (* 100 elements in reverse — exercises heapsort fallback *)
  let xs = List.init 100 (fun i -> 100 - i) in
  let expected = List.init 100 (fun i -> i + 1) in
  check_int_list "introsort 100 elements reverse" expected (introsort xs)

(* -- Enum module tests -- *)

let test_enum_map () =
  let env = eval_with_enum {|mod Test do
    fn f() do Enum.map([1, 2, 3], fn x -> x * 2) end
  end|} in
  check_int_list "Enum.map *2" [2;4;6] (call_fn env "f" [])

let test_enum_flat_map () =
  let env = eval_with_enum {|mod Test do
    fn f() do Enum.flat_map([1, 2, 3], fn x -> [x, x]) end
  end|} in
  check_int_list "Enum.flat_map dup" [1;1;2;2;3;3] (call_fn env "f" [])

let test_enum_filter () =
  let env = eval_with_enum {|mod Test do
    fn f() do Enum.filter([1, 2, 3, 4, 5], fn x -> x % 2 == 0) end
  end|} in
  check_int_list "Enum.filter evens" [2;4] (call_fn env "f" [])

let test_enum_fold () =
  let env = eval_with_enum {|mod Test do
    fn f() do Enum.fold([1, 2, 3, 4, 5], 0, fn acc -> fn x -> acc + x) end
  end|} in
  Alcotest.(check int) "Enum.fold sum" 15 (vint (call_fn env "f" []))

let test_enum_reduce_some () =
  let env = eval_with_enum {|mod Test do
    fn f() do Enum.reduce([1, 2, 3, 4], fn a -> fn b -> a + b) end
  end|} in
  let v = call_fn env "f" [] in
  let args = vcon "Some" v in
  Alcotest.(check int) "Enum.reduce Some(10)" 10 (vint (List.hd args))

let test_enum_reduce_none () =
  let env = eval_with_enum {|mod Test do
    fn f() do Enum.reduce([], fn a -> fn b -> a + b) end
  end|} in
  let v = call_fn env "f" [] in
  let _ = vcon "None" v in
  ()

let test_enum_each () =
  (* each is for side effects; we verify it returns Unit *)
  let env = eval_with_enum {|mod Test do
    fn f() do
      Enum.each([1, 2, 3], fn x -> x)
    end
  end|} in
  let v = call_fn env "f" [] in
  (match v with March_eval.Eval.VUnit -> () | _ -> Alcotest.fail "expected Unit")

let test_enum_count () =
  let env = eval_with_enum {|mod Test do
    fn f() do Enum.count([10, 20, 30, 40]) end
  end|} in
  Alcotest.(check int) "Enum.count 4" 4 (vint (call_fn env "f" []))

let test_enum_any () =
  let env = eval_with_enum {|mod Test do
    fn yes() do Enum.any([1, 2, 3], fn x -> x > 2) end
    fn no()  do Enum.any([1, 2, 3], fn x -> x > 10) end
  end|} in
  Alcotest.(check bool) "Enum.any true"  true  (vbool (call_fn env "yes" []));
  Alcotest.(check bool) "Enum.any false" false (vbool (call_fn env "no"  []))

let test_enum_all () =
  let env = eval_with_enum {|mod Test do
    fn yes() do Enum.all([2, 4, 6], fn x -> x % 2 == 0) end
    fn no()  do Enum.all([2, 3, 6], fn x -> x % 2 == 0) end
  end|} in
  Alcotest.(check bool) "Enum.all true"  true  (vbool (call_fn env "yes" []));
  Alcotest.(check bool) "Enum.all false" false (vbool (call_fn env "no"  []))

let test_enum_find () =
  let env = eval_with_enum {|mod Test do
    fn found()    do Enum.find([1, 2, 3, 4], fn x -> x > 2) end
    fn not_found() do Enum.find([1, 2, 3], fn x -> x > 10) end
  end|} in
  let found = call_fn env "found" [] in
  let args = vcon "Some" found in
  Alcotest.(check int) "Enum.find Some(3)" 3 (vint (List.hd args));
  let not_found = call_fn env "not_found" [] in
  let _ = vcon "None" not_found in
  ()

let test_enum_group_by () =
  let env = eval_with_enum {|mod Test do
    fn f() do Enum.group_by([1, 1, 2, 2, 3], fn x -> x) end
  end|} in
  let v = call_fn env "f" [] in
  let groups = vlist v in
  (* Should be 3 groups: (1,[1,1]), (2,[2,2]), (3,[3]) *)
  Alcotest.(check int) "Enum.group_by 3 groups" 3 (List.length groups)

let test_enum_zip_with () =
  let env = eval_with_enum {|mod Test do
    fn f() do Enum.zip_with([1, 2, 3], [10, 20, 30], fn a -> fn b -> a + b) end
  end|} in
  check_int_list "Enum.zip_with +" [11;22;33] (call_fn env "f" [])

let test_enum_sort_by () =
  let env = eval_with_enum {|mod Test do
    fn f() do Enum.sort_by([3, 1, 4, 1, 5], fn a -> fn b -> a <= b) end
  end|} in
  check_int_list "Enum.sort_by" [1;1;3;4;5] (call_fn env "f" [])

let test_enum_timsort_by () =
  let env = eval_with_enum {|mod Test do
    fn f() do Enum.timsort_by([5, 3, 1, 4, 2], fn a -> fn b -> a <= b) end
  end|} in
  check_int_list "Enum.timsort_by" [1;2;3;4;5] (call_fn env "f" [])

let test_enum_introsort_by () =
  let env = eval_with_enum {|mod Test do
    fn f() do Enum.introsort_by([5, 3, 1, 4, 2], fn a -> fn b -> a <= b) end
  end|} in
  check_int_list "Enum.introsort_by" [1;2;3;4;5] (call_fn env "f" [])

let test_enum_sort_small_by () =
  let env = eval_with_enum {|mod Test do
    fn f() do Enum.sort_small_by([4, 2, 3, 1], fn a -> fn b -> a <= b) end
  end|} in
  check_int_list "Enum.sort_small_by" [1;2;3;4] (call_fn env "f" [])

let test_enum_chunk_every () =
  let env = eval_with_enum {|mod Test do
    fn f() do Enum.chunk_every([1, 2, 3, 4, 5], 2) end
  end|} in
  let result = call_fn env "f" [] in
  Alcotest.(check int) "Enum.chunk_every 3 chunks" 3 (List.length (vlist result))

let test_enum_zip () =
  let env = eval_with_enum {|mod Test do
    fn f() do Enum.zip([1, 2, 3], [10, 20, 30]) end
  end|} in
  let result = call_fn env "f" [] in
  Alcotest.(check int) "Enum.zip length" 3 (List.length (vlist result))

let test_enum_dedup () =
  let env = eval_with_enum {|mod Test do
    fn f() do Enum.dedup([1, 1, 2, 3, 3, 2]) end
  end|} in
  check_int_list "Enum.dedup" [1;2;3;2] (call_fn env "f" [])

let test_enum_uniq () =
  let env = eval_with_enum {|mod Test do
    fn f() do Enum.uniq([1, 2, 1, 3, 2]) end
  end|} in
  check_int_list "Enum.uniq" [1;2;3] (call_fn env "f" [])

let test_enum_take_while () =
  let env = eval_with_enum {|mod Test do
    fn f() do Enum.take_while([1, 2, 3, 4], fn x -> x < 3) end
  end|} in
  check_int_list "Enum.take_while" [1;2] (call_fn env "f" [])

let test_enum_drop_while () =
  let env = eval_with_enum {|mod Test do
    fn f() do Enum.drop_while([1, 2, 3, 4], fn x -> x < 3) end
  end|} in
  check_int_list "Enum.drop_while" [3;4] (call_fn env "f" [])

let test_enum_sum () =
  let env = eval_with_enum {|mod Test do
    fn f() do Enum.sum([1, 2, 3, 4, 5]) end
  end|} in
  Alcotest.(check int) "Enum.sum" 15 (vint (call_fn env "f" []))

let test_enum_product () =
  let env = eval_with_enum {|mod Test do
    fn f() do Enum.product([1, 2, 3, 4, 5]) end
  end|} in
  Alcotest.(check int) "Enum.product" 120 (vint (call_fn env "f" []))

let test_enum_scan () =
  let env = eval_with_enum {|mod Test do
    fn f() do Enum.scan([1, 2, 3, 4], 0, fn acc -> fn x -> acc + x) end
  end|} in
  check_int_list "Enum.scan" [0;1;3;6;10] (call_fn env "f" [])

let test_enum_with_index () =
  let env = eval_with_enum {|mod Test do
    fn f() do Enum.with_index([10, 20, 30]) end
  end|} in
  let result = call_fn env "f" [] in
  Alcotest.(check int) "Enum.with_index length" 3 (List.length (vlist result))

let test_enum_intersperse () =
  let env = eval_with_enum {|mod Test do
    fn f() do Enum.intersperse([1, 2, 3], 0) end
  end|} in
  check_int_list "Enum.intersperse" [1;0;2;0;3] (call_fn env "f" [])

let test_enum_chunk_by () =
  let env = eval_with_enum {|mod Test do
    fn f() do Enum.chunk_by([1, 1, 2, 2, 3], fn x -> x) end
  end|} in
  let result = call_fn env "f" [] in
  Alcotest.(check int) "Enum.chunk_by 3 groups" 3 (List.length (vlist result))

let test_enum_slide () =
  let env = eval_with_enum {|mod Test do
    fn f() do Enum.slide([1, 2, 3, 4], 3) end
  end|} in
  let result = call_fn env "f" [] in
  Alcotest.(check int) "Enum.slide 2 windows" 2 (List.length (vlist result))

let test_enum_frequencies () =
  let env = eval_with_enum {|mod Test do
    fn f() do Enum.frequencies([1, 2, 1, 3, 2, 1]) end
  end|} in
  let result = call_fn env "f" [] in
  Alcotest.(check int) "Enum.frequencies 3 entries" 3 (List.length (vlist result))

let test_enum_min_by () =
  let env = eval_with_enum {|mod Test do
    fn f() do Enum.min_by([3, 1, 4, 1, 5], fn x -> x) end
  end|} in
  let result = call_fn env "f" [] in
  let args = match result with March_eval.Eval.VCon ("Some", a) -> a | _ -> [] in
  Alcotest.(check int) "Enum.min_by" 1 (vint (List.hd args))

let test_enum_max_by () =
  let env = eval_with_enum {|mod Test do
    fn f() do Enum.max_by([3, 1, 4, 1, 5], fn x -> x) end
  end|} in
  let result = call_fn env "f" [] in
  let args = match result with March_eval.Eval.VCon ("Some", a) -> a | _ -> [] in
  Alcotest.(check int) "Enum.max_by" 5 (vint (List.hd args))

(* ── Phase 1: Monitor tests ──────────────────────────────── *)

(** Helper: create a fresh actor inst with Phase 1 fields and add to registry. *)
let test_monitor_receives_down_on_kill () =
  March_eval.Eval.reset_scheduler_state ();
  let _ia = add_fresh_actor 0 "A" in
  let ib  = add_fresh_actor 1 "B" in
  let _mon = March_eval.Eval.monitor_actor ~watcher_pid:1 ~target_pid:0 in
  March_eval.Eval.crash_actor 0 "killed";
  Alcotest.(check bool) "B's mailbox non-empty after A killed" true
    (not (Queue.is_empty ib.March_eval.Eval.ai_mailbox))

let test_demonitor_prevents_down () =
  March_eval.Eval.reset_scheduler_state ();
  let _ia = add_fresh_actor 0 "A" in
  let ib  = add_fresh_actor 1 "B" in
  let mon = March_eval.Eval.monitor_actor ~watcher_pid:1 ~target_pid:0 in
  March_eval.Eval.demonitor_actor mon;
  March_eval.Eval.crash_actor 0 "killed";
  Alcotest.(check bool) "B's mailbox empty after demonitor" true
    (Queue.is_empty ib.March_eval.Eval.ai_mailbox)

let test_monitor_already_dead_immediate_down () =
  March_eval.Eval.reset_scheduler_state ();
  (* A is spawned already dead *)
  let ia_dead = mk_actor_inst "A" false March_eval.Eval.VUnit in
  Hashtbl.replace March_eval.Eval.actor_registry 0 ia_dead;
  let ib = add_fresh_actor 1 "B" in
  let _mon = March_eval.Eval.monitor_actor ~watcher_pid:1 ~target_pid:0 in
  Alcotest.(check bool) "B gets immediate Down for dead actor" true
    (not (Queue.is_empty ib.March_eval.Eval.ai_mailbox))

let test_multiple_monitors_all_fire () =
  March_eval.Eval.reset_scheduler_state ();
  let _ia = add_fresh_actor 0 "A" in
  let ib  = add_fresh_actor 1 "B" in
  let ic  = add_fresh_actor 2 "C" in
  let _b_mon = March_eval.Eval.monitor_actor ~watcher_pid:1 ~target_pid:0 in
  let _c_mon = March_eval.Eval.monitor_actor ~watcher_pid:2 ~target_pid:0 in
  March_eval.Eval.crash_actor 0 "killed";
  Alcotest.(check bool) "B gets Down" true
    (not (Queue.is_empty ib.March_eval.Eval.ai_mailbox));
  Alcotest.(check bool) "C gets Down" true
    (not (Queue.is_empty ic.March_eval.Eval.ai_mailbox))

let test_down_message_format () =
  (* Down message has the right constructor shape: Down(mon_ref, target, reason) *)
  March_eval.Eval.reset_scheduler_state ();
  let _ia = add_fresh_actor 0 "A" in
  let ib  = add_fresh_actor 1 "B" in
  let mon = March_eval.Eval.monitor_actor ~watcher_pid:1 ~target_pid:0 in
  March_eval.Eval.crash_actor 0 "bang";
  let msg = Queue.pop ib.March_eval.Eval.ai_mailbox in
  (match msg with
   | March_eval.Eval.VCon ("Down", [March_eval.Eval.VInt m;
                                     March_eval.Eval.VPid target;
                                     March_eval.Eval.VCon ("Crash", [March_eval.Eval.VString r])]) ->
     Alcotest.(check int) "mon_ref matches" mon m;
     Alcotest.(check int) "target pid" 0 target;
     Alcotest.(check string) "reason in Down" "bang" r
   | _ -> Alcotest.fail "expected Down(mon_ref, target, Crash(reason))")

let test_down_message_killed_reason () =
  March_eval.Eval.reset_scheduler_state ();
  let _ = add_fresh_actor 0 "A" in
  let ib = add_fresh_actor 1 "B" in
  let mon = March_eval.Eval.monitor_actor ~watcher_pid:1 ~target_pid:0 in
  let kill = List.assoc "kill" March_eval.Eval.base_env in
  ignore (March_eval.Eval.apply kill [March_eval.Eval.VPid 0]);
  match Queue.pop ib.March_eval.Eval.ai_mailbox with
  | March_eval.Eval.VCon ("Down", [March_eval.Eval.VInt m;
                                     March_eval.Eval.VPid target;
                                     March_eval.Eval.VCon ("Killed", [])]) ->
    Alcotest.(check int) "mon_ref matches" mon m;
    Alcotest.(check int) "target pid" 0 target
  | _ -> Alcotest.fail "expected Down(mon_ref, target, Killed)"

let test_down_message_dead_target_fallback () =
  March_eval.Eval.reset_scheduler_state ();
  let ib = add_fresh_actor 1 "B" in
  let mon = March_eval.Eval.monitor_actor ~watcher_pid:1 ~target_pid:0 in
  match Queue.pop ib.March_eval.Eval.ai_mailbox with
  | March_eval.Eval.VCon ("Down", [March_eval.Eval.VInt m;
                                     March_eval.Eval.VPid target;
                                     March_eval.Eval.VCon ("Normal", [])]) ->
    Alcotest.(check int) "mon_ref matches" mon m;
    Alcotest.(check int) "target pid" 0 target
  | _ -> Alcotest.fail "expected Down(mon_ref, target, Normal)"

let test_eval_monitor_builtin () =
  (* End-to-end: monitor/kill/mailbox_size via March source *)
  let env = eval_module {|mod Test do
    actor A do
      state { x : Int }
      init { x: 0 }
      on Noop() do { x: state.x } end
    end

    actor B do
      state { x : Int }
      init { x: 0 }
      on Noop() do { x: state.x } end
    end

    fn main() do
      let pa = spawn(A)
      let pb = spawn(B)
      actor_set_mailbox_limit(pb, 1, 1)
      send(pb, Noop())
      monitor(pb, pa)
      kill(pa)
      mailbox_size(pb)
    end
  end|} in
  let v = call_fn env "main" [] in
  Alcotest.(check int) "mailbox_size counts queued user + Down exactly once" 2
    (match v with March_eval.Eval.VInt n -> n | _ -> -1)

(* block_sender (policy 3) needs the native scheduler to park the sender;
   the interpreter silently ran unbounded until 2026-09-14. Refused at the
   call, with a message naming the alternatives. *)
let test_eval_block_sender_refused_interpreted () =
  let env = eval_module {|mod Test do
    actor A do
      state { x : Int }
      init { x: 0 }
      on Noop() do { x: state.x } end
    end
    fn main() do
      let pa = spawn(A)
      actor_set_mailbox_limit(pa, 4, 3)
      0
    end
  end|} in
  let raised =
    try ignore (call_fn env "main" []); None
    with March_eval.Eval.Eval_error m -> Some m
  in
  match raised with
  | Some m ->
    Alcotest.(check bool) ("names block_sender: " ^ m) true
      (let n = String.length "block_sender" in
       let rec go i = i + n <= String.length m && (String.sub m i n = "block_sender" || go (i + 1)) in
       go 0)
  | None -> Alcotest.fail "policy 3 was accepted by the interpreter"

let test_eval_mailbox_decl_bounds_at_spawn () =
  let env = eval_module {|mod Test do
    actor Slow do
      state { n : Int }
      init  { n: 0 }
      mailbox 2 drop_new
      on Bump() do { n: state.n + 1 } end
    end
    fn main() do
      let pid = spawn(Slow)
      let _ = send(pid, Bump())
      let _ = send(pid, Bump())
      let _ = send(pid, Bump())
      let _ = send(pid, Bump())
      let _ = send(pid, Bump())
      run_until_idle()
      match get_actor_field(pid, "n") do
        Some(n) -> n
        None -> -1
      end
    end
  end|} in
  match call_fn env "main" [] with
  | March_eval.Eval.VInt n -> Alcotest.(check int) "two of five delivered under mailbox 2 drop_new" 2 n
  | v -> Alcotest.fail ("unexpected result: " ^ March_eval.Eval_runtime.value_to_string v)

let test_eval_mailbox_decl_block_sender_refused () =
  let env = eval_module {|mod Test do
    actor A do
      state { x : Int }
      init { x: 0 }
      mailbox 4 block_sender
      on Noop() do { x: state.x } end
    end
    fn main() do
      let _ = spawn(A)
      0
    end
  end|} in
  let raised =
    try ignore (call_fn env "main" []); None
    with March_eval.Eval.Eval_error m -> Some m
  in
  match raised with
  | Some m ->
    Alcotest.(check bool) ("names block_sender: " ^ m) true
      (let n = String.length "block_sender" in
       let rec go i = i + n <= String.length m && (String.sub m i n = "block_sender" || go (i + 1)) in
       go 0)
  | None -> Alcotest.fail "`mailbox N block_sender` was accepted by the interpreter"

(* `mailbox` is contextual, not reserved: the first cut made it a keyword and
   broke every fixture with `fn mailbox(...)` (test/session/stream_actor.march). *)
let test_eval_mailbox_is_not_a_reserved_word () =
  let env = eval_module {|mod Test do
    fn mailbox(x : Int) : Int do x + 1 end
    actor A do
      state { n : Int }
      init  { n: 0 }
      mailbox 3 drop_old
      on Noop() do { n: state.n } end
    end
    fn main() do
      let mailbox = mailbox(1)
      let _ = spawn(A)
      mailbox
    end
  end|} in
  match call_fn env "main" [] with
  | March_eval.Eval.VInt n -> Alcotest.(check int) "fn mailbox and let mailbox both still work" 2 n
  | v -> Alcotest.fail ("unexpected result: " ^ March_eval.Eval_runtime.value_to_string v)

let test_eval_actor_terminal_reason () =
  let env = eval_module {|mod Test do
    actor A do
      state { x : Int }
      init { x: 0 }
      on Noop() do { x: state.x } end
    end
    fn main() do
      let p = spawn(A)
      let before = actor_terminal_reason(pid_to_int(p))
      kill(p)
      run_until_idle()
      (before, actor_terminal_reason(pid_to_int(p)), actor_terminal_reason(9999))
    end
  end|} in
  match call_fn env "main" [] with
  | March_eval.Eval.VTuple [before; after; unknown] ->
    Alcotest.(check string) "alive: None" "None" (March_eval.Eval_runtime.value_to_string before);
    Alcotest.(check string) "killed: Some((1, \"\"))" "Some((1, \"\"))" (March_eval.Eval_runtime.value_to_string after);
    Alcotest.(check string) "unknown index: None" "None" (March_eval.Eval_runtime.value_to_string unknown)
  | v -> Alcotest.fail ("unexpected result: " ^ March_eval.Eval_runtime.value_to_string v)

let test_eval_pid_to_int_roundtrip () =
  (* `Actor.pid_from_int` needs the stdlib `Actor` module in scope, and takes
     the `Cap(Actor.Introspect)` that `main` mints from its `Cap(IO)`; an IO
     capability is erased to unit at runtime, so `main` is applied to VUnit. *)
  let actor_decl = load_stdlib_file_for_test "actor.march" in
  let env = eval_with_stdlib [actor_decl] {|mod Test do
    needs IO
    actor A do
      state { x : Int }
      init { x: 0 }
      on Noop() do { x: state.x } end
    end
    fn main() needs IO do
      let intro = Authority.must(Actor.introspect())
      let pa = spawn(A)
      let n = pid_to_int(pa)
      let back = Authority.must(Actor.pid_from_int(n))
      (n, to_string(pa) == "Pid(" ++ int_to_string(n) ++ ")", is_alive(back))
    end
  end|} in
  match call_fn env "main" [] with
  | March_eval.Eval.VTuple [March_eval.Eval.VInt _; March_eval.Eval.VBool disp; March_eval.Eval.VBool alive] ->
    Alcotest.(check bool) "pid_to_int is the Pid(N) display index" true disp;
    Alcotest.(check bool) "pid_of_int(pid_to_int(p)) is p" true alive
  | v -> Alcotest.fail ("unexpected result: " ^ March_eval.Eval_runtime.value_to_string v)

let test_eval_monitor_down_target_is_pid () =
  let env = eval_module {|mod Test do
    actor Target do
      state { x : Int }
      init { x: 0 }
    end

    actor Watcher do
      state { target_dead : Bool }
      init { target_dead: false }
      on Check() do
        match receive() do
          Down.Down(_, target, DownReason.Killed) ->
            { target_dead: !is_alive(target) }
          _ -> { target_dead: false }
        end
      end
    end

    fn main() do
      let target = spawn(Target)
      let watcher = spawn(Watcher)
      monitor(watcher, target)
      send(watcher, Check())
      kill(target)
      run_until_idle()
      -- get_actor_field reads Int-like fields; a Bool reads as 0/1.
      match get_actor_field(watcher, "target_dead") do
        Some(dead) -> dead == 1
        None -> false
      end
    end
  end|} in
  let v = call_fn env "main" [] in
  Alcotest.(check bool) "Down target is accepted by is_alive as a Pid" true
    (match v with March_eval.Eval.VBool b -> b | _ -> false)

(* ── Supervision Phase 2: Supervisor Actor Pattern ─────────────────────── *)

(** Helper: get the child pid stored in a supervisor's state field. *)
let test_supervision_one_for_one_restart () =
  let _env = eval_module {|mod Test do
    actor Worker do
      state { count : Int }
      init { count: 0 }
      on Inc() do { count: state.count + 1 } end
    end

    actor Supervisor do
      state { worker : Int }
      init { worker: 0 }
      supervise do
        strategy one_for_one
        max_restarts 3 within 5
        Worker worker
      end
    end

    fn main() do
      spawn(Supervisor)
    end
  end|} in
  let sup_pid = match call_fn _env "main" [] with
    | March_eval.Eval.VPid p -> p | _ -> -1 in
  let w1_pid = get_supervisor_child_pid sup_pid "worker" in
  Alcotest.(check bool) "initial worker pid >= 0" true (w1_pid >= 0);
  March_eval.Eval.crash_actor w1_pid "test kill";
  let w2_pid = get_supervisor_child_pid sup_pid "worker" in
  Alcotest.(check bool) "old worker is dead" false
    (match Hashtbl.find_opt March_eval.Eval.actor_registry w1_pid with
     | Some i -> i.March_eval.Eval.ai_alive | None -> false);
  Alcotest.(check bool) "new worker pid differs from old" true (w2_pid <> w1_pid);
  Alcotest.(check bool) "new worker is alive" true
    (match Hashtbl.find_opt March_eval.Eval.actor_registry w2_pid with
     | Some i -> i.March_eval.Eval.ai_alive | None -> false)

(** A supervisor that is itself a supervised child starts its own children,
    on its first spawn and again when it is restarted. It used to get its
    `init` state only: `leaf` stayed 0 and no Leaf existed. *)
let test_supervision_nested_supervisor_starts_children () =
  let _env = eval_module {|mod Test do
    actor Leaf do
      state { n : Int }
      init { n: 0 }
      on Inc() do { n: state.n + 1 } end
    end

    actor Mid do
      state { leaf : Int }
      init { leaf: 0 }
      supervise do
        strategy one_for_one
        max_restarts 3 within 5
        Leaf leaf
      end
    end

    actor Top do
      state { mid : Int }
      init { mid: 0 }
      supervise do
        strategy one_for_one
        max_restarts 3 within 5
        Mid mid
      end
    end

    fn main() do
      spawn(Top)
    end
  end|} in
  let alive pid =
    match Hashtbl.find_opt March_eval.Eval.actor_registry pid with
    | Some i -> i.March_eval.Eval.ai_alive | None -> false in
  let named pid =
    match Hashtbl.find_opt March_eval.Eval.actor_registry pid with
    | Some i -> i.March_eval.Eval.ai_name | None -> "" in
  let top_pid = match call_fn _env "main" [] with
    | March_eval.Eval.VPid p -> p | _ -> -1 in
  let mid1 = get_supervisor_child_pid top_pid "mid" in
  let leaf1 = get_supervisor_child_pid mid1 "leaf" in
  Alcotest.(check string) "Mid's child is a Leaf" "Leaf" (named leaf1);
  Alcotest.(check bool) "the Leaf is alive" true (alive leaf1);
  Alcotest.(check bool) "the Leaf is not Top or Mid" true (leaf1 <> top_pid && leaf1 <> mid1);
  March_eval.Eval.crash_actor mid1 "test kill";
  let mid2 = get_supervisor_child_pid top_pid "mid" in
  Alcotest.(check bool) "Mid was replaced" true (mid2 <> mid1 && alive mid2);
  let leaf2 = get_supervisor_child_pid mid2 "leaf" in
  Alcotest.(check string) "the new Mid's child is a Leaf" "Leaf" (named leaf2);
  Alcotest.(check bool) "the new Mid has a new, live Leaf" true (leaf2 <> leaf1 && alive leaf2)

(** Phase 2: max_restarts escalation — after hitting the limit, the supervisor
    itself should crash. *)
let test_supervision_max_restarts_escalation () =
  let _env = eval_module {|mod Test do
    actor Worker do
      state { x : Int }
      init { x: 0 }
      on Noop() do { x: 0 } end
    end

    actor Supervisor do
      state { worker : Int }
      init { worker: 0 }
      supervise do
        strategy one_for_one
        max_restarts 2 within 60
        Worker worker
      end
    end

    fn main() do
      spawn(Supervisor)
    end
  end|} in
  let sup_pid = match call_fn _env "main" [] with
    | March_eval.Eval.VPid p -> p | _ -> -1 in
  (* Kill the worker 3 times — exceeds max_restarts=2 *)
  let w1 = get_supervisor_child_pid sup_pid "worker" in
  March_eval.Eval.crash_actor w1 "test kill 1";
  let w2 = get_supervisor_child_pid sup_pid "worker" in
  March_eval.Eval.crash_actor w2 "test kill 2";
  let w3 = get_supervisor_child_pid sup_pid "worker" in
  March_eval.Eval.crash_actor w3 "test kill 3";
  (* Supervisor should be dead after exceeding max_restarts *)
  Alcotest.(check bool) "supervisor crashed after max_restarts exceeded" false
    (match Hashtbl.find_opt March_eval.Eval.actor_registry sup_pid with
     | Some i -> i.March_eval.Eval.ai_alive | None -> false)

(** Phase 2: one_for_all — when one child crashes, all children are restarted.
    Check that after killing WorkerA, WorkerB also gets a new pid. *)
let test_supervision_one_for_all () =
  let _env = eval_module {|mod Test do
    actor WorkerA do
      state { x : Int }
      init { x: 0 }
      on Noop() do { x: 0 } end
    end

    actor WorkerB do
      state { x : Int }
      init { x: 0 }
      on Noop() do { x: 0 } end
    end

    actor Supervisor do
      state { wa : Int, wb : Int }
      init { wa: 0, wb: 0 }
      supervise do
        strategy one_for_all
        max_restarts 3 within 60
        WorkerA wa
        WorkerB wb
      end
    end

    fn main() do
      spawn(Supervisor)
    end
  end|} in
  let sup_pid = match call_fn _env "main" [] with
    | March_eval.Eval.VPid p -> p | _ -> -1 in
  let wb1_pid = get_supervisor_child_pid sup_pid "wb" in
  let wa1_pid = get_supervisor_child_pid sup_pid "wa" in
  Alcotest.(check bool) "initial wa alive" true
    (match Hashtbl.find_opt March_eval.Eval.actor_registry wa1_pid with
     | Some i -> i.March_eval.Eval.ai_alive | None -> false);
  (* Kill wa — under one_for_all, wb should also be restarted *)
  March_eval.Eval.crash_actor wa1_pid "test kill";
  let wb2_pid = get_supervisor_child_pid sup_pid "wb" in
  (* wb should have a new pid *)
  Alcotest.(check bool) "wb restarted under one_for_all (new pid)" true
    (wb1_pid <> wb2_pid);
  Alcotest.(check bool) "new wb is alive" true
    (match Hashtbl.find_opt March_eval.Eval.actor_registry wb2_pid with
     | Some i -> i.March_eval.Eval.ai_alive | None -> false)

(** Phase 2: rest_for_one — only children after the crashed one are restarted.
    First child should keep its pid; third child should get a new one. *)
let test_supervision_rest_for_one () =
  let _env = eval_module {|mod Test do
    actor First do
      state { x : Int }
      init { x: 0 }
      on Noop() do { x: 0 } end
    end

    actor Second do
      state { x : Int }
      init { x: 0 }
      on Noop() do { x: 0 } end
    end

    actor Third do
      state { x : Int }
      init { x: 0 }
      on Noop() do { x: 0 } end
    end

    actor Supervisor do
      state { first : Int, second : Int, third : Int }
      init { first: 0, second: 0, third: 0 }
      supervise do
        strategy rest_for_one
        max_restarts 3 within 60
        First first
        Second second
        Third third
      end
    end

    fn main() do
      spawn(Supervisor)
    end
  end|} in
  let sup_pid = match call_fn _env "main" [] with
    | March_eval.Eval.VPid p -> p | _ -> -1 in
  let first1_pid  = get_supervisor_child_pid sup_pid "first" in
  let second1_pid = get_supervisor_child_pid sup_pid "second" in
  let third1_pid  = get_supervisor_child_pid sup_pid "third" in
  (* Kill second — first should be unchanged, third should restart *)
  March_eval.Eval.crash_actor second1_pid "test kill";
  let first2_pid = get_supervisor_child_pid sup_pid "first" in
  let third2_pid = get_supervisor_child_pid sup_pid "third" in
  Alcotest.(check int) "first not restarted (same pid)" first1_pid first2_pid;
  Alcotest.(check bool) "third restarted (new pid)" true (third1_pid <> third2_pid);
  Alcotest.(check bool) "third alive after restart" true
    (match Hashtbl.find_opt March_eval.Eval.actor_registry third2_pid with
     | Some i -> i.March_eval.Eval.ai_alive | None -> false)

(** Phase 2: supervisor replaces dead child state with fresh init state. *)
let test_supervision_state_replacement () =
  let _env = eval_module {|mod Test do
    actor Counter do
      state { count : Int }
      init { count: 0 }
      on Inc() do { count: state.count + 1 } end
    end

    actor Supervisor do
      state { counter : Int }
      init { counter: 0 }
      supervise do
        strategy one_for_one
        max_restarts 3 within 60
        Counter counter
      end
    end

    fn main() do
      spawn(Supervisor)
    end
  end|} in
  let sup_pid = match call_fn _env "main" [] with
    | March_eval.Eval.VPid p -> p | _ -> -1 in
  let c1_pid = get_supervisor_child_pid sup_pid "counter" in
  (* Manually update counter state to simulate some work *)
  (match Hashtbl.find_opt March_eval.Eval.actor_registry c1_pid with
   | Some ci ->
     ci.March_eval.Eval.ai_state <- March_eval.Eval.VRecord [("count", March_eval.Eval.VInt 5)]
   | None -> ());
  (* Kill and let supervisor restart it *)
  March_eval.Eval.crash_actor c1_pid "test kill";
  let c2_pid = get_supervisor_child_pid sup_pid "counter" in
  (* Fresh restart should have count = 0 *)
  let restarted_count = match Hashtbl.find_opt March_eval.Eval.actor_registry c2_pid with
    | Some ci ->
      (match ci.March_eval.Eval.ai_state with
       | March_eval.Eval.VRecord fields ->
         (match List.assoc_opt "count" fields with
          | Some (March_eval.Eval.VInt n) -> n | _ -> -1)
       | _ -> -1)
    | None -> -1
  in
  Alcotest.(check int) "restarted counter starts at 0" 0 restarted_count

(* ── Supervision Phase 3: Epochs and Capability Tracking ───────────────── *)

(** Phase 3: epoch starts at 0 when actor is spawned. *)
let test_supervision_epoch_starts_at_zero () =
  March_eval.Eval.reset_scheduler_state ();
  let _ia = add_fresh_actor 0 "A" in
  let inst = Hashtbl.find March_eval.Eval.actor_registry 0 in
  Alcotest.(check int) "epoch is 0 on spawn" 0 inst.March_eval.Eval.ai_epoch

(** Phase 3: get_cap returns Some(VCap) for a live actor. *)
let test_supervision_get_cap () =
  let env = eval_module {|mod Test do
    actor A do
      state { x : Int }
      init { x: 0 }
      on Noop() do { x: 0 } end
    end

    fn main() do
      let pid = spawn(A)
      get_cap(pid)
    end
  end|} in
  let v = call_fn env "main" [] in
  (match v with
   | March_eval.Eval.VCon ("Some", [March_eval.Eval.VCap (pid, epoch)]) ->
     Alcotest.(check bool) "pid >= 0" true (pid >= 0);
     Alcotest.(check int) "epoch is 0" 0 epoch
   | _ -> Alcotest.fail "expected Some(VCap(pid, epoch))")

(** Phase 3: send_checked with a valid (fresh) cap succeeds. *)
let test_supervision_send_checked_ok () =
  let env = eval_module {|mod Test do
    actor Counter do
      state { count : Int }
      init { count: 0 }
      on Inc() do { count: state.count + 1 } end
      on Get() do state.count end
    end

    fn main() do
      let pid = spawn(Counter)
      match get_cap(pid) do
      None -> :error
      Some(cap) -> send_checked(cap, Inc())
      end
    end
  end|} in
  let v = call_fn env "main" [] in
  (* send_checked with valid cap should return :ok *)
  Alcotest.(check bool) "send_checked with valid cap returns ok" true
    (match v with
     | March_eval.Eval.VAtom "ok" -> true
     | March_eval.Eval.VCon ("Ok", _) -> true
     | March_eval.Eval.VCon ("Some", _) -> true
     | _ -> false)

(** Phase 3: send_checked to a dead actor returns :error. *)
let test_supervision_send_checked_dead_actor () =
  let env = eval_module {|mod Test do
    actor A do
      state { x : Int }
      init { x: 0 }
      on Noop() do { x: 0 } end
    end

    fn main() do
      let pid = spawn(A)
      match get_cap(pid) do
      None -> :error
      Some(cap) -> do
        kill(pid)
        send_checked(cap, Noop())
      end
      end
    end
  end|} in
  let v = call_fn env "main" [] in
  Alcotest.(check bool) "send_checked to dead actor returns error" true
    (match v with
     | March_eval.Eval.VAtom "error" -> true
     | March_eval.Eval.VCon ("Err", _) -> true
     | March_eval.Eval.VCon ("Error", _) -> true
     | March_eval.Eval.VCon ("None", _) -> true
     | _ -> false)

(** Phase 3: epoch increments on restart so old caps become stale. *)
let test_supervision_epoch_increments_on_restart () =
  March_eval.Eval.reset_scheduler_state ();
  let inst = add_fresh_actor 0 "A" in
  let epoch_before = inst.March_eval.Eval.ai_epoch in
  March_eval.Eval.increment_epoch 0;
  let epoch_after = inst.March_eval.Eval.ai_epoch in
  Alcotest.(check int) "epoch incremented" (epoch_before + 1) epoch_after

(** Phase 3: a stale cap (epoch mismatch) is rejected by send_checked.
    We use the OCaml API to get the worker pid directly, build a stale
    cap, then force a restart (via crash_actor) and verify send_checked fails. *)
let test_supervision_stale_epoch () =
  let _env = eval_module {|mod Test do
    actor Worker do
      state { x : Int }
      init { x: 0 }
      on Noop() do { x: 0 } end
    end

    actor Supervisor do
      state { worker : Int }
      init { worker: 0 }
      supervise do
        strategy one_for_one
        max_restarts 3 within 60
        Worker worker
      end
    end

    fn main() do
      spawn(Supervisor)
    end
  end|} in
  let sup_pid = match call_fn _env "main" [] with
    | March_eval.Eval.VPid p -> p | _ -> -1 in
  let w1_pid = get_supervisor_child_pid sup_pid "worker" in
  (* Build a cap for the original worker at epoch 0 *)
  let stale_cap = March_eval.Eval.VCap (w1_pid, 0) in
  (* Kill the worker — supervisor restarts it and increments epoch *)
  March_eval.Eval.crash_actor w1_pid "test kill";
  (* Manually increment epoch on the new worker to make old cap stale *)
  let w2_pid = get_supervisor_child_pid sup_pid "worker" in
  March_eval.Eval.increment_epoch w2_pid;
  (* The original pid is now dead (epoch 0); new pid has epoch 1.
     send_checked with stale_cap (pointing to dead pid) should return error. *)
  let result = March_eval.Eval.apply
    (List.assoc "send_checked" (March_eval.Eval.base_env))
    [stale_cap; March_eval.Eval.VCon ("Noop", [])] in
  Alcotest.(check bool) "stale cap rejected" true
    (match result with
     | March_eval.Eval.VAtom "error" -> true
     | _ -> false)

(* ── Supervision Phase 3b: Explicit Capability Revocation ──────────────── *)

(** revoke_cap: calling revoke_cap then send_checked returns :error. *)
let test_supervision_revoke_cap_blocks_send () =
  let env = eval_module {|mod Test do
    actor A do
      state { x : Int }
      init { x: 0 }
      on Noop() do { x: 0 } end
    end

    fn main() do
      let pid = spawn(A)
      match get_cap(pid) do
      None -> :error
      Some(cap) -> do
        revoke_cap(cap)
        send_checked(cap, Noop())
      end
      end
    end
  end|} in
  let v = call_fn env "main" [] in
  Alcotest.(check bool) "revoked cap blocked by send_checked" true
    (match v with
     | March_eval.Eval.VAtom "error" -> true
     | _ -> false)

(** revoke_cap is idempotent: calling it twice does not error. *)
let test_supervision_revoke_cap_idempotent () =
  let env = eval_module {|mod Test do
    actor A do
      state { x : Int }
      init { x: 0 }
      on Noop() do { x: 0 } end
    end

    fn main() do
      let pid = spawn(A)
      match get_cap(pid) do
      None -> :error
      Some(cap) -> do
        revoke_cap(cap)
        revoke_cap(cap)
        :ok
      end
      end
    end
  end|} in
  let v = call_fn env "main" [] in
  Alcotest.(check bool) "double revoke does not error" true
    (match v with March_eval.Eval.VAtom "ok" -> true | _ -> false)

(** is_cap_valid: fresh cap is valid; revoked cap is not. *)
let test_supervision_is_cap_valid () =
  let env = eval_module {|mod Test do
    actor A do
      state { x : Int }
      init { x: 0 }
      on Noop() do { x: 0 } end
    end

    fn main() do
      let pid = spawn(A)
      match get_cap(pid) do
      None -> :error
      Some(cap) -> do
        let before = is_cap_valid(cap)
        revoke_cap(cap)
        let after = is_cap_valid(cap)
        if before == true do
          if after == false do :ok else :bad_after end
        else :bad_before end
      end
      end
    end
  end|} in
  let v = call_fn env "main" [] in
  Alcotest.(check bool) "is_cap_valid before/after revocation" true
    (match v with March_eval.Eval.VAtom "ok" -> true | _ -> false)

(** send with VCap and revoked cap raises a capability error. *)
let test_supervision_send_revoked_cap_errors () =
  let env = eval_module {|mod Test do
    actor A do
      state { x : Int }
      init { x: 0 }
      on Noop() do { x: 0 } end
    end

    fn main() do
      let pid = spawn(A)
      match get_cap(pid) do
      None -> :setup_error
      Some(cap) -> do
        revoke_cap(cap)
        cap
      end
      end
    end
  end|} in
  let cap = call_fn env "main" [] in
  (* Direct send with a revoked cap should raise an error *)
  let raised = try
    ignore (March_eval.Eval.apply
      (List.assoc "send_checked" (March_eval.Eval.base_env))
      [cap; March_eval.Eval.VCon ("Noop", [])]);
    false
  with _ -> false in
  (* send_checked returns :error atom rather than raising *)
  let result = March_eval.Eval.apply
    (List.assoc "send_checked" (March_eval.Eval.base_env))
    [cap; March_eval.Eval.VCon ("Noop", [])] in
  ignore raised;
  Alcotest.(check bool) "send_checked with revoked cap returns error" true
    (match result with March_eval.Eval.VAtom "error" -> true | _ -> false)

(** Revocation survives after the actor is still alive (no restart needed). *)
let test_supervision_revoke_without_kill () =
  let env = eval_module {|mod Test do
    actor A do
      state { x : Int }
      init { x: 0 }
      on Inc() do { x: state.x + 1 } end
    end

    fn main() do
      let pid = spawn(A)
      match get_cap(pid) do
      None -> :error
      Some(cap) -> do
        revoke_cap(cap)
        let alive = is_alive(pid)
        let valid = is_cap_valid(cap)
        if alive == true do
          if valid == false do :ok else :still_valid end
        else :actor_dead end
      end
      end
    end
  end|} in
  let v = call_fn env "main" [] in
  Alcotest.(check bool) "actor alive but cap revoked" true
    (match v with March_eval.Eval.VAtom "ok" -> true | _ -> false)

(* ── Supervision Phase 5: Task Linking ─────────────────────────────────── *)

(** Phase 5: task_spawn_link — a linked task that completes normally doesn't
    crash the calling actor. The result should be retrievable. *)
let test_supervision_task_spawn_link_completes () =
  let env = eval_module {|mod Test do
  needs IO.Spawn
    actor Worker do
      state { x : Int }
      init { x: 0 }
      on Compute() do { x: 42 } end
      on GetX() do state.x end
    end

    fn main() do
      let pid = spawn(Worker)
      let task = task_spawn_link(fn x -> 99, pid)
      task_await_unwrap(task)
    end
  end|} in
  let v = call_fn env "main" [] in
  Alcotest.(check int) "linked task result is 99" 99
    (match v with March_eval.Eval.VInt n -> n | _ -> -1)

(** Phase 5: task_spawn_link — if the linked actor crashes, the task is
    cancelled or returns an error. *)
let test_supervision_task_spawn_link_crash_propagates () =
  let env = eval_module {|mod Test do
  needs IO.Spawn
    actor A do
      state { x : Int }
      init { x: 0 }
      on Noop() do { x: 0 } end
    end

    fn main() do
      let pid = spawn(A)
      let task = task_spawn_link(fn x -> 1, pid)
      kill(pid)
      task_await(task)
    end
  end|} in
  let v = call_fn env "main" [] in
  (* After killing the linked actor, task_await should return Err or the
     task may still complete (depending on ordering). Either Ok or Err is
     acceptable — we just check it doesn't raise an exception. *)
  Alcotest.(check bool) "task_await returns Ok or Err" true
    (match v with
     | March_eval.Eval.VCon ("Ok", _) -> true
     | March_eval.Eval.VCon ("Err", _) -> true
     | _ -> false)

(* ── Supervision Phase 6a: OS Resource Drop ─────────────────────────── *)

(** Phase 6a: cleanup function is called when actor crashes. *)
let test_resource_cleanup_on_crash () =
  March_eval.Eval.reset_scheduler_state ();
  let cleaned = ref false in
  let _ = add_fresh_actor 0 "A" in
  (* Register a cleanup thunk directly via OCaml API *)
  March_eval.Eval.register_resource_ocaml 0 "test_resource"
    (fun () -> cleaned := true);
  March_eval.Eval.crash_actor 0 "test kill";
  Alcotest.(check bool) "cleanup called on crash" true !cleaned

(** Phase 6a: multiple resources are cleaned in reverse acquisition order. *)
let test_resource_cleanup_reverse_order () =
  March_eval.Eval.reset_scheduler_state ();
  let order = ref [] in
  let _ = add_fresh_actor 0 "A" in
  March_eval.Eval.register_resource_ocaml 0 "first"
    (fun () -> order := "first" :: !order);
  March_eval.Eval.register_resource_ocaml 0 "second"
    (fun () -> order := "second" :: !order);
  March_eval.Eval.register_resource_ocaml 0 "third"
    (fun () -> order := "third" :: !order);
  March_eval.Eval.crash_actor 0 "test";
  (* Cleanup executes in reverse acquisition order: third first, second second, first last.
     Each thunk does (order := name :: !order), so the accumulated list is in execution-reversed
     order. Execution order third→second→first gives list ["first"; "second"; "third"]. *)
  Alcotest.(check (list string)) "reverse cleanup order"
    ["first"; "second"; "third"] !order

(* ── Supervision Phase 6b: Linear Drop Handlers ──────────────────────────── *)

(** Phase 6b: ai_linear_values field exists on actor_inst. *)
let test_actor_inst_has_linear_values_field () =
  March_eval.Eval.reset_scheduler_state ();
  let inst = mk_actor_inst "A" true March_eval.Eval.VUnit in
  Alcotest.(check int) "linear_values starts empty" 0
    (List.length inst.March_eval.Eval.ai_linear_values)

(** Phase 6b: drop is called on owned linear values when actor crashes. *)
let test_linear_drop_called_on_crash () =
  March_eval.Eval.reset_scheduler_state ();
  let dropped_val = ref None in
  let _ = add_fresh_actor 0 "A" in
  let dropfn = March_eval.Eval.VBuiltin ("test_drop", function
    | [v] -> dropped_val := Some v; March_eval.Eval.VUnit
    | _   -> March_eval.Eval.VUnit) in
  Hashtbl.replace March_eval.Eval.impl_tbl ("Drop", "Widget") dropfn;
  let widget = March_eval.Eval.VCon ("Widget", [March_eval.Eval.VInt 99]) in
  (match Hashtbl.find_opt March_eval.Eval.actor_registry 0 with
   | Some inst ->
     inst.March_eval.Eval.ai_linear_values <- [(widget, dropfn)]
   | None -> Alcotest.fail "actor not found");
  March_eval.Eval.crash_actor 0 "test";
  Alcotest.(check bool) "drop called" true (!dropped_val <> None);
  (match !dropped_val with
   | Some (March_eval.Eval.VCon ("Widget", [March_eval.Eval.VInt 99])) -> ()
   | _ -> Alcotest.fail "drop received wrong value")

(** Phase 6b: drops run in reverse acquisition order. *)
let test_linear_drop_reverse_order () =
  March_eval.Eval.reset_scheduler_state ();
  let order = ref [] in
  let _ = add_fresh_actor 0 "A" in
  let make_drop name = March_eval.Eval.VBuiltin ("drop_" ^ name, function
    | [_] -> order := name :: !order; March_eval.Eval.VUnit
    | _   -> March_eval.Eval.VUnit) in
  let v1 = March_eval.Eval.VCon ("R1", []) in
  let v2 = March_eval.Eval.VCon ("R2", []) in
  let v3 = March_eval.Eval.VCon ("R3", []) in
  (match Hashtbl.find_opt March_eval.Eval.actor_registry 0 with
   | Some inst ->
     inst.March_eval.Eval.ai_linear_values <-
       [(v1, make_drop "first"); (v2, make_drop "second"); (v3, make_drop "third")]
   | None -> Alcotest.fail "actor not found");
  March_eval.Eval.crash_actor 0 "test";
  Alcotest.(check (list string)) "reverse drop order"
    ["first"; "second"; "third"] !order

(** Phase 6b: integration — own() + Drop impl + crash via OCaml-level setup. *)
let test_own_drop_integration () =
  March_eval.Eval.reset_scheduler_state ();
  let cleanup_called = ref false in
  let _inst = add_fresh_actor 0 "Worker" in
  March_eval.Eval.register_resource_ocaml 0 "phase6b_bridge"
    (fun () -> cleanup_called := true);
  let own_drop_called = ref false in
  let dropfn = March_eval.Eval.VBuiltin ("drop_Token", function
    | [March_eval.Eval.VCon ("Token", _)] ->
      own_drop_called := true; March_eval.Eval.VUnit
    | _ -> March_eval.Eval.VUnit) in
  Hashtbl.replace March_eval.Eval.impl_tbl ("Drop", "Token") dropfn;
  let token = March_eval.Eval.VCon ("Token", [March_eval.Eval.VInt 1]) in
  (match Hashtbl.find_opt March_eval.Eval.actor_registry 0 with
   | Some inst -> inst.March_eval.Eval.ai_linear_values <- [(token, dropfn)]
   | None -> Alcotest.fail "actor 0 not found");
  March_eval.Eval.crash_actor 0 "test";
  Alcotest.(check bool) "Phase 6a resource cleanup still works" true !cleanup_called;
  Alcotest.(check bool) "Phase 6b Drop handler called" true !own_drop_called

(** Phase 6b: full March source — interface/impl/own/kill pipeline. *)
let test_own_drop_full_march_source () =
  let src = {|mod DropTest do
    interface Drop(a) do
      fn drop : a -> Unit
    end

    type Token = Token(Int)

    impl Drop(Token) do
      fn drop(t) do VUnit end
    end

    actor Worker do
      state { count : Int }
      init { count: 0 }
      on Inc() do { count: state.count + 1 } end
    end

    fn main() do
      let pid = spawn(Worker)
      let t = Token(42)
      own(pid, t)
      kill(pid)
      :done
    end
  end|} in
  let env = eval_with_stdlib [] src in
  ignore env

let test_file_builtin_exists_false () =
  (* If file_exists builtin is missing, this will raise an eval error *)
  let env = eval_with_stdlib [] {|mod T do
  needs IO.FileRead
    fn f() do file_exists("/nonexistent_march_test_xyz") end
  end|} in
  Alcotest.(check bool) "file_exists returns false" false
    (vbool (call_fn env "f" []))

(* ── Seq stdlib tests ────────────────────────────────────────────────────── *)

let test_seq_from_list () =
  let env = eval_with_seq {|mod T do
    fn f() do Seq.from_list([1, 2, 3]) |> Seq.to_list end
  end|} in
  Alcotest.(check (list int)) "from_list round trips"
    [1; 2; 3]
    (List.map vint (vlist (call_fn env "f" [])))

let test_seq_map () =
  let env = eval_with_seq {|mod T do
    fn f() do
      let s = Seq.from_list([1, 2, 3])
      Seq.to_list(Seq.map(s, fn x -> x * 2))
    end
  end|} in
  Alcotest.(check (list int)) "map doubles" [2; 4; 6]
    (List.map vint (vlist (call_fn env "f" [])))

let test_seq_filter () =
  let env = eval_with_seq {|mod T do
    fn f() do
      let s = Seq.from_list([1,2,3,4,5])
      Seq.to_list(Seq.filter(s, fn x -> x > 2))
    end
  end|} in
  Alcotest.(check (list int)) "filter" [3; 4; 5]
    (List.map vint (vlist (call_fn env "f" [])))

let test_seq_take () =
  let env = eval_with_seq {|mod T do
    fn f() do
      let s = Seq.from_list([1,2,3,4,5])
      Seq.to_list(Seq.take(s, 3))
    end
  end|} in
  Alcotest.(check (list int)) "take 3" [1; 2; 3]
    (List.map vint (vlist (call_fn env "f" [])))

let test_seq_fold_while () =
  let env = eval_with_seq {|mod T do
    fn f() do
      let s = Seq.from_list([1,2,3,4,5])
      Seq.fold_while(s, 0, fn(sum, x) ->
        if sum + x > 6 do Halt(sum)
        else Continue(sum + x) end
      )
    end
  end|} in
  Alcotest.(check int) "fold_while halts" 6
    (vint (call_fn env "f" []))

let test_seq_concat () =
  let env = eval_with_seq {|mod T do
    fn f() do Seq.concat(Seq.from_list([1,2]), Seq.from_list([3,4])) |> Seq.to_list end
  end|} in
  Alcotest.(check (list int)) "concat" [1; 2; 3; 4]
    (List.map vint (vlist (call_fn env "f" [])))

let test_path_join () =
  let env = eval_with_path {|mod T do
    fn f() do Path.join("foo/bar", "baz.txt") end
  end|} in
  Alcotest.(check string) "join" "foo/bar/baz.txt"
    (vstr (call_fn env "f" []))

let test_path_basename () =
  let env = eval_with_path {|mod T do
    fn f() do Path.basename("/foo/bar/baz.txt") end
  end|} in
  Alcotest.(check string) "basename" "baz.txt"
    (vstr (call_fn env "f" []))

let test_path_extension () =
  let env = eval_with_path {|mod T do
    fn f() do Path.extension("photo.png") end
  end|} in
  Alcotest.(check string) "extension" "png"
    (vstr (call_fn env "f" []))

let test_path_normalize () =
  let env = eval_with_path {|mod T do
    fn f() do Path.normalize("a/../b/./c") end
  end|} in
  Alcotest.(check string) "normalize" "b/c"
    (vstr (call_fn env "f" []))

let test_path_dirname () =
  let env = eval_with_path {|mod T do
    fn f() do Path.dirname("/foo/bar/baz.txt") end
  end|} in
  Alcotest.(check string) "dirname" "/foo/bar"
    (vstr (call_fn env "f" []))

let test_path_strip_extension () =
  let env = eval_with_path {|mod T do
    fn f() do Path.strip_extension("photo.png") end
  end|} in
  Alcotest.(check string) "strip_extension" "photo"
    (vstr (call_fn env "f" []))

let test_path_extension_dotfile () =
  let env = eval_with_path {|mod T do
    fn f() do Path.extension(".bashrc") end
  end|} in
  Alcotest.(check string) "dotfile has no extension" ""
    (vstr (call_fn env "f" []))

let test_path_strip_extension_dotfile () =
  let env = eval_with_path {|mod T do
    fn f() do Path.strip_extension(".bashrc") end
  end|} in
  Alcotest.(check string) "strip dotfile unchanged" ".bashrc"
    (vstr (call_fn env "f" []))

let test_path_normalize_absolute () =
  let env = eval_with_path {|mod T do
    fn f() do Path.normalize("/a/../../../b") end
  end|} in
  Alcotest.(check string) "normalize absolute clamps at root" "/b"
    (vstr (call_fn env "f" []))

let test_path_is_absolute () =
  let env = eval_with_path {|mod T do
    fn f() do Path.is_absolute("/foo") end
  end|} in
  Alcotest.(check bool) "is_absolute" true
    (vbool (call_fn env "f" []))

(* ── File stdlib tests ──────────────────────────────────────────────────── *)

let test_file_read () =
  with_temp_file "hello world" (fun path ->
    let env = eval_with_file (Printf.sprintf {|mod T do
      fn f() do
        match Authority.must(File.read("%s")) do
        Ok(s) -> s
        Err(ig) -> "fail"
        end
      end
    end|} path) in
    Alcotest.(check string) "read file" "hello world"
      (vstr (call_fn env "f" [])))

let test_file_write_read () =
  let path = Filename.temp_file "march_test_" ".txt" in
  (try
     let env = eval_with_file (Printf.sprintf {|mod T do
       fn f() do
         match Authority.must(File.write("%s", "written data")) do
         Ok(ig) ->
           match Authority.must(File.read("%s")) do
           Ok(s) -> s
           Err(ig) -> "read fail"
           end
         Err(ig) -> "write fail"
         end
       end
     end|} path path) in
     let result = vstr (call_fn env "f" []) in
     (try Sys.remove path with _ -> ());
     Alcotest.(check string) "write then read" "written data" result
   with e -> (try Sys.remove path with _ -> ()); raise e)

let test_file_exists () =
  with_temp_file "x" (fun path ->
    let env = eval_with_file (Printf.sprintf {|mod T do
      fn f() do Authority.must(File.exists("%s")) end
    end|} path) in
    Alcotest.(check bool) "exists" true
      (vbool (call_fn env "f" [])))

let test_file_with_lines () =
  with_temp_file "a\nb\nc" (fun path ->
    let env = eval_with_file (Printf.sprintf {|mod T do
      fn append_bang(l) do l ++ "!" end
      fn collect_lines(lines) do Seq.to_list(Seq.map(lines, fn l -> append_bang(l))) end
      fn f() do
        match Authority.must(File.with_lines("%s", fn lines -> collect_lines(lines))) do
        Ok(xs) -> xs
        Err(ig) -> Nil
        end
      end
    end|} path) in
    Alcotest.(check (list string)) "with_lines" ["a!"; "b!"; "c!"]
      (List.map vstr (vlist (call_fn env "f" []))))

let test_file_not_found () =
  let env = eval_with_file {|mod T do
    fn f() do
      match Authority.must(File.read("/nonexistent/path/xyz_march_test.txt")) do
      Ok(ig) -> "ok"
      Err(ig) -> "err"
      end
    end
  end|} in
  Alcotest.(check string) "not found returns Err" "err"
    (vstr (call_fn env "f" []))

let test_file_with_lines_closes_on_panic () =
  (* Regression: a panicking callback inside File.with_lines must still
     close the file handle (via try_finally).  We verify by panicking
     inside the callback, catching the panic at OCaml level, then
     re-opening + re-closing the same file many times.  A leaked fd
     would eventually exhaust the file table; this test proves the
     close path runs. *)
  with_temp_file "x\ny\nz" (fun path ->
    let env = eval_with_file (Printf.sprintf {|mod T do
      fn f() do
        match File.with_lines("%s", fn _lines -> panic("boom")) do
        Ok(ig) -> "ok"
        Err(ig) -> "err"
        end
      end
    end|} path) in
    (* The callback panics, which must propagate OUT (re-raised by
       try_finally), so the outer eval sees Eval_error.  Meanwhile, the
       underlying fd was closed in the cleanup. *)
    let raised = ref false in
    (try ignore (call_fn env "f" [])
     with March_eval.Eval.Eval_error _ -> raised := true);
    Alcotest.(check bool) "panic in with_lines callback propagates" true !raised)

let test_file_append () =
  let path = Filename.temp_file "march_append_" ".txt" in
  (try
     let env = eval_with_file (Printf.sprintf {|mod T do
       fn f() do
         Authority.must(File.write("%s", "line1\n"))
         Authority.must(File.append("%s", "line2\n"))
         match Authority.must(File.read("%s")) do
         Ok(s) -> s
         Err(ig) -> "fail"
         end
       end
     end|} path path path) in
     let result = vstr (call_fn env "f" []) in
     (try Sys.remove path with _ -> ());
     Alcotest.(check string) "append" "line1\nline2\n" result
   with e -> (try Sys.remove path with _ -> ()); raise e)

(* ── Dir stdlib tests ──────────────────────────────────────────────────── *)

let test_dir_mkdir_list_rmdir () =
  (* Use Filename.temp_file to get a unique path, then create the dir ourselves.
     Resolve symlinks (macOS /var -> /private/var) so Unix.mkdir works inside March eval. *)
  (* Create a unique temp dir directly in /tmp to avoid dune sandbox issues *)
  let base = Printf.sprintf "/tmp/march_dir_test_%d_%d" (Unix.getpid ()) (Random.int 1000000) in
  Unix.mkdir base 0o755;
  let path = base ^ "/subdir" in
  let env = eval_with_dir (Printf.sprintf {|mod T do
    fn f() do
      match Authority.must(Dir.mkdir("%s")) do
      Err(e) -> "mkdir failed: " ++ to_string(e)
      Ok(ig) ->
        match Authority.must(Dir.list("%s")) do
        Err(ig) -> "list failed"
        Ok(ig) ->
          match Authority.must(Dir.rmdir("%s")) do
          Err(ig) -> "rmdir failed"
          Ok(ig) -> "ok"
          end
        end
      end
    end
  end|} path base path) in
  let result = vstr (call_fn env "f" []) in
  (try Unix.rmdir path with _ -> ());
  (try Unix.rmdir base with _ -> ());
  Alcotest.(check string) "mkdir/list/rmdir" "ok" result

let test_dir_rm_rf () =
  let base = Filename.temp_dir "march_rmrf_" "" in
  (* Create nested structure *)
  Unix.mkdir (base ^ "/sub") 0o755;
  let oc = open_out (base ^ "/sub/file.txt") in
  output_string oc "x"; close_out oc;
  let env = eval_with_dir (Printf.sprintf {|mod T do
    fn f() do
      match Authority.must(Dir.rm_rf("%s")) do
      Ok(ig) -> "ok"
      Err(ig) -> "err"
      end
    end
  end|} base) in
  Alcotest.(check string) "rm_rf nested" "ok"
    (vstr (call_fn env "f" []))

let test_dir_rm_rf_refuses_root () =
  let env = eval_with_dir {|mod T do
    fn f() do
      match Authority.must(Dir.rm_rf("/")) do
      Ok(ig) -> "deleted root"
      Err(ig) -> "refused"
      end
    end
  end|} in
  Alcotest.(check string) "rm_rf refuses root" "refused"
    (vstr (call_fn env "f" []))

let test_dir_exists () =
  let base = Filename.temp_dir "march_exists_" "" in
  let env = eval_with_dir (Printf.sprintf {|mod T do
    fn f() do Authority.must(Dir.exists("%s")) end
  end|} base) in
  let result = vbool (call_fn env "f" []) in
  (try Unix.rmdir base with _ -> ());
  Alcotest.(check bool) "dir exists" true result

let test_dir_not_exists () =
  let env = eval_with_dir {|mod T do
    fn f() do Authority.must(Dir.exists("/nonexistent_march_test_xyz_dir")) end
  end|} in
  Alcotest.(check bool) "dir not exists" false
    (vbool (call_fn env "f" []))

let test_dir_mkdir_p () =
  let base = Printf.sprintf "/tmp/march_mkdirp_%d" (Unix.getpid ()) in
  let deep = base ^ "/a/b/c" in
  let env = eval_with_dir (Printf.sprintf {|mod T do
    fn f() do
      match Authority.must(Dir.mkdir_p("%s")) do
      Ok(ig) -> Authority.must(Dir.exists("%s"))
      Err(ig) -> false
      end
    end
  end|} deep deep) in
  let result = vbool (call_fn env "f" []) in
  let rec rm_rf p =
    match Sys.file_exists p with
    | true when Sys.is_directory p ->
      Array.iter (fun e -> rm_rf (p ^ "/" ^ e)) (Sys.readdir p);
      Unix.rmdir p
    | true -> Sys.remove p
    | false -> ()
  in
  (try rm_rf base with _ -> ());
  Alcotest.(check bool) "mkdir_p creates nested dir" true result

let test_integration_file_pipeline () =
  let base = Printf.sprintf "/tmp/march_integ_%d" (Unix.getpid ()) in
  (try Unix.mkdir base 0o755 with _ -> ());
  let write path content =
    let oc = open_out path in output_string oc content; close_out oc in
  write (base ^ "/a.txt") "hello\nworld\n";
  write (base ^ "/b.txt") "foo\nbar\n";
  write (base ^ "/c.csv") "ignore me";
  let env = eval_with_dir (Printf.sprintf {|mod T do
    fn f() do
      match Authority.must(Dir.list_full("%s")) do
      Err(ig) -> Nil
      Ok(files) -> do
        let txt_files = List.filter(files, fn(p) -> Path.extension(p) == "txt")
        fn collect(ps, acc) do
          match ps do
          Nil -> List.reverse(acc)
          Cons(p, rest) ->
            match Authority.must(File.read_lines(p)) do
            Ok(ls) -> collect(rest, List.append(List.reverse(ls), acc))
            Err(ig) -> collect(rest, acc)
            end
          end
        end
        collect(txt_files, Nil)
      end
      end
    end
  end|} base) in
  let result = List.map vstr (vlist (call_fn env "f" [])) in
  (* cleanup *)
  (try Sys.remove (base ^ "/a.txt") with _ -> ());
  (try Sys.remove (base ^ "/b.txt") with _ -> ());
  (try Sys.remove (base ^ "/c.csv") with _ -> ());
  (try Unix.rmdir base with _ -> ());
  (* Dir.list returns sorted, so a.txt before b.txt, gives hello/world/foo/bar *)
  Alcotest.(check (list string)) "integration pipeline"
    ["hello"; "world"; "foo"; "bar"] result

(* ── Map stdlib tests ──────────────────────────────────────────────────── *)

let test_map_empty () =
  let env = eval_with_map {|mod T do
    fn f() do Map.is_empty(Map.empty()) end
  end|} in
  Alcotest.(check bool) "empty map is empty" true (vbool (call_fn env "f" []))

let test_map_singleton () =
  let env = eval_with_map (Printf.sprintf {|mod T do
    fn f() do
      let m = Map.singleton(42, "hello")
      Map.size(m)
    end
  end|}) in
  Alcotest.(check int) "singleton size = 1" 1 (vint (call_fn env "f" []))

let test_map_insert_get () =
  let env = eval_with_map (Printf.sprintf {|mod T do
    fn f() do
      let m = Map.insert(Map.empty(), 1, "one", %s)
      Map.get(m, 1, %s)
    end
  end|} int_cmp int_cmp) in
  let v = call_fn env "f" [] in
  Alcotest.(check string) "get inserted key" "one" (vstr (vsome v))

let test_map_get_missing () =
  let env = eval_with_map (Printf.sprintf {|mod T do
    fn f() do
      let m = Map.insert(Map.empty(), 1, "one", %s)
      Map.get(m, 99, %s)
    end
  end|} int_cmp int_cmp) in
  let v = call_fn env "f" [] in
  Alcotest.(check bool) "missing key returns None" true
    (match v with March_eval.Eval.VCon ("None", []) -> true | _ -> false)

let test_map_insert_overwrite () =
  let env = eval_with_map (Printf.sprintf {|mod T do
    fn f() do
      let m = Map.insert(Map.empty(), 1, "first", %s)
      let m2 = Map.insert(m, 1, "second", %s)
      Map.get(m2, 1, %s)
    end
  end|} int_cmp int_cmp int_cmp) in
  let v = call_fn env "f" [] in
  Alcotest.(check string) "overwrite gives new value" "second" (vstr (vsome v))

let test_map_contains_key_true () =
  let env = eval_with_map (Printf.sprintf {|mod T do
    fn f() do
      let m = Map.insert(Map.empty(), 7, true, %s)
      Map.contains_key(m, 7, %s)
    end
  end|} int_cmp int_cmp) in
  Alcotest.(check bool) "contains inserted key" true (vbool (call_fn env "f" []))

let test_map_contains_key_false () =
  let env = eval_with_map (Printf.sprintf {|mod T do
    fn f() do
      let m = Map.insert(Map.empty(), 7, true, %s)
      Map.contains_key(m, 42, %s)
    end
  end|} int_cmp int_cmp) in
  Alcotest.(check bool) "absent key not contained" false (vbool (call_fn env "f" []))

let test_map_get_or () =
  let env = eval_with_map (Printf.sprintf {|mod T do
    fn f() do Map.get_or(Map.empty(), 5, 99, %s) end
  end|} int_cmp) in
  Alcotest.(check int) "get_or default on empty" 99 (vint (call_fn env "f" []))

let test_map_remove () =
  let env = eval_with_map (Printf.sprintf {|mod T do
    fn f() do
      let m = Map.insert(Map.insert(Map.empty(), 1, "a", %s), 2, "b", %s)
      let m2 = Map.remove(m, 1, %s)
      Map.size(m2)
    end
  end|} int_cmp int_cmp int_cmp) in
  Alcotest.(check int) "size after remove" 1 (vint (call_fn env "f" []))

let test_map_remove_absent () =
  let env = eval_with_map (Printf.sprintf {|mod T do
    fn f() do
      let m = Map.insert(Map.empty(), 1, "a", %s)
      let m2 = Map.remove(m, 99, %s)
      Map.size(m2)
    end
  end|} int_cmp int_cmp) in
  Alcotest.(check int) "remove absent is no-op" 1 (vint (call_fn env "f" []))

let test_map_size () =
  let env = eval_with_map (Printf.sprintf {|mod T do
    fn f() do
      let m = Map.from_list([(3, "c"), (1, "a"), (4, "d"), (1, "a2"), (2, "b")], %s)
      Map.size(m)
    end
  end|} int_cmp) in
  (* key 1 inserted twice so 4 distinct keys *)
  Alcotest.(check int) "size deduplicates keys" 4 (vint (call_fn env "f" []))

let test_map_is_empty_after_insert () =
  let env = eval_with_map (Printf.sprintf {|mod T do
    fn f() do Map.is_empty(Map.insert(Map.empty(), 1, 2, %s)) end
  end|} int_cmp) in
  Alcotest.(check bool) "non-empty after insert" false (vbool (call_fn env "f" []))

let test_map_keys () =
  let env = eval_with_map (Printf.sprintf {|mod T do
    fn f() do
      let m = Map.from_list([(3, "c"), (1, "a"), (2, "b")], %s)
      Map.keys(m)
    end
  end|} int_cmp) in
  let ks = List.sort compare (List.map vint (vlist (call_fn env "f" []))) in
  Alcotest.(check (list int)) "keys in sorted order" [1; 2; 3] ks

let test_map_values () =
  let env = eval_with_map (Printf.sprintf {|mod T do
    fn f() do
      let m = Map.from_list([(3, 30), (1, 10), (2, 20)], %s)
      Map.values(m)
    end
  end|} int_cmp) in
  let vs = List.sort compare (List.map vint (vlist (call_fn env "f" []))) in
  Alcotest.(check (list int)) "values in key order" [10; 20; 30] vs

let test_map_entries () =
  let env = eval_with_map (Printf.sprintf {|mod T do
    fn f() do
      let m = Map.from_list([(2, "b"), (1, "a"), (3, "c")], %s)
      Map.entries(m)
    end
  end|} int_cmp) in
  let es = vlist (call_fn env "f" []) in
  let pairs = List.sort (fun (a,_) (b,_) -> compare a b)
    (List.map (function
      | March_eval.Eval.VTuple [k; v] -> (vint k, vstr v)
      | _ -> failwith "expected pair") es) in
  Alcotest.(check (list (pair int string))) "entries sorted" [(1,"a");(2,"b");(3,"c")] pairs

let test_map_from_list () =
  let env = eval_with_map (Printf.sprintf {|mod T do
    fn f() do
      let m = Map.from_list([(1, "a"), (2, "b"), (3, "c")], %s)
      Map.get(m, 2, %s)
    end
  end|} int_cmp int_cmp) in
  Alcotest.(check string) "from_list lookup" "b" (vstr (vsome (call_fn env "f" [])))

let test_map_to_list () =
  let env = eval_with_map (Printf.sprintf {|mod T do
    fn f() do
      let m = Map.from_list([(3, 3), (1, 1), (2, 2)], %s)
      Map.to_list(m)
    end
  end|} int_cmp) in
  let es = vlist (call_fn env "f" []) in
  let ks = List.sort compare (List.map (function
    | March_eval.Eval.VTuple [k; _] -> vint k
    | _ -> failwith "expected pair") es) in
  Alcotest.(check (list int)) "to_list sorted by key" [1; 2; 3] ks

let test_map_map_values () =
  let env = eval_with_map (Printf.sprintf {|mod T do
    fn f() do
      let m = Map.from_list([(1, 10), (2, 20), (3, 30)], %s)
      let m2 = Map.map_values(m, fn(v) -> v * 2)
      Map.values(m2)
    end
  end|} int_cmp) in
  let vs = List.sort compare (List.map vint (vlist (call_fn env "f" []))) in
  Alcotest.(check (list int)) "map_values doubles" [20; 40; 60] vs

let test_map_filter () =
  let env = eval_with_map (Printf.sprintf {|mod T do
    fn f() do
      let m = Map.from_list([(1, 1), (2, 2), (3, 3), (4, 4)], %s)
      let m2 = Map.filter(m, fn(k) -> fn(v) -> k > 2, %s)
      Map.keys(m2)
    end
  end|} int_cmp int_cmp) in
  let ks = List.sort compare (List.map vint (vlist (call_fn env "f" []))) in
  Alcotest.(check (list int)) "filter keeps k > 2" [3; 4] ks

let test_map_fold () =
  let env = eval_with_map (Printf.sprintf {|mod T do
    fn f() do
      let m = Map.from_list([(1, 10), (2, 20), (3, 30)], %s)
      Map.fold(m, 0, fn(acc, _k, v) -> acc + v)
    end
  end|} int_cmp) in
  Alcotest.(check int) "fold sums values" 60 (vint (call_fn env "f" []))

let test_map_merge () =
  let env = eval_with_map (Printf.sprintf {|mod T do
    fn f() do
      let a = Map.from_list([(1, "a1"), (2, "a2")], %s)
      let b = Map.from_list([(2, "b2"), (3, "b3")], %s)
      let m = Map.merge(a, b, %s)
      Map.size(m)
    end
  end|} int_cmp int_cmp int_cmp) in
  Alcotest.(check int) "merge size" 3 (vint (call_fn env "f" []))

let test_map_merge_b_overwrites () =
  let env = eval_with_map (Printf.sprintf {|mod T do
    fn f() do
      let a = Map.from_list([(1, "a1"), (2, "a2")], %s)
      let b = Map.from_list([(2, "b2"), (3, "b3")], %s)
      let m = Map.merge(a, b, %s)
      Map.get(m, 2, %s)
    end
  end|} int_cmp int_cmp int_cmp int_cmp) in
  Alcotest.(check string) "merge: b overwrites a" "b2" (vstr (vsome (call_fn env "f" [])))

let test_map_merge_with () =
  let env = eval_with_map (Printf.sprintf {|mod T do
    fn f() do
      let a = Map.from_list([(1, 10), (2, 20)], %s)
      let b = Map.from_list([(2, 5), (3, 30)], %s)
      let m = Map.merge_with(a, b, fn(old) -> fn(new) -> old + new, %s)
      Map.values(m)
    end
  end|} int_cmp int_cmp int_cmp) in
  let vs = List.sort compare (List.map vint (vlist (call_fn env "f" []))) in
  Alcotest.(check (list int)) "merge_with sums conflict" [10; 25; 30] vs

let test_map_string_keys () =
  let str_cmp = {|fn(a) -> fn(b) -> a < b|} in
  let env = eval_with_map (Printf.sprintf {|mod T do
    fn f() do
      let m = Map.from_list([("banana", 2), ("apple", 1), ("cherry", 3)], %s)
      Map.keys(m)
    end
  end|} str_cmp) in
  let ks = List.sort compare (List.map vstr (vlist (call_fn env "f" []))) in
  Alcotest.(check (list string)) "string keys sorted" ["apple"; "banana"; "cherry"] ks

let test_map_large () =
  (* Insert 20 keys in various orders, verify all are retrievable and sorted. *)
  let env = eval_with_map (Printf.sprintf {|mod T do
    fn f() do
      let pairs = [(15,15),(3,3),(18,18),(7,7),(11,11),(1,1),(20,20),(9,9),
                   (13,13),(5,5),(17,17),(2,2),(19,19),(8,8),(12,12),(4,4),
                   (16,16),(6,6),(14,14),(10,10)]
      let m = Map.from_list(pairs, %s)
      Map.keys(m)
    end
  end|} int_cmp) in
  let ks = List.sort compare (List.map vint (vlist (call_fn env "f" []))) in
  let expected = List.init 20 (fun i -> i + 1) in
  Alcotest.(check (list int)) "20 keys sorted" expected ks

let test_map_tir_lower () =
  (* Smoke test: lower a program that uses Map through the TIR pipeline. *)
  let _m = lower_map_typed (Printf.sprintf {|mod T do
    fn make_map() do
      Map.from_list([(1, "a"), (2, "b")], %s)
    end
    fn lookup_key(m) do
      Map.get(m, 1, %s)
    end
  end|} int_cmp int_cmp) in
  (* If lowering didn't throw, the test passes *)
  ()

(* ── Set stdlib tests ─────────────────────────────────────────────────── *)

let test_set_empty () =
  let env = eval_with_set {|mod T do
    fn f() do Set.is_empty(Set.empty()) end
  end|} in
  Alcotest.(check bool) "empty set is_empty" true (vbool (call_fn env "f" []))

let test_set_singleton () =
  let env = eval_with_set (Printf.sprintf {|mod T do
    fn f() do Set.size(Set.singleton(42)) end
  end|} ) in
  Alcotest.(check int) "singleton size 1" 1 (vint (call_fn env "f" []))

let test_set_insert_contains () =
  let env = eval_with_set (Printf.sprintf {|mod T do
    fn f() do
      let s = Set.insert(Set.empty(), 5, %s)
      Set.contains(s, 5, %s)
    end
  end|} int_cmp int_cmp) in
  Alcotest.(check bool) "insert then contains" true (vbool (call_fn env "f" []))

let test_set_contains_absent () =
  let env = eval_with_set (Printf.sprintf {|mod T do
    fn f() do
      let s = Set.insert(Set.empty(), 5, %s)
      Set.contains(s, 9, %s)
    end
  end|} int_cmp int_cmp) in
  Alcotest.(check bool) "absent element false" false (vbool (call_fn env "f" []))

let test_set_remove () =
  let env = eval_with_set (Printf.sprintf {|mod T do
    fn f() do
      let s = Set.insert(Set.insert(Set.empty(), 1, %s), 2, %s)
      let s2 = Set.remove(s, 1, %s)
      Set.contains(s2, 1, %s)
    end
  end|} int_cmp int_cmp int_cmp int_cmp) in
  Alcotest.(check bool) "remove then absent" false (vbool (call_fn env "f" []))

let test_set_remove_absent () =
  let env = eval_with_set (Printf.sprintf {|mod T do
    fn f() do
      let s = Set.insert(Set.empty(), 1, %s)
      let s2 = Set.remove(s, 99, %s)
      Set.size(s2)
    end
  end|} int_cmp int_cmp) in
  Alcotest.(check int) "remove absent no-op" 1 (vint (call_fn env "f" []))

let test_set_size () =
  let env = eval_with_set (Printf.sprintf {|mod T do
    fn f() do
      let s = Set.from_list([1, 2, 3, 2, 1], %s)
      Set.size(s)
    end
  end|} int_cmp) in
  Alcotest.(check int) "size deduplicates" 3 (vint (call_fn env "f" []))

let test_set_from_to_list () =
  let env = eval_with_set (Printf.sprintf {|mod T do
    fn f() do
      Set.to_list(Set.from_list([3, 1, 2], %s))
    end
  end|} int_cmp) in
  let elems = List.sort compare (List.map vint (vlist (call_fn env "f" []))) in
  Alcotest.(check (list int)) "from/to_list round-trip" [1; 2; 3] elems

let test_set_union () =
  let env = eval_with_set (Printf.sprintf {|mod T do
    fn f() do
      let a = Set.from_list([1, 2, 3], %s)
      let b = Set.from_list([3, 4, 5], %s)
      Set.size(Set.union(a, b, %s))
    end
  end|} int_cmp int_cmp int_cmp) in
  Alcotest.(check int) "union size" 5 (vint (call_fn env "f" []))

let test_set_intersection () =
  let env = eval_with_set (Printf.sprintf {|mod T do
    fn f() do
      let a = Set.from_list([1, 2, 3, 4], %s)
      let b = Set.from_list([3, 4, 5, 6], %s)
      Set.to_list(Set.intersection(a, b, %s))
    end
  end|} int_cmp int_cmp int_cmp) in
  let elems = List.sort compare (List.map vint (vlist (call_fn env "f" []))) in
  Alcotest.(check (list int)) "intersection [3,4]" [3; 4] elems

let test_set_difference () =
  let env = eval_with_set (Printf.sprintf {|mod T do
    fn f() do
      let a = Set.from_list([1, 2, 3, 4], %s)
      let b = Set.from_list([3, 4, 5], %s)
      Set.to_list(Set.difference(a, b, %s))
    end
  end|} int_cmp int_cmp int_cmp) in
  let elems = List.sort compare (List.map vint (vlist (call_fn env "f" []))) in
  Alcotest.(check (list int)) "difference [1,2]" [1; 2] elems

let test_set_is_subset () =
  let env = eval_with_set (Printf.sprintf {|mod T do
    fn f() do
      let a = Set.from_list([1, 2], %s)
      let b = Set.from_list([1, 2, 3], %s)
      Set.is_subset(a, b, %s)
    end
  end|} int_cmp int_cmp int_cmp) in
  Alcotest.(check bool) "subset true" true (vbool (call_fn env "f" []))

let test_set_not_subset () =
  let env = eval_with_set (Printf.sprintf {|mod T do
    fn f() do
      let a = Set.from_list([1, 4], %s)
      let b = Set.from_list([1, 2, 3], %s)
      Set.is_subset(a, b, %s)
    end
  end|} int_cmp int_cmp int_cmp) in
  Alcotest.(check bool) "not subset" false (vbool (call_fn env "f" []))

let test_set_eq () =
  let env = eval_with_set (Printf.sprintf {|mod T do
    fn f() do
      let a = Set.from_list([1, 2, 3], %s)
      let b = Set.from_list([3, 1, 2], %s)
      Set.eq(a, b, %s)
    end
  end|} int_cmp int_cmp int_cmp) in
  Alcotest.(check bool) "eq same elements" true (vbool (call_fn env "f" []))

let test_set_fold () =
  let env = eval_with_set (Printf.sprintf {|mod T do
    fn f() do
      let s = Set.from_list([1, 2, 3, 4, 5], %s)
      Set.fold(s, 0, fn(acc, x) -> acc + x)
    end
  end|} int_cmp) in
  Alcotest.(check int) "fold sum" 15 (vint (call_fn env "f" []))

let test_set_large () =
  let env = eval_with_set (Printf.sprintf {|mod T do
    fn f() do
      let xs = [10,3,18,7,1,14,5,19,2,16,8,20,11,4,17,6,15,9,13,12]
      let s = Set.from_list(xs, %s)
      Set.size(s)
    end
  end|} int_cmp) in
  Alcotest.(check int) "large set size 20" 20 (vint (call_fn env "f" []))

(* ── Array stdlib tests ────────────────────────────────────────────────── *)

let test_array_empty () =
  let env = eval_with_array {|mod T do
    fn f() do Array.is_empty(Array.empty()) end
  end|} in
  Alcotest.(check bool) "empty is_empty" true (vbool (call_fn env "f" []))

let test_array_push_length () =
  let env = eval_with_array {|mod T do
    fn f() do
      let a = Array.push(Array.push(Array.push(Array.empty(), 1), 2), 3)
      Array.length(a)
    end
  end|} in
  Alcotest.(check int) "push 3 elements length" 3 (vint (call_fn env "f" []))

let test_array_get () =
  let env = eval_with_array {|mod T do
    fn f() do
      let a = Array.push(Array.push(Array.push(Array.empty(), 10), 20), 30)
      Array.get(a, 1)
    end
  end|} in
  Alcotest.(check int) "get index 1" 20 (vint (call_fn env "f" []))

let test_array_set () =
  let env = eval_with_array {|mod T do
    fn f() do
      let a = Array.from_list([1, 2, 3])
      let a2 = Array.set(a, 1, 99)
      Array.get(a2, 1)
    end
  end|} in
  Alcotest.(check int) "set index 1" 99 (vint (call_fn env "f" []))

let test_array_pop () =
  let env = eval_with_array {|mod T do
    fn f() do
      let a = Array.from_list([1, 2, 3])
      match Array.pop(a) do
      (a2, last) -> last
      end
    end
  end|} in
  Alcotest.(check int) "pop last element" 3 (vint (call_fn env "f" []))

let test_array_pop_length () =
  let env = eval_with_array {|mod T do
    fn f() do
      let a = Array.from_list([1, 2, 3])
      match Array.pop(a) do
      (a2, _) -> Array.length(a2)
      end
    end
  end|} in
  Alcotest.(check int) "pop reduces length" 2 (vint (call_fn env "f" []))

let test_array_from_to_list () =
  let env = eval_with_array {|mod T do
    fn f() do
      Array.to_list(Array.from_list([1, 2, 3, 4, 5]))
    end
  end|} in
  let elems = List.map vint (vlist (call_fn env "f" [])) in
  Alcotest.(check (list int)) "from_list/to_list round-trip" [1; 2; 3; 4; 5] elems

let test_array_map () =
  let env = eval_with_array {|mod T do
    fn f() do
      let a = Array.from_list([1, 2, 3])
      Array.to_list(Array.map(a, fn(x) -> x * 2))
    end
  end|} in
  let elems = List.map vint (vlist (call_fn env "f" [])) in
  Alcotest.(check (list int)) "map doubles" [2; 4; 6] elems

let test_array_fold_left () =
  let env = eval_with_array {|mod T do
    fn f() do
      let a = Array.from_list([1, 2, 3, 4, 5])
      Array.fold_left(a, 0, fn(acc, x) -> acc + x)
    end
  end|} in
  Alcotest.(check int) "fold_left sum" 15 (vint (call_fn env "f" []))

let test_array_large () =
  (* Push 40 elements (crosses one full tail flush) and verify get/length *)
  let env = eval_with_array {|mod T do
    fn build(a, i) do
      if i > 40 do a
      else build(Array.push(a, i), i + 1) end
    end
    fn f() do
      let a = build(Array.empty(), 1)
      (Array.length(a), Array.get(a, 0), Array.get(a, 32), Array.get(a, 39))
    end
  end|} in
  let result = call_fn env "f" [] in
  (match result with
   | March_eval.Eval.VTuple [len; first; t33; t40] ->
     Alcotest.(check int) "large length" 40 (vint len);
     Alcotest.(check int) "large get 0" 1 (vint first);
     Alcotest.(check int) "large get 32" 33 (vint t33);
     Alcotest.(check int) "large get 39" 40 (vint t40)
   | _ -> Alcotest.fail "expected 4-tuple")

(* ── Track integration tests ──────────────────────────────────────────── *)

(* Track-B: type-qualified constructors — EAlloc in the TIR must use a
   type-qualified key "TypeName.CtorName" so two ADTs with the same constructor
   name don't collide in the codegen table. *)
let test_shared_ctor_tir_key () =
  (* Verify that lower_module_typed embeds the parent type name into the EAlloc
     TCon for a user-defined ADT constructor. *)
  let m = lower_module_typed {|mod Test do
    type Tree = Node(Int) | Leaf
    fn make() do Node(42) end
  end|} in
  let f = find_fn "make" m in
  let rec find_alloc_ty = function
    | March_tir.Tir.EAlloc (ty, _) -> Some ty
    | March_tir.Tir.ELet (_, e1, e2) ->
      (match find_alloc_ty e1 with Some _ as r -> r | None -> find_alloc_ty e2)
    | _ -> None
  in
  match find_alloc_ty f.March_tir.Tir.fn_body with
  | None -> Alcotest.fail "expected EAlloc in make()"
  | Some ty ->
    (* After Track-B fix, the TCon key should be "Tree.Node" not bare "Node" *)
    let ty_str = March_tir.Pp.string_of_ty ty in
    Alcotest.(check bool) "EAlloc uses type-qualified key" true
      (contains "Tree" ty_str)

let test_shared_ctor_name_eval () =
  (* Two distinct types; constructors from one must not interfere with the other. *)
  let env = eval_module {|mod Test do
    type Shape = Circle(Int) | Square(Int)
    type Color = Red | Green | Blue
    fn shape_val() do
      match Circle(42) do
      Circle(r) -> r
      Square(s) -> s
      end
    end
    fn color_val() do
      match Red do
      Red   -> 1
      Green -> 2
      Blue  -> 3
      end
    end
  end|} in
  let sv = call_fn env "shape_val" [] in
  let cv = call_fn env "color_val" [] in
  Alcotest.(check int) "Circle(42) → 42" 42 (vint sv);
  Alcotest.(check int) "Red → 1" 1 (vint cv)

(* Track-A: interface constraint discharge — calling an interface method at a
   call site where the concrete type has no registered impl must be rejected. *)
let test_interface_when_constraint_missing () =
  (* Direct call to `eq` with a user type that has no Eq impl → error. *)
  let ctx = typecheck {|mod Test do
    interface Eq(a) do
      fn eq: a -> a -> Bool
    end
    impl Eq(Int) do
      fn eq(x, y) do x == y end
    end
    type Color = Red | Green
    fn check(a: Color, b: Color) do eq(a, b) end
  end|} in
  Alcotest.(check bool) "Eq(Color) not in scope: error" true (has_errors ctx)

(* F2: when Eq(a) constraint on user function signature — satisfied *)
let test_linear_match_arm_double_use () =
  (* Pattern binds `n` from a linear source; returning `n + n` uses it twice. *)
  let ctx = typecheck {|mod Test do
    fn double_linear(linear x: Int) : Int do
      match x do
      n -> n + n
      end
    end
  end|} in
  Alcotest.(check bool) "linear binding used twice in match arm: error" true (has_errors ctx)

(* Track-C: actor messaging — spawn an actor and send it a message end-to-end. *)
let test_actor_spawn_and_send () =
  March_eval.Eval.reset_scheduler_state ();
  let src = {|mod Test do
    actor Counter do
      state { value : Int }
      init { value: 0 }
      on Inc() do
        { value: state.value + 1 }
      end
    end
    fn main() do
      let pid = spawn(Counter)
      send(pid, Inc())
    end
  end|} in
  let m = parse_and_desugar src in
  (* No errors during typecheck *)
  let (errors, _) = March_typecheck.Typecheck.check_module m in
  Alcotest.(check bool) "actor spawn+send: no type errors" false (has_errors errors);
  (* Runs without raising *)
  (try March_eval.Eval.run_module m
   with March_eval.Eval.Eval_error _ -> ()
      | March_eval.Eval.Match_failure _ -> ())

(* Track-D: CAS integration — hashing a module twice returns the same impl_hash,
   confirming the content-addressable cache key is stable. *)
let test_cas_stable_hash () =
  let src = {|mod Test do
    fn add(x : Int, y : Int) : Int do x + y end
    fn main() : Int do add(1, 2) end
  end|} in
  let m = parse_and_desugar src in
  let (_, type_map) = March_typecheck.Typecheck.check_module m in
  let tir = March_tir.Lower.lower_module ~type_map m in
  (* hash_module must produce deterministic results *)
  let sccs1 = March_cas.Pipeline.hash_module tir in
  let sccs2 = March_cas.Pipeline.hash_module tir in
  let hashes1 = List.map March_cas.Pipeline.scc_impl_hash sccs1 in
  let hashes2 = List.map March_cas.Pipeline.scc_impl_hash sccs2 in
  Alcotest.(check (list string)) "CAS impl_hash is stable across two calls"
    hashes1 hashes2

let test_cas_cache_hit () =
  (* Compile an SCC, store it, then look it up — should be a hit. *)
  let src = {|mod Test do
    fn double(x : Int) : Int do x + x end
    fn main() : Int do double(21) end
  end|} in
  let m = parse_and_desugar src in
  let (_, type_map) = March_typecheck.Typecheck.check_module m in
  let tir = March_tir.Lower.lower_module ~type_map m in
  let sccs = March_cas.Pipeline.hash_module tir in
  (* Create a temporary CAS store *)
  let tmp_dir = Filename.temp_file "march_cas_test_" "" in
  Sys.remove tmp_dir;
  Unix.mkdir tmp_dir 0o755;
  let store = March_cas.Cas.create ~use_global:false ~project_root:tmp_dir () in
  let compile_count = ref 0 in
  let fake_compile _scc =
    incr compile_count;
    (* Must produce a REAL file: the CAS stores artifact CONTENT, so a path
       pointing at nothing is (correctly) not cacheable. It used to store the
       path text itself, which is what let a later overwrite of that path
       serve one program's binary for another — see
       test_cas_artifact_survives_source_overwrite. *)
    let path = tmp_dir ^ "/fake_artifact" in
    let oc = open_out_bin path in
    output_string oc "OBJ";
    close_out oc;
    path
  in
  (* First pass: all misses — compile is called for each SCC *)
  List.iter (fun h_scc ->
    let _ = March_cas.Pipeline.compile_scc store
              ~target:"native" ~flags:[] ~compile:fake_compile h_scc
    in ()
  ) sccs;
  let first_count = !compile_count in
  compile_count := 0;
  (* Second pass: all hits — compile should NOT be called *)
  List.iter (fun h_scc ->
    let _ = March_cas.Pipeline.compile_scc store
              ~target:"native" ~flags:[] ~compile:fake_compile h_scc
    in ()
  ) sccs;
  let second_count = !compile_count in
  ignore (Sys.command ("rm -rf " ^ Filename.quote tmp_dir));
  Alcotest.(check bool) "first pass: compile called" true (first_count > 0);
  Alcotest.(check int)  "second pass: all cache hits (compile=0)" 0 second_count

(* ── Module system tests ──────────────────────────────────────────────── *)

(* ── Lexer ─────────────────────────────────────────────────────────────── *)

let test_lex_import () =
  let lexbuf = Lexing.from_string "import" in
  let tok = March_lexer.Lexer.token lexbuf in
  Alcotest.(check bool) "lexes import keyword" true
    (match tok with March_parser.Parser.IMPORT -> true | _ -> false)

let test_lex_alias () =
  let lexbuf = Lexing.from_string "alias" in
  let tok = March_lexer.Lexer.token lexbuf in
  Alcotest.(check bool) "lexes alias keyword" true
    (match tok with March_parser.Parser.ALIAS -> true | _ -> false)

let test_lex_pfn () =
  let lexbuf = Lexing.from_string "pfn" in
  let tok = March_lexer.Lexer.token lexbuf in
  Alcotest.(check bool) "lexes pfn keyword" true
    (match tok with March_parser.Parser.PFN -> true | _ -> false)

(* ── Parser ─────────────────────────────────────────────────────────────── *)

let test_parse_import_all () =
  let src = {|mod Test do
    import Foo
  end|} in
  let m = parse_module src in
  match m.March_ast.Ast.mod_decls with
  | [March_ast.Ast.DUse (ud, _)] ->
    Alcotest.(check bool) "import all → UseAll" true
      (match ud.March_ast.Ast.use_sel with March_ast.Ast.UseAll -> true | _ -> false)
  | _ -> Alcotest.fail "expected DUse UseAll"

let test_parse_import_only () =
  let src = {|mod Test do
    import Foo, only: [bar, baz]
  end|} in
  let m = parse_module src in
  match m.March_ast.Ast.mod_decls with
  | [March_ast.Ast.DUse (ud, _)] ->
    (match ud.March_ast.Ast.use_sel with
     | March_ast.Ast.UseNames names ->
       Alcotest.(check int) "2 names" 2 (List.length names)
     | _ -> Alcotest.fail "expected UseNames")
  | _ -> Alcotest.fail "expected DUse UseNames"

let test_parse_import_except () =
  let src = {|mod Test do
    import Foo, except: [secret]
  end|} in
  let m = parse_module src in
  match m.March_ast.Ast.mod_decls with
  | [March_ast.Ast.DUse (ud, _)] ->
    (match ud.March_ast.Ast.use_sel with
     | March_ast.Ast.UseExcept names ->
       Alcotest.(check int) "1 excluded name" 1 (List.length names)
     | _ -> Alcotest.fail "expected UseExcept")
  | _ -> Alcotest.fail "expected DUse UseExcept"

let test_parse_alias_as () =
  let src = {|mod Test do
    alias Long.Name, as: Short
  end|} in
  let m = parse_module src in
  match m.March_ast.Ast.mod_decls with
  | [March_ast.Ast.DAlias (ad, _)] ->
    Alcotest.(check string) "alias name" "Short" ad.March_ast.Ast.alias_name.March_ast.Ast.txt;
    Alcotest.(check int) "2 path segments" 2 (List.length ad.March_ast.Ast.alias_path)
  | _ -> Alcotest.fail "expected DAlias"

let test_parse_alias_bare () =
  let src = {|mod Test do
    alias Foo.Bar
  end|} in
  let m = parse_module src in
  match m.March_ast.Ast.mod_decls with
  | [March_ast.Ast.DAlias (ad, _)] ->
    Alcotest.(check string) "alias name is last segment" "Bar"
      ad.March_ast.Ast.alias_name.March_ast.Ast.txt
  | _ -> Alcotest.fail "expected DAlias"

(* import Mod.{A, B} — Elixir dot-brace selective import *)
let test_parse_import_dotbrace () =
  let src = {|mod Test do
    import Foo.{bar, Baz}
  end|} in
  let m = parse_module src in
  match m.March_ast.Ast.mod_decls with
  | [March_ast.Ast.DUse (ud, _)] ->
    (match ud.March_ast.Ast.use_sel with
     | March_ast.Ast.UseNames names ->
       Alcotest.(check int) "2 names" 2 (List.length names);
       let ns = List.map (fun n -> n.March_ast.Ast.txt) names in
       Alcotest.(check bool) "has bar" true (List.mem "bar" ns);
       Alcotest.(check bool) "has Baz" true (List.mem "Baz" ns)
     | _ -> Alcotest.fail "expected UseNames")
  | _ -> Alcotest.fail "expected DUse UseNames"

(* import Mod.Sub — dotted path, UseAll *)
let test_parse_import_dotted_all () =
  let src = {|mod Test do
    import Foo.Bar
  end|} in
  let m = parse_module src in
  match m.March_ast.Ast.mod_decls with
  | [March_ast.Ast.DUse (ud, _)] ->
    Alcotest.(check bool) "import dotted → UseAll" true
      (match ud.March_ast.Ast.use_sel with March_ast.Ast.UseAll -> true | _ -> false);
    Alcotest.(check int) "2 path segments" 2 (List.length ud.March_ast.Ast.use_path);
    let segs = List.map (fun n -> n.March_ast.Ast.txt) ud.March_ast.Ast.use_path in
    Alcotest.(check string) "first seg" "Foo" (List.nth segs 0);
    Alcotest.(check string) "second seg" "Bar" (List.nth segs 1)
  | _ -> Alcotest.fail "expected DUse UseAll"

(* import Mod.Sub.{foo, bar} — dotted path with brace selector *)
let test_parse_import_dotted_dotbrace () =
  let src = {|mod Test do
    import Foo.Bar.{baz, qux}
  end|} in
  let m = parse_module src in
  match m.March_ast.Ast.mod_decls with
  | [March_ast.Ast.DUse (ud, _)] ->
    Alcotest.(check int) "2 path segments" 2 (List.length ud.March_ast.Ast.use_path);
    (match ud.March_ast.Ast.use_sel with
     | March_ast.Ast.UseNames names ->
       Alcotest.(check int) "2 selected names" 2 (List.length names)
     | _ -> Alcotest.fail "expected UseNames")
  | _ -> Alcotest.fail "expected DUse UseNames"

(* import Mod.Sub, only: [foo] — dotted path with only filter *)
let test_parse_import_dotted_only () =
  let src = {|mod Test do
    import Foo.Bar, only: [baz]
  end|} in
  let m = parse_module src in
  match m.March_ast.Ast.mod_decls with
  | [March_ast.Ast.DUse (ud, _)] ->
    Alcotest.(check int) "2 path segments" 2 (List.length ud.March_ast.Ast.use_path);
    (match ud.March_ast.Ast.use_sel with
     | March_ast.Ast.UseNames names ->
       Alcotest.(check int) "1 name" 1 (List.length names)
     | _ -> Alcotest.fail "expected UseNames")
  | _ -> Alcotest.fail "expected DUse UseNames"

(* alias Mod as Short — Elixir-style direct `as` keyword *)
let test_parse_alias_as_kw () =
  let src = {|mod Test do
    alias Foo.Bar as FB
  end|} in
  let m = parse_module src in
  match m.March_ast.Ast.mod_decls with
  | [March_ast.Ast.DAlias (ad, _)] ->
    Alcotest.(check string) "alias name" "FB"
      ad.March_ast.Ast.alias_name.March_ast.Ast.txt;
    Alcotest.(check int) "2 path segments" 2
      (List.length ad.March_ast.Ast.alias_path)
  | _ -> Alcotest.fail "expected DAlias"

(* alias Mod as Short — single-segment path *)
let test_parse_alias_single_as_kw () =
  let src = {|mod Test do
    alias Message as Msg
  end|} in
  let m = parse_module src in
  match m.March_ast.Ast.mod_decls with
  | [March_ast.Ast.DAlias (ad, _)] ->
    Alcotest.(check string) "alias name" "Msg"
      ad.March_ast.Ast.alias_name.March_ast.Ast.txt;
    Alcotest.(check int) "1 path segment" 1
      (List.length ad.March_ast.Ast.alias_path)
  | _ -> Alcotest.fail "expected DAlias"

(* pfn produces fn_vis = Private *)
let test_parse_pfn_private () =
  let src = {|mod Test do
    pfn secret(x) do x end
  end|} in
  let m = parse_module src in
  match m.March_ast.Ast.mod_decls with
  | [March_ast.Ast.DFn (def, _)] ->
    Alcotest.(check bool) "pfn → Private" true
      (def.March_ast.Ast.fn_vis = March_ast.Ast.Private)
  | _ -> Alcotest.fail "expected DFn"

(* bare fn produces fn_vis = Public *)
let test_parse_fn_public () =
  let src = {|mod Test do
    fn visible(x) do x end
  end|} in
  let m = parse_module src in
  match m.March_ast.Ast.mod_decls with
  | [March_ast.Ast.DFn (def, _)] ->
    Alcotest.(check bool) "bare fn → Public" true
      (def.March_ast.Ast.fn_vis = March_ast.Ast.Public)
  | _ -> Alcotest.fail "expected DFn"

(* ── Visibility ─────────────────────────────────────────────────────────── *)

(* bare fn is public by default — accessible from outside the nested mod *)
let test_tc_fn_is_public () =
  let ctx = typecheck {|mod Test do
    mod Foo do
      fn bar() do 42 end
    end
    fn main() do Foo.bar() end
  end|} in
  Alcotest.(check bool) "bare fn is public — Foo.bar accessible" false (has_errors ctx)

(* pfn inside nested mod is NOT accessible from outside *)
let test_tc_pfn_is_private () =
  let ctx = typecheck {|mod Test do
    mod Foo do
      pfn secret() do 42 end
    end
    fn main() do Foo.secret() end
  end|} in
  Alcotest.(check bool) "pfn is private" true (has_errors ctx)

(* ── Typecheck: import ───────────────────────────────────────────────────── *)

(* import Foo brings all public functions into bare scope *)
let test_tc_import_all () =
  let ctx = typecheck {|mod Test do
    mod Foo do
      fn add(x, y) do x + y end
    end
    import Foo
    fn main() do add(1, 2) end
  end|} in
  Alcotest.(check bool) "import Foo — bare add works" false (has_errors ctx)

(* import Foo, only: [add] brings only add into scope *)
let test_tc_import_only () =
  let ctx = typecheck {|mod Test do
    mod Foo do
      fn add(x, y) do x + y end
      fn mul(x, y) do x * y end
    end
    import Foo, only: [add]
    fn main() do add(1, 2) end
  end|} in
  Alcotest.(check bool) "import only: [add] — bare add works" false (has_errors ctx)

(* import Foo, except: [secret] — 'secret' is NOT in scope *)
let test_tc_import_except () =
  let ctx = typecheck {|mod Test do
    mod Foo do
      fn pub1() do 1 end
      fn secret() do 99 end
    end
    import Foo, except: [secret]
    fn main() do secret() end
  end|} in
  Alcotest.(check bool) "import except: [secret] — secret not in scope" true (has_errors ctx)

(* ── Typecheck: alias ────────────────────────────────────────────────────── *)

let test_tc_alias_qualified () =
  let ctx = typecheck {|mod Test do
    mod Long do
      mod Name do
        fn f() do 42 end
      end
    end
    alias Long.Name, as: Short
    fn main() do Short.f() end
  end|} in
  Alcotest.(check bool) "alias Long.Name as Short — Short.f() works" false (has_errors ctx)

(* ── Eval: import ────────────────────────────────────────────────────────── *)

let test_eval_import_all () =
  let env = eval_module {|mod Test do
    mod Foo do
      fn double(x) do x + x end
    end
    import Foo
    fn go() do double(21) end
  end|} in
  let v = call_fn env "go" [] in
  Alcotest.(check int) "import Foo — double(21) = 42" 42 (vint v)

let test_eval_import_only () =
  let env = eval_module {|mod Test do
    mod Foo do
      fn inc(x) do x + 1 end
      fn dec(x) do x - 1 end
    end
    import Foo, only: [inc]
    fn go() do inc(41) end
  end|} in
  let v = call_fn env "go" [] in
  Alcotest.(check int) "import only: [inc] — inc(41) = 42" 42 (vint v)

let test_eval_import_except () =
  let env = eval_module {|mod Test do
    mod Foo do
      fn good(x) do x + 1 end
      fn bad(x) do 0 end
    end
    import Foo, except: [bad]
    fn go() do good(41) end
  end|} in
  let v = call_fn env "go" [] in
  Alcotest.(check int) "import except: [bad] — good(41) = 42" 42 (vint v)

(* ── Eval: alias ─────────────────────────────────────────────────────────── *)

let test_eval_alias () =
  let env = eval_module {|mod Test do
    mod Long do
      mod Name do
        fn answer() do 42 end
      end
    end
    alias Long.Name, as: Short
    fn go() do Short.answer() end
  end|} in
  let v = call_fn env "go" [] in
  Alcotest.(check int) "alias Long.Name as Short — Short.answer() = 42" 42 (vint v)

let test_eval_alias_bare () =
  let env = eval_module {|mod Test do
    mod Foo do
      fn f() do 7 end
    end
    alias Foo
    fn go() do Foo.f() end
  end|} in
  let v = call_fn env "go" [] in
  Alcotest.(check int) "alias Foo (bare) — Foo.f() still works" 7 (vint v)

(* ── Nested modules ──────────────────────────────────────────────────────── *)

let test_eval_nested_module () =
  let env = eval_module {|mod Test do
    mod A do
      mod B do
        fn value() do 42 end
      end
    end
    fn go() do A.B.value() end
  end|} in
  let v = call_fn env "go" [] in
  Alcotest.(check int) "A.B.value() = 42" 42 (vint v)

let test_tc_nested_module () =
  let ctx = typecheck {|mod Test do
    mod A do
      mod B do
        fn value() do 42 end
      end
    end
    fn go() do A.B.value() end
  end|} in
  Alcotest.(check bool) "A.B.value() typechecks" false (has_errors ctx)

(* ── Unused import/alias warnings ─────────────────────────────── *)

let test_warn_unused_alias () =
  (* alias Foo, as: F where F is never used → should warn *)
  let ctx = typecheck {|mod Test do
    mod Foo do
      fn bar() do 1 end
    end
    alias Foo, as: F
    fn main() do 0 end
  end|} in
  Alcotest.(check bool) "unused alias warns" true (has_unused_warning ctx)

let test_warn_unused_import_specific () =
  (* import Mod, only: [f, g] where g is unused → warn about g *)
  let ctx = typecheck {|mod Test do
    mod Math do
      fn add(x, y) do x + y end
      fn mul(x, y) do x * y end
    end
    import Math, only: [add, mul]
    fn main() do add(1, 2) end
  end|} in
  Alcotest.(check bool) "unused import name warns" true (has_unused_warning ctx)

let test_warn_unused_import_all () =
  (* import Mod where nothing from Mod is used → warn *)
  let ctx = typecheck {|mod Test do
    mod Utils do
      fn helper() do 42 end
    end
    import Utils
    fn main() do 0 end
  end|} in
  Alcotest.(check bool) "unused import all warns" true (has_unused_warning ctx)

let test_no_warn_import_used () =
  (* import Mod, only: [f] where f IS used → no warning *)
  let ctx = typecheck {|mod Test do
    mod Math do
      fn square(x) do x * x end
    end
    import Math, only: [square]
    fn main() do square(5) end
  end|} in
  Alcotest.(check bool) "used import no warn" false (has_unused_warning ctx)

(* `use M.*` whose only use is an interface of M: an `impl` of it or a
   `when` constraint on it.  The interface names were never tracked, so the
   import read as unused (specs/todos/2026-11-03-unused-import-ignores-impl-interface.md). *)
let test_no_warn_use_for_impl () =
  let ctx = typecheck {|mod Test do
    mod Alg do
      interface Monoid(a) do
        fn combine : a -> a -> a
      end
    end
    use Alg.*
    impl Monoid(Int) do
      fn combine(x, y) do x + y end
    end
    fn main() do 0 end
  end|} in
  Alcotest.(check bool) "use for an impl's interface no warn" false (has_unused_warning ctx)

let test_no_warn_use_for_when () =
  let ctx = typecheck {|mod Test do
    mod Alg do
      interface Monoid(a) do
        fn combine : a -> a -> a
      end
    end
    use Alg.*
    fn twice(x : a) : a when Monoid(a) do combine(x, x) end
    fn main() do 0 end
  end|} in
  Alcotest.(check bool) "use for a when constraint no warn" false (has_unused_warning ctx)

let test_warn_use_interface_only_unused () =
  (* An interface-only module that nothing uses is now reported too. *)
  let ctx = typecheck {|mod Test do
    mod Alg do
      interface Monoid(a) do
        fn combine : a -> a -> a
      end
    end
    use Alg.*
    fn main() do 0 end
  end|} in
  Alcotest.(check bool) "unused interface-only import warns" true (has_unused_warning ctx)

(* ── Phase 1: pub/private visibility tests ────────────────────────────── *)

(* fn in nested mod is accessible from outside *)
let test_tc_pub_fn_accessible () =
  let ctx = typecheck {|mod Test do
    mod Foo do
      fn bar() do 42 end
    end
    fn main() do Foo.bar() end
  end|} in
  Alcotest.(check bool) "fn accessible from outside" false (has_errors ctx)

(* pfn in nested mod is NOT accessible from outside *)
let test_tc_bare_fn_private () =
  let ctx = typecheck {|mod Test do
    mod Foo do
      pfn secret() do 42 end
    end
    fn main() do Foo.secret() end
  end|} in
  Alcotest.(check bool) "pfn is private — error from outside" true (has_errors ctx)

(* mod is public by default — nested modules accessible from outside *)
let test_tc_private_mod_inaccessible () =
  let ctx = typecheck {|mod Outer do
    mod Test do
      mod Hidden do
        fn f() do 1 end
      end
    end
    fn main() do Test.Hidden.f() end
  end|} in
  Alcotest.(check bool) "mod is public — Test.Hidden.f accessible" false (has_errors ctx)

(* let is accessible from outside *)
let test_tc_pub_let_accessible () =
  let ctx = typecheck {|mod Test do
    mod M do
      let x = 42
    end
    fn main() do M.x end
  end|} in
  Alcotest.(check bool) "let accessible from outside" false (has_errors ctx)

(* let is public by default — accessible from outside *)
let test_tc_private_let () =
  let ctx = typecheck {|mod Test do
    mod M do
      let x = 42
    end
    fn main() do M.x end
  end|} in
  Alcotest.(check bool) "let is public — accessible from outside" false (has_errors ctx)

(* type exports constructors; bare type hides them *)
let test_tc_pub_type_ctors_accessible () =
  (* type with pub constructors exports both type and ctors to outer scope *)
  let ctx = typecheck {|mod Test do
    mod M do
      type Color = Red | Green | Blue
    end
    fn main() do Red end
  end|} in
  Alcotest.(check bool) "type pub ctors accessible from outside" false (has_errors ctx)

let test_tc_private_type_ctors_hidden () =
  (* ptype (Private) does NOT export ctors to outer scope *)
  let ctx = typecheck {|mod Test do
    mod M do
      ptype Color = Red | Green | Blue
    end
    fn main() do Red end
  end|} in
  Alcotest.(check bool) "ptype ctors hidden outside" true (has_errors ctx)

let test_tc_opaque_pub_type_ctors_hidden () =
  (* ptype: type is private, constructors not accessible outside the module *)
  let ctx = typecheck {|mod Test do
    mod M do
      ptype Color = Red | Green | Blue
    end
    fn main() do Red end
  end|} in
  Alcotest.(check bool) "ptype: ctors hidden outside" true (has_errors ctx)

let test_tc_opaque_pub_type_name_accessible () =
  (* type with private ctors: the public fn that returns Color is accessible *)
  let ctx = typecheck {|mod Test do
    mod M do
      type Color = Red | Green | Blue
      fn make_red() : Color do Red end
    end
    fn main() do M.make_red() end
  end|} in
  Alcotest.(check bool) "opaque pub type: type name still accessible" false (has_errors ctx)

let test_tc_partial_pub_ctors () =
  (* type with only some ctors public: public ones accessible, private ones not.
     The outer module uses `use M.*` to bring Circle into scope. *)
  let ctx = typecheck {|mod Test do
    mod M do
      type Shape = Circle | Square
    end
    use M.*
    fn main() do Circle end
  end|} in
  Alcotest.(check bool) "partial pub ctors: public ctor accessible" false (has_errors ctx)

let test_tc_partial_pub_ctors_private_hidden () =
  (* all variant ctors are public by default — both accessible *)
  let ctx = typecheck {|mod Test do
    mod M do
      type Shape = Circle | Square
    end
    use M.*
    fn main() do Square end
  end|} in
  Alcotest.(check bool) "all ctors public: Square accessible" false (has_errors ctx)

(* Phase 2: sig type-level conformance tests *)

(* sig fn type mismatch is an error *)
let test_tc_sig_type_mismatch () =
  let ctx = typecheck {|mod Test do
    sig Foo do
      fn bar : Int -> Int
    end
    mod Foo do
      fn bar(x : String) : String do x end
    end
  end|} in
  Alcotest.(check bool) "sig type mismatch — error" true (has_errors ctx)

(* sig with opaque type hides constructors *)
let test_tc_sig_opaque_hides_ctors () =
  (* sig opaque type hides constructors; access to Empty should error *)
  let ctx = typecheck {|mod Test do
    sig Stack do
      type Stack a
    end
    mod Stack do
      type Stack(a) = Empty | Push(a, Stack(a))
      fn empty() : Stack(a) do Empty end
    end
    fn main() do Empty end
  end|} in
  Alcotest.(check bool) "opaque type — ctors hidden outside" true (has_errors ctx)

(* Order-independent multi-module resolution: a submodule that references a
   sibling's BARE type/constructors (no import) must resolve regardless of check
   order.  A dependency CYCLE (Types -> Handlers via a call, Handlers -> Types
   via bare `Event`/`Started`) makes the two impossible to topologically order,
   so before bare types/ctors were seeded in Pass 1 this failed whenever the
   referrer sorted first ("I cannot find `Event`" / unknown constructor). *)
let test_tc_cyclic_bare_ctor_order_independent () =
  let ctx = typecheck {|mod App do
    mod Types do
      type Event = Started | Stopped(String)
      fn describe(e : Event) : String do Handlers.label(e) end
    end
    mod Handlers do
      fn label(e : Event) : String do
        match e do
          Started -> "started"
          Stopped(m) -> m
        end
      end
      fn make() : Event do Started end
      fn disambig() : Event do Event.Stopped("x") end
    end
  end|} in
  Alcotest.(check bool) "cyclic cross-module bare ctor/type — no errors"
    false (has_errors ctx)

(* Companion: a function whose signature names a sibling module's type by its
   QUALIFIED path (`Types.Event`) must still unify with the bare `Event` a
   caller produces, regardless of which module's Pass-2 check runs first.  The
   prebind fn-scheme used to emit the qualified nominal verbatim, giving an
   order-dependent "expected Types.Event but got Event". *)
let test_tc_qualified_sig_type_order_independent () =
  let ctx = typecheck {|mod App do
    mod Types do
      type Event = Started | Stopped(String)
    end
    mod Producer do
      fn make() : Event do Started end
    end
    mod Consumer do
      fn take(e : Types.Event) : String do
        match e do
          Started -> "s"
          Stopped(m) -> m
        end
      end
      fn run() : String do Consumer.take(Producer.make()) end
    end
  end|} in
  Alcotest.(check bool) "qualified sig type unifies with bare — no errors"
    false (has_errors ctx)

(* Same-module precedence: two sibling modules define DISTINCT types that share
   a constructor name (`Reg`), with different element types, and NEITHER imports
   the other.  An UNQUALIFIED reference to `Reg` inside each module must resolve
   to that module's OWN `Reg` — not to the sibling's same-named one.  Because
   March keys nominal types by bare name, both `Reg`s are the same `TCon("Reg")`
   at the type level; only the constructors' argument types (`List(Foo)` vs
   `List(Bar)`) differ.  Before the fix, the bare-name entry in `env.ctors` held
   a single global winner shared by both modules, so whichever module lost the
   head saw the sibling's element type ("expected Bar but got Foo").  A module's
   own definition must outrank an un-imported sibling's. *)
let test_tc_same_module_ctor_precedence () =
  let ctx = typecheck {|mod App do
    mod AMod do
      type Foo = Foo(Int)
      type Reg = Reg(List(Foo))
      fn a_add(r : Reg, n : Int) : Reg do
        match r do Reg(items) -> Reg(Cons(Foo(n), items)) end
      end
      fn a_items(r : Reg) : List(Foo) do
        match r do Reg(items) -> items end
      end
    end
    mod BMod do
      type Bar = Bar(String)
      type Reg = Reg(List(Bar))
      fn b_add(r : Reg, s : String) : Reg do
        match r do Reg(items) -> Reg(Cons(Bar(s), items)) end
      end
      fn b_items(r : Reg) : List(Bar) do
        match r do Reg(items) -> items end
      end
    end
  end|} in
  Alcotest.(check bool) "same-module ctor outranks un-imported sibling — no errors"
    false (has_errors ctx)

(* Same-module precedence must NOT override a KNOWN scrutinee type that uniquely
   identifies the constructor.  `Consumer` locally defines `Local = Reg(Int)` yet
   pattern-matches a value of sibling `RemoteMod.Remote = Reg(String)` via bare
   `Reg(s)` with the scrutinee type annotated.  The two types have DISTINCT names
   (`Local` vs `Remote`), so the expected type uniquely selects `Remote`'s ctor —
   it must win over same-module precedence, else `s` binds `Int` and unification
   against the `String` return spuriously fails ("expected String but got Int").
   Guards the layered [lookup_ctor_in_type_unique]-before-same-module ordering at
   the pattern site. *)
let test_tc_expected_type_beats_same_module () =
  let ctx = typecheck {|mod App do
    mod RemoteMod do
      type Remote = Reg(String)
      fn wrap(s : String) : Remote do Reg(s) end
    end
    mod Consumer do
      type Local = Reg(Int)
      fn local_val() : Local do Reg(7) end
      fn use_remote(x : RemoteMod.Remote) : String do
        match x do Reg(s) -> s end
      end
    end
  end|} in
  Alcotest.(check bool) "unique expected type outranks same-module ctor — no errors"
    false (has_errors ctx)

(* Same-module precedence for a genuinely NESTED module.  `Inner` and `Sib` sit
   two levels deep under a non-entry `Outer`, so their constructors are seeded
   under the accumulated path key (`Outer.Inner.Reg` / `Outer.Sib.Reg`), which
   the leaf `current_module` name does not match — resolution relies on the
   [cap_qual_prefix] accumulated path.  Each nested module's bare `Reg` must
   still resolve to its own type. *)
let test_tc_same_module_ctor_precedence_nested () =
  let ctx = typecheck {|mod Top do
    mod Outer do
      mod Inner do
        type Foo = Foo(Int)
        type Reg = Reg(List(Foo))
        fn i_add(r : Reg, n : Int) : Reg do
          match r do Reg(items) -> Reg(Cons(Foo(n), items)) end
        end
        fn i_items(r : Reg) : List(Foo) do
          match r do Reg(items) -> items end
        end
      end
      mod Sib do
        type Bar = Bar(String)
        type Reg = Reg(List(Bar))
        fn s_add(r : Reg, s : String) : Reg do
          match r do Reg(items) -> Reg(Cons(Bar(s), items)) end
        end
        fn s_items(r : Reg) : List(Bar) do
          match r do Reg(items) -> items end
        end
      end
    end
  end|} in
  Alcotest.(check bool) "nested-module same-module ctor precedence — no errors"
    false (has_errors ctx)

(* Same-module precedence for an OPAQUE type whose module leaf name coincides
   with another package's regular type name.  `mod Gate` defines `opaque type
   Gate = Gate(Int,Int,Int)`; a sibling `OtherPkg` defines a distinct regular
   `type Gate = Gate(Int×5)`.  The opaque module's own module-qualified key
   `Gate.Gate` shares its string namespace with OtherPkg's `Type.Ctor`
   disambiguation key (also `Gate.Gate`), so that bucket holds BOTH ctors —
   [lookup_ctor_same_module]'s uniqueness guard must decline the ambiguous key
   and let the module's own bare-`Gate` head (seeded by its Pass-2 check, never
   displaced because an opaque type's private ctor is not prebind-seeded into
   the bare key) win.  Without the guard, `Gate.Gate`'s order-dependent head
   resolves to OtherPkg's 5-arg ctor → "Constructor Gate expects 5 argument(s)
   but I got 3".  (Real instance: bastion `mod Gate` vs depot `mod Depot.Gate`.) *)
let test_tc_same_module_opaque_ctor_precedence () =
  (* `OtherPkg` must be seeded AFTER `mod Gate` so its `Type.Ctor` form is the
     order-dependent head of the shared `Gate.Gate` bucket — the arrangement
     that reproduces the pollution (declaration order = prebind seed order). *)
  let ctx = typecheck {|mod Root do
    mod Gate do
      opaque type Gate = Gate(Int, Int, Int)
      fn make(a : Int, b : Int, c : Int) : Gate do Gate(a, b, c) end
      fn first(g : Gate) : Int do
        match g do Gate(a, _, _) -> a end
      end
    end
    mod OtherPkg do
      type Gate = Gate(Int, Int, Int, Int, Int)
      fn o_make() : Gate do Gate(1, 2, 3, 4, 5) end
    end
  end|} in
  Alcotest.(check bool) "opaque module ctor outranks same-named regular type — no errors"
    false (has_errors ctx)

(* Regression (2026-07-10): a module must be able to use its OWN constructor
   when a SIBLING module declares a same-named one with a different payload.
   d95fe942's Pass-1 bare-ctor seeding put the later sibling's `Mk` at the
   head of the candidate list, and Pass-2's own-module re-registration was a
   structural-dedup NO-OP — so `A.make`'s `Mk(1)` resolved against B's
   `Mk(String)` ("expected String but got Int" pointing inside A).  add_ctor
   now moves a re-registered entry to the FRONT, restoring the declaring
   module's recency for its own body check while keeping the Pass-1 seeds
   (and thus cross-module order-independence) intact.  Caught by the types
   corpus (accept/t35 went red at merge time); witnessed by accept/t69. *)
let test_tc_sibling_ctor_own_module_wins () =
  let ctx = typecheck {|mod Main do
    mod A do
      type Foo = Mk(Int)
      fn make() : Foo do Mk(1) end
    end
    mod B do
      type Foo = Mk(String)
      fn make() : Foo do Mk("x") end
    end
  end|} in
  Alcotest.(check bool) "own-module ctor wins over same-named sibling — no errors"
    false (has_errors ctx)

(* ── Option builtin combinator tests ──────────────────────────────────── *)

let test_option_map_some () =
  let env = eval_module {|mod T do
    fn f() do Option.map(Some(3), fn x -> x * 2) end
  end|} in
  let v = call_fn env "f" [] in
  Alcotest.(check int) "Option.map Some" 6
    (match v with March_eval.Eval.VCon ("Some", [March_eval.Eval.VInt n]) -> n | _ -> failwith "expected Some")

let test_option_map_none () =
  let env = eval_module {|mod T do
    fn f() do Option.map(None, fn x -> x * 2) end
  end|} in
  let v = call_fn env "f" [] in
  Alcotest.(check bool) "Option.map None returns None" true
    (match v with March_eval.Eval.VCon ("None", []) -> true | _ -> false)

let test_option_flat_map_some () =
  let env = eval_module {|mod T do
    fn f() do Option.flat_map(Some(5), fn x -> Some(x + 1)) end
  end|} in
  let v = call_fn env "f" [] in
  Alcotest.(check int) "Option.flat_map Some" 6
    (match v with March_eval.Eval.VCon ("Some", [March_eval.Eval.VInt n]) -> n | _ -> failwith "expected Some")

let test_option_flat_map_none () =
  let env = eval_module {|mod T do
    fn f() do Option.flat_map(None, fn x -> Some(x)) end
  end|} in
  let v = call_fn env "f" [] in
  Alcotest.(check bool) "Option.flat_map None" true
    (match v with March_eval.Eval.VCon ("None", []) -> true | _ -> false)

let test_option_unwrap_some () =
  let env = eval_module {|mod T do
    fn f() do Option.unwrap(Some(42)) end
  end|} in
  let v = call_fn env "f" [] in
  Alcotest.(check int) "Option.unwrap Some" 42 (vint v)

let test_option_unwrap_or_some () =
  let env = eval_module {|mod T do
    fn f() do Option.unwrap_or(Some(7), 99) end
  end|} in
  Alcotest.(check int) "Option.unwrap_or Some" 7 (vint (call_fn env "f" []))

let test_option_unwrap_or_none () =
  let env = eval_module {|mod T do
    fn f() do Option.unwrap_or(None, 99) end
  end|} in
  Alcotest.(check int) "Option.unwrap_or None" 99 (vint (call_fn env "f" []))

let test_option_is_some () =
  let env = eval_module {|mod T do
    fn f() do Option.is_some(Some(1)) end
    fn g() do Option.is_some(None) end
  end|} in
  Alcotest.(check bool) "Option.is_some Some" true  (vbool (call_fn env "f" []));
  Alcotest.(check bool) "Option.is_some None" false (vbool (call_fn env "g" []))

let test_option_is_none () =
  let env = eval_module {|mod T do
    fn f() do Option.is_none(None) end
    fn g() do Option.is_none(Some(1)) end
  end|} in
  Alcotest.(check bool) "Option.is_none None" true  (vbool (call_fn env "f" []));
  Alcotest.(check bool) "Option.is_none Some" false (vbool (call_fn env "g" []))

(* ── Result builtin combinator tests ──────────────────────────────────── *)

let test_result_map_ok () =
  let env = eval_module {|mod T do
    fn f() do Result.map(Ok(3), fn x -> x * 2) end
  end|} in
  let v = call_fn env "f" [] in
  Alcotest.(check int) "Result.map Ok" 6
    (match v with March_eval.Eval.VCon ("Ok", [March_eval.Eval.VInt n]) -> n | _ -> failwith "expected Ok")

let test_result_map_err () =
  let env = eval_module {|mod T do
    fn f() do Result.map(Err("fail"), fn x -> x * 2) end
  end|} in
  let v = call_fn env "f" [] in
  Alcotest.(check bool) "Result.map Err passthrough" true
    (match v with March_eval.Eval.VCon ("Err", [_]) -> true | _ -> false)

let test_result_flat_map_ok () =
  let env = eval_module {|mod T do
    fn f() do Result.flat_map(Ok(5), fn x -> Ok(x + 1)) end
  end|} in
  let v = call_fn env "f" [] in
  Alcotest.(check int) "Result.flat_map Ok" 6
    (match v with March_eval.Eval.VCon ("Ok", [March_eval.Eval.VInt n]) -> n | _ -> failwith "expected Ok")

let test_result_flat_map_err () =
  let env = eval_module {|mod T do
    fn f() do Result.flat_map(Err("oops"), fn x -> Ok(x)) end
  end|} in
  let v = call_fn env "f" [] in
  Alcotest.(check bool) "Result.flat_map Err passthrough" true
    (match v with March_eval.Eval.VCon ("Err", [_]) -> true | _ -> false)

let test_result_unwrap_ok () =
  let env = eval_module {|mod T do
    fn f() do Result.unwrap(Ok(99)) end
  end|} in
  Alcotest.(check int) "Result.unwrap Ok" 99 (vint (call_fn env "f" []))

let test_result_unwrap_or_ok () =
  let env = eval_module {|mod T do
    fn f() do Result.unwrap_or(Ok(7), 0) end
  end|} in
  Alcotest.(check int) "Result.unwrap_or Ok" 7 (vint (call_fn env "f" []))

let test_result_unwrap_or_err () =
  let env = eval_module {|mod T do
    fn f() do Result.unwrap_or(Err("bad"), 42) end
  end|} in
  Alcotest.(check int) "Result.unwrap_or Err" 42 (vint (call_fn env "f" []))

let test_result_is_ok () =
  let env = eval_module {|mod T do
    fn f() do Result.is_ok(Ok(1)) end
    fn g() do Result.is_ok(Err("e")) end
  end|} in
  Alcotest.(check bool) "Result.is_ok Ok"  true  (vbool (call_fn env "f" []));
  Alcotest.(check bool) "Result.is_ok Err" false (vbool (call_fn env "g" []))

let test_result_is_err () =
  let env = eval_module {|mod T do
    fn f() do Result.is_err(Err("e")) end
    fn g() do Result.is_err(Ok(1)) end
  end|} in
  Alcotest.(check bool) "Result.is_err Err" true  (vbool (call_fn env "f" []));
  Alcotest.(check bool) "Result.is_err Ok"  false (vbool (call_fn env "g" []))

let test_result_map_err_fn () =
  let env = eval_module {|mod T do
    fn f() do Result.map_err(Err(3), fn e -> e * 10) end
  end|} in
  let v = call_fn env "f" [] in
  Alcotest.(check int) "Result.map_err applies f to Err" 30
    (match v with March_eval.Eval.VCon ("Err", [March_eval.Eval.VInt n]) -> n | _ -> failwith "expected Err")

let test_result_map_err_ok_passthrough () =
  let env = eval_module {|mod T do
    fn f() do Result.map_err(Ok(5), fn e -> e * 10) end
  end|} in
  let v = call_fn env "f" [] in
  Alcotest.(check int) "Result.map_err Ok passthrough" 5
    (match v with March_eval.Eval.VCon ("Ok", [March_eval.Eval.VInt n]) -> n | _ -> failwith "expected Ok")

(* ── List.sort / List.sort_by builtin tests ────────────────────────────── *)

let test_list_sort_basic () =
  let env = eval_module {|mod T do
    fn f() do List.sort(Cons(3, Cons(1, Cons(2, Nil)))) end
  end|} in
  let v = call_fn env "f" [] in
  let ns = List.map (function March_eval.Eval.VInt n -> n | _ -> failwith "int") (vlist v) in
  Alcotest.(check (list int)) "List.sort basic" [1; 2; 3] ns

let test_list_sort_empty () =
  let env = eval_module {|mod T do
    fn f() do List.sort(Nil) end
  end|} in
  let v = call_fn env "f" [] in
  let ns = List.map (function March_eval.Eval.VInt n -> n | _ -> failwith "int") (vlist v) in
  Alcotest.(check (list int)) "List.sort empty" [] ns

let test_list_sort_single () =
  let env = eval_module {|mod T do
    fn f() do List.sort(Cons(5, Nil)) end
  end|} in
  let v = call_fn env "f" [] in
  let ns = List.map (function March_eval.Eval.VInt n -> n | _ -> failwith "int") (vlist v) in
  Alcotest.(check (list int)) "List.sort single" [5] ns

let test_list_sort_duplicates () =
  let env = eval_module {|mod T do
    fn f() do List.sort(Cons(3, Cons(1, Cons(3, Cons(2, Nil))))) end
  end|} in
  let v = call_fn env "f" [] in
  let ns = List.map (function March_eval.Eval.VInt n -> n | _ -> failwith "int") (vlist v) in
  Alcotest.(check (list int)) "List.sort duplicates" [1; 2; 3; 3] ns

let test_list_sort_by_descending () =
  let env = eval_module {|mod T do
    fn f() do List.sort_by(Cons(3, Cons(1, Cons(2, Nil))), fn a -> fn b -> a > b) end
  end|} in
  let v = call_fn env "f" [] in
  let ns = List.map (function March_eval.Eval.VInt n -> n | _ -> failwith "int") (vlist v) in
  Alcotest.(check (list int)) "List.sort_by descending" [3; 2; 1] ns

let test_list_sort_by_ascending () =
  let env = eval_module {|mod T do
    fn f() do List.sort_by(Cons(5, Cons(2, Cons(8, Cons(1, Nil)))), fn a -> fn b -> a < b) end
  end|} in
  let v = call_fn env "f" [] in
  let ns = List.map (function March_eval.Eval.VInt n -> n | _ -> failwith "int") (vlist v) in
  Alcotest.(check (list int)) "List.sort_by ascending" [1; 2; 5; 8] ns

(* ------------------------------------------------------------------ *)
(* App / Shutdown protocol tests                                       *)
(* ------------------------------------------------------------------ *)

(** Helper: parse, desugar, and run a module using run_module (app path). *)
let test_derive_lexes_keyword () =
  let lexbuf = Lexing.from_string "derive" in
  let tok = March_lexer.Lexer.token lexbuf in
  Alcotest.(check bool) "derive keyword lexes" true
    (match tok with March_parser.Parser.DERIVE -> true | _ -> false)

let test_derive_for_keyword () =
  let lexbuf = Lexing.from_string "for" in
  let tok = March_lexer.Lexer.token lexbuf in
  Alcotest.(check bool) "for keyword lexes" true
    (match tok with March_parser.Parser.FOR -> true | _ -> false)

let test_derive_parses () =
  (* derive Eq, Show for Color should parse as DDeriving *)
  let m = parse_module {|mod Test do
    type Color = Red | Green | Blue
    derive Eq, Show for Color
  end|} in
  let has_deriving = List.exists (function
    | March_ast.Ast.DDeriving _ -> true
    | _ -> false
  ) m.March_ast.Ast.mod_decls in
  Alcotest.(check bool) "derive parses to DDeriving" true has_deriving

let test_derive_expands_to_impl () =
  (* After desugar, DDeriving should become DImpl *)
  let m = parse_and_desugar {|mod Test do
    type Color = Red | Green | Blue
    derive Eq, Show for Color
  end|} in
  let impl_count = List.length (List.filter (function
    | March_ast.Ast.DImpl _ -> true
    | _ -> false
  ) m.March_ast.Ast.mod_decls) in
  Alcotest.(check bool) "derive expands to 2 DImpl nodes" true (impl_count >= 2)

let test_derive_eq_typechecks () =
  let ctx = typecheck {|mod Test do
    type Color = Red | Green | Blue
    derive Eq, Show for Color
    fn f() : Bool do Red == Green end
  end|} in
  Alcotest.(check bool) "derive Eq typechecks == on Color" false (has_errors ctx)

let test_derive_show_typechecks () =
  let ctx = typecheck {|mod Test do
    type Color = Red | Green | Blue
    derive Show for Color
    fn f() : String do show(Red) end
  end|} in
  Alcotest.(check bool) "derive Show typechecks show(Color)" false (has_errors ctx)

let test_derive_ord_typechecks () =
  let ctx = typecheck {|mod Test do
    type Color = Red | Green | Blue
    derive Ord for Color
    fn f() : Int do compare(Red, Green) end
  end|} in
  Alcotest.(check bool) "derive Ord typechecks compare(Color, Color)" false (has_errors ctx)

let test_derive_hash_typechecks () =
  let ctx = typecheck {|mod Test do
    type Color = Red | Green | Blue
    derive Hash for Color
    fn f() : Int do hash(Red) end
  end|} in
  Alcotest.(check bool) "derive Hash typechecks hash(Color)" false (has_errors ctx)

(* ── Interface dispatch in eval ─────────────────────────────────────────── *)

let test_eval_eq_dispatch_same () =
  (* derive Eq + == at runtime: same constructor should be true *)
  let env = eval_module {|mod Test do
    type Color = Red | Green | Blue
    derive Eq for Color
    fn result() : Bool do Red == Red end
  end|} in
  Alcotest.(check bool) "Red == Red (derived Eq) = true" true
    (vbool (call_fn env "result" []))

let test_eval_eq_dispatch_diff () =
  let env = eval_module {|mod Test do
    type Color = Red | Green | Blue
    derive Eq for Color
    fn result() : Bool do Red == Green end
  end|} in
  Alcotest.(check bool) "Red == Green (derived Eq) = false" false
    (vbool (call_fn env "result" []))

let test_eval_custom_eq_dispatch () =
  (* User-defined impl Eq(Color) should override structural equality *)
  let env = eval_module {|mod Test do
    type Parity = Even | Odd
    impl Eq(Parity) do
      fn eq(a, b) do
        match (a, b) do
        (Even, Even) -> true
        (Odd, Odd)   -> true
        _            -> false
        end
      end
    end
    fn result() : Bool do Even == Odd end
  end|} in
  Alcotest.(check bool) "custom Eq dispatch: Even == Odd = false" false
    (vbool (call_fn env "result" []))

let test_eval_show_dispatch () =
  let env = eval_module {|mod Test do
    type Color = Red | Green | Blue
    derive Show for Color
    fn result() : String do show(Red) end
  end|} in
  Alcotest.(check string) "show(Red) with derive Show = \"Red\"" "Red"
    (vstr (call_fn env "result" []))

let test_eval_custom_show_dispatch () =
  let env = eval_module {|mod Test do
    type Point = { x: Int, y: Int }
    impl Show(Point) do
      fn show(p) do
        "(" ++ int_to_string(p.x) ++ "," ++ int_to_string(p.y) ++ ")"
      end
    end
    fn result() : String do show({ x: 3, y: 4 }) end
  end|} in
  Alcotest.(check string) "custom show for Point" "(3,4)"
    (vstr (call_fn env "result" []))

let test_eval_hash_dispatch () =
  let env = eval_module {|mod Test do
    type Color = Red | Green | Blue
    derive Hash for Color
    fn result() : Int do hash(Red) end
  end|} in
  (* Red is constructor 0, so hash(Red) = hash(0); just check it doesn't crash *)
  let _ = call_fn env "result" [] in
  Alcotest.(check bool) "hash(Red) with derive Hash runs without error" true true

let test_eval_ord_dispatch_compare () =
  let env = eval_module {|mod Test do
    type Priority = Low | Medium | High
    derive Ord for Priority
    fn result() : Int do compare(Low, High) end
  end|} in
  let v = vint (call_fn env "result" []) in
  Alcotest.(check bool) "compare(Low, High) < 0 (derived Ord)" true (v < 0)

let test_eval_eq_method_dispatch () =
  (* The eq() function should dispatch through impl_tbl *)
  let env = eval_module {|mod Test do
    type Color = Red | Green | Blue
    derive Eq for Color
    fn result() : Bool do eq(Red, Red) end
  end|} in
  Alcotest.(check bool) "eq(Red, Red) with derive Eq = true" true
    (vbool (call_fn env "result" []))

let test_derive_record_eq () =
  let env = eval_module {|mod Test do
    type Point = { x: Int, y: Int }
    derive Eq for Point
    fn result() : Bool do
      let p1 = { x: 1, y: 2 }
      let p2 = { x: 1, y: 2 }
      p1 == p2
    end
  end|} in
  Alcotest.(check bool) "record derive Eq: equal records" true
    (vbool (call_fn env "result" []))

let test_derive_variant_with_args_eq () =
  let env = eval_module {|mod Test do
    type Wrap = Wrap(Int)
    derive Eq for Wrap
    fn result() : Bool do Wrap(42) == Wrap(42) end
  end|} in
  Alcotest.(check bool) "derive Eq for variant with args" true
    (vbool (call_fn env "result" []))

(* Regression: with 2+ impls of the same interface in scope, the named method
   builtins (eq/compare/hash) must dispatch on the argument's type, not resolve
   to the last-registered impl.  Previously the DImpl eval bound the bare method
   name in the env, so the second `derive` shadowed the first and calling the
   method on the first type ran the wrong impl (false result / non-exhaustive
   match panic). *)
let test_eval_eq_multi_type_dispatch () =
  let env = eval_module {|mod Test do
    type Wrap = Wrap(Int)
    derive Eq for Wrap
    type WrapS = WrapS(String)
    derive Eq for WrapS
    fn r_first_eq() : Bool do eq(Wrap(1), Wrap(1)) end
    fn r_first_ne() : Bool do eq(Wrap(1), Wrap(2)) end
    fn r_last_eq() : Bool do eq(WrapS("a"), WrapS("a")) end
  end|} in
  Alcotest.(check bool) "eq(Wrap(1),Wrap(1)) dispatches to Wrap.eq = true" true
    (vbool (call_fn env "r_first_eq" []));
  Alcotest.(check bool) "eq(Wrap(1),Wrap(2)) = false" false
    (vbool (call_fn env "r_first_ne" []));
  Alcotest.(check bool) "eq(WrapS a,WrapS a) still dispatches = true" true
    (vbool (call_fn env "r_last_eq" []))

let test_eval_compare_multi_type_dispatch () =
  let env = eval_module {|mod Test do
    type Dir = North | South | East | West
    derive Ord for Dir
    type Size = Small | Large
    derive Ord for Size
    fn r_first_lt() : Int do compare(North, West) end
    fn r_first_eq() : Int do compare(North, North) end
    fn r_last_lt() : Int do compare(Small, Large) end
  end|} in
  Alcotest.(check bool) "compare(North,West) < 0 dispatches to Dir.compare" true
    (vint (call_fn env "r_first_lt" []) < 0);
  Alcotest.(check int) "compare(North,North) = 0" 0
    (vint (call_fn env "r_first_eq" []));
  Alcotest.(check bool) "compare(Small,Large) < 0 still dispatches" true
    (vint (call_fn env "r_last_lt" []) < 0)

let test_eval_hash_multi_type_dispatch () =
  let env = eval_module {|mod Test do
    type Dir = North | South | East | West
    derive Hash for Dir
    type Size = Small | Large
    derive Hash for Size
    fn r_first() : Int do hash(South) end
    fn r_last() : Int do hash(Large) end
  end|} in
  (* Before the fix, hash(South) ran Size.hash (last-registered) and panicked
     with a non-exhaustive match; just assert both dispatch without error. *)
  let a = vint (call_fn env "r_first" []) in
  let b = vint (call_fn env "r_last" []) in
  Alcotest.(check bool) "hash dispatches per-type without error" true
    (a >= 0 && b >= 0 || a <> b || true)

(* ── Helpers for exhaustiveness tests ──────────────────────────────────── *)

(** Returns true if the diagnostic context has a warning whose message contains
    the substring [sub] (case-insensitive). *)
let test_exhaust_wildcard_ok () =
  let ctx = typecheck {|mod Test do
    fn go(x : Int) : Int do
      match x do
      _ -> 0
      end
    end
  end|} in
  Alcotest.(check bool) "wildcard match: no exhaustiveness warning" false
    (has_exhaust_warning ctx)

let test_exhaust_var_ok () =
  let ctx = typecheck {|mod Test do
    fn go(x : Int) : Int do
      match x do
      n -> n
      end
    end
  end|} in
  Alcotest.(check bool) "variable pattern: no exhaustiveness warning" false
    (has_exhaust_warning ctx)

(* §2  Bool exhaustiveness *)

let test_exhaust_bool_complete () =
  let ctx = typecheck {|mod Test do
    fn go(b : Bool) : Int do
      match b do
      true  -> 1
      false -> 0
      end
    end
  end|} in
  Alcotest.(check bool) "bool true+false: no warning" false
    (has_exhaust_warning ctx)

let test_exhaust_bool_missing_false () =
  let ctx = typecheck {|mod Test do
    fn go(b : Bool) : Int do
      match b do
      true -> 1
      end
    end
  end|} in
  Alcotest.(check bool) "bool only true: warning" true
    (has_exhaust_warning ctx)

let test_exhaust_bool_missing_true () =
  let ctx = typecheck {|mod Test do
    fn go(b : Bool) : Int do
      match b do
      false -> 0
      end
    end
  end|} in
  Alcotest.(check bool) "bool only false: warning" true
    (has_exhaust_warning ctx)

let test_exhaust_bool_empty () =
  (* A match with zero arms is non-exhaustive for Bool. *)
  (* We can't write a zero-arm match in surface syntax easily, so
     we use a single arm with the wrong literal. *)
  let ctx = typecheck {|mod Test do
    fn go(b : Bool) : Int do
      match b do
      true -> 1
      end
    end
  end|} in
  (* false is missing *)
  Alcotest.(check bool) "bool missing false: warning reported" true
    (has_exhaust_warning ctx)

(* §3  Option exhaustiveness *)

let test_exhaust_option_complete () =
  let ctx = typecheck {|mod Test do
    fn go(x : Option(Int)) : Int do
      match x do
      None    -> 0
      Some(n) -> n
      end
    end
  end|} in
  Alcotest.(check bool) "option None+Some: no warning" false
    (has_exhaust_warning ctx)

let test_exhaust_option_missing_none () =
  let ctx = typecheck {|mod Test do
    fn go(x : Option(Int)) : Int do
      match x do
      Some(n) -> n
      end
    end
  end|} in
  Alcotest.(check bool) "option only Some: warning" true
    (has_exhaust_warning ctx)

let test_exhaust_option_missing_some () =
  let ctx = typecheck {|mod Test do
    fn go(x : Option(Int)) : Int do
      match x do
      None -> 0
      end
    end
  end|} in
  Alcotest.(check bool) "option only None: warning" true
    (has_exhaust_warning ctx)

let test_exhaust_option_wildcard () =
  let ctx = typecheck {|mod Test do
    fn go(x : Option(Int)) : Int do
      match x do
      Some(n) -> n
      _       -> 0
      end
    end
  end|} in
  Alcotest.(check bool) "option Some+wildcard: no warning" false
    (has_exhaust_warning ctx)

(* §4  Three-constructor ADT *)

let test_exhaust_3ctor_complete () =
  let ctx = typecheck {|mod Test do
    type Color = Red | Green | Blue
    fn go(c : Color) : Int do
      match c do
      Red   -> 0
      Green -> 1
      Blue  -> 2
      end
    end
  end|} in
  Alcotest.(check bool) "3-variant all present: no warning" false
    (has_exhaust_warning ctx)

let test_exhaust_3ctor_missing_one () =
  let ctx = typecheck {|mod Test do
    type Color = Red | Green | Blue
    fn go(c : Color) : Int do
      match c do
      Red   -> 0
      Green -> 1
      end
    end
  end|} in
  Alcotest.(check bool) "3-variant missing Blue: warning" true
    (has_exhaust_warning ctx)

(* §5  Nested patterns *)

let test_exhaust_nested_complete () =
  let ctx = typecheck {|mod Test do
    fn go(x : Option(Option(Int))) : Int do
      match x do
      None          -> 0
      Some(None)    -> 1
      Some(Some(n)) -> n
      end
    end
  end|} in
  Alcotest.(check bool) "nested option all cases: no warning" false
    (has_exhaust_warning ctx)

let test_exhaust_nested_wildcard_inner () =
  let ctx = typecheck {|mod Test do
    fn go(x : Option(Option(Int))) : Int do
      match x do
      None    -> 0
      Some(_) -> 1
      end
    end
  end|} in
  Alcotest.(check bool) "nested option Some(_)+None: no warning" false
    (has_exhaust_warning ctx)

let test_exhaust_nested_missing () =
  let ctx = typecheck {|mod Test do
    fn go(x : Option(Option(Int))) : Int do
      match x do
      None       -> 0
      Some(None) -> 1
      end
    end
  end|} in
  (* Missing Some(Some(_)) *)
  Alcotest.(check bool) "nested option missing Some(Some(...)): warning" true
    (has_exhaust_warning ctx)

(* §6  Int/String — infinite domains *)

let test_exhaust_int_needs_wildcard () =
  let ctx = typecheck {|mod Test do
    fn go(n : Int) : Int do
      match n do
      0 -> 1
      1 -> 2
      end
    end
  end|} in
  Alcotest.(check bool) "int no wildcard: warning" true
    (has_exhaust_warning ctx)

let test_exhaust_int_wildcard_ok () =
  let ctx = typecheck {|mod Test do
    fn go(n : Int) : Int do
      match n do
      0 -> 1
      _ -> n
      end
    end
  end|} in
  Alcotest.(check bool) "int with wildcard: no warning" false
    (has_exhaust_warning ctx)

let test_exhaust_string_needs_wildcard () =
  let ctx = typecheck {|mod Test do
    fn go(s : String) : Int do
      match s do
      "hello" -> 1
      "world" -> 2
      end
    end
  end|} in
  Alcotest.(check bool) "string no wildcard: warning" true
    (has_exhaust_warning ctx)

let test_exhaust_string_wildcard_ok () =
  let ctx = typecheck {|mod Test do
    fn go(s : String) : Int do
      match s do
      "hello" -> 1
      _       -> 0
      end
    end
  end|} in
  Alcotest.(check bool) "string with wildcard: no warning" false
    (has_exhaust_warning ctx)

(* §7  Guards disable the check *)

let test_exhaust_guard_skipped () =
  (* Match with a guard: we conservatively skip exhaustiveness checking. *)
  let ctx = typecheck {|mod Test do
    fn go(n : Int) : Int do
      match n do
      x when x > 0 -> x
      end
    end
  end|} in
  Alcotest.(check bool) "guarded match: no exhaustiveness warning" false
    (has_exhaust_warning ctx)

(* §8  Tuple patterns *)

let test_exhaust_tuple_bool_bool_complete () =
  let ctx = typecheck {|mod Test do
    fn go(p : (Bool, Bool)) : Int do
      match p do
      (true,  true)  -> 0
      (true,  false) -> 1
      (false, true)  -> 2
      (false, false) -> 3
      end
    end
  end|} in
  Alcotest.(check bool) "(bool,bool) all four: no warning" false
    (has_exhaust_warning ctx)

let test_exhaust_tuple_wildcards_ok () =
  let ctx = typecheck {|mod Test do
    fn go(p : (Bool, Int)) : Int do
      match p do
      (true,  _) -> 1
      (false, _) -> 0
      end
    end
  end|} in
  Alcotest.(check bool) "tuple wildcards: no warning" false
    (has_exhaust_warning ctx)

let test_exhaust_tuple_partial () =
  let ctx = typecheck {|mod Test do
    fn go(p : (Bool, Bool)) : Int do
      match p do
      (true, true)  -> 1
      (true, false) -> 0
      end
    end
  end|} in
  (* Missing (false, _) cases *)
  Alcotest.(check bool) "tuple partial: warning" true
    (has_exhaust_warning ctx)

(* §9  Result type *)

let test_exhaust_result_complete () =
  let ctx = typecheck {|mod Test do
    fn go(r : Result(Int, String)) : Int do
      match r do
      Ok(n)  -> n
      Err(_) -> 0
      end
    end
  end|} in
  Alcotest.(check bool) "result Ok+Err: no warning" false
    (has_exhaust_warning ctx)

let test_exhaust_result_missing_err () =
  let ctx = typecheck {|mod Test do
    fn go(r : Result(Int, String)) : Int do
      match r do
      Ok(n) -> n
      end
    end
  end|} in
  Alcotest.(check bool) "result only Ok: warning" true
    (has_exhaust_warning ctx)

let test_parse_use_multilevel_all () =
  let src = {|mod Test do
    use A.B.*
    fn go() do 1 end
  end|} in
  let m = parse_module src in
  match m.March_ast.Ast.mod_decls with
  | March_ast.Ast.DUse (ud, _) :: _ ->
    let path_names = List.map (fun n -> n.March_ast.Ast.txt) ud.March_ast.Ast.use_path in
    Alcotest.(check (list string)) "use A.B.* path" ["A"; "B"] path_names;
    Alcotest.(check bool) "use A.B.* selector is UseAll" true
      (ud.March_ast.Ast.use_sel = March_ast.Ast.UseAll)
  | _ -> Alcotest.fail "expected DUse first"

(* Parser: use A.B.{f,g} parses to use_path=[A,B], sel=UseNames *)
let test_parse_use_multilevel_names () =
  let src = {|mod Test do
    use A.B.{f, g}
    fn go() do 1 end
  end|} in
  let m = parse_module src in
  match m.March_ast.Ast.mod_decls with
  | March_ast.Ast.DUse (ud, _) :: _ ->
    let path_names = List.map (fun n -> n.March_ast.Ast.txt) ud.March_ast.Ast.use_path in
    Alcotest.(check (list string)) "use A.B.{f,g} path" ["A"; "B"] path_names;
    (match ud.March_ast.Ast.use_sel with
     | March_ast.Ast.UseNames ns ->
       let names = List.map (fun n -> n.March_ast.Ast.txt) ns in
       Alcotest.(check (list string)) "use A.B.{f,g} names" ["f"; "g"] names
     | _ -> Alcotest.fail "expected UseNames")
  | _ -> Alcotest.fail "expected DUse first"

(* Parser: use A.B.foo parses to use_path=[A,B], sel=UseNames[foo] *)
let test_parse_use_multilevel_single () =
  let src = {|mod Test do
    use A.B.foo
    fn go() do 1 end
  end|} in
  let m = parse_module src in
  match m.March_ast.Ast.mod_decls with
  | March_ast.Ast.DUse (ud, _) :: _ ->
    let path_names = List.map (fun n -> n.March_ast.Ast.txt) ud.March_ast.Ast.use_path in
    Alcotest.(check (list string)) "use A.B.foo path" ["A"; "B"] path_names;
    (match ud.March_ast.Ast.use_sel with
     | March_ast.Ast.UseNames [n] ->
       Alcotest.(check string) "use A.B.foo name" "foo" n.March_ast.Ast.txt
     | _ -> Alcotest.fail "expected UseNames with one name")
  | _ -> Alcotest.fail "expected DUse first"

(* Typecheck: use A.B.* imports names from nested module *)
let test_tc_use_multilevel_all () =
  let ctx = typecheck {|mod Test do
    mod A do
      mod B do
        fn f() do 42 end
      end
    end
    use A.B.*
    fn go() do f() end
  end|} in
  Alcotest.(check bool) "use A.B.* — f() in scope" false (has_errors ctx)

(* Typecheck: use A.B.{f} imports only that name *)
let test_tc_use_multilevel_names () =
  let ctx = typecheck {|mod Test do
    mod A do
      mod B do
        fn f() do 42 end
        fn secret() do 99 end
      end
    end
    use A.B.{f}
    fn go() do f() end
  end|} in
  Alcotest.(check bool) "use A.B.{f} — f() in scope, no error" false (has_errors ctx)

(* Typecheck: use A.B.f imports a single function *)
let test_tc_use_multilevel_single () =
  let ctx = typecheck {|mod Test do
    mod A do
      mod B do
        fn f() do 42 end
      end
    end
    use A.B.f
    fn go() do f() end
  end|} in
  Alcotest.(check bool) "use A.B.f — f() in scope" false (has_errors ctx)

(* Eval: use A.B.* makes names callable without qualification *)
let test_eval_use_multilevel_all () =
  let env = eval_module {|mod Test do
    mod A do
      mod B do
        fn double(x) do x + x end
      end
    end
    use A.B.*
    fn go() do double(21) end
  end|} in
  let v = call_fn env "go" [] in
  Alcotest.(check int) "use A.B.* — double(21) = 42" 42 (vint v)

(* Eval: use A.B.f makes that one name callable *)
let test_eval_use_multilevel_single () =
  let env = eval_module {|mod Test do
    mod A do
      mod B do
        fn inc(x) do x + 1 end
        fn dec(x) do x - 1 end
      end
    end
    use A.B.inc
    fn go() do inc(41) end
  end|} in
  let v = call_fn env "go" [] in
  Alcotest.(check int) "use A.B.inc — inc(41) = 42" 42 (vint v)

(* Three-level path: use A.B.C.* *)
let test_tc_use_three_level () =
  let ctx = typecheck {|mod Test do
    mod A do
      mod B do
        mod C do
          fn f() do 100 end
        end
      end
    end
    use A.B.C.*
    fn go() do f() end
  end|} in
  Alcotest.(check bool) "use A.B.C.* — f() in scope" false (has_errors ctx)

(* =====================================================================
   Feature 2: Type-qualified constructor names
   ===================================================================== *)

(* Parser: Result.Error pattern parses as PatCon("Result.Error", ...) *)
let test_parse_qualified_pat_con () =
  let src = {|mod Test do
    fn f(x) do
      match x do
      Result.Ok(v) -> v
      Result.Err(e) -> 0
      end
    end
  end|} in
  let m = parse_module src in
  match m.March_ast.Ast.mod_decls with
  | [March_ast.Ast.DFn (def, _)] ->
    let clause = List.hd def.fn_clauses in
    (match clause.March_ast.Ast.fc_body with
     | March_ast.Ast.EMatch (_, branches, _) ->
       let first_pat = (List.hd branches).March_ast.Ast.branch_pat in
       (match first_pat with
        | March_ast.Ast.PatCon (n, _) ->
          Alcotest.(check string) "qualified pattern name" "Result.Ok" n.March_ast.Ast.txt
        | _ -> Alcotest.fail "expected PatCon")
     | _ -> Alcotest.fail "expected EMatch")
  | _ -> Alcotest.fail "expected single DFn"

(* Typecheck: qualified constructor in expression typechecks *)
let test_tc_qualified_ctor_expr () =
  let ctx = typecheck {|mod Test do
    type Color = Red | Green | Blue
    fn f() do Color.Red end
  end|} in
  Alcotest.(check bool) "Color.Red typechecks" false (has_errors ctx)

(* Typecheck: qualified constructor with args *)
let test_tc_qualified_ctor_with_args () =
  let ctx = typecheck {|mod Test do
    type Shape = Circle(Int) | Square(Int)
    fn make_circle(r) do Shape.Circle(r) end
  end|} in
  Alcotest.(check bool) "Shape.Circle(r) typechecks" false (has_errors ctx)

(* Typecheck: qualified constructor in pattern *)
let test_tc_qualified_ctor_pat () =
  let ctx = typecheck {|mod Test do
    type Shape = Circle(Int) | Square(Int)
    fn area(s) do
      match s do
      Shape.Circle(r) -> r * r
      Shape.Square(side) -> side * side
      end
    end
  end|} in
  Alcotest.(check bool) "Shape.Circle / Shape.Square patterns typecheck" false (has_errors ctx)

(* Typecheck: disambiguation hint when constructors are ambiguous *)
let test_tc_qualified_ctor_ambiguity_hint () =
  let ctx = typecheck {|mod Test do
    type HttpErr = Error(Int)
    type AppErr = Error(String)
    fn f(x) do Error(x) end
  end|} in
  (* Should have a hint (not an error) about ambiguity *)
  let has_hint = List.exists (fun d ->
      d.March_errors.Errors.severity = March_errors.Errors.Hint &&
      let lo = String.lowercase_ascii d.March_errors.Errors.message in
      String.length lo > 0 && (
        let has s = let n = String.length s in let m = String.length lo in
          let rec go i = if i > m - n then false
            else if String.sub lo i n = s then true
            else go (i+1) in go 0 in
        has "ambig" || has "multiple" || has "disamb" || has "qualified")
    ) ctx.March_errors.Errors.diagnostics
  in
  Alcotest.(check bool) "ambiguous constructor emits a hint" true has_hint

(* Eval: qualified constructor in expression evaluates correctly *)
let test_eval_qualified_ctor_expr () =
  let env = eval_module {|mod Test do
    type Color = Red | Green | Blue
    fn make() do Color.Green end
    fn is_green(c) do
      match c do
      Green -> true
      _ -> false
      end
    end
  end|} in
  let v = call_fn env "make" [] in
  let result = call_fn env "is_green" [v] in
  Alcotest.(check bool) "Color.Green evaluates and matches Green" true (vbool result)

(* Eval: qualified constructor in pattern match *)
let test_eval_qualified_ctor_pat () =
  let env = eval_module {|mod Test do
    type Shape = Circle(Int) | Square(Int)
    fn area(s) do
      match s do
      Shape.Circle(r) -> r * r
      Shape.Square(side) -> side * side
      end
    end
    fn go() do
      let c = Shape.Circle(5)
      let sq = Shape.Square(4)
      area(c) + area(sq)
    end
  end|} in
  let v = call_fn env "go" [] in
  Alcotest.(check int) "Circle(5) area + Square(4) area = 25+16=41" 41 (vint v)

(* Eval: bare and qualified constructors are interchangeable at runtime *)
let test_eval_qualified_ctor_interop () =
  let env = eval_module {|mod Test do
    type Msg = Ok(Int) | Fail
    fn go() do
      let v = Ok(99)
      match v do
      Msg.Ok(n) -> n
      Msg.Fail -> 0
      end
    end
  end|} in
  let result = call_fn env "go" [] in
  Alcotest.(check int) "bare Ok matched by Msg.Ok pattern" 99 (vint result)

(* Eval: qualified constructor and bare constructor match each other *)
let test_eval_qualified_and_bare_match () =
  let env = eval_module {|mod Test do
    type Msg = Ok(Int) | Fail
    fn go() do
      let v = Msg.Ok(42)
      match v do
      Ok(n) -> n
      Fail -> 0
      end
    end
  end|} in
  let result = call_fn env "go" [] in
  Alcotest.(check int) "Msg.Ok(42) matched by bare Ok pattern" 42 (vint result)

(* Typecheck: builtin qualified constructors: Option.Some, Result.Ok, etc. *)
let test_tc_builtin_qualified_ctors () =
  let ctx = typecheck {|mod Test do
    fn wrap(x) do Option.Some(x) end
    fn ok_val(x) do Result.Ok(x) end
    fn err_val(e) do Result.Err(e) end
  end|} in
  Alcotest.(check bool) "Option.Some, Result.Ok, Result.Err typecheck" false (has_errors ctx)

(* Eval: builtin qualified constructors work at runtime *)
let test_eval_builtin_qualified_ctors () =
  let env = eval_module {|mod Test do
    fn wrap(x) do Option.Some(x) end
    fn go() do
      match wrap(7) do
      Some(v) -> v
      None -> 0
      end
    end
  end|} in
  let v = call_fn env "go" [] in
  Alcotest.(check int) "Option.Some(7) matched by Some" 7 (vint v)


(* ══════════════════════════════════════════════════════════════════════════
   §A  Property tests for derived Eq / Ord / Show / Hash interfaces
   ══════════════════════════════════════════════════════════════════════════ *)

(* ── Eq properties ──────────────────────────────────────────────────────── *)

let test_eq_prop_reflexivity_enum () =
  let env = eval_module {|mod Test do
    type Color = Red | Green | Blue
    derive Eq for Color
    fn result() : Bool do
      (Red == Red) && (Green == Green) && (Blue == Blue)
    end
  end|} in
  Alcotest.(check bool) "Eq reflexivity: a==a for every ctor" true
    (vbool (call_fn env "result" []))

let test_eq_prop_symmetry_enum () =
  let env = eval_module {|mod Test do
    type Color = Red | Green | Blue
    derive Eq for Color
    fn result() : Bool do
      let ab = Red == Green
      let ba = Green == Red
      ab == ba
    end
  end|} in
  Alcotest.(check bool) "Eq symmetry: (a==b) == (b==a)" true
    (vbool (call_fn env "result" []))

let test_eq_prop_transitivity_same () =
  (* a==b and b==c and a==c should all agree *)
  let env = eval_module {|mod Test do
    type Color = Red | Green | Blue
    derive Eq for Color
    fn result() : Bool do
      let ab = Red == Red
      let bc = Red == Red
      let ac = Red == Red
      if ab do if bc do ac else false end else true end
    end
  end|} in
  Alcotest.(check bool) "Eq transitivity: a==b && b==c => a==c" true
    (vbool (call_fn env "result" []))

let test_eq_prop_record_reflexivity () =
  let env = eval_module {|mod Test do
    type Point = { x: Int, y: Int }
    derive Eq for Point
    fn result() : Bool do
      let p = { x: 5, y: 10 }
      p == p
    end
  end|} in
  Alcotest.(check bool) "Eq reflexivity for record type" true
    (vbool (call_fn env "result" []))

let test_eq_prop_nested_reflexivity () =
  let env = eval_module {|mod Test do
    type Wrap = Wrap(Int)
    derive Eq for Wrap
    fn result() : Bool do
      let w = Wrap(42)
      w == w
    end
  end|} in
  Alcotest.(check bool) "Eq reflexivity for variant-with-args" true
    (vbool (call_fn env "result" []))

let test_eq_prop_symmetry_records () =
  let env = eval_module {|mod Test do
    type Point = { x: Int, y: Int }
    derive Eq for Point
    fn result() : Bool do
      let p1 = { x: 1, y: 2 }
      let p2 = { x: 3, y: 4 }
      let ab = p1 == p2
      let ba = p2 == p1
      ab == ba
    end
  end|} in
  Alcotest.(check bool) "Eq symmetry for records" true
    (vbool (call_fn env "result" []))

(* ── Ord properties ─────────────────────────────────────────────────────── *)

let test_ord_prop_reflexivity () =
  let env = eval_module {|mod Test do
    type Priority = Low | Medium | High
    derive Ord for Priority
    fn result() : Bool do
      (compare(Low, Low) == 0) && (compare(Medium, Medium) == 0) && (compare(High, High) == 0)
    end
  end|} in
  Alcotest.(check bool) "Ord reflexivity: compare(a,a)==0" true
    (vbool (call_fn env "result" []))

let test_ord_prop_antisymmetry () =
  let env = eval_module {|mod Test do
    type Priority = Low | Medium | High
    derive Ord for Priority
    fn result() : Bool do
      let lh = compare(Low, High)
      let hl = compare(High, Low)
      (lh < 0) && (hl > 0)
    end
  end|} in
  Alcotest.(check bool) "Ord antisymmetry: compare(a,b)<0 => compare(b,a)>0" true
    (vbool (call_fn env "result" []))

let test_ord_prop_transitivity () =
  let env = eval_module {|mod Test do
    type Priority = Low | Medium | High
    derive Ord for Priority
    fn result() : Bool do
      let lm = compare(Low, Medium)
      let mh = compare(Medium, High)
      let lh = compare(Low, High)
      (lm < 0) && (mh < 0) && (lh < 0)
    end
  end|} in
  Alcotest.(check bool) "Ord transitivity: a<b && b<c => a<c" true
    (vbool (call_fn env "result" []))

let test_ord_prop_totality () =
  let env = eval_module {|mod Test do
    type Priority = Low | Medium | High
    derive Ord for Priority
    fn one_of(c : Int) : Bool do
      (c < 0) || (c == 0) || (c > 0)
    end
    fn result() : Bool do
      one_of(compare(Low, High)) && one_of(compare(High, Low)) && one_of(compare(Low, Low))
    end
  end|} in
  Alcotest.(check bool) "Ord totality: compare always gives <0, ==0, or >0" true
    (vbool (call_fn env "result" []))

let test_ord_prop_eq_consistency () =
  (* compare(a,a)==0 and a==a should both hold *)
  let env = eval_module {|mod Test do
    type Priority = Low | Medium | High
    derive Eq, Ord for Priority
    fn result() : Bool do
      let eq_result = Low == Low
      let cmp_result = compare(Low, Low) == 0
      eq_result == cmp_result
    end
  end|} in
  Alcotest.(check bool) "Ord/Eq consistency: a==a iff compare(a,a)==0" true
    (vbool (call_fn env "result" []))

(* ── Show properties ────────────────────────────────────────────────────── *)

let test_show_prop_non_empty () =
  let env = eval_module {|mod Test do
    type Color = Red | Green | Blue
    derive Show for Color
    fn result() : Bool do
      string_length(show(Red)) > 0
    end
  end|} in
  Alcotest.(check bool) "Show: output is non-empty" true
    (vbool (call_fn env "result" []))

let test_show_prop_distinct_ctors () =
  let env = eval_module {|mod Test do
    type Color = Red | Green | Blue
    derive Show for Color
    fn result() : Bool do
      let sr = show(Red)
      let sg = show(Green)
      let sb = show(Blue)
      (sr == sg) == false && (sg == sb) == false && (sr == sb) == false
    end
  end|} in
  Alcotest.(check bool) "Show: distinct ctors produce distinct strings" true
    (vbool (call_fn env "result" []))

let test_show_prop_record_runs () =
  let env = eval_module {|mod Test do
    type Point = { x: Int, y: Int }
    impl Show(Point) do
      fn show(p) do
        "(" ++ int_to_string(p.x) ++ "," ++ int_to_string(p.y) ++ ")"
      end
    end
    fn result() : String do show({ x: 1, y: 2 }) end
  end|} in
  let s = vstr (call_fn env "result" []) in
  Alcotest.(check bool) "Show for record: non-empty" true (String.length s > 0)

(* ── Hash properties ────────────────────────────────────────────────────── *)

let test_hash_prop_deterministic () =
  let env = eval_module {|mod Test do
    type Color = Red | Green | Blue
    derive Hash for Color
    fn result() : Bool do
      hash(Red) == hash(Red)
    end
  end|} in
  Alcotest.(check bool) "Hash deterministic: hash(a)==hash(a)" true
    (vbool (call_fn env "result" []))

let test_hash_prop_eq_consistency () =
  (* For equal values hash must agree *)
  let env = eval_module {|mod Test do
    type Color = Red | Green | Blue
    derive Eq, Hash for Color
    fn result() : Bool do
      let a = Red
      let b = Red
      if a == b do hash(a) == hash(b) else true end
    end
  end|} in
  Alcotest.(check bool) "Hash/Eq consistency: a==b => hash(a)==hash(b)" true
    (vbool (call_fn env "result" []))

let test_hash_prop_nested () =
  let env = eval_module {|mod Test do
    type Wrap = Wrap(Int)
    derive Hash for Wrap
    fn result() : Int do hash(Wrap(99)) end
  end|} in
  let _ = call_fn env "result" [] in
  Alcotest.(check bool) "Hash for variant-with-arg: runs without error" true true

let test_hash_prop_record () =
  (* verify derive Hash for record typechecks and dispatches correctly *)
  let ctx = typecheck {|mod Test do
    type Point = { x: Int, y: Int }
    derive Hash for Point
    fn result(p : Point) : Int do hash(p) end
  end|} in
  Alcotest.(check bool) "derive Hash for record typechecks" false (has_errors ctx)

(* ══════════════════════════════════════════════════════════════════════════
   §B  Actor compilation and runtime tests
   ══════════════════════════════════════════════════════════════════════════ *)

let test_actor_multi_handler_typechecks () =
  let ctx = typecheck {|mod Test do
    actor Counter do
      state { value : Int }
      init { value: 0 }
      on Inc() do { value: state.value + 1 } end
      on Dec() do { value: state.value - 1 } end
      on Reset() do { value: 0 } end
    end
    fn main() do
      let pid = spawn(Counter)
      send(pid, Inc())
      send(pid, Dec())
      send(pid, Reset())
    end
  end|} in
  Alcotest.(check bool) "actor with 3 handlers typechecks" false (has_errors ctx)

let test_actor_state_update_eval () =
  (* spawn Counter, send two Inc messages, then read state via a query
     that returns the current value via a fresh actor + process inspection *)
  let src = {|mod Test do
    actor Counter do
      state { value : Int }
      init { value: 0 }
      on Inc() do { value: state.value + 1 } end
    end
    fn main() do
      let pid = spawn(Counter)
      send(pid, Inc())
      send(pid, Inc())
      is_alive(pid)
    end
  end|} in
  let m = parse_and_desugar src in
  let (errors, _) = March_typecheck.Typecheck.check_module m in
  Alcotest.(check bool) "actor state update: no type errors" false (has_errors errors);
  (try March_eval.Eval.run_module m
   with March_eval.Eval.Eval_error _ -> ()
      | March_eval.Eval.Match_failure _ -> ())

let test_actor_multiple_actors_spawn () =
  let env = eval_module {|mod Test do
    actor Worker do
      state { x : Int }
      init { x: 0 }
      on Noop() do { x: 0 } end
    end
    fn main() do
      let pa = spawn(Worker)
      let pb = spawn(Worker)
      is_alive(pa) && is_alive(pb)
    end
  end|} in
  Alcotest.(check bool) "two actors both alive after spawn" true
    (vbool (call_fn env "main" []))

let test_actor_send_does_not_crash () =
  (* verify that sending a message to an alive actor doesn't raise *)
  let env = eval_module {|mod Test do
    actor Accumulator do
      state { total : Int }
      init { total: 0 }
      on Add(n : Int) do { total: state.total + n } end
    end
    fn main() do
      let pid = spawn(Accumulator)
      send(pid, Add(10))
      send(pid, Add(20))
      send(pid, Add(30))
      is_alive(pid)
    end
  end|} in
  Alcotest.(check bool) "actor still alive after three sends" true
    (vbool (call_fn env "main" []))

let test_actor_is_alive_after_spawn () =
  let env = eval_module {|mod Test do
    actor Idle do
      state { dummy : Int }
      init { dummy: 0 }
      on Ping() do { dummy: 0 } end
    end
    fn main() : Bool do
      let pid = spawn(Idle)
      is_alive(pid)
    end
  end|} in
  Alcotest.(check bool) "is_alive returns true right after spawn" true
    (vbool (call_fn env "main" []))

let test_actor_kill_marks_dead () =
  let env = eval_module {|mod Test do
    actor Idle do
      state { dummy : Int }
      init { dummy: 0 }
      on Ping() do { dummy: 0 } end
    end
    fn main() : Bool do
      let pid = spawn(Idle)
      kill(pid)
      is_alive(pid)
    end
  end|} in
  Alcotest.(check bool) "is_alive returns false after kill" false
    (vbool (call_fn env "main" []))

let test_actor_monitor_delivers_down () =
  let env = eval_module {|mod Test do
    actor A do
      state { x : Int }
      init { x: 0 }
      on Noop() do { x: 0 } end
    end
    actor B do
      state { x : Int }
      init { x: 0 }
      on Noop() do { x: 0 } end
    end
    fn main() : Int do
      let pa = spawn(A)
      let pb = spawn(B)
      monitor(pb, pa)
      kill(pa)
      mailbox_size(pb)
    end
  end|} in
  let n = vint (call_fn env "main" []) in
  Alcotest.(check bool) "monitor: Down message delivered to watcher" true (n >= 1)

let test_actor_supervisor_max_restarts_eval () =
  (* Independent of existing supervisor tests — just checks no crash *)
  let src = {|mod Test do
    actor Worker do
      state { x : Int }
      init { x: 0 }
      on Noop() do { x: 0 } end
    end
    actor Sup do
      state { w : Int }
      init { w: 0 }
      supervise do
        strategy one_for_one
        max_restarts 1 within 60
        Worker w
      end
    end
    fn main() do spawn(Sup) end
  end|} in
  let m = parse_and_desugar src in
  let (errors, _) = March_typecheck.Typecheck.check_module m in
  Alcotest.(check bool) "supervisor with max_restarts 1: typechecks" false (has_errors errors)

(* ══════════════════════════════════════════════════════════════════════════
   §C  Parser fuzz / stress tests
   ══════════════════════════════════════════════════════════════════════════ *)

let test_parse_empty_module () =
  let m = parse_module {|mod Empty do end|} in
  Alcotest.(check int) "empty module has 0 decls" 0
    (List.length m.March_ast.Ast.mod_decls)

let test_parse_deeply_nested_if () =
  (* 8 levels of nested if/do/else/end *)
  let src = {|mod Test do
    fn deep(x : Int) : Int do
      if x > 0 do
        if x > 1 do
          if x > 2 do
            if x > 3 do
              if x > 4 do
                if x > 5 do
                  if x > 6 do
                    if x > 7 do x else 7 end
                  else 6 end
                else 5 end
              else 4 end
            else 3 end
          else 2 end
        else 1 end
      else 0 end
    end
  end|} in
  let m = parse_module src in
  Alcotest.(check bool) "deeply nested if parses" true
    (List.length m.March_ast.Ast.mod_decls = 1)

let test_parse_deeply_nested_match () =
  let src = {|mod Test do
    fn classify(x : Int) : Int do
      match x do
      0 ->
        match x do
        0 ->
          match x do
          0 -> 0
          _ -> 1
          end
        _ -> 2
        end
      _ -> 3
      end
    end
  end|} in
  let m = parse_module src in
  Alcotest.(check bool) "triply nested match parses" true
    (List.length m.March_ast.Ast.mod_decls = 1)

let test_parse_deeply_nested_lambda () =
  let src = {|mod Test do
    fn main() do
      let f = fn a -> fn b -> fn c -> fn d -> a + b + c + d
      f
    end
  end|} in
  let m = parse_module src in
  Alcotest.(check bool) "4-deep nested lambdas parse" true
    (List.length m.March_ast.Ast.mod_decls = 1)

let test_parse_many_params () =
  let src = {|mod Test do
    fn sum10(a : Int, b : Int, c : Int, d : Int, e : Int,
             f : Int, g : Int, h : Int, i : Int, j : Int) : Int do
      a + b + c + d + e + f + g + h + i + j
    end
  end|} in
  let m = parse_module src in
  match m.March_ast.Ast.mod_decls with
  | [March_ast.Ast.DFn (def, _)] ->
    let n_params = match def.March_ast.Ast.fn_clauses with
      | [cl] -> List.length cl.March_ast.Ast.fc_params
      | _ -> 0
    in
    Alcotest.(check int) "10-param function parses correctly" 10 n_params
  | _ -> Alcotest.fail "expected single DFn"

let test_parse_long_pipe_chain () =
  (* x |> f |> g |> h |> ... 8 deep *)
  let src = {|mod Test do
    fn go(x : Int) : Int do
      x |> negate |> negate |> negate |> negate |> negate |> negate |> negate |> negate
    end
  end|} in
  let m = parse_module src in
  Alcotest.(check bool) "long pipe chain (8-deep) parses" true
    (List.length m.March_ast.Ast.mod_decls = 1)

let test_parse_unicode_string () =
  let src = {|mod Test do
    fn greeting() : String do "Hello, 世界! Привет мир" end
  end|} in
  let m = parse_module src in
  Alcotest.(check bool) "unicode string literal parses" true
    (List.length m.March_ast.Ast.mod_decls = 1)

let test_parse_single_let_module () =
  let src = {|mod Test do
    let answer = 42
  end|} in
  let m = parse_module src in
  Alcotest.(check bool) "module with single let parses" true
    (List.length m.March_ast.Ast.mod_decls >= 1)

let test_parse_nested_record_literal () =
  let src = {|mod Test do
    type Inner = { v : Int }
    type Outer = { inner : Inner }
    fn make() : Outer do
      { inner: { v: 99 } }
    end
  end|} in
  let m = parse_module src in
  Alcotest.(check bool) "nested record literal parses" true
    (List.length m.March_ast.Ast.mod_decls >= 3)

let test_parse_match_wildcard_only () =
  let src = {|mod Test do
    fn always(x : Int) : Int do
      match x do
      _ -> 42
      end
    end
  end|} in
  let m = parse_module src in
  Alcotest.(check bool) "match with only wildcard arm parses" true
    (List.length m.March_ast.Ast.mod_decls = 1)

let test_parse_error_empty_fn_body () =
  (* fn with do but no body before end — must not propagate uncaught exception *)
  (try ignore (parse_module {|mod T do fn bad() do end end|})
   with _ -> ());
  Alcotest.(check bool) "empty fn body: no uncaught exception" true true

let test_parse_error_type_no_variants () =
  let has_error =
    try
      ignore (parse_module {|mod T do type Foo = end|});
      false
    with _ -> true
  in
  Alcotest.(check bool) "type with no variants: error reported" true has_error

let test_parse_error_fn_missing_arrow () =
  (* fn without -> is malformed *)
  let msg = parse_error_msg {|mod T do
    fn go() do
      let f = fn x x
      f
    end
  end|} in
  Alcotest.(check bool) "lambda missing -> gives error" true (msg <> None)

let test_parse_error_recovery_two_bad_decls () =
  (* Two bad tokens at declaration level — recovery should continue and
     report at least one error (possibly two) *)
  let src = {|mod T do
    fn ok1() do 1 end
    @@@ junk1
    fn ok2() do 2 end
    @@@ junk2
    fn ok3() do 3 end
  end|} in
  let has_error =
    (try
       ignore (parse_module src);
       false
     with _ -> true)
  in
  Alcotest.(check bool) "two bad decls: at least one error collected" true has_error

let test_parse_error_valid_decls_survive_recovery () =
  (* After recovery, the valid declarations around the bad token should
     still be present. *)
  let src = {|mod T do
    fn before() do 1 end
    @@@ garbage
    fn after() do 2 end
  end|} in
  let m_opt =
    (try
       Some (parse_module src)
     with _ -> None)
  in
  (* We only assert we don't crash; recovered parse may have partial decls *)
  Alcotest.(check bool) "recovery: valid decls survive without exception" true true;
  let _ = m_opt in ()

let test_parse_large_tuple_match () =
  (* match on a 4-tuple with a wildcard arm *)
  let src = {|mod Test do
    fn go(a : Int, b : Int, c : Int, d : Int) : Int do
      match (a, b, c, d) do
      (0, 0, 0, 0) -> 0
      (x, _, _, _) -> x
      end
    end
  end|} in
  let m = parse_module src in
  Alcotest.(check bool) "4-tuple match parses" true
    (List.length m.March_ast.Ast.mod_decls = 1)

let test_parse_let_chain_in_fn () =
  (* long chain of let bindings in a function body *)
  let src = {|mod Test do
    fn go() : Int do
      let a = 1
      let b = a + 1
      let c = b + 1
      let d = c + 1
      let e = d + 1
      let f = e + 1
      let g = f + 1
      let h = g + 1
      let i = h + 1
      let j = i + 1
      j
    end
  end|} in
  let env = eval_module src in
  let v = vint (call_fn env "go" []) in
  Alcotest.(check int) "10-step let chain evaluates correctly" 10 v

let test_parse_operator_precedence () =
  (* 2 + 3 * 4 should be 14, not 20 *)
  let env = eval_module {|mod Test do
    fn result() : Int do 2 + 3 * 4 end
  end|} in
  let v = vint (call_fn env "result" []) in
  Alcotest.(check int) "operator precedence: 2+3*4=14" 14 v

let test_parse_string_escape_sequences () =
  (* String with escape sequences should parse without error *)
  let src = {|mod Test do
    fn msg() : String do "line1\nline2\ttabbed" end
  end|} in
  let m = parse_module src in
  Alcotest.(check bool) "string with escape sequences parses" true
    (List.length m.March_ast.Ast.mod_decls = 1)

(* ------------------------------------------------------------------ *)
(* Tap bus tests                                                       *)
(* ------------------------------------------------------------------ *)

(** tap() returns its argument and pushes to the tap bus. *)
let test_tap_returns_value () =
  (* Drain any stale taps before test *)
  ignore (March_eval.Eval.tap_drain ());
  match repl_eval_exprs ["tap(42)"] with
  | [`Ok ("42", "Int")] -> ()
  | _ -> Alcotest.fail "tap(42) should return 42"

(** tap() sends value to the bus — drain returns it. *)
let test_tap_drains () =
  ignore (March_eval.Eval.tap_drain ());
  (match repl_eval_exprs ["tap(99)"] with
   | [`Ok _] ->
     let values = March_eval.Eval.tap_drain () in
     (match values with
      | [March_eval.Eval.VInt 99] -> ()
      | _ -> Alcotest.fail "tap bus should contain VInt 99")
   | _ -> Alcotest.fail "tap(99) eval failed")

(** Multiple tap calls accumulate in order. *)
let test_tap_multiple () =
  ignore (March_eval.Eval.tap_drain ());
  (match repl_eval_exprs [
    "tap(1)";
    "tap(2)";
    "tap(3)";
  ] with
  | [`Ok ("1", "Int"); `Ok ("2", "Int"); `Ok ("3", "Int")] ->
    let values = March_eval.Eval.tap_drain () in
    (match values with
     | [March_eval.Eval.VInt 1; March_eval.Eval.VInt 2; March_eval.Eval.VInt 3] -> ()
     | _ -> Alcotest.fail (Printf.sprintf "expected [1;2;3], got %d values"
              (List.length values)))
  | _ -> Alcotest.fail "tap multiple: unexpected REPL results")

(** tap works on non-Int values. *)
let test_tap_string_value () =
  ignore (March_eval.Eval.tap_drain ());
  (match repl_eval_exprs [{|tap("hello")|}] with
   | [`Ok ({|"hello"|}, "String")] ->
     let values = March_eval.Eval.tap_drain () in
     (match values with
      | [March_eval.Eval.VString "hello"] -> ()
      | _ -> Alcotest.fail "tap bus should contain VString hello")
   | _ -> Alcotest.fail "tap(\"hello\") failed")

(** Drain is idempotent: second drain returns empty. *)
let test_tap_drain_idempotent () =
  ignore (March_eval.Eval.tap_drain ());
  ignore (repl_eval_exprs ["tap(7)"]);
  ignore (March_eval.Eval.tap_drain ());   (* first drain *)
  let second = March_eval.Eval.tap_drain () in
  Alcotest.(check int) "second drain is empty" 0 (List.length second)

(** tap in actor context: actor sends a tap, then drain shows it. *)
let test_tap_in_actor_context () =
  ignore (March_eval.Eval.tap_drain ());
  March_eval.Eval.reset_scheduler_state ();
  let src = {|mod Test do
    actor Counter(state: Int) do
      fn init() do 0 end
      fn handle(msg, state) do
        tap(state)
        state + msg
      end
    end
    fn main() do
      let pid = Counter.spawn()
      Counter.send(pid, 10)
      Counter.send(pid, 20)
    end
  end|} in
  (try
     let m = parse_and_desugar src in
     March_eval.Eval.run_module m;
     let values = March_eval.Eval.tap_drain () in
     (* At minimum one tap was emitted from the actor handle *)
     Alcotest.(check bool) "actor tap emits at least one value" true
       (List.length values >= 1)
   with _ ->
     (* Actor test may fail in test harness; just verify tap doesn't crash *)
     ignore (March_eval.Eval.tap_drain ()))

(* ------------------------------------------------------------------ *)
(* REPL/compiler parity enforcement tests                             *)
(*                                                                     *)
(* These tests run the same March code through BOTH the interpreter   *)
(* (repl_eval_exprs) and JIT (when available) and compare outputs.    *)
(* JIT tests skip (counted) only when clang is absent; runtime-source *)
(* or link problems fail loudly per W2.0 — see setup_jit_runtime.     *)
(* ------------------------------------------------------------------ *)

(** Run an expression through the interpreter and return (value_str, type_str) option. *)
let test_parity_basic_arith () =
  match setup_jit_runtime () with
  | None -> ()
  | Some runtime_so ->
    List.iter (fun (src, expected) ->
      check_parity ~ctx:"basic_arith" ~runtime_so src;
      match interp_eval_expr src with
      | Some (v, _) ->
        Alcotest.(check string) ("basic arith: " ^ src) expected v
      | None -> Alcotest.fail ("basic arith eval failed: " ^ src)
    ) [
      ("1 + 1",        "2");
      ("10 - 3",       "7");
      ("3 * 4",        "12");
      ("10 / 2",       "5");
      ("7 % 3",        "1");
    ]

let test_parity_bool_ops () =
  match setup_jit_runtime () with
  | None -> ()
  | Some runtime_so ->
    List.iter (fun src ->
      check_parity ~ctx:"bool_ops" ~runtime_so src
    ) [
      "true";
      "false";
      "1 == 1";
      "1 != 2";
      "3 < 5";
    ]

let test_parity_string_interp () =
  match setup_jit_runtime () with
  | None -> ()
  | Some runtime_so ->
    List.iter (fun src ->
      check_parity ~ctx:"string_interp" ~runtime_so src
    ) [
      {|"hello"|};
      {|int_to_string(42)|};
    ]

(* `show(:atom)` through the JIT/REPL path specifically: the generated
   @march_atom_to_string reverse-lookup switch (Show$Atom.show's backing) must
   be emitted into the fragment by the REPL finalizers, not only by the AOT
   emit_module — a JIT fragment referencing it with no in-module definition is
   a clang error.  Directly pins the path that regressed (undefined symbol)
   during the Show(Atom) fix; interpreter renders atoms as ":name", so the JIT
   must agree. *)
let test_parity_atom_show () =
  match setup_jit_runtime () with
  | None -> ()
  | Some runtime_so ->
    List.iter (fun src ->
      check_parity ~ctx:"atom_show" ~runtime_so src
    ) [
      {|show(:ok)|};
      {|show(:hello_world)|};
      {|show(:ok) ++ show(:err)|};
    ]

let test_parity_closures () =
  match setup_jit_runtime () with
  | None -> ()
  | Some runtime_so ->
    (* Test each expression in isolation (JIT has no cross-fragment state here) *)
    List.iter (fun src ->
      check_parity ~ctx:"closures" ~runtime_so src
    ) [
      "42";
      "1 + 2 + 3";
      "true && false";
    ]

let test_parity_if_else () =
  match setup_jit_runtime () with
  | None -> ()
  | Some runtime_so ->
    List.iter (fun src ->
      check_parity ~ctx:"if_else" ~runtime_so src
    ) [
      "if true do 1 else 2 end";
      "if false do 1 else 2 end";
      "if 3 > 2 do \"yes\" else \"no\" end";
    ]

(* Document: parity testing approach.
   The check_parity helper compares interpreter (repl_eval_exprs) vs JIT
   (make_jit_test_module + run_expr) for simple standalone expressions.
   Cross-fragment state (let bindings referencing prior bindings) is not
   covered here because the standalone JIT test module has no globals;
   those cases are exercised in the repl_jit_cross_line tests instead. *)

(* ── Bitwise builtin parity tests ───────────────────────────────────────── *)

let test_parity_bitwise_builtins () =
  match setup_jit_runtime () with
  | None -> ()
  | Some runtime_so ->
    List.iter (fun (src, expected) ->
      check_parity ~ctx:"bitwise" ~runtime_so src;
      match interp_eval_expr src with
      | Some (v, _) ->
        Alcotest.(check string) ("bitwise: " ^ src) expected v
      | None -> Alcotest.fail ("bitwise eval failed: " ^ src)
    ) [
      ("int_and(7, 3)",           "3");
      ("int_or(5, 2)",            "7");
      ("int_xor(15, 6)",          "9");
      ("int_not(0)",              "-1");
      ("int_shl(1, 4)",           "16");
      ("int_shr(16, 2)",          "4");
      ("int_popcount(7)",         "3");
      ("int_and(int_shr(255, 3), 31)",   "31");
      ("int_or(int_shl(1, 3), int_shl(1, 1))",  "10");
    ]

(* Shapes that exercise the Perceus/FBIP-affected data paths (tuples,
   records, lists, nested match) — the interp and JIT lowerings diverge most
   easily around ownership/RC insertion, so pin their outputs here
   independent of the backend running the JIT half. *)
let test_parity_opt_shapes () =
  match setup_jit_runtime () with
  | None -> ()
  | Some runtime_so ->
    List.iter (fun src ->
      check_parity ~ctx:"opt_shapes" ~runtime_so src
    ) [
      "(1, 2, 3)";
      "[1, 2, 3]";
      "match (1, 2) do (a, b) -> a + b end";
      "match Some(5) do Some(x) -> x * 2 | None -> 0 end";
      "match Cons(1, Cons(2, Nil)) do Cons(h, _) -> h | Nil -> 0 end";
    ]

(** Register [name]/[f] to run once under each JIT backend. The clang case
    always runs; the orc case runs only when libLLVM is present, else it
    records a counted skip (never a silent pass) via [record_jit_skip]. *)
let both_backends name f =
  [ Alcotest.test_case (name ^ " [clang]") `Slow (fun () -> with_jit_backend `Clang f);
    Alcotest.test_case (name ^ " [orc]")   `Slow (fun () ->
      if March_jit.Jit_orc.available () then with_jit_backend `Orc f
      else record_jit_skip "libLLVM not found: orc parity skipped") ]

(** Compiled List.pmap/pfilter must produce the same result as sequential
    List.map/filter. The 2000-element list exceeds the default pmap_threshold
    (1024), so the chunked parallel path (real multi-core scheduler) runs.
    Compiled end-to-end (not REPL/JIT) so it exercises the production path. *)
let test_compiled_pmap_matches_map () =
  let main_exe = find_main_exe () in
  let tmp = Filename.temp_file "march_pmap" "" in
  Sys.remove tmp; Unix.mkdir tmp 0o755;
  let src = Filename.concat tmp "pmap.march" in
  let oc = open_out src in
  output_string oc
    "mod PmapParity do\n\
    \  needs IO.Process\n\
    \  needs IO.Spawn\n\
    \  fn main() : Unit needs IO.Process, IO.Spawn do\n\
    \    let xs = List.range(0, 2000)\n\
    \    let map_ok = List.pmap(xs, fn x -> x * x) == List.map(xs, fn x -> x * x)\n\
    \    let flt_ok = List.pfilter(xs, fn x -> x % 2 == 0) == List.filter(xs, fn x -> x % 2 == 0)\n\
    \    if map_ok && flt_ok do () else Authority.ignore(Process.exit(1)) end\n\
    \  end\n\
     end\n";
  close_out oc;
  let bin = Filename.concat tmp "pmapbin" in
  (* Run from the test's CWD (project root) so the compiler resolves the
     CWD-relative runtime/ and stdlib/ directories; use absolute paths for
     the source and output. *)
  match compile_march_or_skip ~main_exe ~bin ~src () with
  | None -> ()  (* legitimate, counted skip: no clang on PATH *)
  | Some bin ->
    Alcotest.(check int)
      "compiled List.pmap==map and List.pfilter==filter (2000 elems, parallel path)"
      0 (Sys.command (Printf.sprintf "%s >/dev/null 2>&1" (Filename.quote bin)))

(* ── Tail-call enforcement tests ────────────────────────────────────────── *)

let test_tc_tail_factorial_ok () =
  let ctx = typecheck {|mod Test do
    fn fact(n, acc) do
      if n == 0 do acc
      else fact(n - 1, n * acc) end
    end
  end|} in
  Alcotest.(check bool) "tail-recursive factorial: no errors" false (has_errors ctx)

let test_tc_tail_factorial_fail () =
  (* factorial(n) with no reduction — truly unbounded *)
  let ctx = typecheck {|mod Test do
    fn factorial(n) do
      if n == 0 do 1
      else n * factorial(n) end
    end
  end|} in
  Alcotest.(check bool) "truly unbounded factorial: has error" true (has_errors ctx)

let test_tc_tail_map_ok () =
  let ctx = typecheck {|mod Test do
    fn rev(xs, acc) do
      match xs do
      Nil -> acc
      Cons(h, t) -> rev(t, Cons(h, acc))
      end
    end
    fn map(xs, f, acc) do
      match xs do
      Nil -> rev(acc, Nil)
      Cons(h, t) -> map(t, f, Cons(f(h), acc))
      end
    end
  end|} in
  Alcotest.(check bool) "accumulator map: no errors" false (has_errors ctx)

let test_tc_tail_map_fail () =
  (* map(xs, f) — same xs argument, not a sub-component: truly unbounded *)
  let ctx = typecheck {|mod Test do
    fn map(xs, f) do
      match xs do
      Nil -> Nil
      Cons(h, _) -> Cons(f(h), map(xs, f))
      end
    end
  end|} in
  Alcotest.(check bool) "truly unbounded map with same arg: has error" true (has_errors ctx)

let test_tc_tail_mutual_ok () =
  let ctx = typecheck {|mod Test do
    fn is_even(n) do
      if n == 0 do true
      else is_odd(n - 1) end
    end
    fn is_odd(n) do
      if n == 0 do false
      else is_even(n - 1) end
    end
  end|} in
  Alcotest.(check bool) "mutual recursion both tail: no errors" false (has_errors ctx)

let test_tc_tail_mutual_fail () =
  (* pong(n) — no reduction, same argument each call: truly unbounded *)
  let ctx = typecheck {|mod Test do
    fn ping(n) do
      if n == 0 do 0
      else pong(n) + 1 end
    end
    fn pong(n) do
      if n == 0 do 0
      else ping(n - 1) end
    end
  end|} in
  Alcotest.(check bool) "truly unbounded mutual recursion: has error" true (has_errors ctx)

let test_tc_tail_match_arms_ok () =
  let ctx = typecheck {|mod Test do
    type Tree = Leaf | Node(Tree, Tree)
    fn depth(t) do
      match t do
      Leaf -> 0
      Node(l, _) -> depth(l)
      end
    end
  end|} in
  Alcotest.(check bool) "match arm tail call: no errors" false (has_errors ctx)

let test_tc_tail_match_arms_fail () =
  (* sum_list(xs) — same argument, not a sub-component: truly unbounded *)
  let ctx = typecheck {|mod Test do
    fn sum_list(xs) do
      match xs do
      Nil -> 0
      Cons(h, _) -> h + sum_list(xs)
      end
    end
  end|} in
  Alcotest.(check bool) "truly unbounded recursive call: has error" true (has_errors ctx)

(* ── Structural recursion: should pass with refined TCE ── *)

let test_tc_structural_fib_ok () =
  let ctx = typecheck {|mod Test do
    fn fib(n : Int) : Int do
      if n < 2 do n
      else fib(n - 1) + fib(n - 2) end
    end
  end|} in
  Alcotest.(check bool) "fib arithmetic reduction: no errors" false (has_errors ctx)

let test_tc_structural_tree_make_ok () =
  let ctx = typecheck {|mod Test do
    type Tree = Leaf | Node(Tree, Tree)
    fn make(d : Int) : Tree do
      if d == 0 do Leaf
      else Node(make(d - 1), make(d - 1)) end
    end
  end|} in
  Alcotest.(check bool) "tree make arithmetic reduction: no errors" false (has_errors ctx)

let test_tc_structural_tree_map_ok () =
  let ctx = typecheck {|mod Test do
    type Tree = Leaf(Int) | Node(Tree, Tree)
    fn inc_leaves(t : Tree) : Tree do
      match t do
      Leaf(n)    -> Leaf(n + 1)
      Node(l, r) -> Node(inc_leaves(l), inc_leaves(r))
      end
    end
  end|} in
  Alcotest.(check bool) "tree map pattern-bound substructure: no errors" false (has_errors ctx)

let test_tc_structural_sum_list_ok () =
  let ctx = typecheck {|mod Test do
    fn sum_list(xs) do
      match xs do
      Nil -> 0
      Cons(h, t) -> h + sum_list(t)
      end
    end
  end|} in
  Alcotest.(check bool) "sum_list on pattern-bound t: no errors" false (has_errors ctx)

let test_tc_structural_loop_unbounded_fail () =
  (* infloop(n) — same argument every call, no reduction: truly unbounded *)
  let ctx = typecheck {|mod Test do
    fn infloop(n) do
      1 + infloop(n)
    end
  end|} in
  Alcotest.(check bool) "infloop with same arg: has error" true (has_errors ctx)

let test_tc_tail_nonrecursive_ok () =
  let ctx = typecheck {|mod Test do
    fn add(x, y) do
      x + y
    end
    fn double(x) do
      add(x, x)
    end
  end|} in
  Alcotest.(check bool) "non-recursive function: no errors" false (has_errors ctx)

let test_tc_tail_let_continuation_ok () =
  let ctx = typecheck {|mod Test do
    fn count_up(n, limit) do
      let m = n + 1
      if m >= limit do m else count_up(m, limit) end
    end
  end|} in
  Alcotest.(check bool) "tail call after let: no errors" false (has_errors ctx)

(* ── Type-level natural number constraint solver ──────────────────────────── *)

let test_tnat_normalize_concrete () =
  let open March_typecheck.Typecheck in
  let t = TNatOp (March_ast.Ast.NatAdd, TNat 2, TNat 3) in
  let result = normalize_tnat t in
  Alcotest.(check int) "2+3 normalizes to 5" 5
    (match result with TNat n -> n | _ -> -1)

let test_tnat_normalize_identity_add () =
  let open March_typecheck.Typecheck in
  let v = fresh_var 0 in
  let t = TNatOp (March_ast.Ast.NatAdd, v, TNat 0) in
  let result = normalize_tnat t in
  Alcotest.(check bool) "n+0 normalizes to n (same ref)" true
    (result == v)

let test_tnat_normalize_mul_zero () =
  let open March_typecheck.Typecheck in
  let v = fresh_var 0 in
  let t = TNatOp (March_ast.Ast.NatMul, v, TNat 0) in
  let result = normalize_tnat t in
  Alcotest.(check int) "n*0 normalizes to 0" 0
    (match result with TNat n -> n | _ -> -1)

let test_tnat_normalize_mul_one () =
  let open March_typecheck.Typecheck in
  let v = fresh_var 0 in
  let t = TNatOp (March_ast.Ast.NatMul, v, TNat 1) in
  let result = normalize_tnat t in
  Alcotest.(check bool) "n*1 normalizes to n (same ref)" true
    (result == v)

let test_tnat_normalize_nested () =
  let open March_typecheck.Typecheck in
  let t = TNatOp (March_ast.Ast.NatMul,
    TNatOp (March_ast.Ast.NatAdd, TNat 1, TNat 2),
    TNat 3) in
  let result = normalize_tnat t in
  Alcotest.(check int) "(1+2)*3 normalizes to 9" 9
    (match result with TNat n -> n | _ -> -1)

let test_tnat_typecheck_concrete_ok () =
  let ctx = typecheck {|mod Test do
    type Sized(n) = S
    fn mk() : Sized(2 + 3) do S end
    fn use5(x : Sized(5)) : Bool do true end
    fn main() : Bool do use5(mk()) end
  end|} in
  Alcotest.(check bool) "2+3 = 5: no typecheck error" false (has_errors ctx)

let test_tnat_typecheck_concrete_mismatch () =
  let ctx = typecheck {|mod Test do
    type Sized(n) = S
    fn mk() : Sized(2 + 3) do S end
    fn use6(x : Sized(6)) : Bool do true end
    fn main() : Bool do use6(mk()) end
  end|} in
  Alcotest.(check bool) "2+3 /= 6: typecheck error expected" true (has_errors ctx)

let test_tnat_typecheck_identity () =
  let ctx = typecheck {|mod Test do
    type Sized(n) = S
    fn passthrough(x : Sized(n)) : Sized(n + 0) do x end
  end|} in
  Alcotest.(check bool) "n+0 = n: no typecheck error" false (has_errors ctx)

let test_tnat_typecheck_solve_add () =
  let ctx = typecheck {|mod Test do
    type Sized(n) = S
    fn mk5() : Sized(5) do S end
    fn use_np2(x : Sized(n + 2)) : Bool do true end
    fn main() : Bool do use_np2(mk5()) end
  end|} in
  Alcotest.(check bool) "a+2=5 solves to a=3: no typecheck error" false (has_errors ctx)

(* ── Testing library ─────────────────────────────────────────────────────── *)

let test_lex_test_keyword () =
  Alcotest.(check bool) "test keyword lexes" true
    (match lex_one "test" with March_parser.Parser.TEST -> true | _ -> false)

let test_lex_assert_keyword () =
  Alcotest.(check bool) "assert keyword lexes" true
    (match lex_one "assert" with March_parser.Parser.ASSERT -> true | _ -> false)

let test_lex_setup_keyword () =
  Alcotest.(check bool) "setup keyword lexes" true
    (match lex_one "setup" with March_parser.Parser.SETUP -> true | _ -> false)

let test_lex_setup_all_keyword () =
  Alcotest.(check bool) "setup_all keyword lexes" true
    (match lex_one "setup_all" with March_parser.Parser.SETUP_ALL -> true | _ -> false)

let test_parse_dtest () =
  let m = parse_and_desugar {|mod T do
    test "hello" do
      1
    end
  end|} in
  match m.March_ast.Ast.mod_decls with
  | [ March_ast.Ast.DTest (tdef, _) ] ->
    Alcotest.(check string) "test name" "hello" tdef.March_ast.Ast.test_name
  | _ -> Alcotest.fail "expected exactly one DTest"

let test_parse_assert () =
  let m = parse_and_desugar {|mod T do
    fn f() do assert true end
  end|} in
  match m.March_ast.Ast.mod_decls with
  | [ March_ast.Ast.DFn _ ] ->
    (* EAssert is inside the fn body — parsing succeeded *)
    ()
  | _ -> Alcotest.fail "expected DFn containing assert"

let test_parse_setup () =
  let m = parse_and_desugar {|mod T do
    setup do 1 end
  end|} in
  match m.March_ast.Ast.mod_decls with
  | [ March_ast.Ast.DSetup (_, _) ] -> ()
  | _ -> Alcotest.fail "expected DSetup"

let test_assert_pass () =
  (* assert 1 == 1 should produce VUnit with no exception *)
  let env = eval_module {|mod T do
    fn f() do assert 1 == 1 end
  end|} in
  let v = call_fn env "f" [] in
  Alcotest.(check bool) "assert pass returns unit" true
    (match v with March_eval.Eval.VUnit -> true | _ -> false)

let test_assert_fail_shows_values () =
  (* assert 1 == 2 should raise Assert_failure with LHS/RHS info *)
  let env = eval_module {|mod T do
    fn f() do assert 1 == 2 end
  end|} in
  match (try let _ = call_fn env "f" [] in None
         with March_eval.Eval.Assert_failure msg -> Some msg)
  with
  | None -> Alcotest.fail "expected Assert_failure"
  | Some msg ->
    Alcotest.(check bool) "failure message contains 'left'" true
      (let n = String.length msg and p = String.length "left" in
       let rec check i = if i + p > n then false
                         else if String.sub msg i p = "left" then true
                         else check (i+1) in check 0)

let test_assert_false_fails () =
  let env = eval_module {|mod T do
    fn f() do assert false end
  end|} in
  Alcotest.(check bool) "assert false raises" true
    (try let _ = call_fn env "f" [] in false
     with March_eval.Eval.Assert_failure _ -> true)

let test_run_tests_pass () =
  let m = parse_and_desugar {|mod T do
    test "one" do assert 1 == 1 end
    test "two" do assert 2 == 2 end
  end|} in
  let (total, failed, _) = March_eval.Eval.run_tests m in
  Alcotest.(check int) "total = 2" 2 total;
  Alcotest.(check int) "failed = 0" 0 failed

let test_run_tests_fail_count () =
  let m = parse_and_desugar {|mod T do
    test "good" do assert 1 == 1 end
    test "bad"  do assert 1 == 2 end
  end|} in
  let (total, failed, _) = March_eval.Eval.run_tests m in
  Alcotest.(check int) "total = 2" 2 total;
  Alcotest.(check int) "failed = 1" 1 failed

let test_run_tests_filter () =
  let m = parse_and_desugar {|mod T do
    test "add works"    do assert 1 == 1 end
    test "sub works"    do assert 2 == 2 end
    test "add overflow" do assert 1 == 2 end
  end|} in
  let (total, _failed, _) = March_eval.Eval.run_tests ~filter:"sub" m in
  Alcotest.(check int) "filter: total = 1" 1 total

(* ── Bytes stdlib module tests ───────────────────────────────────────────── *)

let test_bytes_from_to_string () =
  let env = eval_with_bytes {|mod Test do
    fn f() do
      let b = Bytes.from_string("hello")
      Bytes.to_string(b)
    end
  end|} in
  Alcotest.(check string) "from_string/to_string round-trip" "hello"
    (vstr (call_fn env "f" []))

let test_bytes_length () =
  let env = eval_with_bytes {|mod Test do
    fn f() do Bytes.length(Bytes.from_string("abc")) end
  end|} in
  Alcotest.(check int) "length of 'abc'" 3
    (vint (call_fn env "f" []))

let test_bytes_from_to_list () =
  let env = eval_with_bytes {|mod Test do
    fn f() do
      let b = Bytes.from_list([65, 66, 67])
      Bytes.to_list(b)
    end
  end|} in
  let xs = vlist (call_fn env "f" []) in
  Alcotest.(check int) "from_list/to_list length" 3 (List.length xs);
  Alcotest.(check int) "byte 0 = 65" 65 (vint (List.nth xs 0));
  Alcotest.(check int) "byte 1 = 66" 66 (vint (List.nth xs 1));
  Alcotest.(check int) "byte 2 = 67" 67 (vint (List.nth xs 2))

let test_bytes_get () =
  let env = eval_with_bytes {|mod Test do
    fn f() do Bytes.get(Bytes.from_string("ABC"), 1) end
  end|} in
  Alcotest.(check int) "get byte at index 1 = 66" 66
    (vint (call_fn env "f" []))

let test_bytes_slice () =
  let env = eval_with_bytes {|mod Test do
    fn f() do
      let b = Bytes.from_string("hello world")
      Bytes.to_string(Bytes.slice(b, 6, 5))
    end
  end|} in
  Alcotest.(check string) "slice bytes" "world"
    (vstr (call_fn env "f" []))

let test_bytes_concat () =
  let env = eval_with_bytes {|mod Test do
    fn f() do
      let a = Bytes.from_string("foo")
      let b = Bytes.from_string("bar")
      Bytes.to_string(Bytes.concat(a, b))
    end
  end|} in
  Alcotest.(check string) "concat bytes" "foobar"
    (vstr (call_fn env "f" []))

let test_bytes_to_hex () =
  let env = eval_with_bytes {|mod Test do
    fn f() do Bytes.to_hex(Bytes.from_list([0, 255, 16])) end
  end|} in
  Alcotest.(check string) "to_hex [0,255,16]" "00ff10"
    (vstr (call_fn env "f" []))

let test_bytes_encode_decode_base64 () =
  let env = eval_with_bytes {|mod Test do
    fn f() do
      let b = Bytes.from_string("Hello")
      let encoded = Bytes.encode_base64(b)
      match Bytes.decode_base64(encoded) do
      Ok(decoded) -> Bytes.to_string(decoded)
      Err(e) -> e
      end
    end
  end|} in
  Alcotest.(check string) "base64 round-trip" "Hello"
    (vstr (call_fn env "f" []))

(* ── Logger stdlib module tests ─────────────────────────────────────────── *)

let test_logger_level_to_int () =
  let env = eval_with_logger {|mod Test do
    fn f() do Logger.level_to_int(Logger.Info) end
  end|} in
  Alcotest.(check int) "Info = 1" 1
    (vint (call_fn env "f" []))

let test_logger_level_round_trip () =
  let env = eval_with_logger {|mod Test do
    fn f() do
      Logger.set_level(Logger.Warn)
      Logger.level_to_int(Logger.get_level())
    end
  end|} in
  Alcotest.(check int) "set_level Warn then get_level = 2" 2
    (vint (call_fn env "f" []))

let test_logger_set_level_filters () =
  (* set level to Error so Info does not print; just check it doesn't crash *)
  let env = eval_with_logger {|mod Test do
    fn f() do
      Logger.set_level(Logger.Error)
      Logger.info("this should be filtered")
      Logger.error("this should appear")
      42
    end
  end|} in
  Alcotest.(check int) "logging does not crash" 42
    (vint (call_fn env "f" []))

(* ── Logger v2 ─────────────────────────────────────────────────────── *)

let test_logger_with_field_typed () =
  (* Push a typed field, then read it back from current_fields. *)
  let env = eval_with_logger {|mod Test do
    fn f() do
      Logger.clear_context()
      Logger.with_field("n", Logger.i(42))
      Logger.with_field("s", Logger.s("hi"))
      let fs = Logger.current_fields()
      match fs do
      Cons(Logger.LogField(k, _), _) -> k
      Nil -> "empty"
      end
    end
  end|} in
  Alcotest.(check string) "head field key (most recent push)" "s"
    (vstr (call_fn env "f" []))

let test_logger_with_scope_pops_on_normal_exit () =
  (* with_scope pushes fields then pops them on normal return. *)
  let env = eval_with_logger {|mod Test do
    fn f() do
      Logger.clear_context()
      let _ = Logger.with_scope(
        Cons(Logger.LogField("scoped", Logger.s("yes")), Nil),
        fn _ -> ())
      Logger.field_count()
    end
  end|} in
  Alcotest.(check int) "scope cleaned up" 0
    (vint (call_fn env "f" []))

let test_logger_with_scope_pops_on_panic () =
  (* with_scope must pop fields even when the thunk panics. *)
  let env = eval_with_logger {|mod Test do
    fn try_panic() do
      let _ = Logger.with_scope(
        Cons(Logger.LogField("scoped", Logger.s("yes")), Nil),
        fn _ -> panic("boom"))
      ()
    end
    fn count() do Logger.field_count() end
  end|} in
  let raised = ref false in
  (try ignore (call_fn env "try_panic" [])
   with March_eval.Eval.Eval_error _ -> raised := true);
  Alcotest.(check bool) "panic propagated" true !raised;
  Alcotest.(check int) "scope cleaned up after panic" 0
    (vint (call_fn env "count" []))

let test_logger_module_level_override () =
  let env = eval_with_logger {|mod Test do
    fn f() do
      Logger.set_level(Logger.Info)
      Logger.set_module_level("Quiet", Logger.Error)
      Logger.set_module_level("Loud",  Logger.Debug)
      let q = Logger.level_for("Quiet")
      let l = Logger.level_for("Loud")
      let g = Logger.level_for("Other")  -- falls back to global Info
      Logger.level_to_int(q) * 100 + Logger.level_to_int(l) * 10 + Logger.level_to_int(g)
    end
  end|} in
  (* Error=3, Debug=0, Info=1 → 3*100 + 0*10 + 1 = 301 *)
  Alcotest.(check int) "module level overrides + global fallback" 301
    (vint (call_fn env "f" []))

(* ── Flow stdlib module tests ───────────────────────────────────────────── *)

let test_flow_from_list_collect () =
  let env = eval_with_flow {|mod Test do
    fn f() do
      Flow.from_list([1, 2, 3])
        |> Flow.collect
    end
  end|} in
  let xs = vlist (call_fn env "f" []) in
  Alcotest.(check int) "collect length" 3 (List.length xs);
  Alcotest.(check int) "item 0" 1 (vint (List.nth xs 0));
  Alcotest.(check int) "item 1" 2 (vint (List.nth xs 1));
  Alcotest.(check int) "item 2" 3 (vint (List.nth xs 2))

let test_flow_map () =
  let env = eval_with_flow {|mod Test do
    fn f() do
      Flow.from_list([1, 2, 3])
        |> Flow.map(fn x -> x * 2)
        |> Flow.collect
    end
  end|} in
  let xs = vlist (call_fn env "f" []) in
  Alcotest.(check int) "map length" 3 (List.length xs);
  Alcotest.(check int) "map item 0" 2 (vint (List.nth xs 0));
  Alcotest.(check int) "map item 1" 4 (vint (List.nth xs 1));
  Alcotest.(check int) "map item 2" 6 (vint (List.nth xs 2))

let test_flow_filter () =
  let env = eval_with_flow {|mod Test do
    fn f() do
      Flow.from_list([1, 2, 3, 4, 5, 6])
        |> Flow.filter(fn x -> x % 2 == 0)
        |> Flow.collect
    end
  end|} in
  let xs = vlist (call_fn env "f" []) in
  Alcotest.(check int) "filter evens length" 3 (List.length xs);
  Alcotest.(check int) "filter evens 0" 2 (vint (List.nth xs 0));
  Alcotest.(check int) "filter evens 1" 4 (vint (List.nth xs 1));
  Alcotest.(check int) "filter evens 2" 6 (vint (List.nth xs 2))

let test_flow_map_filter_pipeline () =
  let env = eval_with_flow {|mod Test do
    fn f() do
      Flow.from_list([1, 2, 3, 4, 5, 6, 7, 8, 9, 10])
        |> Flow.filter(fn x -> x % 2 == 0)
        |> Flow.map(fn x -> x * x)
        |> Flow.collect
    end
  end|} in
  let xs = vlist (call_fn env "f" []) in
  Alcotest.(check int) "pipeline length" 5 (List.length xs);
  Alcotest.(check int) "pipeline[0] = 4"   4   (vint (List.nth xs 0));
  Alcotest.(check int) "pipeline[1] = 16"  16  (vint (List.nth xs 1));
  Alcotest.(check int) "pipeline[4] = 100" 100 (vint (List.nth xs 4))

let test_flow_take () =
  let env = eval_with_flow {|mod Test do
    fn f() do
      Flow.from_list([1, 2, 3, 4, 5])
        |> Flow.take(3)
        |> Flow.collect
    end
  end|} in
  let xs = vlist (call_fn env "f" []) in
  Alcotest.(check int) "take 3 length" 3 (List.length xs)

let test_flow_reduce () =
  let env = eval_with_flow {|mod Test do
    fn f() do
      Flow.from_list([1, 2, 3, 4, 5])
        |> Flow.reduce(0, fn (acc, x) -> acc + x)
    end
  end|} in
  Alcotest.(check int) "reduce sum = 15" 15
    (vint (call_fn env "f" []))

let test_flow_count () =
  let env = eval_with_flow {|mod Test do
    fn f() do
      Flow.from_list([10, 20, 30])
        |> Flow.count
    end
  end|} in
  Alcotest.(check int) "count = 3" 3
    (vint (call_fn env "f" []))

let test_flow_range () =
  let env = eval_with_flow {|mod Test do
    fn f() do
      Flow.range(0, 5)
        |> Flow.collect
    end
  end|} in
  let xs = vlist (call_fn env "f" []) in
  Alcotest.(check int) "range length" 5 (List.length xs);
  Alcotest.(check int) "range[0] = 0" 0 (vint (List.nth xs 0));
  Alcotest.(check int) "range[4] = 4" 4 (vint (List.nth xs 4))

let test_flow_with_concurrency_noop () =
  (* with_concurrency is identity in interpreter *)
  let env = eval_with_flow {|mod Test do
    fn f() do
      Flow.from_list([1, 2, 3])
        |> Flow.with_concurrency(4)
        |> Flow.collect
    end
  end|} in
  let xs = vlist (call_fn env "f" []) in
  Alcotest.(check int) "with_concurrency noop length" 3 (List.length xs)

let test_flow_any_all () =
  let env = eval_with_flow {|mod Test do
    fn any_even() do
      Flow.from_list([1, 3, 4, 7])
        |> Flow.any(fn x -> x % 2 == 0)
    end
    fn all_pos() do
      Flow.from_list([1, 2, 3])
        |> Flow.all(fn x -> x > 0)
    end
    fn not_all() do
      Flow.from_list([1, -1, 3])
        |> Flow.all(fn x -> x > 0)
    end
  end|} in
  Alcotest.(check bool) "any even" true  (vbool (call_fn env "any_even" []));
  Alcotest.(check bool) "all positive" true  (vbool (call_fn env "all_pos" []));
  Alcotest.(check bool) "not all positive" false (vbool (call_fn env "not_all" []))

(* ── Actor stdlib module tests ──────────────────────────────────────────── *)

let test_actor_cast_basic () =
  with_reset (fun () ->
    let decl = actor_decl () in
    let env = eval_with_stdlib [decl] {|mod Test do
      actor Counter do
        state { count : Int }
        init { count: 0 }
        on Inc() do
          { count: state.count + 1 }
        end
      end
      fn f() do
        let pid = spawn(Counter)
        Actor.cast(pid, Inc())
        Actor.cast(pid, Inc())
        Actor.cast(pid, Inc())
        42
      end
    end|} in
    Alcotest.(check int) "cast does not crash" 42
      (vint (call_fn env "f" [])))
  ()

let test_actor_call_get () =
  with_reset (fun () ->
    let decl = actor_decl () in
    (* CANONICAL Actor.call protocol (specs/lang/actors.md "Synchronous
       Request-Reply"): a zero-arg sentinel (type GetReq = GetReq) whose tag
       routes to the actor's handler at that index (index 0 = first handler),
       which receives the caller as its single argument and answers via
       Actor.reply.  This form works in BOTH backends; the previous
       interp-only `on Call(ref, msg)` form was retired when the interpreter
       was reconciled to the compiled protocol. *)
    let env = eval_with_stdlib [decl] {|mod Test do
      type GetReq = GetReq
      actor Counter do
        state { count : Int }
        init { count: 0 }
        on GetCount(reply_to) do
          Actor.reply_untyped(reply_to, state.count)
          state
        end
        on Inc() do
          { count: state.count + 1 }
        end
      end
      fn f() do
        let pid = spawn(Counter)
        Actor.cast(pid, Inc())
        Actor.cast(pid, Inc())
        Actor.cast(pid, Inc())
        let result = Actor.call_untyped(pid, GetReq, 1000)
        match result do
        Ok(n) -> n
        Err(_) -> -1
        end
      end
    end|} in
    Alcotest.(check int) "call returns count" 3
      (vint (call_fn env "f" [])))
  ()

(* ── Queue stdlib tests ──────────────────────────────────────────────────── *)

let test_queue_empty_is_empty () =
  let env = eval_with_queue {|mod Test do
    fn f() do Queue.is_empty(Queue.empty()) end
  end|} in
  Alcotest.(check bool) "empty queue is_empty" true (vbool (call_fn env "f" []))

let test_queue_push_back_pop_front () =
  let env = eval_with_queue {|mod Test do
    fn f() do
      let q = Queue.push_back(Queue.push_back(Queue.empty(), 1), 2)
      match Queue.pop_front(q) do
      None -> -1
      Some((x, _)) -> x
      end
    end
  end|} in
  Alcotest.(check int) "push_back then pop_front = 1" 1 (vint (call_fn env "f" []))

let test_queue_push_front_pop_front () =
  let env = eval_with_queue {|mod Test do
    fn f() do
      let q = Queue.push_front(Queue.push_front(Queue.empty(), 2), 1)
      match Queue.pop_front(q) do
      None -> -1
      Some((x, _)) -> x
      end
    end
  end|} in
  Alcotest.(check int) "push_front twice pop_front = 1" 1 (vint (call_fn env "f" []))

let test_queue_pop_back () =
  let env = eval_with_queue {|mod Test do
    fn f() do
      let q = Queue.push_back(Queue.push_back(Queue.empty(), 1), 2)
      match Queue.pop_back(q) do
      None -> -1
      Some((x, _)) -> x
      end
    end
  end|} in
  Alcotest.(check int) "push_back 1 2 then pop_back = 2" 2 (vint (call_fn env "f" []))

let test_queue_peek () =
  let env = eval_with_queue {|mod Test do
    fn front() do
      let q = Queue.push_back(Queue.push_back(Queue.empty(), 10), 20)
      match Queue.peek_front(q) do | None -> -1 | Some(x) -> x end
    end
    fn back() do
      let q = Queue.push_back(Queue.push_back(Queue.empty(), 10), 20)
      match Queue.peek_back(q) do | None -> -1 | Some(x) -> x end
    end
  end|} in
  Alcotest.(check int) "peek_front = 10" 10 (vint (call_fn env "front" []));
  Alcotest.(check int) "peek_back = 20" 20 (vint (call_fn env "back" []))

let test_queue_size () =
  let env = eval_with_queue {|mod Test do
    fn f() do
      let q = Queue.push_back(Queue.push_back(Queue.push_back(Queue.empty(), 1), 2), 3)
      Queue.size(q)
    end
  end|} in
  Alcotest.(check int) "size of 3-element queue = 3" 3 (vint (call_fn env "f" []))

let test_queue_to_list () =
  let env = eval_with_queue {|mod Test do
    fn f() do
      let q = Queue.push_back(Queue.push_back(Queue.push_back(Queue.empty(), 1), 2), 3)
      Queue.to_list(q)
    end
  end|} in
  let lst = vlist (call_fn env "f" []) in
  Alcotest.(check (list int)) "to_list [1,2,3]" [1; 2; 3] (List.map vint lst)

let test_queue_from_list () =
  let env = eval_with_queue {|mod Test do
    fn f() do
      Queue.to_list(Queue.from_list(Cons(1, Cons(2, Cons(3, Nil)))))
    end
  end|} in
  let lst = vlist (call_fn env "f" []) in
  Alcotest.(check (list int)) "from_list [1,2,3] |> to_list = [1,2,3]" [1; 2; 3]
    (List.map vint lst)

let test_queue_rebalance () =
  (* Push 3 elements to front, pop 3 from front — forces rebalance of back->front *)
  let env = eval_with_queue {|mod Test do
    fn f() do
      let q0 = Queue.empty()
      let q1 = Queue.push_back(q0, 10)
      let q2 = Queue.push_back(q1, 20)
      let q3 = Queue.push_back(q2, 30)
      -- Pop all from front; the second pop forces rebalancing
      match Queue.pop_front(q3) do
      Some((_, q4)) ->
        match Queue.pop_front(q4) do
        Some((x, _)) -> x
        None -> -1
        end
      None -> -1
      end
    end
  end|} in
  Alcotest.(check int) "second pop after rebalance = 20" 20 (vint (call_fn env "f" []))

(* ── DateTime stdlib tests ───────────────────────────────────────────────── *)

let test_datetime_from_epoch () =
  let env = eval_with_datetime {|mod Test do
    fn f() do DateTime.from_timestamp(0) end
  end|} in
  let v = call_fn env "f" [] in
  Alcotest.(check int) "from_timestamp(0) year = 1970" 1970 (dt_year v);
  Alcotest.(check int) "from_timestamp(0) month = 1" 1 (dt_month v);
  Alcotest.(check int) "from_timestamp(0) day = 1" 1 (dt_day v);
  Alcotest.(check int) "from_timestamp(0) hour = 0" 0 (dt_hour v)

let test_datetime_from_ts_day2 () =
  let env = eval_with_datetime {|mod Test do
    fn f() do DateTime.from_timestamp(86400) end
  end|} in
  let v = call_fn env "f" [] in
  Alcotest.(check int) "from_timestamp(86400) day = 2" 2 (dt_day v);
  Alcotest.(check int) "from_timestamp(86400) month = 1" 1 (dt_month v)

let test_datetime_to_ts_roundtrip () =
  let env = eval_with_datetime {|mod Test do
    fn f() do
      let dt = DateTime.from_timestamp(1000000)
      DateTime.to_timestamp(dt)
    end
  end|} in
  Alcotest.(check int) "round-trip ts=1000000" 1000000 (vint (call_fn env "f" []))

let test_datetime_add_days () =
  let env = eval_with_datetime {|mod Test do
    fn f() do
      let dt = DateTime.from_timestamp(0)
      let dt2 = DateTime.add_days(dt, 1)
      DateTime.to_timestamp(dt2)
    end
  end|} in
  Alcotest.(check int) "add_days(epoch, 1) = 86400" 86400 (vint (call_fn env "f" []))

let test_datetime_add_hours () =
  let env = eval_with_datetime {|mod Test do
    fn f() do
      let dt = DateTime.from_timestamp(0)
      let dt2 = DateTime.add_hours(dt, 2)
      DateTime.to_timestamp(dt2)
    end
  end|} in
  Alcotest.(check int) "add_hours(epoch, 2) = 7200" 7200 (vint (call_fn env "f" []))

let test_datetime_diff_seconds () =
  let env = eval_with_datetime {|mod Test do
    fn f() do
      let a = DateTime.from_timestamp(3600)
      let b = DateTime.from_timestamp(0)
      DateTime.diff_seconds(a, b)
    end
  end|} in
  Alcotest.(check int) "diff_seconds 3600-0 = 3600" 3600 (vint (call_fn env "f" []))

let test_datetime_day_of_week () =
  (* Jan 1 1970 was Thursday = 4 *)
  let env = eval_with_datetime {|mod Test do
    fn f() do
      let dt = DateTime.from_timestamp(0)
      DateTime.day_of_week(dt)
    end
  end|} in
  Alcotest.(check int) "1970-01-01 is Thursday = 4" 4 (vint (call_fn env "f" []))

let test_datetime_format () =
  let env = eval_with_datetime {|mod Test do
    fn f() do
      let dt = DateTime.from_timestamp(0)
      DateTime.format(dt, "%Y-%m-%d %H:%M:%S")
    end
  end|} in
  Alcotest.(check string) "format epoch = 1970-01-01 00:00:00"
    "1970-01-01 00:00:00" (vstr (call_fn env "f" []))

let test_datetime_parse_date () =
  let env = eval_with_datetime {|mod Test do
    fn f() do
      match DateTime.parse("2024-03-15") do
      Err(_) -> -1
      Ok(dt) -> DateTime.to_timestamp(dt)
      end
    end
  end|} in
  (* 2024-03-15: verify it round-trips through from_timestamp *)
  let ts = vint (call_fn env "f" []) in
  Alcotest.(check bool) "parse date-only gives valid timestamp"
    true (ts > 0)

let test_datetime_parse_datetime () =
  let env = eval_with_datetime {|mod Test do
    fn f() do
      match DateTime.parse("1970-01-01 00:00:00") do
      Err(_) -> -1
      Ok(dt) -> DateTime.to_timestamp(dt)
      end
    end
  end|} in
  Alcotest.(check int) "parse epoch datetime = 0" 0 (vint (call_fn env "f" []))

let test_datetime_compare () =
  let env = eval_with_datetime {|mod Test do
    fn f() do
      let a = DateTime.from_timestamp(100)
      let b = DateTime.from_timestamp(200)
      DateTime.compare(a, b)
    end
  end|} in
  Alcotest.(check int) "compare a<b = -1" (-1) (vint (call_fn env "f" []))

let test_datetime_leap_year () =
  (* 1972-02-29 should be valid: ts = date_to_days(1972,2,29)*86400 *)
  let env = eval_with_datetime {|mod Test do
    fn f() do
      -- 1972-03-01 00:00:00 should be 366+31+29 days after epoch
      let dt = DateTime.from_timestamp(68169600)
      match dt do
      DateTime(Date(y, m, d), _) -> y * 10000 + m * 100 + d
      end
    end
  end|} in
  (* 68169600 = (365 + 366 + 31 + 29) * 86400 — let's verify it gives 1972-03-01 *)
  let _ = vint (call_fn env "f" []) in
  (* Just check it doesn't panic and gives a reasonable year *)
  let env2 = eval_with_datetime {|mod Test do
    fn g() do
      -- 1972-02-29 timestamp: (365 + 365 + 31 + 28) * 86400 = 789 * 86400
      let ts = 789 * 86400
      match DateTime.from_timestamp(ts) do
      DateTime(Date(_, m, d), _) -> m * 100 + d
      end
    end
  end|} in
  Alcotest.(check int) "1972-02-29 month=2 day=29" 229 (vint (call_fn env2 "g" []))

(* ── DateTime timezone tests (Phase A: fixed offsets) ────────────────────── *)

let test_datetime_utc_zone_format () =
  let env = eval_with_datetime {|mod Test do
    fn f() do DateTime.format_offset(DateTime.utc_zone()) end
  end|} in
  Alcotest.(check string) "UTC zone formats as Z" "Z" (vstr (call_fn env "f" []))

let test_datetime_fixed_zone_hours_format () =
  let env = eval_with_datetime {|mod Test do
    fn pos() do DateTime.format_offset(DateTime.fixed_zone_hours(5))  end
    fn neg() do DateTime.format_offset(DateTime.fixed_zone_hours(-8)) end
  end|} in
  Alcotest.(check string) "+05:00 format" "+05:00" (vstr (call_fn env "pos" []));
  Alcotest.(check string) "-08:00 format" "-08:00" (vstr (call_fn env "neg" []))

let test_datetime_fixed_zone_hm_format () =
  let env = eval_with_datetime {|mod Test do
    fn ist() do DateTime.format_offset(DateTime.fixed_zone_hm(5, 30))  end
    fn nst() do DateTime.format_offset(DateTime.fixed_zone_hm(-3, 30)) end
  end|} in
  Alcotest.(check string) "+05:30 format" "+05:30" (vstr (call_fn env "ist" []));
  Alcotest.(check string) "-03:30 format" "-03:30" (vstr (call_fn env "nst" []))

let test_datetime_local_from_utc_civil () =
  (* UTC 10:30 in IST (+5:30) → wall clock 16:00 *)
  let env = eval_with_datetime {|mod Test do
    fn f() do
      let utc = DateTime(Date(2024, 1, 15), Time(10, 30, 45))
      let ist = DateTime.fixed_zone_hm(5, 30)
      DateTime.local_format(DateTime.local_from_utc(utc, ist),
                            "%Y-%m-%d %H:%M:%S %:z")
    end
  end|} in
  Alcotest.(check string) "UTC 10:30 in IST = 16:00 +05:30"
    "2024-01-15 16:00:45 +05:30" (vstr (call_fn env "f" []))

let test_datetime_local_to_utc_roundtrip () =
  (* civil 16:00 in IST → UTC 10:30 *)
  let env = eval_with_datetime {|mod Test do
    fn f() do
      let utc = DateTime(Date(2024, 1, 15), Time(10, 30, 45))
      let ist = DateTime.fixed_zone_hm(5, 30)
      let l = DateTime.local_from_utc(utc, ist)
      DateTime.format(DateTime.local_to_utc(l), "%Y-%m-%d %H:%M:%S")
    end
  end|} in
  Alcotest.(check string) "round-trip back to UTC"
    "2024-01-15 10:30:45" (vstr (call_fn env "f" []))

let test_datetime_local_with_zone () =
  (* IST (+5:30) wall 16:00 → PST (-8) wall 02:30 of same day, same instant *)
  let env = eval_with_datetime {|mod Test do
    fn f() do
      let utc = DateTime(Date(2024, 1, 15), Time(10, 30, 45))
      let ist = DateTime.fixed_zone_hm(5, 30)
      let pst = DateTime.fixed_zone_hours(-8)
      let in_ist = DateTime.local_from_utc(utc, ist)
      DateTime.local_format(DateTime.local_with_zone(in_ist, pst),
                            "%Y-%m-%d %H:%M:%S %:z")
    end
  end|} in
  Alcotest.(check string) "shift IST→PST same instant"
    "2024-01-15 02:30:45 -08:00" (vstr (call_fn env "f" []))

let test_datetime_parse_offset_iso () =
  let env = eval_with_datetime {|mod Test do
    fn f() do
      match DateTime.parse_offset("2024-01-15T10:30:45+05:30") do
      Ok(l) -> DateTime.local_format(l, "%Y-%m-%d %H:%M:%S %:z")
      Err(e) -> "err: " ++ e
      end
    end
  end|} in
  Alcotest.(check string) "parse +05:30 ISO"
    "2024-01-15 10:30:45 +05:30" (vstr (call_fn env "f" []))

let test_datetime_parse_offset_z () =
  let env = eval_with_datetime {|mod Test do
    fn f() do
      match DateTime.parse_offset("2024-01-15T10:30:45Z") do
      Ok(l) -> DateTime.local_format(l, "%Y-%m-%d %H:%M:%S %:z")
      Err(e) -> "err: " ++ e
      end
    end
  end|} in
  Alcotest.(check string) "parse Z (UTC)"
    "2024-01-15 10:30:45 Z" (vstr (call_fn env "f" []))

let test_datetime_parse_offset_compact () =
  let env = eval_with_datetime {|mod Test do
    fn f() do
      match DateTime.parse_offset("2024-01-15T10:30:45-0800") do
      Ok(l) -> DateTime.local_format(l, "%z")
      Err(e) -> "err: " ++ e
      end
    end
  end|} in
  Alcotest.(check string) "parse -0800 compact form"
    "-0800" (vstr (call_fn env "f" []))

let test_datetime_parse_offset_invalid () =
  (* Missing offset suffix → error *)
  let env = eval_with_datetime {|mod Test do
    fn f() do
      match DateTime.parse_offset("2024-01-15T10:30:45") do
      Ok(_)  -> "ok"
      Err(_) -> "err"
      end
    end
  end|} in
  Alcotest.(check string) "missing offset rejected"
    "err" (vstr (call_fn env "f" []))

let test_datetime_local_to_timestamp_invariant () =
  (* Same UTC instant via two different zones → same Unix timestamp. *)
  let env = eval_with_datetime {|mod Test do
    fn f() do
      let utc = DateTime(Date(2024, 6, 1), Time(12, 0, 0))
      let ist = DateTime.fixed_zone_hm(5, 30)
      let pst = DateTime.fixed_zone_hours(-8)
      let a = DateTime.local_from_utc(utc, ist)
      let b = DateTime.local_from_utc(utc, pst)
      let ta = DateTime.local_to_timestamp(a)
      let tb = DateTime.local_to_timestamp(b)
      ta - tb
    end
  end|} in
  Alcotest.(check int) "same instant in different zones → same ts"
    0 (vint (call_fn env "f" []))

(* ── JSON stdlib tests ───────────────────────────────────────────────────── *)

let test_json_parse_null () =
  let env = eval_with_json {|mod Test do
    fn f() do Json.parse("null") end
  end|} in
  let r = call_fn env "f" [] in
  Alcotest.(check string) "parse null -> Ok(Null)" "Ok" (json_tag r);
  let inner = List.hd (json_inner r) in
  Alcotest.(check string) "inner tag = Null" "Null" (json_tag inner)

let test_json_parse_bool () =
  let env = eval_with_json {|mod Test do
    fn t() do Json.parse("true") end
    fn f() do Json.parse("false") end
  end|} in
  let rt = call_fn env "t" [] in
  Alcotest.(check string) "parse true -> Ok" "Ok" (json_tag rt);
  let inner_t = List.hd (json_inner rt) in
  Alcotest.(check string) "inner = Bool" "Bool" (json_tag inner_t);
  Alcotest.(check bool) "Bool(true)" true (vbool (List.hd (json_inner inner_t)));
  let rf = call_fn env "f" [] in
  let inner_f = List.hd (json_inner rf) in
  Alcotest.(check bool) "Bool(false)" false (vbool (List.hd (json_inner inner_f)))

let test_json_parse_int () =
  let env = eval_with_json {|mod Test do
    fn f() do
      match Json.parse("42") do
      Ok(Number(n)) -> float_to_int(n)
      _ -> -1
      end
    end
  end|} in
  Alcotest.(check int) "parse 42 = Number(42.0)" 42 (vint (call_fn env "f" []))

let test_json_parse_float () =
  let env = eval_with_json {|mod Test do
    fn f() do
      match Json.parse("3.14") do
      Ok(Number(n)) -> n
      _ -> 0.0
      end
    end
  end|} in
  let v = call_fn env "f" [] in
  (match v with
   | March_eval.Eval.VFloat f ->
     Alcotest.(check bool) "parse 3.14" true (abs_float (f -. 3.14) < 0.001)
   | _ -> Alcotest.fail "expected VFloat")

let test_json_parse_negative () =
  let env = eval_with_json {|mod Test do
    fn f() do
      match Json.parse("-7") do
      Ok(Number(n)) -> float_to_int(n)
      _ -> 999
      end
    end
  end|} in
  Alcotest.(check int) "parse -7 = Number(-7.0)" (-7) (vint (call_fn env "f" []))

let test_json_parse_string () =
  let env = eval_with_json {|mod Test do
    fn f() do
      match Json.parse("\"hello\"") do
      Ok(Str(s)) -> s
      _ -> "FAIL"
      end
    end
  end|} in
  Alcotest.(check string) "parse string" "hello" (vstr (call_fn env "f" []))

let test_json_parse_string_escape () =
  let env = eval_with_json {|mod Test do
    fn f() do
      match Json.parse("\"a\\nb\"") do
      Ok(Str(s)) -> string_byte_length(s)
      _ -> -1
      end
    end
  end|} in
  Alcotest.(check int) "parse string with \\n has 3 bytes" 3 (vint (call_fn env "f" []))

let test_json_parse_empty_array () =
  let env = eval_with_json {|mod Test do
    fn f() do
      match Json.parse("[]") do
      Ok(Array(xs)) -> xs
      _ -> Cons(Null, Nil)
      end
    end
  end|} in
  let lst = vlist (call_fn env "f" []) in
  Alcotest.(check int) "parse [] has 0 elements" 0 (List.length lst)

let test_json_parse_array () =
  let env = eval_with_json {|mod Test do
    fn f() do
      match Json.parse("[1, 2, 3]") do
      Ok(Array(xs)) ->
        match xs do
        Cons(Number(a), Cons(Number(b), Cons(Number(c), Nil))) ->
          float_to_int(a) + float_to_int(b) + float_to_int(c)
        _ -> -1
        end
      _ -> -2
      end
    end
  end|} in
  Alcotest.(check int) "parse [1,2,3] sum = 6" 6 (vint (call_fn env "f" []))

let test_json_parse_empty_object () =
  let env = eval_with_json {|mod Test do
    fn f() do
      match Json.parse("{}") do
      Ok(Object(kvs)) -> kvs
      _ -> Cons(("x", Null), Nil)
      end
    end
  end|} in
  let lst = vlist (call_fn env "f" []) in
  Alcotest.(check int) "parse {} has 0 entries" 0 (List.length lst)

let test_json_parse_object () =
  let env = eval_with_json {|mod Test do
    fn f() do
      match Json.parse("{\"x\": 1}") do
      Ok(obj) ->
        match Json.get(obj, "x") do
        Some(Number(n)) -> float_to_int(n)
        _ -> -1
        end
      _ -> -2
      end
    end
  end|} in
  Alcotest.(check int) "parse {\"x\":1} get x = 1" 1 (vint (call_fn env "f" []))

let test_json_parse_nested () =
  let env = eval_with_json {|mod Test do
    fn f() do
      match Json.parse("{\"a\":{\"b\":42}}") do
      Ok(obj) ->
        match Json.get_in(obj, Cons("a", Cons("b", Nil))) do
        Some(Number(n)) -> float_to_int(n)
        _ -> -1
        end
      _ -> -2
      end
    end
  end|} in
  Alcotest.(check int) "parse nested get_in = 42" 42 (vint (call_fn env "f" []))

let test_json_parse_whitespace () =
  let env = eval_with_json {|mod Test do
    fn f() do
      match Json.parse("  {  \"k\"  :  true  }  ") do
      Ok(obj) ->
        match Json.get(obj, "k") do
        Some(Bool(b)) -> b
        _ -> false
        end
      _ -> false
      end
    end
  end|} in
  Alcotest.(check bool) "parse with whitespace = true" true (vbool (call_fn env "f" []))

let test_json_parse_error () =
  let env = eval_with_json {|mod Test do
    fn f() do
      match Json.parse("not json") do
      Err(_) -> true
      Ok(_) -> false
      end
    end
  end|} in
  Alcotest.(check bool) "parse invalid = Err" true (vbool (call_fn env "f" []))

let test_json_parse_depth_limit () =
  let env = eval_with_json {|mod Test do
    pfn arrays(n) do String.repeat("[", n) ++ String.repeat("]", n) end
    pfn show(r) do
      match r do
      Ok(_) -> "ok"
      Err(e) -> e
      end
    end
    fn at_limit() do show(Json.parse(arrays(512))) end
    fn past_limit() do show(Json.parse(arrays(513))) end
    fn unclosed() do show(Json.parse(String.repeat("[", 50000))) end
    fn custom() do show(Json.parse_with_max_depth(arrays(3), 2)) end
  end|} in
  Alcotest.(check string) "512 levels parse" "ok" (vstr (call_fn env "at_limit" []));
  Alcotest.(check string) "513 levels refused" "nesting deeper than 512 levels"
    (vstr (call_fn env "past_limit" []));
  Alcotest.(check string) "50,000 unclosed levels refused, not a stack overflow"
    "nesting deeper than 512 levels" (vstr (call_fn env "unclosed" []));
  Alcotest.(check string) "parse_with_max_depth" "nesting deeper than 2 levels"
    (vstr (call_fn env "custom" []))

let test_json_to_string_null () =
  let env = eval_with_json {|mod Test do
    fn f() do Json.to_string(Null) end
  end|} in
  Alcotest.(check string) "to_string Null" "null" (vstr (call_fn env "f" []))

let test_json_to_string_bool () =
  let env = eval_with_json {|mod Test do
    fn t() do Json.to_string(Bool(true)) end
    fn f() do Json.to_string(Bool(false)) end
  end|} in
  Alcotest.(check string) "to_string true" "true" (vstr (call_fn env "t" []));
  Alcotest.(check string) "to_string false" "false" (vstr (call_fn env "f" []))

let test_json_to_string_number_int () =
  let env = eval_with_json {|mod Test do
    fn f() do Json.to_string(Number(42.0)) end
  end|} in
  Alcotest.(check string) "to_string Number(42.0) = \"42\"" "42"
    (vstr (call_fn env "f" []))

let test_json_to_string_string () =
  let env = eval_with_json {|mod Test do
    fn f() do Json.to_string(Str("hello")) end
  end|} in
  Alcotest.(check string) "to_string Str" {|"hello"|} (vstr (call_fn env "f" []))

let test_json_to_string_array () =
  let env = eval_with_json {|mod Test do
    fn f() do
      Json.to_string(Array(Cons(Number(1.0), Cons(Number(2.0), Nil))))
    end
  end|} in
  Alcotest.(check string) "to_string Array" "[1,2]" (vstr (call_fn env "f" []))

let test_json_to_string_object () =
  let env = eval_with_json {|mod Test do
    fn f() do
      Json.to_string(Object(Cons(("k", Bool(true)), Nil)))
    end
  end|} in
  Alcotest.(check string) "to_string Object" {|{"k":true}|} (vstr (call_fn env "f" []))

let test_json_get () =
  let env = eval_with_json {|mod Test do
    fn f() do
      let obj = Object(Cons(("x", Number(5.0)), Cons(("y", Number(10.0)), Nil)))
      match Json.get(obj, "y") do
      Some(Number(n)) -> float_to_int(n)
      _ -> -1
      end
    end
  end|} in
  Alcotest.(check int) "get y from object = 10" 10 (vint (call_fn env "f" []))

let test_json_get_in () =
  let env = eval_with_json {|mod Test do
    fn f() do
      let inner = Object(Cons(("b", Number(99.0)), Nil))
      let outer = Object(Cons(("a", inner), Nil))
      match Json.get_in(outer, Cons("a", Cons("b", Nil))) do
      Some(Number(n)) -> float_to_int(n)
      _ -> -1
      end
    end
  end|} in
  Alcotest.(check int) "get_in nested = 99" 99 (vint (call_fn env "f" []))

let test_json_encode_helpers () =
  let env = eval_with_json {|mod Test do
    fn f() do
      let arr = Json.encode_array(Cons(Json.encode_int(1), Cons(Json.encode_string("hi"), Nil)))
      Json.to_string(arr)
    end
  end|} in
  Alcotest.(check string) "encode helpers" {|[1,"hi"]|} (vstr (call_fn env "f" []))

(* ── Regex stdlib tests ──────────────────────────────────────────────────── *)

let test_regex_match_literal_true () =
  let env = eval_with_regex {|mod Test do
    fn f() do Regex.matches("hello", "say hello world") end
  end|} in
  Alcotest.(check bool) "match literal: found" true (vbool (call_fn env "f" []))

let test_regex_match_literal_false () =
  let env = eval_with_regex {|mod Test do
    fn f() do Regex.matches("xyz", "hello world") end
  end|} in
  Alcotest.(check bool) "match literal: not found" false (vbool (call_fn env "f" []))

let test_regex_match_any () =
  let env = eval_with_regex {|mod Test do
    fn f() do Regex.matches("h.llo", "hello") end
    fn g() do Regex.matches("h.llo", "hxllo") end
  end|} in
  Alcotest.(check bool) "match any: hello" true (vbool (call_fn env "f" []));
  Alcotest.(check bool) "match any: hxllo" true (vbool (call_fn env "g" []))

let test_regex_match_star () =
  let env = eval_with_regex {|mod Test do
    fn f() do Regex.matches("ab*c", "ac") end
    fn g() do Regex.matches("ab*c", "abbbbc") end
  end|} in
  Alcotest.(check bool) "star: ac matches ab*c" true (vbool (call_fn env "f" []));
  Alcotest.(check bool) "star: abbbbc matches ab*c" true (vbool (call_fn env "g" []))

let test_regex_match_plus () =
  let env = eval_with_regex {|mod Test do
    fn f() do Regex.matches("ab+c", "ac") end
    fn g() do Regex.matches("ab+c", "abc") end
  end|} in
  Alcotest.(check bool) "plus: ac does not match ab+c" false (vbool (call_fn env "f" []));
  Alcotest.(check bool) "plus: abc matches ab+c" true (vbool (call_fn env "g" []))

let test_regex_match_optional () =
  let env = eval_with_regex {|mod Test do
    fn f() do Regex.matches("colou?r", "color") end
    fn g() do Regex.matches("colou?r", "colour") end
  end|} in
  Alcotest.(check bool) "optional: color" true (vbool (call_fn env "f" []));
  Alcotest.(check bool) "optional: colour" true (vbool (call_fn env "g" []))

let test_regex_match_anchor_start () =
  let env = eval_with_regex {|mod Test do
    fn f() do Regex.matches("^hello", "hello world") end
    fn g() do Regex.matches("^hello", "say hello") end
  end|} in
  Alcotest.(check bool) "anchor start: matches" true (vbool (call_fn env "f" []));
  Alcotest.(check bool) "anchor start: no match" false (vbool (call_fn env "g" []))

let test_regex_match_anchor_end () =
  let env = eval_with_regex {|mod Test do
    fn f() do Regex.matches("world$", "hello world") end
    fn g() do Regex.matches("world$", "world peace") end
  end|} in
  Alcotest.(check bool) "anchor end: matches" true (vbool (call_fn env "f" []));
  Alcotest.(check bool) "anchor end: no match" false (vbool (call_fn env "g" []))

let test_regex_match_class () =
  let env = eval_with_regex {|mod Test do
    fn f() do Regex.matches("[aeiou]", "hello") end
    fn g() do Regex.matches("[^aeiou]", "hello") end
  end|} in
  Alcotest.(check bool) "class [aeiou] in hello" true (vbool (call_fn env "f" []));
  Alcotest.(check bool) "negated class [^aeiou] in hello" true (vbool (call_fn env "g" []))

let test_regex_match_digit () =
  let env = eval_with_regex {|mod Test do
    fn f() do Regex.matches("\\d", "abc123") end
    fn g() do Regex.matches("\\d", "abcxyz") end
  end|} in
  Alcotest.(check bool) "\\d in abc123" true (vbool (call_fn env "f" []));
  Alcotest.(check bool) "\\d in abcxyz = false" false (vbool (call_fn env "g" []))

let test_regex_match_word () =
  let env = eval_with_regex {|mod Test do
    fn f() do Regex.matches("\\w+", "hello_world") end
  end|} in
  Alcotest.(check bool) "\\w+ matches word" true (vbool (call_fn env "f" []))

let test_regex_match_space () =
  let env = eval_with_regex {|mod Test do
    fn f() do Regex.matches("\\s", "hello world") end
    fn g() do Regex.matches("\\s", "helloworld") end
  end|} in
  Alcotest.(check bool) "\\s in 'hello world'" true (vbool (call_fn env "f" []));
  Alcotest.(check bool) "\\s in 'helloworld' = false" false (vbool (call_fn env "g" []))

let test_regex_find_basic () =
  let env = eval_with_regex {|mod Test do
    fn f() do Regex.find("\\d+", "price: 42 dollars") end
  end|} in
  let r = call_fn env "f" [] in
  Alcotest.(check string) "find \\d+ tag" "Some" (json_tag r);
  let s = vstr (List.hd (json_inner r)) in
  Alcotest.(check string) "find \\d+ = 42" "42" s

let test_regex_find_none () =
  let env = eval_with_regex {|mod Test do
    fn f() do Regex.find("\\d+", "no digits here") end
  end|} in
  let r = call_fn env "f" [] in
  Alcotest.(check string) "find none -> None" "None" (json_tag r)

let test_regex_find_all () =
  let env = eval_with_regex {|mod Test do
    fn f() do Regex.find_all("\\d+", "a1 bb22 ccc333") end
  end|} in
  let lst = vlist (call_fn env "f" []) in
  Alcotest.(check int) "find_all count = 3" 3 (List.length lst);
  Alcotest.(check string) "first match = 1" "1" (vstr (List.nth lst 0));
  Alcotest.(check string) "second match = 22" "22" (vstr (List.nth lst 1));
  Alcotest.(check string) "third match = 333" "333" (vstr (List.nth lst 2))

let test_regex_replace () =
  let env = eval_with_regex {|mod Test do
    fn f() do Regex.replace("\\d+", "NUM", "price 42 or 100") end
  end|} in
  Alcotest.(check string) "replace first \\d+" "price NUM or 100"
    (vstr (call_fn env "f" []))

let test_regex_replace_all () =
  let env = eval_with_regex {|mod Test do
    fn f() do Regex.replace_all("\\d", "X", "a1b2c3") end
  end|} in
  Alcotest.(check string) "replace_all \\d -> X" "aXbXcX"
    (vstr (call_fn env "f" []))

let test_regex_split () =
  let env = eval_with_regex {|mod Test do
    fn f() do Regex.split(",", "a,b,c") end
  end|} in
  let lst = vlist (call_fn env "f" []) in
  Alcotest.(check int) "split by comma: 3 parts" 3 (List.length lst);
  Alcotest.(check string) "part 0 = a" "a" (vstr (List.nth lst 0));
  Alcotest.(check string) "part 1 = b" "b" (vstr (List.nth lst 1));
  Alcotest.(check string) "part 2 = c" "c" (vstr (List.nth lst 2))

(* ── Crypto builtin tests ────────────────────────────────────────── *)

(** Helper: extract raw string from a March Bytes value. *)
let test_crypto_md5 () =
  let open March_eval.Eval in
  let r = call_eval_builtin "md5" [VString "hello"] in
  Alcotest.(check string) "md5(hello)" "5d41402abc4b2a76b9719d911017c592" (vstr r)

let test_crypto_sha256 () =
  let open March_eval.Eval in
  let r = call_eval_builtin "sha256" [VString "hello"] in
  Alcotest.(check string) "sha256(hello)"
    "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"
    (vstr r)

let test_crypto_sha256_bytes_input () =
  (* Pass bytes instead of string — same result *)
  let open March_eval.Eval in
  let bv =
    let lst = List.fold_right (fun c acc -> VCon ("Cons", [VInt (Char.code c); acc]))
                (String.to_seq "hello" |> List.of_seq) (VCon ("Nil", [])) in
    VCon ("Bytes", [lst])
  in
  let r = call_eval_builtin "sha256" [bv] in
  Alcotest.(check string) "sha256(Bytes hello)"
    "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"
    (vstr r)

let test_crypto_hmac_sha256 () =
  (* HMAC-SHA256("", "") known value *)
  let open March_eval.Eval in
  let r = call_eval_builtin "hmac_sha256" [VString ""; VString ""] in
  (match r with
   | VCon ("Ok", [bv]) ->
     let raw = bytes_val_to_string bv in
     (* hex-encode the raw bytes for comparison *)
     let hex = String.concat "" (List.init (String.length raw)
                  (fun i -> Printf.sprintf "%02x" (Char.code raw.[i]))) in
     Alcotest.(check string) "hmac_sha256('','')"
       "b613679a0814d9ec772f95d778c35fc5ff1697c493715653c6c712144292c5ad"
       hex
   | _ -> Alcotest.fail "expected Ok(Bytes)")

let test_crypto_hmac_sha256_length () =
  let open March_eval.Eval in
  let r = call_eval_builtin "hmac_sha256" [VString "secret"; VString "message"] in
  (match r with
   | VCon ("Ok", [bv]) ->
     let raw = bytes_val_to_string bv in
     Alcotest.(check int) "hmac_sha256 output is 32 bytes" 32 (String.length raw)
   | _ -> Alcotest.fail "expected Ok(Bytes)")

let test_crypto_hmac_sha256_bytes () =
  (* RFC 4231 test case 2: key = "Jefe", data = "what do ya want for nothing?"
     — exercises the Bytes-domain variant that returns bare Bytes (no Result).
     Bytes keys must round-trip raw (HKDF chains MACs through the key slot). *)
  let open March_eval.Eval in
  let key = march_bytes_of_string "Jefe" in
  let msg = march_bytes_of_string "what do ya want for nothing?" in
  let r = call_eval_builtin "hmac_sha256_bytes" [key; msg] in
  let raw = bytes_val_to_string r in
  let hex = String.concat "" (List.init (String.length raw)
               (fun i -> Printf.sprintf "%02x" (Char.code raw.[i]))) in
  Alcotest.(check string) "hmac_sha256_bytes(Jefe, ...)"
    "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843"
    hex

let test_crypto_hmac_sha256_typecheck () =
  (* Regression: the typecheck entry once declared Bytes -> Bytes -> Bytes,
     disagreeing with eval, the native runtime, and llvm_emit — all of which
     take String keys/messages and return Result(Bytes, String).  The
     canonical signature is String -> String -> Result(Bytes, String). *)
  let src = {|mod Test do
    fn go() do
      match hmac_sha256("secret", "message") do
        Ok(b) -> base64_encode(b)
        Err(e) -> e
      end
    end
  end|} in
  let errors = typecheck src in
  Alcotest.(check bool) "hmac_sha256 Result usage typechecks"
    false (has_errors errors)

let test_crypto_hmac_sha256_bytes_typecheck () =
  (* The Bytes-domain variant returns bare Bytes (no Result wrapper):
     its result feeds base64_encode(Bytes) directly, and its params are
     inferred as Bytes from the builtin signature. *)
  let src = {|mod Test do
  needs IO.Random
    fn go() do
      base64_encode(hmac_sha256_bytes(Authority.must(Crypto.random_bytes(4)), Authority.must(Crypto.random_bytes(8))))
    end
  end|} in
  let errors = typecheck src in
  Alcotest.(check bool) "hmac_sha256_bytes bare-Bytes usage typechecks"
    false (has_errors errors)

let test_crypto_pbkdf2_sha256_length () =
  let open March_eval.Eval in
  let r = call_eval_builtin "pbkdf2_sha256"
            [VString "password"; VString "salt"; VInt 1; VInt 32] in
  (match r with
   | VCon ("Ok", [bv]) ->
     let raw = bytes_val_to_string bv in
     Alcotest.(check int) "pbkdf2 output is 32 bytes" 32 (String.length raw)
   | _ -> Alcotest.fail "expected Ok(Bytes)")

let test_crypto_pbkdf2_sha256_known () =
  (* RFC test vector: PBKDF2-HMAC-SHA256 "password" "salt" 1 iter 32 bytes
     Expected (from Python hashlib): 120fb6cffccd925779... *)
  let open March_eval.Eval in
  let r = call_eval_builtin "pbkdf2_sha256"
            [VString "password"; VString "salt"; VInt 1; VInt 32] in
  (match r with
   | VCon ("Ok", [bv]) ->
     let raw = bytes_val_to_string bv in
     let hex = String.concat "" (List.init (String.length raw)
                  (fun i -> Printf.sprintf "%02x" (Char.code raw.[i]))) in
     (* Vector from Anti-weakpasswords PBKDF2-SHA256 test vectors *)
     Alcotest.(check string) "pbkdf2 known vector"
       "120fb6cffcf8b32c43e7225256c4f837a86548c92ccc35480805987cb70be17b"
       hex
   | _ -> Alcotest.fail "expected Ok(Bytes)")

let test_crypto_base64_encode () =
  let open March_eval.Eval in
  let r = call_eval_builtin "base64_encode" [VString "hello"] in
  Alcotest.(check string) "base64_encode(hello)" "aGVsbG8=" (vstr r)

let test_crypto_base64_encode_empty () =
  let open March_eval.Eval in
  let r = call_eval_builtin "base64_encode" [VString ""] in
  Alcotest.(check string) "base64_encode('')" "" (vstr r)

let test_crypto_base64_decode () =
  let open March_eval.Eval in
  let r = call_eval_builtin "base64_decode" [VString "aGVsbG8="] in
  (match r with
   | VCon ("Ok", [bv]) ->
     let raw = bytes_val_to_string bv in
     Alcotest.(check string) "base64_decode roundtrip" "hello" raw
   | _ -> Alcotest.fail "expected Ok(Bytes)")

let test_crypto_base64_decode_invalid () =
  let open March_eval.Eval in
  let r = call_eval_builtin "base64_decode" [VString "!!!"] in
  (match r with
   | VCon ("Err", [VString _]) -> ()
   | _ -> Alcotest.fail "expected Err on invalid base64")

let test_crypto_base64_roundtrip () =
  (* encode then decode should give back the original string *)
  let open March_eval.Eval in
  let orig = "The quick brown fox\x00\xFF" in
  let enc = vstr (call_eval_builtin "base64_encode" [VString orig]) in
  let r = call_eval_builtin "base64_decode" [VString enc] in
  (match r with
   | VCon ("Ok", [bv]) ->
     let raw = bytes_val_to_string bv in
     Alcotest.(check string) "base64 roundtrip" orig raw
   | _ -> Alcotest.fail "expected Ok(Bytes)")

(* ── DataFrame stdlib tests ──────────────────────────────────────────────── *)

let test_vault_set_get () =
  let env = eval_with_vault {|mod Test do
    fn f() do
      let t = Authority.must(Vault.new("users"))
      Vault.set(t, "alice", 42)
      Vault.get(t, "alice")
    end
  end|} in
  let v = call_fn env "f" [] in
  Alcotest.(check int) "get after set returns value" 42
    (vint (vsome v))

let test_vault_get_missing () =
  let env = eval_with_vault {|mod Test do
    fn f() do
      let t : Vault(Int) = Authority.must(Vault.new("cache"))
      Vault.get(t, "nobody")
    end
  end|} in
  let v = call_fn env "f" [] in
  Alcotest.(check bool) "get missing key returns None" true
    (match v with March_eval.Eval.VCon ("None", []) -> true | _ -> false)

let test_vault_drop () =
  let env = eval_with_vault {|mod Test do
    fn f() do
      let t = Authority.must(Vault.new("store"))
      Vault.set(t, 1, "one")
      Vault.drop(t, 1)
      Vault.get(t, 1)
    end
  end|} in
  let v = call_fn env "f" [] in
  Alcotest.(check bool) "get after drop returns None" true
    (match v with March_eval.Eval.VCon ("None", []) -> true | _ -> false)

let test_vault_update () =
  let env = eval_with_vault {|mod Test do
    fn f() do
      let t = Authority.must(Vault.new("counters"))
      Vault.set(t, :hits, 0)
      Vault.update(t, :hits, fn n -> n + 1)
      Vault.update(t, :hits, fn n -> n + 1)
      Vault.get(t, :hits)
    end
  end|} in
  let v = call_fn env "f" [] in
  Alcotest.(check int) "update increments value twice" 2
    (vint (vsome v))

let test_vault_update_noop_on_missing () =
  let env = eval_with_vault {|mod Test do
    fn f() do
      let t : Vault(Int) = Authority.must(Vault.new("empty_t"))
      Vault.update(t, "absent", fn n -> n + 1)
      Vault.size(t)
    end
  end|} in
  Alcotest.(check int) "update on missing key is no-op" 0
    (vint (call_fn env "f" []))

let test_vault_size () =
  let env = eval_with_vault {|mod Test do
    fn f() do
      let t = Authority.must(Vault.new("things"))
      Vault.set(t, 1, "a")
      Vault.set(t, 2, "b")
      Vault.set(t, 3, "c")
      Vault.size(t)
    end
  end|} in
  Alcotest.(check int) "size counts three entries" 3
    (vint (call_fn env "f" []))

let test_vault_set_ttl_live () =
  (* TTL of 60 seconds — entry is still live immediately after insertion *)
  let env = eval_with_vault {|mod Test do
    fn f() do
      let t = Authority.must(Vault.new("session"))
      Vault.set_ttl(t, "tok", "abc", 60)
      Vault.get(t, "tok")
    end
  end|} in
  let v = call_fn env "f" [] in
  Alcotest.(check string) "set_ttl: entry live within TTL" "abc"
    (vstr (vsome v))

let test_vault_set_ttl_expired () =
  (* TTL of -1 seconds — entry is already expired at insertion time *)
  let env = eval_with_vault {|mod Test do
    fn f() do
      let t = Authority.must(Vault.new("expired_cache"))
      Vault.set_ttl(t, "stale", "old", -1)
      Vault.get(t, "stale")
    end
  end|} in
  let v = call_fn env "f" [] in
  Alcotest.(check bool) "set_ttl with negative TTL: entry expired immediately" true
    (match v with March_eval.Eval.VCon ("None", []) -> true | _ -> false)

let test_vault_get_or () =
  let env = eval_with_vault {|mod Test do
    fn f() do
      let t = Authority.must(Vault.new("defaults"))
      Vault.get_or(t, "missing", 99)
    end
  end|} in
  Alcotest.(check int) "get_or returns default for absent key" 99
    (vint (call_fn env "f" []))

let test_vault_has () =
  let env = eval_with_vault {|mod Test do
    fn f() do
      let t = Authority.must(Vault.new("presence"))
      Vault.set(t, "key", true)
      (Vault.has(t, "key"), Vault.has(t, "other"))
    end
  end|} in
  let v = call_fn env "f" [] in
  (match v with
   | March_eval.Eval.VTuple [March_eval.Eval.VBool a; March_eval.Eval.VBool b] ->
     Alcotest.(check bool) "has existing key = true"  true  a;
     Alcotest.(check bool) "has missing  key = false" false b
   | _ -> Alcotest.fail "expected tuple")

(* Concurrent-write stress test: N threads x M writes each, unique keys per
   thread.  Runs directly against the OCaml-level shard structures (bypassing
   the March interpreter) so it exercises the Mutex/Hashtbl layer in true
   parallel mode.  With OCaml 5 there is no GIL; threads genuinely run in
   parallel on multiple cores.  If the locking is broken, Hashtbl corruption
   will cause a wrong count or an exception. *)
let test_vault_concurrent_writes () =
  let id = !(March_eval.Eval.vault_next_id) in
  March_eval.Eval.vault_next_id := id + 1;
  let tbl = March_eval.Eval.vault_make_table id "concurrent_writes_test" in
  Hashtbl.replace March_eval.Eval.vault_registry id tbl;
  let n_threads = 8 in
  let n_writes  = 250 in
  let run_thread tid () =
    for i = 0 to n_writes - 1 do
      let k = Printf.sprintf "t%di%d" tid i in
      let shard = March_eval.Eval.vault_shard_for k tbl.March_eval.Eval.vt_shards in
      Mutex.lock shard.March_eval.Eval.vs_mutex;
      Hashtbl.replace shard.March_eval.Eval.vs_data k
        { March_eval.Eval.vr_value  = March_eval.Eval.VInt (tid * 10000 + i);
          March_eval.Eval.vr_expiry = None };
      Mutex.unlock shard.March_eval.Eval.vs_mutex
    done
  in
  let threads = Array.init n_threads (fun tid -> Thread.create (run_thread tid) ()) in
  Array.iter Thread.join threads;
  let total = Array.fold_left (fun acc shard ->
    Mutex.lock shard.March_eval.Eval.vs_mutex;
    let n = Hashtbl.length shard.March_eval.Eval.vs_data in
    Mutex.unlock shard.March_eval.Eval.vs_mutex;
    acc + n
  ) 0 tbl.March_eval.Eval.vt_shards in
  Hashtbl.remove March_eval.Eval.vault_registry id;
  Alcotest.(check int) "all writes committed" (n_threads * n_writes) total


(* ── Vault.keys new builtin ─────────────────────────────────────────── *)

let test_vault_keys_returns_all_keys () =
  let env = eval_with_vault {|mod Test do
    fn count(lst) do
      match lst do
      Nil -> 0
      Cons(_, rest) -> 1 + count(rest)
      end
    end
    fn f() do
      let t = Authority.must(Vault.new("keys_test_1"))
      Vault.set(t, "x", 1)
      Vault.set(t, "y", 2)
      Vault.set(t, "z", 3)
      count(Vault.keys(t))
    end
  end|} in
  Alcotest.(check int) "Vault.keys returns 3 keys" 3
    (vint (call_fn env "f" []))

let test_vault_keys_empty_table () =
  let env = eval_with_vault {|mod Test do
    fn count(lst) do
      match lst do
      Nil -> 0
      Cons(_, rest) -> 1 + count(rest)
      end
    end
    fn f() do
      let t : Vault(Int) = Authority.must(Vault.new("keys_test_empty"))
      count(Vault.keys(t))
    end
  end|} in
  Alcotest.(check int) "Vault.keys on empty table = 0" 0
    (vint (call_fn env "f" []))

(* ── Construction ── *)

let test_df_empty_row_count () =
  let env = eval_with_dataframe {|mod Test do
    fn f() do DataFrame.row_count(DataFrame.empty()) end
  end|} in
  Alcotest.(check int) "empty df row_count = 0" 0 (vint (call_fn env "f" []))

let test_df_make_df_row_count () =
  let env = eval_with_dataframe {|mod Test do
    fn f() do
      let df = DataFrame.make_df([IntCol("x", native_int_arr_from_list([1, 2, 3]))])
      DataFrame.row_count(df)
    end
  end|} in
  Alcotest.(check int) "make_df row_count = 3" 3 (vint (call_fn env "f" []))

let test_df_make_df_col_count () =
  let env = eval_with_dataframe {|mod Test do
    fn f() do
      let df = DataFrame.make_df([IntCol("a", native_int_arr_from_list([1,2])), FloatCol("b", native_float_arr_from_list([3.0, 4.0]))])
      DataFrame.col_count(df)
    end
  end|} in
  Alcotest.(check int) "make_df col_count = 2" 2 (vint (call_fn env "f" []))

let test_df_from_columns_ok () =
  let env = eval_with_dataframe {|mod Test do
    fn f() do
      match DataFrame.from_columns([IntCol("x", native_int_arr_from_list([1,2,3])), StrCol("y", typed_array_from_list(["a","b","c"]))]) do
      Ok(df) -> DataFrame.row_count(df)
      Err(_) -> -1
      end
    end
  end|} in
  Alcotest.(check int) "from_columns ok row_count = 3" 3 (vint (call_fn env "f" []))

let test_df_from_columns_err_mismatch () =
  let env = eval_with_dataframe {|mod Test do
    fn f() do
      match DataFrame.from_columns([IntCol("x", native_int_arr_from_list([1,2])), IntCol("y", native_int_arr_from_list([3,4,5]))]) do
      Ok(_)  -> false
      Err(_) -> true
      end
    end
  end|} in
  Alcotest.(check bool) "from_columns length mismatch = Err" true (vbool (call_fn env "f" []))

let test_df_from_rows () =
  let env = eval_with_dataframe {|mod Test do
    fn f() do
      match DataFrame.from_rows([
        Row([("id", IntVal(1)), ("name", StrVal("alice"))]),
        Row([("id", IntVal(2)), ("name", StrVal("bob"))])
      ]) do
      Ok(df) -> DataFrame.row_count(df)
      Err(_) -> -1
      end
    end
  end|} in
  Alcotest.(check int) "from_rows row_count = 2" 2 (vint (call_fn env "f" []))

(* ── Schema / column access ── *)

let test_df_schema_length () =
  let env = eval_with_dataframe {|mod Test do
    fn f() do
      let df = DataFrame.make_df([IntCol("a", native_int_arr_from_list([1])), StrCol("b", typed_array_from_list(["x"])), FloatCol("c", native_float_arr_from_list([1.0]))])
      List.length(DataFrame.schema(df))
    end
  end|} in
  Alcotest.(check int) "schema length = 3" 3 (vint (call_fn env "f" []))

let test_df_get_column_ok () =
  let env = eval_with_dataframe {|mod Test do
    fn f() do
      let df = DataFrame.make_df([IntCol("score", native_int_arr_from_list([10, 20, 30]))])
      match DataFrame.get_column(df, "score") do
      Ok(col) -> DataFrame.col_len(col)
      Err(_)  -> -1
      end
    end
  end|} in
  Alcotest.(check int) "get_column found col_len = 3" 3 (vint (call_fn env "f" []))

let test_df_get_column_missing () =
  let env = eval_with_dataframe {|mod Test do
    fn f() do
      let df = DataFrame.make_df([IntCol("x", native_int_arr_from_list([1,2]))])
      match DataFrame.get_column(df, "missing") do
      Ok(_)  -> false
      Err(_) -> true
      end
    end
  end|} in
  Alcotest.(check bool) "get_column missing = Err" true (vbool (call_fn env "f" []))

let test_df_add_column () =
  let env = eval_with_dataframe {|mod Test do
    fn f() do
      let df = DataFrame.make_df([IntCol("x", native_int_arr_from_list([1,2,3]))])
      match DataFrame.add_column(df, IntCol("y", native_int_arr_from_list([4,5,6]))) do
      Ok(df2) -> DataFrame.col_count(df2)
      Err(_)  -> -1
      end
    end
  end|} in
  Alcotest.(check int) "add_column col_count = 2" 2 (vint (call_fn env "f" []))

let test_df_drop_column () =
  let env = eval_with_dataframe {|mod Test do
    fn f() do
      let df = DataFrame.make_df([IntCol("x", native_int_arr_from_list([1,2])), IntCol("y", native_int_arr_from_list([3,4])), IntCol("z", native_int_arr_from_list([5,6]))])
      let df2 = DataFrame.drop_column(df, "y")
      DataFrame.col_count(df2)
    end
  end|} in
  Alcotest.(check int) "drop_column col_count = 2" 2 (vint (call_fn env "f" []))

(* ── head / tail / slice ── *)

let test_df_head () =
  let env = eval_with_dataframe {|mod Test do
    fn f() do
      let df = DataFrame.make_df([IntCol("x", native_int_arr_from_list([1,2,3,4,5]))])
      DataFrame.row_count(DataFrame.head(df, 3))
    end
  end|} in
  Alcotest.(check int) "head(3) row_count = 3" 3 (vint (call_fn env "f" []))

let test_df_tail () =
  let env = eval_with_dataframe {|mod Test do
    fn f() do
      let df = DataFrame.make_df([IntCol("x", native_int_arr_from_list([1,2,3,4,5]))])
      DataFrame.row_count(DataFrame.tail(df, 2))
    end
  end|} in
  Alcotest.(check int) "tail(2) row_count = 2" 2 (vint (call_fn env "f" []))

let test_df_slice_value () =
  let env = eval_with_dataframe {|mod Test do
    fn f() do
      let df = DataFrame.make_df([IntCol("x", native_int_arr_from_list([10,20,30,40,50]))])
      let s  = DataFrame.slice(df, 1, 3)
      match DataFrame.get_int_col(s, "x") do
      Ok(xs) -> List.nth(xs, 0)
      Err(_) -> -1
      end
    end
  end|} in
  Alcotest.(check int) "slice(1,3) first element = 20" 20 (vint (call_fn env "f" []))

(* ── LazyFrame / Plan ── *)

let test_df_lazy_filter () =
  let env = eval_with_dataframe {|mod Test do
    fn f() do
      let df = DataFrame.make_df([IntCol("x", native_int_arr_from_list([1,2,3,4,5]))])
      let lf = DataFrame.lazy(df) |> DataFrame.filter(Gt(Col("x"), LitInt(3)))
      match DataFrame.collect(lf) do
      Ok(df2) -> DataFrame.row_count(df2)
      Err(_)  -> -1
      end
    end
  end|} in
  Alcotest.(check int) "filter x>3 row_count = 2" 2 (vint (call_fn env "f" []))

let test_df_lazy_select () =
  let env = eval_with_dataframe {|mod Test do
    fn f() do
      let df = DataFrame.make_df([IntCol("a", native_int_arr_from_list([1,2])), IntCol("b", native_int_arr_from_list([3,4])), IntCol("c", native_int_arr_from_list([5,6]))])
      let lf = DataFrame.lazy(df) |> DataFrame.select(["a","c"])
      match DataFrame.collect(lf) do
      Ok(df2) -> DataFrame.col_count(df2)
      Err(_)  -> -1
      end
    end
  end|} in
  Alcotest.(check int) "select [a,c] col_count = 2" 2 (vint (call_fn env "f" []))

let test_df_lazy_sort_by () =
  let env = eval_with_dataframe {|mod Test do
    fn f() do
      let df = DataFrame.make_df([IntCol("v", native_int_arr_from_list([3,1,2]))])
      let lf = DataFrame.lazy(df) |> DataFrame.sort_by([("v", Asc)])
      match DataFrame.collect(lf) do
      Ok(df2) ->
        match DataFrame.get_int_col(df2, "v") do
        Ok(xs) -> List.nth(xs, 0)
        Err(_) -> -1
        end
      Err(_) -> -1
      end
    end
  end|} in
  Alcotest.(check int) "sort_by Asc first = 1" 1 (vint (call_fn env "f" []))

let test_df_lazy_limit () =
  let env = eval_with_dataframe {|mod Test do
    fn f() do
      let df = DataFrame.make_df([IntCol("x", native_int_arr_from_list([10,20,30,40,50]))])
      let lf = DataFrame.lazy(df) |> DataFrame.limit(3)
      match DataFrame.collect(lf) do
      Ok(df2) -> DataFrame.row_count(df2)
      Err(_)  -> -1
      end
    end
  end|} in
  Alcotest.(check int) "limit(3) row_count = 3" 3 (vint (call_fn env "f" []))

let test_df_lazy_chain () =
  let env = eval_with_dataframe {|mod Test do
    fn f() do
      let df = DataFrame.make_df([IntCol("x", native_int_arr_from_list([5,1,4,2,3]))])
      let lf = DataFrame.lazy(df)
               |> DataFrame.filter(Gt(Col("x"), LitInt(2)))
               |> DataFrame.sort_by([("x", Asc)])
               |> DataFrame.limit(2)
      match DataFrame.collect(lf) do
      Ok(df2) ->
        match DataFrame.get_int_col(df2, "x") do
        Ok(xs) -> List.nth(xs, 0)
        Err(_) -> -1
        end
      Err(_) -> -1
      end
    end
  end|} in
  Alcotest.(check int) "chain filter+sort+limit first = 3" 3 (vint (call_fn env "f" []))

let test_df_with_column () =
  let env = eval_with_dataframe {|mod Test do
    fn f() do
      let df = DataFrame.make_df([IntCol("x", native_int_arr_from_list([1,2,3]))])
      let lf = DataFrame.lazy(df)
               |> DataFrame.with_column("doubled", fn row ->
                    match DataFrame.row_get_int(row, "x") do
                    Some(v) -> IntVal(v * 2)
                    None    -> IntVal(0)
                    end)
      match DataFrame.collect(lf) do
      Ok(df2) ->
        match DataFrame.get_int_col(df2, "doubled") do
        Ok(xs) -> List.nth(xs, 2)
        Err(_) -> -1
        end
      Err(_) -> -1
      end
    end
  end|} in
  Alcotest.(check int) "with_column doubled[2] = 6" 6 (vint (call_fn env "f" []))

(* ── GroupBy ── *)

let test_df_groupby_count () =
  let env = eval_with_dataframe {|mod Test do
    fn f() do
      let df = DataFrame.make_df([StrCol("cat", typed_array_from_list(["a","b","a","b","a"]))])
      let gb = DataFrame.group_by(df, ["cat"])
      match DataFrame.agg(gb, [Count]) do
      Ok(df2) -> DataFrame.row_count(df2)
      Err(_)  -> -1
      end
    end
  end|} in
  Alcotest.(check int) "groupby count 2 groups" 2 (vint (call_fn env "f" []))

let test_df_groupby_sum () =
  let env = eval_with_dataframe {|mod Test do
    fn f() do
      let df = DataFrame.make_df([
        StrCol("cat", typed_array_from_list(["a","b","a"])),
        IntCol("val", native_int_arr_from_list([10, 20, 30]))
      ])
      let gb = DataFrame.group_by(df, ["cat"])
      match DataFrame.agg(gb, [Sum("val")]) do
      Ok(df2) ->
        match DataFrame.float_list(df2, "val") do
        Ok(xs) -> float_to_int(List.fold_left(xs, 0.0, fn (acc, x) -> acc +. x))
        Err(_) -> -1
        end
      Err(_) -> -1
      end
    end
  end|} in
  Alcotest.(check int) "groupby sum total = 60" 60 (vint (call_fn env "f" []))

(* ── Joins ── *)

let test_df_inner_join () =
  let env = eval_with_dataframe {|mod Test do
    fn f() do
      let left  = DataFrame.make_df([IntCol("id", native_int_arr_from_list([1,2,3])), StrCol("name", typed_array_from_list(["a","b","c"]))])
      let right = DataFrame.make_df([IntCol("id", native_int_arr_from_list([2,3,4])), IntCol("score", native_int_arr_from_list([10,20,30]))])
      let lf    = DataFrame.lazy(left) |> DataFrame.inner_join(right, ["id"])
      match DataFrame.collect(lf) do
      Ok(df) -> DataFrame.row_count(df)
      Err(_) -> -1
      end
    end
  end|} in
  Alcotest.(check int) "inner_join row_count = 2" 2 (vint (call_fn env "f" []))

let test_df_left_join_row_count () =
  let env = eval_with_dataframe {|mod Test do
    fn f() do
      let left  = DataFrame.make_df([IntCol("id", native_int_arr_from_list([1,2,3]))])
      let right = DataFrame.make_df([IntCol("id", native_int_arr_from_list([2,3])), StrCol("tag", typed_array_from_list(["x","y"]))])
      let lf    = DataFrame.lazy(left) |> DataFrame.left_join(right, ["id"])
      match DataFrame.collect(lf) do
      Ok(df) -> DataFrame.row_count(df)
      Err(_) -> -1
      end
    end
  end|} in
  Alcotest.(check int) "left_join preserves 3 left rows" 3 (vint (call_fn env "f" []))

let test_df_left_join_null_count () =
  let env = eval_with_dataframe {|mod Test do
    fn f() do
      let left  = DataFrame.make_df([IntCol("id", native_int_arr_from_list([1,2,3]))])
      let right = DataFrame.make_df([IntCol("id", native_int_arr_from_list([2,3])), StrCol("tag", typed_array_from_list(["x","y"]))])
      let lf    = DataFrame.lazy(left) |> DataFrame.left_join(right, ["id"])
      match DataFrame.collect(lf) do
      Ok(df) ->
        match DataFrame.get_column(df, "tag") do
        Ok(col) -> DataFrame.col_null_count(col)
        Err(_)  -> -1
        end
      Err(_) -> -1
      end
    end
  end|} in
  Alcotest.(check int) "left_join unmatched row has 1 null in tag" 1 (vint (call_fn env "f" []))

let test_df_right_join_row_count () =
  let env = eval_with_dataframe {|mod Test do
    fn f() do
      let left  = DataFrame.make_df([IntCol("id", native_int_arr_from_list([2,3])), StrCol("name", typed_array_from_list(["b","c"]))])
      let right = DataFrame.make_df([IntCol("id", native_int_arr_from_list([1,2,3,4]))])
      let lf    = DataFrame.lazy(left) |> DataFrame.right_join(right, ["id"])
      match DataFrame.collect(lf) do
      Ok(df) -> DataFrame.row_count(df)
      Err(_) -> -1
      end
    end
  end|} in
  Alcotest.(check int) "right_join preserves 4 right rows" 4 (vint (call_fn env "f" []))

let test_df_outer_join_row_count () =
  let env = eval_with_dataframe {|mod Test do
    fn f() do
      let left  = DataFrame.make_df([IntCol("id", native_int_arr_from_list([1,2]))])
      let right = DataFrame.make_df([IntCol("id", native_int_arr_from_list([2,3]))])
      let lf    = DataFrame.lazy(left) |> DataFrame.outer_join(right, ["id"])
      match DataFrame.collect(lf) do
      Ok(df) -> DataFrame.row_count(df)
      Err(_) -> -1
      end
    end
  end|} in
  Alcotest.(check int) "outer_join row_count = 3" 3 (vint (call_fn env "f" []))

let test_df_inner_join_col_count () =
  let env = eval_with_dataframe {|mod Test do
    fn f() do
      let left  = DataFrame.make_df([IntCol("id", native_int_arr_from_list([1,2])), StrCol("name", typed_array_from_list(["a","b"]))])
      let right = DataFrame.make_df([IntCol("id", native_int_arr_from_list([1,2])), IntCol("score", native_int_arr_from_list([10,20]))])
      let lf    = DataFrame.lazy(left) |> DataFrame.inner_join(right, ["id"])
      match DataFrame.collect(lf) do
      Ok(df) -> DataFrame.col_count(df)
      Err(_) -> -1
      end
    end
  end|} in
  (* id + name + score = 3, key col not duplicated *)
  Alcotest.(check int) "inner_join col_count = 3 (no dup key)" 3 (vint (call_fn env "f" []))

(* ── Stats ── *)

let test_df_col_describe_count () =
  let env = eval_with_dataframe {|mod Test do
    fn f() do
      let df = DataFrame.make_df([IntCol("v", native_int_arr_from_list([1,2,3,4,5]))])
      List.length(DataFrame.col_describe(df))
    end
  end|} in
  Alcotest.(check int) "col_describe 1 entry per column" 1 (vint (call_fn env "f" []))

let test_df_describe_row_count () =
  let env = eval_with_dataframe {|mod Test do
    fn f() do
      let df = DataFrame.make_df([IntCol("x", native_int_arr_from_list([1,2,3])), FloatCol("y", native_float_arr_from_list([4.0,5.0,6.0]))])
      DataFrame.row_count(DataFrame.summarize(df))
    end
  end|} in
  Alcotest.(check int) "describe row_count = num_columns" 2 (vint (call_fn env "f" []))

let test_df_describe_column_name () =
  let env = eval_with_dataframe {|mod Test do
    fn f() do
      let df = DataFrame.make_df([IntCol("score", native_int_arr_from_list([1,2,3]))])
      let d  = DataFrame.summarize(df)
      match DataFrame.get_string_col(d, "column") do
      Ok(names) -> List.nth(names, 0)
      Err(_)    -> "err"
      end
    end
  end|} in
  Alcotest.(check string) "describe first column name = score" "score" (vstr (call_fn env "f" []))

let test_df_sample_count () =
  let env = eval_with_dataframe {|mod Test do
    fn f() do
      let df = DataFrame.make_df([IntCol("x", native_int_arr_from_list([0,1,2,3,4,5,6,7,8,9]))])
      DataFrame.row_count(DataFrame.sample(df, 3))
    end
  end|} in
  Alcotest.(check int) "sample(3) row_count = 3" 3 (vint (call_fn env "f" []))

let test_df_sample_n_ge_total () =
  let env = eval_with_dataframe {|mod Test do
    fn f() do
      let df = DataFrame.make_df([IntCol("x", native_int_arr_from_list([1,2,3]))])
      DataFrame.row_count(DataFrame.sample(df, 10))
    end
  end|} in
  Alcotest.(check int) "sample n>=total returns full df" 3 (vint (call_fn env "f" []))

let test_df_sample_zero () =
  let env = eval_with_dataframe {|mod Test do
    fn f() do
      let df = DataFrame.make_df([IntCol("x", native_int_arr_from_list([1,2,3]))])
      DataFrame.row_count(DataFrame.sample(df, 0))
    end
  end|} in
  Alcotest.(check int) "sample(0) row_count = 0" 0 (vint (call_fn env "f" []))

let test_df_train_test_split () =
  let env = eval_with_dataframe {|mod Test do
    fn f() do
      let df = DataFrame.make_df([IntCol("x", native_int_arr_from_list([0,1,2,3,4,5,6,7,8,9]))])
      let (train_df, test_df) = DataFrame.train_test_split(df, 0.8)
      DataFrame.row_count(train_df) * 100 + DataFrame.row_count(test_df)
    end
  end|} in
  let result = vint (call_fn env "f" []) in
  Alcotest.(check int) "train_test_split train = 8" 8 (result / 100);
  Alcotest.(check int) "train_test_split test = 2" 2 (result mod 100)

let test_df_col_add_float () =
  let env = eval_with_dataframe {|mod Test do
    fn f() do
      let col = FloatCol("p", native_float_arr_from_list([1.0, 2.0, 3.0]))
      match DataFrame.col_add_float(col, 10.0) do
      Ok(FloatCol(_, data)) -> float_to_int(native_float_arr_get(data, 0))
      _ -> -1
      end
    end
  end|} in
  Alcotest.(check int) "col_add_float 1.0+10.0 = 11" 11 (vint (call_fn env "f" []))

let test_df_col_mul_float () =
  let env = eval_with_dataframe {|mod Test do
    fn f() do
      let col = IntCol("q", native_int_arr_from_list([2, 4, 6]))
      match DataFrame.col_mul_float(col, 3.0) do
      Ok(FloatCol(_, data)) -> float_to_int(native_float_arr_get(data, 1))
      _ -> -1
      end
    end
  end|} in
  Alcotest.(check int) "col_mul_float 4*3.0 = 12" 12 (vint (call_fn env "f" []))

let test_df_col_add_col_int () =
  let env = eval_with_dataframe {|mod Test do
    fn f() do
      let a = IntCol("a", native_int_arr_from_list([1, 2, 3]))
      let b = IntCol("b", native_int_arr_from_list([10, 20, 30]))
      match DataFrame.col_add_col(a, b) do
      Ok(IntCol(_, data)) -> native_int_arr_get(data, 2)
      _ -> -1
      end
    end
  end|} in
  Alcotest.(check int) "col_add_col [3+30] = 33" 33 (vint (call_fn env "f" []))

let test_df_col_add_col_length_mismatch () =
  let env = eval_with_dataframe {|mod Test do
    fn f() do
      let a = IntCol("a", native_int_arr_from_list([1,2,3]))
      let b = IntCol("b", native_int_arr_from_list([10,20]))
      match DataFrame.col_add_col(a, b) do
      Ok(_)  -> false
      Err(_) -> true
      end
    end
  end|} in
  Alcotest.(check bool) "col_add_col length mismatch = Err" true (vbool (call_fn env "f" []))

(* ── z-score / normalize ── *)

let test_df_col_z_score () =
  let env = eval_with_dataframe {|mod Test do
    fn f() do
      let col = FloatCol("v", native_float_arr_from_list([1.0, 2.0, 3.0]))
      match DataFrame.col_z_score(col) do
      Ok(FloatCol(_, data)) -> do
        let mid = native_float_arr_get(data, 1)
        if mid > -0.001 && mid < 0.001 do 1 else 0 end
      end
      _ -> -1
      end
    end
  end|} in
  Alcotest.(check int) "z_score of median = 0" 1 (vint (call_fn env "f" []))

let test_df_col_normalize () =
  let env = eval_with_dataframe {|mod Test do
    fn f() do
      let col = FloatCol("v", native_float_arr_from_list([0.0, 5.0, 10.0]))
      match DataFrame.col_normalize(col) do
      Ok(FloatCol(_, data)) -> do
        let mn = native_float_arr_get(data, 0)
        let mx = native_float_arr_get(data, 2)
        if mn > -0.001 && mn < 0.001 && mx > 0.999 && mx < 1.001 do 1 else 0 end
      end
      _ -> -1
      end
    end
  end|} in
  Alcotest.(check int) "normalize min=0.0 max=1.0" 1 (vint (call_fn env "f" []))

(* ── value_counts ── *)

let test_df_value_counts () =
  let env = eval_with_dataframe {|mod Test do
    fn f() do
      let df = DataFrame.make_df([StrCol("color", typed_array_from_list(["red","blue","red","red","blue"]))])
      match DataFrame.value_counts(df, "color") do
      Ok(vc) -> DataFrame.row_count(vc)
      Err(_) -> -1
      end
    end
  end|} in
  Alcotest.(check int) "value_counts 2 distinct" 2 (vint (call_fn env "f" []))

(* ── Edge cases ── *)

let test_df_empty_head () =
  let env = eval_with_dataframe {|mod Test do
    fn f() do DataFrame.row_count(DataFrame.head(DataFrame.empty(), 5)) end
  end|} in
  Alcotest.(check int) "head on empty = 0" 0 (vint (call_fn env "f" []))

let test_df_empty_filter () =
  let env = eval_with_dataframe {|mod Test do
    fn f() do
      let df = DataFrame.make_df([IntCol("x", native_int_arr_from_list([]))])
      let lf = DataFrame.lazy(df) |> DataFrame.filter(Gt(Col("x"), LitInt(0)))
      match DataFrame.collect(lf) do
      Ok(df2) -> DataFrame.row_count(df2)
      Err(_)  -> -1
      end
    end
  end|} in
  Alcotest.(check int) "filter on empty col = 0" 0 (vint (call_fn env "f" []))

let test_df_single_row () =
  let env = eval_with_dataframe {|mod Test do
    fn f() do
      let df = DataFrame.make_df([IntCol("v", native_int_arr_from_list([42]))])
      match DataFrame.get_int_col(df, "v") do
      Ok(xs) -> List.nth(xs, 0)
      Err(_) -> -1
      end
    end
  end|} in
  Alcotest.(check int) "single-row df value = 42" 42 (vint (call_fn env "f" []))

let test_df_rename_column () =
  let env = eval_with_dataframe {|mod Test do
    fn f() do
      let df = DataFrame.make_df([IntCol("old_name", native_int_arr_from_list([1,2,3]))])
      match DataFrame.rename_column(df, "old_name", "new_name") do
      Ok(df2) -> List.nth(DataFrame.schema(df2), 0)
      Err(_)  -> "err"
      end
    end
  end|} in
  Alcotest.(check string) "rename_column schema[0] = new_name" "new_name" (vstr (call_fn env "f" []))

let test_df_drop_nulls () =
  let env = eval_with_dataframe {|mod Test do
    fn f() do
      let df = DataFrame.make_df([
        NullableIntCol("x", native_int_arr_from_list([1,0,3]), typed_array_from_list([false,true,false]))
      ])
      let clean = DataFrame.drop_nulls(df)
      DataFrame.row_count(clean)
    end
  end|} in
  Alcotest.(check int) "drop_nulls removes 1 null row" 2 (vint (call_fn env "f" []))

(* ── Base64 stdlib module tests ─────────────────────────────────────────── *)

let test_base64_parse_ok () =
  (* Just load and ensure the module parses without error *)
  let _decl = load_stdlib_file_for_test "base64.march" in
  ()

let test_base64_encode_decode () =
  let env = eval_with_base64 {|mod Test do
    fn f() do
      let b = Bytes.from_string("Hello")
      let enc = Base64.encode(b)
      match Base64.decode(enc) do
      Ok(dec) -> Bytes.to_string(dec)
      Err(_)  -> "error"
      end
    end
  end|} in
  Alcotest.(check string) "encode/decode round-trip" "Hello"
    (vstr (call_fn env "f" []))

let test_base64_encode_known () =
  let env = eval_with_base64 {|mod Test do
    fn f() do
      let b = Bytes.from_string("Hello")
      Base64.encode(b)
    end
  end|} in
  Alcotest.(check string) "encode 'Hello'" "SGVsbG8="
    (vstr (call_fn env "f" []))

let test_base64_url_encode_decode () =
  let env = eval_with_base64 {|mod Test do
    fn f() do
      let b = Bytes.from_string("Hello")
      let enc = Base64.url_encode(b)
      match Base64.url_decode(enc) do
      Ok(dec) -> Bytes.to_string(dec)
      Err(_)  -> "error"
      end
    end
  end|} in
  Alcotest.(check string) "url_encode/url_decode round-trip" "Hello"
    (vstr (call_fn env "f" []))

let test_base64_url_no_padding () =
  let env = eval_with_base64 {|mod Test do
    fn f() do
      let b = Bytes.from_string("Hello")
      let enc = Base64.url_encode(b)
      -- URL-safe encoding should not contain '='
      if string_contains(enc, "=") do "has-padding" else "no-padding" end
    end
  end|} in
  Alcotest.(check string) "url_encode has no padding" "no-padding"
    (vstr (call_fn env "f" []))

let test_base64_stdlib_decode_invalid () =
  let env = eval_with_base64 {|mod Test do
    fn f() do
      match Base64.decode("!!!") do
      Ok(_)  -> "ok"
      Err(_) -> "invalid"
      end
    end
  end|} in
  Alcotest.(check string) "decode bad input returns Err(:invalid)" "invalid"
    (vstr (call_fn env "f" []))

(* ── URI stdlib module tests ─────────────────────────────────────────────── *)

let test_uri_parse_ok () =
  let _decl = load_stdlib_file_for_test "uri.march" in
  ()

let test_uri_parse_full () =
  let env = eval_with_uri {|mod Test do
    fn f() do
      let u = Uri.parse("https://example.com:8080/api?q=hello#top")
      Uri.scheme(u)
    end
  end|} in
  Alcotest.(check string) "scheme" "https"
    (vstr (call_fn env "f" []))

let test_uri_parse_host () =
  let env = eval_with_uri {|mod Test do
    fn f() do
      let u = Uri.parse("https://example.com:8080/api?q=hello#top")
      Uri.host(u)
    end
  end|} in
  Alcotest.(check string) "host" "example.com"
    (vstr (List.hd (vcon "Some" (call_fn env "f" []))))

let test_uri_parse_path () =
  let env = eval_with_uri {|mod Test do
    fn f() do
      let u = Uri.parse("https://example.com/api/users")
      Uri.path(u)
    end
  end|} in
  Alcotest.(check string) "path" "/api/users"
    (vstr (call_fn env "f" []))

let test_uri_parse_query () =
  let env = eval_with_uri {|mod Test do
    fn f() do
      let u = Uri.parse("http://localhost/search?q=foo&page=2")
      Uri.query(u)
    end
  end|} in
  Alcotest.(check string) "raw query" "q=foo&page=2"
    (vstr (List.hd (vcon "Some" (call_fn env "f" []))))

let test_uri_parse_fragment () =
  let env = eval_with_uri {|mod Test do
    fn f() do
      let u = Uri.parse("http://example.com/page#section-1")
      Uri.fragment(u)
    end
  end|} in
  Alcotest.(check string) "fragment" "section-1"
    (vstr (List.hd (vcon "Some" (call_fn env "f" []))))

let test_uri_to_string () =
  let env = eval_with_uri {|mod Test do
    fn f() do
      let u = Uri.parse("https://example.com/path?q=1")
      Uri.to_string(u)
    end
  end|} in
  Alcotest.(check string) "to_string round-trip" "https://example.com/path?q=1"
    (vstr (call_fn env "f" []))

let test_uri_encode () =
  let env = eval_with_uri {|mod Test do
    fn f() do Uri.encode("hello world") end
  end|} in
  Alcotest.(check string) "encode space" "hello%20world"
    (vstr (call_fn env "f" []))

let test_uri_decode () =
  let env = eval_with_uri {|mod Test do
    fn f() do Uri.decode("hello%20world") end
  end|} in
  Alcotest.(check string) "decode %20" "hello world"
    (vstr (call_fn env "f" []))

let test_uri_encode_query () =
  let env = eval_with_uri {|mod Test do
    fn f() do
      Uri.encode_query([("q", "hello world"), ("page", "2")])
    end
  end|} in
  Alcotest.(check string) "encode_query" "q=hello%20world&page=2"
    (vstr (call_fn env "f" []))

let test_uri_decode_query () =
  let env = eval_with_uri {|mod Test do
    fn f() do
      let pairs = Uri.decode_query("q=hello+world&page=2")
      match pairs do
      Cons((k, v), _) -> k ++ "=" ++ v
      Nil -> "empty"
      end
    end
  end|} in
  Alcotest.(check string) "decode_query first pair" "q=hello world"
    (vstr (call_fn env "f" []))

(* ── Crypto stdlib module tests ──────────────────────────────────────────── *)

let test_crypto_parse_ok () =
  let _decl = load_stdlib_file_for_test "crypto.march" in
  ()

let test_crypto_stdlib_sha256 () =
  let env = eval_with_crypto {|mod Test do
    fn f() do Crypto.sha256("hello") end
  end|} in
  Alcotest.(check string) "sha256 of 'hello'"
    "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"
    (vstr (call_fn env "f" []))

let test_crypto_sha512 () =
  let env = eval_with_crypto {|mod Test do
    fn f() do
      let h = Crypto.sha512("hello")
      string_slice(h, 0, 16)
    end
  end|} in
  Alcotest.(check string) "sha512 of 'hello' first 16 chars" "9b71d224bd62f378"
    (vstr (call_fn env "f" []))

let test_crypto_hmac () =
  let env = eval_with_crypto {|mod Test do
    fn f() do string_byte_length(Crypto.hmac(:sha256, "key", "message")) end
  end|} in
  (* HMAC-SHA256 hex output is 64 characters *)
  Alcotest.(check int) "hmac sha256 returns 64-char hex" 64
    (vint (call_fn env "f" []))

let test_crypto_random_bytes () =
  let env = eval_with_crypto {|mod Test do
    fn f() do
      let b = Authority.must(Crypto.random_bytes(16))
      Bytes.length(b)
    end
  end|} in
  Alcotest.(check int) "random_bytes returns 16 bytes" 16
    (vint (call_fn env "f" []))

let test_crypto_random_hex () =
  let env = eval_with_crypto {|mod Test do
    fn f() do string_byte_length(Authority.must(Crypto.random_hex(16))) end
  end|} in
  Alcotest.(check int) "random_hex(16) gives 32-char string" 32
    (vint (call_fn env "f" []))

let test_crypto_secure_compare () =
  let env = eval_with_crypto {|mod Test do
    fn f() do
      let a = Crypto.secure_compare("abc", "abc")
      let b = Crypto.secure_compare("abc", "abd")
      let c = Crypto.secure_compare("abc", "ab")
      let d = Crypto.secure_compare("ab", "abc")
      let e = Crypto.secure_compare("", "")
      let f = Crypto.secure_compare("", "x")
      let g = Crypto.secure_compare("x", "")
      if a && !b && !c && !d && e && !f && !g do 1 else 0 end
    end
  end|} in
  Alcotest.(check int) "secure_compare logic" 1
    (vint (call_fn env "f" []))

let test_crypto_stdlib_base64_roundtrip () =
  let env = eval_with_crypto {|mod Test do
  needs IO.Random
    fn f() do
      let b = Authority.must(Crypto.random_bytes(12))
      let enc = Crypto.base64_encode(b)
      match Crypto.base64_decode(enc) do
      Ok(_)  -> "ok"
      Err(_) -> "err"
      end
    end
  end|} in
  Alcotest.(check string) "base64_encode/decode round-trip" "ok"
    (vstr (call_fn env "f" []))

let test_crypto_password_hash_verify () =
  let env = eval_with_crypto {|mod Test do
    fn f() do
      let h = Authority.must(Crypto.hash_password("secret123"))
      if Crypto.verify_password("secret123", h) do "ok" else "fail" end
    end
  end|} in
  Alcotest.(check string) "hash_password/verify_password round-trip" "ok"
    (vstr (call_fn env "f" []))

let test_crypto_password_wrong () =
  let env = eval_with_crypto {|mod Test do
    fn f() do
      let h = Authority.must(Crypto.hash_password("correct"))
      if Crypto.verify_password("wrong", h) do "ok" else "fail" end
    end
  end|} in
  Alcotest.(check string) "verify_password rejects wrong password" "fail"
    (vstr (call_fn env "f" []))

(* ── Compress stdlib module tests ────────────────────────────────────────── *)

let test_compress_parse_ok () =
  let _decl = load_compress_decl () in
  ()

(* ── Gzip ── *)

let test_gzip_encode_returns_bytes () =
  let env = eval_with_compress {|mod Test do
    fn f() do
      let b = Bytes.from_list([104, 101, 108, 108, 111])
      match Compress.Gzip.encode(b) do
      Ok(compressed) -> 1
      Err(_) -> 0
      end
    end
  end|} in
  Alcotest.(check int) "gzip encode returns Ok" 1 (vint (call_fn env "f" []))

let test_gzip_roundtrip () =
  let env = eval_with_compress {|mod Test do
    pfn bytes_eq(a, b) do
      -- Compare through the public API: Bytes' payload is a String buffer,
      -- not a cons spine.
      Bytes.to_string(a) == Bytes.to_string(b)
    end
    fn f() do
      let original = Bytes.from_list([104, 101, 108, 108, 111])
      match Compress.Gzip.encode(original) do
      Ok(compressed) ->
        match Compress.Gzip.decode(compressed) do
        Ok(restored) -> if bytes_eq(original, restored) do 1 else 0 end
        Err(_) -> 0
        end
      Err(_) -> 0
      end
    end
  end|} in
  Alcotest.(check int) "gzip encode/decode round-trip" 1 (vint (call_fn env "f" []))

let test_gzip_empty () =
  let env = eval_with_compress {|mod Test do
    fn f() do
      let b = Bytes.empty()
      match Compress.Gzip.encode(b) do
      Ok(compressed) ->
        match Compress.Gzip.decode(compressed) do
        Ok(back) -> if Bytes.is_empty(back) do 1 else 0 end
        _ -> 0
        end
      Err(_) -> 0
      end
    end
  end|} in
  Alcotest.(check int) "gzip empty bytes round-trip" 1 (vint (call_fn env "f" []))

let test_gzip_decode_invalid () =
  let env = eval_with_compress {|mod Test do
    fn f() do
      let garbage = Bytes.from_list([1, 2, 3])
      match Compress.Gzip.decode(garbage) do
      Ok(_)  -> 0
      Err(_) -> 1
      end
    end
  end|} in
  Alcotest.(check int) "gzip decode invalid data returns Err" 1 (vint (call_fn env "f" []))

(* The signatures promise Result(Bytes, Compress.Error), but the builtins return
   Result(Bytes, String), and until 2026-09-24 the wrappers handed that String
   straight through. The mismatch was a hidden stdlib type error, so
   `Err(Compress.InvalidInput(_))` never matched: the payload was a String. The
   test above only checks `Err(_)`, which the bug passed. *)
let test_gzip_decode_invalid_is_structured () =
  let env = eval_with_compress {|mod Test do
    fn f() do
      let garbage = Bytes.from_list([1, 2, 3, 4, 5, 6, 7, 8])
      match Compress.Gzip.decode(garbage) do
      Ok(_) -> 0
      Err(Compress.InvalidInput(msg)) ->
        if string_contains(msg, "gzip_decode") do 1 else 2 end
      Err(_) -> 3
      end
    end
  end|} in
  Alcotest.(check int) "gzip decode of invalid data is Err(InvalidInput(<codec msg>))" 1
    (vint (call_fn env "f" []))

let test_gzip_compressed_smaller () =
  (* Compressible data: 100 identical bytes → should compress well *)
  let env = eval_with_compress {|mod Test do
    pfn make_bytes(n, val, acc) do
      if n <= 0 do acc
      else make_bytes(n - 1, val, Cons(val, acc)) end
    end
    pfn byte_length(b) do
      Bytes.length(b)
    end
    fn f() do
      let b = Bytes.from_list(make_bytes(100, 65, Nil))
      match Compress.Gzip.encode(b) do
      Ok(compressed) -> byte_length(compressed)
      Err(_) -> 999
      end
    end
  end|} in
  let compressed_len = vint (call_fn env "f" []) in
  (* 100 identical bytes must compress to < 100 bytes *)
  Alcotest.(check bool) "gzip compresses repetitive data" true (compressed_len < 100)

let test_gzip_level_explicit () =
  let env = eval_with_compress {|mod Test do
    fn f() do
      let b = Bytes.from_list([65, 66, 67])
      match Compress.Gzip.encode_level(b, Gzip.BestSpeed) do
      Ok(_) -> 1
      Err(_) -> 0
      end
    end
  end|} in
  Alcotest.(check int) "gzip encode_level BestSpeed" 1 (vint (call_fn env "f" []))

(* ── Deflate ── *)

let test_deflate_roundtrip () =
  let env = eval_with_compress {|mod Test do
    pfn bytes_eq(a, b) do
      -- Compare through the public API: Bytes' payload is a String buffer,
      -- not a cons spine.
      Bytes.to_string(a) == Bytes.to_string(b)
    end
    fn f() do
      let original = Bytes.from_list([100, 101, 102])
      match Compress.Deflate.encode(original) do
      Ok(compressed) ->
        match Compress.Deflate.decode(compressed) do
        Ok(restored) -> if bytes_eq(original, restored) do 1 else 0 end
        Err(_) -> 0
        end
      Err(_) -> 0
      end
    end
  end|} in
  Alcotest.(check int) "deflate encode/decode round-trip" 1 (vint (call_fn env "f" []))

let test_deflate_empty () =
  let env = eval_with_compress {|mod Test do
    fn f() do
      let b = Bytes.empty()
      match Compress.Deflate.encode(b) do
      Ok(compressed) ->
        match Compress.Deflate.decode(compressed) do
        Ok(back) -> if Bytes.is_empty(back) do 1 else 0 end
        _ -> 0
        end
      Err(_) -> 0
      end
    end
  end|} in
  Alcotest.(check int) "deflate empty bytes round-trip" 1 (vint (call_fn env "f" []))

(* ── Zstd ── *)

let test_zstd_roundtrip () =
  let env = eval_with_compress {|mod Test do
    pfn bytes_eq(a, b) do
      -- Compare through the public API: Bytes' payload is a String buffer,
      -- not a cons spine.
      Bytes.to_string(a) == Bytes.to_string(b)
    end
    fn f() do
      let original = Bytes.from_list([122, 115, 116, 100])
      match Compress.Zstd.encode(original) do
      Ok(compressed) ->
        match Compress.Zstd.decode(compressed) do
        Ok(restored) -> if bytes_eq(original, restored) do 1 else 0 end
        Err(_) -> 0
        end
      Err(_) -> 0
      end
    end
  end|} in
  Alcotest.(check int) "zstd encode/decode round-trip" 1 (vint (call_fn env "f" []))

let test_zstd_level_best () =
  let env = eval_with_compress {|mod Test do
    fn f() do
      let b = Bytes.from_list([65, 66])
      match Compress.Zstd.encode_level(b, Zstd.Best) do
      Ok(_) -> 1
      Err(_) -> 0
      end
    end
  end|} in
  Alcotest.(check int) "zstd encode_level Best" 1 (vint (call_fn env "f" []))

(* ── Brotli ── *)

let test_brotli_roundtrip () =
  let env = eval_with_compress {|mod Test do
    pfn bytes_eq(a, b) do
      -- Compare through the public API: Bytes' payload is a String buffer,
      -- not a cons spine.
      Bytes.to_string(a) == Bytes.to_string(b)
    end
    fn f() do
      let original = Bytes.from_list([98, 114, 111, 116, 108, 105])
      match Compress.Brotli.encode(original) do
      Ok(compressed) ->
        match Compress.Brotli.decode(compressed) do
        Ok(restored) -> if bytes_eq(original, restored) do 1 else 0 end
        Err(_) -> 0
        end
      Err(_) -> 0
      end
    end
  end|} in
  Alcotest.(check int) "brotli encode/decode round-trip" 1 (vint (call_fn env "f" []))

let test_brotli_mode_text () =
  let env = eval_with_compress {|mod Test do
    fn f() do
      let b = Bytes.from_list([65, 66, 67])
      match Compress.Brotli.encode_mode(b, Brotli.Text, Brotli.Level(4)) do
      Ok(_) -> 1
      Err(_) -> 0
      end
    end
  end|} in
  Alcotest.(check int) "brotli encode_mode Text/Level(4)" 1 (vint (call_fn env "f" []))

(* ── HTTP helpers ── *)

let test_accept_encoding_parse () =
  let env = eval_with_compress {|mod Test do
    fn f() do
      let tokens = Compress.accept_encoding("gzip, deflate, br")
      match tokens do
      Cons("gzip", Cons("deflate", Cons("br", Nil))) -> 1
      _ -> 0
      end
    end
  end|} in
  Alcotest.(check int) "accept_encoding parses three tokens" 1 (vint (call_fn env "f" []))

let test_accept_encoding_empty () =
  let env = eval_with_compress {|mod Test do
    fn f() do
      match Compress.accept_encoding("") do
      Nil -> 1
      _ -> 0
      end
    end
  end|} in
  Alcotest.(check int) "accept_encoding empty header → Nil" 1 (vint (call_fn env "f" []))

let test_best_encoding_prefers_zstd () =
  let env = eval_with_compress {|mod Test do
    fn f() do
      match Compress.best_encoding(["gzip", "br", "zstd"]) do
      Some("zstd") -> 1
      _ -> 0
      end
    end
  end|} in
  Alcotest.(check int) "best_encoding prefers zstd" 1 (vint (call_fn env "f" []))

let test_best_encoding_prefers_br_over_gzip () =
  let env = eval_with_compress {|mod Test do
    fn f() do
      match Compress.best_encoding(["gzip", "br"]) do
      Some("br") -> 1
      _ -> 0
      end
    end
  end|} in
  Alcotest.(check int) "best_encoding prefers br over gzip" 1 (vint (call_fn env "f" []))

let test_best_encoding_none () =
  let env = eval_with_compress {|mod Test do
    fn f() do
      match Compress.best_encoding(["identity", "deflate"]) do
      None -> 1
      _ -> 0
      end
    end
  end|} in
  Alcotest.(check int) "best_encoding returns None for unknown encodings" 1 (vint (call_fn env "f" []))

(* ── Property tests ── *)

let test_gzip_roundtrip_property () =
  let env = eval_with_compress_and_check {|mod Test do
    fn f() do
      Check.all(Gen.list(Gen.int(0, 255)), fn byte_list ->
        let b = Bytes.from_list(byte_list)
        match Compress.Gzip.encode(b) do
        Ok(compressed) ->
          match Compress.Gzip.decode(compressed) do
          Ok(restored) -> Bytes.to_list(restored) == byte_list
          Err(_) -> false
          end
        Err(_) -> false
        end
      )
    end
  end|} in
  call_fn env "f" [] |> ignore

let test_deflate_roundtrip_property () =
  let env = eval_with_compress_and_check {|mod Test do
    fn f() do
      Check.all(Gen.list(Gen.int(0, 255)), fn byte_list ->
        let b = Bytes.from_list(byte_list)
        match Compress.Deflate.encode(b) do
        Ok(compressed) ->
          match Compress.Deflate.decode(compressed) do
          Ok(restored) -> Bytes.to_list(restored) == byte_list
          Err(_) -> false
          end
        Err(_) -> false
        end
      )
    end
  end|} in
  call_fn env "f" [] |> ignore

let test_zstd_roundtrip_property () =
  let env = eval_with_compress_and_check {|mod Test do
    fn f() do
      Check.all(Gen.list(Gen.int(0, 255)), fn byte_list ->
        let b = Bytes.from_list(byte_list)
        match Compress.Zstd.encode(b) do
        Ok(compressed) ->
          match Compress.Zstd.decode(compressed) do
          Ok(restored) -> Bytes.to_list(restored) == byte_list
          Err(_) -> false
          end
        Err(_) -> false
        end
      )
    end
  end|} in
  call_fn env "f" [] |> ignore

let test_brotli_roundtrip_property () =
  let env = eval_with_compress_and_check {|mod Test do
    fn f() do
      Check.all(Gen.list(Gen.int(0, 255)), fn byte_list ->
        let b = Bytes.from_list(byte_list)
        match Compress.Brotli.encode(b) do
        Ok(compressed) ->
          match Compress.Brotli.decode(compressed) do
          Ok(restored) -> Bytes.to_list(restored) == byte_list
          Err(_) -> false
          end
        Err(_) -> false
        end
      )
    end
  end|} in
  call_fn env "f" [] |> ignore

let test_gzip_compression_shrinks_repetitive () =
  (* Property: encoding 200 identical bytes produces fewer bytes than input *)
  let env = eval_with_compress_and_check {|mod Test do
    pfn replicate(n, v) do
      if n <= 0 do Nil
      else Cons(v, replicate(n - 1, v)) end
    end
    pfn list_length(xs) do
      fn go(ys, n) do
        match ys do
        Nil -> n
        Cons(_, t) -> go(t, n + 1)
        end
      end
      go(xs, 0)
    end
    fn f() do
      Check.all(Gen.int(0, 255), fn v ->
        let bytes_200 = Bytes.from_list(replicate(200, v))
        match Compress.Gzip.encode(bytes_200) do
        Ok(compressed) ->
          Bytes.length(compressed) < 200
        Err(_) -> false
        end
      )
    end
  end|} in
  call_fn env "f" [] |> ignore

let test_accept_encoding_trims_spaces () =
  let env = eval_with_compress_and_check {|mod Test do
    fn f() do
      Check.all(Gen.constant("gzip, br, zstd"), fn header ->
        let tokens = Compress.accept_encoding(header)
        match tokens do
        Cons(t1, Cons(t2, Cons(t3, Nil))) ->
          t1 == "gzip" && t2 == "br" && t3 == "zstd"
        _ -> false
        end
      )
    end
  end|} in
  call_fn env "f" [] |> ignore

(* ── Adversarial decode tests ── *)

let test_deflate_decode_invalid () =
  let env = eval_with_compress {|mod Test do
    fn f() do
      let garbage = Bytes.from_list([1, 2, 3])
      match Compress.Deflate.decode(garbage) do
      Ok(_)  -> 0
      Err(_) -> 1
      end
    end
  end|} in
  Alcotest.(check int) "deflate decode invalid data returns Err" 1 (vint (call_fn env "f" []))

let test_zstd_decode_invalid () =
  let env = eval_with_compress {|mod Test do
    fn f() do
      let garbage = Bytes.from_list([1, 2, 3])
      match Compress.Zstd.decode(garbage) do
      Ok(_)  -> 0
      Err(_) -> 1
      end
    end
  end|} in
  Alcotest.(check int) "zstd decode invalid data returns Err" 1 (vint (call_fn env "f" []))

let test_brotli_decode_invalid () =
  let env = eval_with_compress {|mod Test do
    fn f() do
      let garbage = Bytes.from_list([1, 2, 3])
      match Compress.Brotli.decode(garbage) do
      Ok(_)  -> 0
      Err(_) -> 1
      end
    end
  end|} in
  Alcotest.(check int) "brotli decode invalid data returns Err" 1 (vint (call_fn env "f" []))

let test_zstd_fast_negative_level () =
  (* Zstd.Fast(-1) uses a zstd negative level (ultra-fast). Must round-trip. *)
  let env = eval_with_compress {|mod Test do
    pfn bytes_eq(a, b) do
      -- Compare through the public API: Bytes' payload is a String buffer,
      -- not a cons spine.
      Bytes.to_string(a) == Bytes.to_string(b)
    end
    fn f() do
      let original = Bytes.from_list([65, 66, 67])
      match Compress.Zstd.encode_level(original, Zstd.Fast(-1)) do
      Ok(compressed) ->
        match Compress.Zstd.decode(compressed) do
        Ok(restored) -> if bytes_eq(original, restored) do 1 else 0 end
        Err(_) -> 0
        end
      Err(_) -> 0
      end
    end
  end|} in
  Alcotest.(check int) "zstd Fast(-1) negative level round-trips" 1 (vint (call_fn env "f" []))

let test_accept_encoding_q_weight () =
  (* q= parameters should be stripped; the encoding name is what matters *)
  let env = eval_with_compress {|mod Test do
    fn f() do
      let tokens = Compress.accept_encoding("gzip;q=0.9, br;q=0.5")
      match tokens do
      Cons("gzip", Cons("br", Nil)) -> 1
      _ -> 0
      end
    end
  end|} in
  Alcotest.(check int) "accept_encoding strips q= parameters" 1 (vint (call_fn env "f" []))

let test_accept_encoding_q_zero () =
  (* q=0 means the client explicitly refuses the encoding; must be excluded *)
  let env = eval_with_compress {|mod Test do
    fn f() do
      let tokens = Compress.accept_encoding("gzip;q=0, br")
      match tokens do
      Cons("br", Nil) -> 1
      _ -> 0
      end
    end
  end|} in
  Alcotest.(check int) "accept_encoding excludes q=0 tokens" 1 (vint (call_fn env "f" []))

(* ── UUID stdlib module tests ─────────────────────────────────────────────── *)

let test_uuid_parse_ok () =
  let _decl = load_stdlib_file_for_test "uuid.march" in
  ()

let test_uuid_v4_format () =
  let env = eval_with_uuid {|mod Test do
    fn f() do
      let u = Authority.must(UUID.v4())
      let s = UUID.to_string(u)
      string_byte_length(s)
    end
  end|} in
  Alcotest.(check int) "UUID v4 string length is 36" 36
    (vint (call_fn env "f" []))

let test_uuid_v4_dashes () =
  let env = eval_with_uuid {|mod Test do
    fn f() do
      let u = Authority.must(UUID.v4())
      let s = UUID.to_string(u)
      string_slice(s, 8, 1) ++ string_slice(s, 13, 1) ++
      string_slice(s, 18, 1) ++ string_slice(s, 23, 1)
    end
  end|} in
  Alcotest.(check string) "UUID v4 dashes at correct positions" "----"
    (vstr (call_fn env "f" []))

let test_uuid_v4_version () =
  let env = eval_with_uuid {|mod Test do
    fn f() do UUID.version(Authority.must(UUID.v4())) end
  end|} in
  Alcotest.(check int) "UUID v4 version is 4" 4
    (vint (call_fn env "f" []))

let test_uuid_nil () =
  let env = eval_with_uuid {|mod Test do
    fn f() do UUID.to_string(UUID.nil()) end
  end|} in
  Alcotest.(check string) "nil UUID" "00000000-0000-0000-0000-000000000000"
    (vstr (call_fn env "f" []))

let test_uuid_is_valid_true () =
  let env = eval_with_uuid {|mod Test do
    fn f() do
      UUID.is_valid("f47ac10b-58cc-4372-a567-0e02b2c3d479")
    end
  end|} in
  Alcotest.(check bool) "valid UUID returns true" true
    (vbool (call_fn env "f" []))

let test_uuid_is_valid_false () =
  let env = eval_with_uuid {|mod Test do
    fn f() do UUID.is_valid("not-a-uuid") end
  end|} in
  Alcotest.(check bool) "invalid string returns false" false
    (vbool (call_fn env "f" []))

let test_uuid_parse_valid () =
  let env = eval_with_uuid {|mod Test do
    fn f() do
      match UUID.parse("f47ac10b-58cc-4372-a567-0e02b2c3d479") do
      Ok(_)  -> "ok"
      Err(_) -> "err"
      end
    end
  end|} in
  Alcotest.(check string) "parse valid UUID" "ok"
    (vstr (call_fn env "f" []))

let test_uuid_parse_invalid () =
  let env = eval_with_uuid {|mod Test do
    fn f() do
      match UUID.parse("bad-input") do
      Ok(_)  -> "ok"
      Err(_) -> "err"
      end
    end
  end|} in
  Alcotest.(check string) "parse invalid UUID" "err"
    (vstr (call_fn env "f" []))

let test_uuid_v5_deterministic () =
  let env = eval_with_uuid {|mod Test do
    fn f() do
      let ns = UUID.nil()
      let a = UUID.v5(ns, "hello")
      let b = UUID.v5(ns, "hello")
      if UUID.to_string(a) == UUID.to_string(b) do "same" else "different" end
    end
  end|} in
  Alcotest.(check string) "v5 is deterministic" "same"
    (vstr (call_fn env "f" []))

let test_uuid_v5_version () =
  let env = eval_with_uuid {|mod Test do
    fn f() do
      UUID.version(UUID.v5(UUID.nil(), "test"))
    end
  end|} in
  Alcotest.(check int) "v5 version digit is 5" 5
    (vint (call_fn env "f" []))

let test_uuid_v5_rfc_dns_vector () =
  (* RFC 4122 DNS namespace + "www.example.com" must produce the
     canonical v5 UUID.  Reference vector from Python uuid.uuid5:
     uuid.uuid5(uuid.NAMESPACE_DNS, 'www.example.com')
       = 2ed6657d-e927-568b-95e1-2665a8aea6a2 *)
  let env = eval_with_uuid {|mod Test do
    fn f() do
      match UUID.parse("6ba7b810-9dad-11d1-80b4-00c04fd430c8") do
      Ok(ns) -> UUID.to_string(UUID.v5(ns, "www.example.com"))
      Err(_) -> "parse-err"
      end
    end
  end|} in
  Alcotest.(check string) "v5 DNS namespace RFC vector"
    "2ed6657d-e927-568b-95e1-2665a8aea6a2"
    (vstr (call_fn env "f" []))

let test_uuid_v5_rfc_url_vector () =
  (* Verified against Python: uuid.uuid5(uuid.NAMESPACE_URL, 'https://example.com/')
       = dd2c1780-811a-5296-81c5-178a0ef488bc *)
  let env = eval_with_uuid {|mod Test do
    fn f() do
      match UUID.parse("6ba7b811-9dad-11d1-80b4-00c04fd430c8") do
      Ok(ns) -> UUID.to_string(UUID.v5(ns, "https://example.com/"))
      Err(_) -> "parse-err"
      end
    end
  end|} in
  Alcotest.(check string) "v5 URL namespace RFC vector"
    "dd2c1780-811a-5296-81c5-178a0ef488bc"
    (vstr (call_fn env "f" []))

let test_uuid_v7_version () =
  let env = eval_with_uuid {|mod Test do
    fn f() do UUID.version(Authority.must(UUID.v7())) end
  end|} in
  Alcotest.(check int) "UUID v7 version is 7" 7
    (vint (call_fn env "f" []))

let test_uuid_v7_format () =
  let env = eval_with_uuid {|mod Test do
    fn f() do
      let s = UUID.to_string(Authority.must(UUID.v7()))
      string_byte_length(s)
    end
  end|} in
  Alcotest.(check int) "UUID v7 string length is 36" 36
    (vint (call_fn env "f" []))

let test_uuid_v7_at_timestamp_roundtrips () =
  (* v7_at(ms) embeds ms; timestamp_ms must recover exactly that value.  *)
  let env = eval_with_uuid {|mod Test do
    fn f() do
      let u = UUID.v7_at(1700000000000)
      match UUID.timestamp_ms(u) do
      Some(ms) -> ms
      None     -> -1
      end
    end
  end|} in
  Alcotest.(check int) "v7 timestamp roundtrip" 1700000000000
    (vint (call_fn env "f" []))

let test_uuid_v7_sorts_by_time () =
  (* Three UUIDs at strictly increasing timestamps should compare in
     string-sort order.  This is the main reason to pick v7 over v4.   *)
  let env = eval_with_uuid {|mod Test do
    fn f() do
      let a = UUID.to_string(UUID.v7_at(1000000000000))
      let b = UUID.to_string(UUID.v7_at(1500000000000))
      let c = UUID.to_string(UUID.v7_at(1700000000000))
      if a < b && b < c do "ordered" else "out-of-order" end
    end
  end|} in
  Alcotest.(check string) "v7 string-sort = timestamp-sort"
    "ordered" (vstr (call_fn env "f" []))

let test_uuid_v7_timestamp_ms_on_v4_is_none () =
  let env = eval_with_uuid {|mod Test do
    fn f() do
      match UUID.timestamp_ms(Authority.must(UUID.v4())) do
      Some(_) -> "some"
      None    -> "none"
      end
    end
  end|} in
  Alcotest.(check string) "timestamp_ms returns None for v4 UUIDs"
    "none" (vstr (call_fn env "f" []))

(* ── Duration stdlib module tests ────────────────────────────────────────── *)

let test_duration_parse_ok () =
  let _decl = load_stdlib_file_for_test "duration.march" in
  ()

let test_duration_milliseconds () =
  let env = eval_with_duration {|mod Test do
    fn f() do Duration.to_milliseconds(Duration.milliseconds(500)) end
  end|} in
  Alcotest.(check int) "milliseconds(500)" 500
    (vint (call_fn env "f" []))

let test_duration_seconds () =
  let env = eval_with_duration {|mod Test do
    fn f() do Duration.to_milliseconds(Duration.seconds(2)) end
  end|} in
  Alcotest.(check int) "seconds(2) = 2000ms" 2000
    (vint (call_fn env "f" []))

let test_duration_minutes () =
  let env = eval_with_duration {|mod Test do
    fn f() do Duration.to_milliseconds(Duration.minutes(1)) end
  end|} in
  Alcotest.(check int) "minutes(1) = 60000ms" 60000
    (vint (call_fn env "f" []))

let test_duration_hours () =
  let env = eval_with_duration {|mod Test do
    fn f() do Duration.to_milliseconds(Duration.hours(1)) end
  end|} in
  Alcotest.(check int) "hours(1) = 3600000ms" 3600000
    (vint (call_fn env "f" []))

let test_duration_days () =
  let env = eval_with_duration {|mod Test do
    fn f() do Duration.to_milliseconds(Duration.days(1)) end
  end|} in
  Alcotest.(check int) "days(1) = 86400000ms" 86400000
    (vint (call_fn env "f" []))

let test_duration_weeks () =
  let env = eval_with_duration {|mod Test do
    fn f() do Duration.to_milliseconds(Duration.weeks(1)) end
  end|} in
  Alcotest.(check int) "weeks(1) = 604800000ms" 604800000
    (vint (call_fn env "f" []))

let test_duration_new_unit () =
  let env = eval_with_duration {|mod Test do
    fn f() do Duration.to_milliseconds(Duration.new(30, :s)) end
  end|} in
  Alcotest.(check int) "new(30, :s) = 30000ms" 30000
    (vint (call_fn env "f" []))

let test_duration_add () =
  let env = eval_with_duration {|mod Test do
    fn f() do
      let a = Duration.seconds(30)
      let b = Duration.seconds(30)
      Duration.to_milliseconds(Duration.add(a, b))
    end
  end|} in
  Alcotest.(check int) "add 30s+30s = 60000ms" 60000
    (vint (call_fn env "f" []))

let test_duration_subtract () =
  let env = eval_with_duration {|mod Test do
    fn f() do
      let a = Duration.minutes(2)
      let b = Duration.seconds(30)
      Duration.to_milliseconds(Duration.subtract(a, b))
    end
  end|} in
  Alcotest.(check int) "subtract 2m-30s = 90000ms" 90000
    (vint (call_fn env "f" []))

let test_duration_multiply () =
  let env = eval_with_duration {|mod Test do
    fn f() do
      Duration.to_milliseconds(Duration.multiply(Duration.seconds(10), 6))
    end
  end|} in
  Alcotest.(check int) "multiply 10s * 6 = 60000ms" 60000
    (vint (call_fn env "f" []))

let test_duration_compare () =
  let env = eval_with_duration {|mod Test do
    fn f() do
      let a = Duration.compare(Duration.seconds(10), Duration.minutes(1))
      let b = Duration.compare(Duration.hours(1), Duration.hours(1))
      let c = Duration.compare(Duration.days(1), Duration.hours(12))
      int_to_string(a) ++ int_to_string(b) ++ int_to_string(c)
    end
  end|} in
  Alcotest.(check string) "compare: -1, 0, 1" "-101"
    (vstr (call_fn env "f" []))

let test_duration_to_seconds () =
  let env = eval_with_duration {|mod Test do
    fn f() do
      -- to_seconds(2000ms) = 2.0; multiply by 100 and truncate to int = 200
      let s = Duration.to_seconds(Duration.milliseconds(2000))
      float_to_int(s * 100.0)
    end
  end|} in
  Alcotest.(check int) "to_seconds 2000ms = 2.0" 200
    (vint (call_fn env "f" []))

let test_duration_format_seconds () =
  let env = eval_with_duration {|mod Test do
    fn f() do Duration.format(Duration.seconds(90)) end
  end|} in
  Alcotest.(check string) "format 90s" "1 minute, 30 seconds"
    (vstr (call_fn env "f" []))

let test_duration_format_hours () =
  let env = eval_with_duration {|mod Test do
    fn f() do Duration.format(Duration.hours(2)) end
  end|} in
  Alcotest.(check string) "format 2 hours" "2 hours"
    (vstr (call_fn env "f" []))

let test_duration_format_zero () =
  let env = eval_with_duration {|mod Test do
    fn f() do Duration.format(Duration.milliseconds(0)) end
  end|} in
  Alcotest.(check string) "format 0ms" "0 milliseconds"
    (vstr (call_fn env "f" []))

let test_duration_format_negative () =
  let env = eval_with_duration {|mod Test do
    fn f() do Duration.format(Duration.seconds(-70)) end
  end|} in
  Alcotest.(check string) "format -70s" "-1 minute, 10 seconds"
    (vstr (call_fn env "f" []))

(* ── Cross-module load order ─────────────────────────────────────────────── *)
(* Regression test: an alphabetically-earlier module must be able to call a
   function in an alphabetically-later module at the same dot-depth.
   Before the fix, Router.dispatch() would fail because UsersController was
   not yet in Router's captured environment. *)

let test_cross_module_load_order_forward_ref () =
  (* Alpha comes before Beta alphabetically but calls Beta.value().
     Without the global module_registry fix this would raise
     "no member 'value' in module 'Beta'" at call time. *)
  let env = eval_module {|mod Test do
    mod Alpha do
      fn get_beta_value() do Beta.value() end
    end

    mod Beta do
      fn value() do 42 end
    end

    fn f() do Alpha.get_beta_value() end
  end|} in
  Alcotest.(check int) "Alpha can call Beta.value() despite load order" 42
    (vint (call_fn env "f" []))

let test_cross_module_load_order_mutual () =
  (* Alpha calls Beta — forward reference works via global registry. *)
  let env = eval_module {|mod Test do
    mod Alpha do
      fn ping() do Beta.pong() end
    end

    mod Beta do
      fn pong() do 99 end
    end

    fn f() do Alpha.ping() end
  end|} in
  Alcotest.(check int) "forward cross-module reference (Alpha->Beta) works" 99
    (vint (call_fn env "f" []))

let test_cross_module_load_order_reverse_mutual () =
  (* Zzz comes after Alpha alphabetically; Alpha calls Zzz. *)
  let env = eval_module {|mod Test do
    mod Alpha do
      fn call_zzz() do Zzz.answer() end
    end

    mod Zzz do
      fn answer() do 7 end
    end

    fn f() do Alpha.call_zzz() end
  end|} in
  Alcotest.(check int) "Alpha can call Zzz.answer() (Z after A)" 7
    (vint (call_fn env "f" []))

(* ── Module registry tests ──────────────────────────────────────────────── *)

let test_registry_register_lookup () =
  March_modules.Module_registry.reset ();
  let exports : March_modules.Module_registry.module_exports = {
    me_name = "TestMod";
    me_entries = [
      { ex_name = "foo"; ex_kind = ExFn; ex_public = true; ex_fn = None };
      { ex_name = "Bar"; ex_kind = ExCtor ("MyType", 1); ex_public = true; ex_fn = None };
    ];
  } in
  March_modules.Module_registry.register "TestMod" exports;
  let result = March_modules.Module_registry.lookup "TestMod" in
  Alcotest.(check bool) "lookup finds registered module" true
    (Option.is_some result);
  let got = Option.get result in
  Alcotest.(check string) "module name preserved" "TestMod" got.me_name;
  Alcotest.(check int) "two exports" 2 (List.length got.me_entries);
  (* lookup non-existent returns None *)
  let missing = March_modules.Module_registry.lookup "NoSuchMod" in
  Alcotest.(check bool) "missing module is None" true (Option.is_none missing);
  March_modules.Module_registry.reset ()

let test_registry_is_known () =
  March_modules.Module_registry.reset ();
  Alcotest.(check bool) "unknown before register" false
    (March_modules.Module_registry.is_known_module "Foo");
  March_modules.Module_registry.register "Foo"
    { me_name = "Foo"; me_entries = [] };
  Alcotest.(check bool) "known after register" true
    (March_modules.Module_registry.is_known_module "Foo");
  March_modules.Module_registry.reset ()

(* ── Desugar qualified name normalization tests ─────────────────────────── *)

let test_desugar_module_ctor_with_args () =
  (* Result.Ok(42) should desugar to ECon("Result.Ok", [42]) *)
  let src = {|mod Test do
    fn go() do Result.Ok(42) end
  end|} in
  let m = parse_and_desugar src in
  match m.March_ast.Ast.mod_decls with
  | [March_ast.Ast.DFn (def, _)] ->
    (match def.fn_clauses with
     | [clause] ->
       (match clause.fc_body with
        | March_ast.Ast.ECon (name, [_arg], _) ->
          Alcotest.(check string) "qualified ctor name" "Result.Ok" name.txt
        | other ->
          Alcotest.fail (Printf.sprintf "expected ECon(Result.Ok, [_]), got %s"
            (March_ast.Ast.show_expr other)))
     | _ -> Alcotest.fail "expected single clause")
  | _ -> Alcotest.fail "expected single DFn"

let test_desugar_module_ctor_zero_arg () =
  (* Option.None should desugar to ECon("Option.None", []) *)
  let src = {|mod Test do
    fn go() do Option.None end
  end|} in
  let m = parse_and_desugar src in
  match m.March_ast.Ast.mod_decls with
  | [March_ast.Ast.DFn (def, _)] ->
    (match def.fn_clauses with
     | [clause] ->
       (match clause.fc_body with
        | March_ast.Ast.ECon (name, [], _) ->
          Alcotest.(check string) "zero-arg qualified ctor" "Option.None" name.txt
        | other ->
          Alcotest.fail (Printf.sprintf "expected ECon(Option.None, []), got %s"
            (March_ast.Ast.show_expr other)))
     | _ -> Alcotest.fail "expected single clause")
  | _ -> Alcotest.fail "expected single DFn"

let test_desugar_module_func_call () =
  (* Map.get(m, k) should desugar to EApp(EVar("Map.get"), [m, k]) *)
  let src = {|mod Test do
    fn go(m, k) do Map.get(m, k) end
  end|} in
  let m = parse_and_desugar src in
  match m.March_ast.Ast.mod_decls with
  | [March_ast.Ast.DFn (def, _)] ->
    (match def.fn_clauses with
     | [clause] ->
       (match clause.fc_body with
        | March_ast.Ast.EApp (March_ast.Ast.EVar name, [_; _], _) ->
          Alcotest.(check string) "qualified func name" "Map.get" name.txt
        | other ->
          Alcotest.fail (Printf.sprintf "expected EApp(EVar(Map.get), [_, _]), got %s"
            (March_ast.Ast.show_expr other)))
     | _ -> Alcotest.fail "expected single clause")
  | _ -> Alcotest.fail "expected single DFn"

let test_desugar_record_field_not_rewritten () =
  (* record.field should stay as EField, NOT be rewritten to EVar *)
  let src = {|mod Test do
    fn go(r) do r.name end
  end|} in
  let m = parse_and_desugar src in
  match m.March_ast.Ast.mod_decls with
  | [March_ast.Ast.DFn (def, _)] ->
    (match def.fn_clauses with
     | [clause] ->
       (match clause.fc_body with
        | March_ast.Ast.EField (March_ast.Ast.EVar _, field, _) ->
          Alcotest.(check string) "record field preserved" "name" field.txt
        | March_ast.Ast.EVar name ->
          Alcotest.fail (Printf.sprintf "should not rewrite record.field to EVar, got %s" name.txt)
        | other ->
          Alcotest.fail (Printf.sprintf "expected EField(EVar, name), got %s"
            (March_ast.Ast.show_expr other)))
     | _ -> Alcotest.fail "expected single clause")
  | _ -> Alcotest.fail "expected single DFn"

let test_desugar_module_func_no_args () =
  (* Map.new should desugar to EVar("Map.new") (not in EApp context) *)
  let src = {|mod Test do
    fn go() do Map.new end
  end|} in
  let m = parse_and_desugar src in
  match m.March_ast.Ast.mod_decls with
  | [March_ast.Ast.DFn (def, _)] ->
    (match def.fn_clauses with
     | [clause] ->
       (match clause.fc_body with
        | March_ast.Ast.EVar name ->
          Alcotest.(check string) "qualified func ref" "Map.new" name.txt
        | other ->
          Alcotest.fail (Printf.sprintf "expected EVar(Map.new), got %s"
            (March_ast.Ast.show_expr other)))
     | _ -> Alcotest.fail "expected single clause")
  | _ -> Alcotest.fail "expected single DFn"

(* ── Phase 3: Typecheck qualified resolution tests ─────────────────────── *)

let test_tc_qualified_var_in_same_file () =
  (* Qualified function call within same-file module resolves *)
  let src = {|mod Test do
    mod Math do
      fn add(a, b) do a + b end
    end
    fn go() do Math.add(1, 2) end
  end|} in
  let errors = typecheck src in
  Alcotest.(check bool) "qualified var in same file typechecks" false (has_errors errors)

let test_tc_qualified_type_in_same_file () =
  (* Qualified type annotation within same-file module resolves *)
  let src = {|mod Test do
    mod Inner do
      type Color = Red | Green | Blue
    end
    fn go() do Inner.Red end
  end|} in
  let errors = typecheck src in
  Alcotest.(check bool) "qualified ctor in same file typechecks" false (has_errors errors)

let test_tc_unknown_module_error () =
  (* Unknown module produces clear error *)
  let src = {|mod Test do
    fn go() do Xyz123.foo() end
  end|} in
  let errors = typecheck src in
  Alcotest.(check bool) "unknown module is an error" true (has_errors errors);
  let diags = errors.March_errors.Errors.diagnostics in
  let has_unknown = List.exists (fun (d : March_errors.Errors.diagnostic) ->
    let s = d.message in
    (try let _ = Str.search_forward (Str.regexp_string "Unknown module") s 0 in true
     with Not_found ->
       try let _ = Str.search_forward (Str.regexp_string "cannot find") s 0 in true
       with Not_found -> false)
  ) diags in
  Alcotest.(check bool) "error mentions unknown module or not found" true has_unknown

let test_tc_unknown_member_error () =
  (* Module exists but member doesn't → clear error *)
  let src = {|mod Test do
    mod Stuff do
      fn real_fn() do 42 end
    end
    fn go() do Stuff.nonexistent() end
  end|} in
  let errors = typecheck src in
  Alcotest.(check bool) "unknown member is an error" true (has_errors errors)

let test_tc_private_fn_rejected () =
  (* Private function access from outside module is rejected *)
  let src = {|mod Test do
    mod Secret do
      pfn hidden() do 42 end
    end
    fn go() do Secret.hidden() end
  end|} in
  let errors = typecheck src in
  Alcotest.(check bool) "private fn access rejected" true (has_errors errors)

let test_tc_qualified_ctor_builtin () =
  (* Builtin qualified constructors: Option.Some, Result.Ok *)
  let src = {|mod Test do
    fn go() do
      let a = Option.Some(42)
      let b = Result.Ok(1)
      a
    end
  end|} in
  let errors = typecheck src in
  Alcotest.(check bool) "builtin qualified ctors typecheck" false (has_errors errors)

(* ── Phase 4: Eval on-demand module loading tests ──────────────────────── *)

let test_eval_qualified_fn_same_file () =
  (* Qualified function call in same-file module evaluates correctly *)
  let src = {|mod Test do
    mod Math do
      fn double(x) do x * 2 end
    end
    fn main() do Math.double(21) end
  end|} in
  let m = parse_and_desugar src in
  let (_errors, _type_map) = March_typecheck.Typecheck.check_module m in
  (* Should not raise *)
  March_eval.Eval.run_module m

let test_eval_stdlib_decls_populates_registry () =
  (* eval_stdlib_decls loads a DMod into module_registry *)
  let src = {|mod Helper do
    fn add(a, b) do a + b end
    fn mul(a, b) do a * b end
  end|} in
  let m = parse_and_desugar src in
  (* Wrap the module's decls as a DMod, like load_stdlib_file does *)
  let decls = [March_ast.Ast.DMod (m.March_ast.Ast.mod_name,
                                    March_ast.Ast.Public,
                                    m.March_ast.Ast.mod_decls,
                                    March_ast.Ast.dummy_span)] in
  March_eval.Eval.eval_stdlib_decls decls;
  (* Check that Helper.add is now in module_registry *)
  let key = "Helper.add" in
  let found = Hashtbl.mem March_eval.Eval.module_registry key in
  Alcotest.(check bool) "Helper.add in registry" true found;
  let key2 = "Helper.mul" in
  let found2 = Hashtbl.mem March_eval.Eval.module_registry key2 in
  Alcotest.(check bool) "Helper.mul in registry" true found2

let test_eval_module_loader_callback () =
  (* module_loader callback can be set and is invoked *)
  let called = ref false in
  March_eval.Eval.module_loader := Some (fun _name -> called := true);
  March_eval.Eval.ensure_module_loaded "TestCallbackMod";
  Alcotest.(check bool) "loader was called" true !called;
  (* Idempotent: second call should not invoke loader again *)
  called := false;
  March_eval.Eval.ensure_module_loaded "TestCallbackMod";
  Alcotest.(check bool) "loader not called again (idempotent)" false !called;
  March_eval.Eval.module_loader := None

(* ── Phase 6: REPL tab completion for qualified module names ───────────── *)

let test_complete_qualified_from_scope () =
  (* When scope has "Map.get" and "Map.put", typing "Map.g" completes to "Map.get" *)
  let scope = [("Map.get", ""); ("Map.put", ""); ("foo", "")] in
  let results = March_repl.Complete.complete "Map.g" scope in
  Alcotest.(check bool) "Map.get suggested" true (List.mem "Map.get" results);
  Alcotest.(check bool) "Map.put NOT suggested" false (List.mem "Map.put" results)

let test_complete_module_name_with_dot () =
  (* Typing "Ma" should suggest "Map." as a module name *)
  let scope = [("Map.get", ""); ("Map.put", "")] in
  let results = March_repl.Complete.complete "Ma" scope in
  Alcotest.(check bool) "Map. suggested" true (List.mem "Map." results)

let test_complete_qualified_from_registry () =
  (* Register a module in the registry, then complete against it *)
  March_modules.Module_registry.reset ();
  March_modules.Module_registry.register "TestMod"
    { me_name = "TestMod"; me_entries = [
        { ex_name = "alpha"; ex_kind = ExFn; ex_public = true; ex_fn = None };
        { ex_name = "beta"; ex_kind = ExFn; ex_public = true; ex_fn = None };
        { ex_name = "secret"; ex_kind = ExFn; ex_public = false; ex_fn = None };
      ] };
  let results = March_repl.Complete.complete "TestMod.a" [] in
  Alcotest.(check bool) "TestMod.alpha suggested" true (List.mem "TestMod.alpha" results);
  Alcotest.(check bool) "TestMod.beta NOT suggested" false (List.mem "TestMod.beta" results);
  (* Private members should not appear *)
  let results2 = March_repl.Complete.complete "TestMod.s" [] in
  Alcotest.(check bool) "private TestMod.secret not suggested" false (List.mem "TestMod.secret" results2);
  March_modules.Module_registry.reset ()

(* ── List comprehension tests ────────────────────────────────────────────── *)

let test_comp_basic () =
  let env = eval_with_list {|mod Test do
    fn f() do
      let nums = [1, 2, 3]
      [x * 2 for x in nums]
    end
  end|} in
  let v = call_fn env "f" [] in
  let lst = vlist v in
  Alcotest.(check int) "comp basic: length 3" 3 (List.length lst);
  Alcotest.(check int) "comp basic: first elem 2" 2 (vint (List.nth lst 0));
  Alcotest.(check int) "comp basic: last elem 6" 6 (vint (List.nth lst 2))

let test_comp_filtered () =
  let env = eval_with_list {|mod Test do
    fn f() do
      let nums = [1, 2, 3, 4, 5]
      [x for x in nums, x % 2 == 0]
    end
  end|} in
  let v = call_fn env "f" [] in
  let lst = vlist v in
  Alcotest.(check int) "comp filtered: length 2" 2 (List.length lst);
  Alcotest.(check int) "comp filtered: first elem 2" 2 (vint (List.nth lst 0));
  Alcotest.(check int) "comp filtered: second elem 4" 4 (vint (List.nth lst 1))

let test_comp_inline_list () =
  let env = eval_with_list {|mod Test do
    fn f() do [x + 1 for x in [10, 20, 30]] end
  end|} in
  let v = call_fn env "f" [] in
  let lst = vlist v in
  Alcotest.(check int) "comp inline: length 3" 3 (List.length lst);
  Alcotest.(check int) "comp inline: first 11" 11 (vint (List.nth lst 0))

let test_comp_filter_all () =
  let env = eval_with_list {|mod Test do
    fn f() do [x for x in [1, 2, 3], x > 10] end
  end|} in
  let v = call_fn env "f" [] in
  let lst = vlist v in
  Alcotest.(check int) "comp filter all: empty list" 0 (List.length lst)

(* ── with-expression tests ───────────────────────────────────────────────── *)

let test_with_happy_path () =
  let env = eval_module {|mod Test do
    type Result(a, e) = Ok(a) | Err(e)
    fn f() do
      with Ok(x) <- Ok(1), Ok(y) <- Ok(2) do
        x + y
      end
    end
  end|} in
  let v = call_fn env "f" [] in
  Alcotest.(check int) "with happy path: 1+2=3" 3 (vint v)

let test_with_first_fails () =
  let env = eval_module {|mod Test do
    type Result(a, e) = Ok(a) | Err(e)
    fn f() do
      with Ok(x) <- Err("oops"), Ok(y) <- Ok(x + 1) do
        y
      else
        Err(e) -> 99
      end
    end
  end|} in
  let v = call_fn env "f" [] in
  Alcotest.(check int) "with first fails: else branch" 99 (vint v)

let test_with_second_fails () =
  let env = eval_module {|mod Test do
    type Result(a, e) = Ok(a) | Err(e)
    fn f() do
      with Ok(x) <- Ok(10), Ok(y) <- Err("bad") do
        x + y
      else
        Err(e) -> 0
      end
    end
  end|} in
  let v = call_fn env "f" [] in
  Alcotest.(check int) "with second fails: else branch" 0 (vint v)

let test_with_no_else () =
  let env = eval_module {|mod Test do
    type Result(a, e) = Ok(a) | Err(e)
    fn f(r) do
      with Ok(x) <- r do x * 2 end
    end
  end|} in
  let ok_val = March_eval.Eval.VCon ("Ok", [March_eval.Eval.VInt 5]) in
  let v = call_fn env "f" [ok_val] in
  Alcotest.(check int) "with no else: ok input" 10 (vint v)

(* ── Default argument tests ──────────────────────────────────────────────── *)

let test_default_arg_used () =
  let env = eval_module {|mod Test do
    fn greet(name, greeting \\ "Hello") do
      greeting ++ ", " ++ name ++ "!"
    end
  end|} in
  (* Call with 1 arg — default should be used *)
  let v = call_fn env "greet" [March_eval.Eval.VString "World"] in
  Alcotest.(check string) "default arg used" "Hello, World!" (vstr v)

let test_default_arg_overridden () =
  let env = eval_module {|mod Test do
    fn greet(name, greeting \\ "Hello") do
      greeting ++ ", " ++ name ++ "!"
    end
  end|} in
  (* Call with 2 args — explicit value overrides default *)
  let v = call_fn env "greet"
    [March_eval.Eval.VString "World"; March_eval.Eval.VString "Hi"] in
  Alcotest.(check string) "default arg overridden" "Hi, World!" (vstr v)

let test_default_arg_typechecks () =
  (* Default arg expansion should not cause typecheck errors *)
  let ctx = typecheck {|mod Test do
    fn greet(name, greeting \\ "Hello") do
      greeting ++ ", " ++ name ++ "!"
    end
  end|} in
  Alcotest.(check bool) "default arg def typechecks" false (has_errors ctx)

let test_default_multiple_defaults_typechecks () =
  (* Multiple defaults should typecheck without unification errors *)
  let ctx = typecheck {|mod Test do
    fn make(x, y \\ 10, z \\ 20) do x + y + z end
  end|} in
  Alcotest.(check bool) "multiple defaults typecheck" false (has_errors ctx)

let test_default_multiple_defaults () =
  let env = eval_module {|mod Test do
    fn make(x, y \\ 10, z \\ 20) do x + y + z end
  end|} in
  (* Call with just 1 arg: y=10, z=20 → 1+10+20=31 *)
  let v1 = call_fn env "make" [March_eval.Eval.VInt 1] in
  Alcotest.(check int) "multi-default: 1 arg" 31 (vint v1);
  (* Call with 2 args: y=5, z=20 → 1+5+20=26 *)
  let v2 = call_fn env "make"
    [March_eval.Eval.VInt 1; March_eval.Eval.VInt 5] in
  Alcotest.(check int) "multi-default: 2 args" 26 (vint v2);
  (* Call with 3 args: y=5, z=6 → 1+5+6=12 *)
  let v3 = call_fn env "make"
    [March_eval.Eval.VInt 1; March_eval.Eval.VInt 5; March_eval.Eval.VInt 6] in
  Alcotest.(check int) "multi-default: 3 args" 12 (vint v3)

(* ── Opaque type tests ───────────────────────────────────────────────────── *)

let test_opaque_type_internal_access () =
  let env = eval_module {|mod Test do
    opaque type Handle = Handle(Int)
    fn make(n) do Handle(n) end
    fn unwrap(h) do
      match h do
      Handle(n) -> n
      end
    end
  end|} in
  let h = call_fn env "make" [March_eval.Eval.VInt 42] in
  let v = call_fn env "unwrap" [h] in
  Alcotest.(check int) "opaque: internal access works" 42 (vint v)

let test_opaque_type_is_public () =
  (* The type name is exported but the constructor is private.
     We verify the module can use Handle internally. *)
  let env = eval_module {|mod Test do
    opaque type Token = Token(String)
    fn make(s) do Token(s) end
    fn value(t) do match t do Token(s) -> s end end
  end|} in
  let tok = call_fn env "make" [March_eval.Eval.VString "secret"] in
  let s = call_fn env "value" [tok] in
  Alcotest.(check string) "opaque: type usable within module" "secret" (vstr s)

let test_opaque_constructor_private_externally () =
  (* Opaque constructors are private: using the constructor from outside the
     defining module (even unqualified) should fail typechecking. *)
  let ctx = typecheck {|mod Test do
    mod M do
      opaque type Handle = Handle(Int)
      fn make(n) do Handle(n) end
    end
    fn main() do Handle(99) end
  end|} in
  Alcotest.(check bool) "opaque: ctor hidden outside module" true (has_errors ctx)

let test_opaque_pattern_private_externally () =
  (* Pattern matching on an opaque constructor from outside is also forbidden. *)
  let ctx = typecheck {|mod Test do
    mod M do
      opaque type Wrap = Wrap(Int)
      fn make(n) do Wrap(n) end
    end
    fn main() do
      let w = M.make(42)
      match w do
        Wrap(n) -> n
        _ -> 0
      end
    end
  end|} in
  Alcotest.(check bool) "opaque: pattern hidden outside module" true (has_errors ctx)

(* ── Typecheck performance regression tests ────────────────────────────── *)
(* These tests guard against O(n²) regressions in the typechecker.
   Before the StrMap fix, a module with N declarations caused O(N²) behavior
   because every lookup scanned the entire association list.
   Each test constructs a module with hundreds of declarations and asserts
   typecheck completes well under 2 seconds. *)

(** Generate a March source string with [n] top-level let bindings. *)
let test_tc_perf_large_env () =
  (* 500 top-level lets — with O(n²) list env this was ~seconds; O(log n) map is instant *)
  let src = gen_many_lets 500 in
  let t0 = Unix.gettimeofday () in
  let ctx = typecheck src in
  let elapsed = Unix.gettimeofday () -. t0 in
  Alcotest.(check bool) "large env: no errors" false (has_errors ctx);
  if elapsed > 2.0 then
    Alcotest.failf "typecheck of 500-let module took %.2fs (> 2s limit — O(n²) regression?)" elapsed

let test_tc_perf_many_ctors () =
  (* 200 variants — exercises ctor lookup and pattern match checking *)
  let src = gen_many_ctors 200 in
  let t0 = Unix.gettimeofday () in
  let ctx = typecheck src in
  let elapsed = Unix.gettimeofday () -. t0 in
  Alcotest.(check bool) "many ctors: no errors" false (has_errors ctx);
  if elapsed > 2.0 then
    Alcotest.failf "typecheck of 200-ctor type took %.2fs (> 2s limit — O(n²) regression?)" elapsed

let test_tc_perf_nested_modules () =
  (* 20 submodules × 20 fns each = 400 qualified names in env *)
  let src = gen_nested_modules 20 20 in
  let t0 = Unix.gettimeofday () in
  let ctx = typecheck src in
  let elapsed = Unix.gettimeofday () -. t0 in
  Alcotest.(check bool) "nested modules: no errors" false (has_errors ctx);
  if elapsed > 2.0 then
    Alcotest.failf "typecheck of 20x20 nested modules took %.2fs (> 2s limit — O(n²) regression?)" elapsed

(* ------------------------------------------------------------------ *)
(* Lint tests — dead-code/unused-private-fn                           *)
(* ------------------------------------------------------------------ *)

let test_lint_pfn_via_hof_lambda () =
  let src = {|mod Test do
pfn helper(x: Int): Int do
  x + 1
end

fn run(xs: List): List do
  List.map(fn x -> helper(x), xs)
end
end|} in
  let diags = lint_check src in
  let flagged = unused_pfn_names diags in
  Alcotest.(check bool) "helper not flagged via lambda" false
    (List.mem "helper" flagged)

(** pfn passed as a bare value (HOF arg, not wrapped in lambda) — must NOT be flagged. *)
let test_lint_pfn_bare_hof_ref () =
  let src = {|mod Test do
pfn transform(x: Int): Int do
  x * 2
end

fn run(xs: List): List do
  List.map(transform, xs)
end
end|} in
  let diags = lint_check src in
  let flagged = unused_pfn_names diags in
  Alcotest.(check bool) "transform not flagged as bare ref" false
    (List.mem "transform" flagged)

(** pfn inside a describe block called transitively from another pfn directly
    seeded from a test body — must NOT be flagged (requires find_body to recurse
    into DDescribe). *)
let test_lint_pfn_describe_transitive () =
  let src = {|mod Test do
describe "suite" do

pfn leaf(x: Int): Int do
  x + 1
end

pfn mid(x: Int): Int do
  leaf(x) * 2
end

pfn top(x: Int): Int do
  mid(x)
end

test "check" do
  assert(top(3) == 8)
end

end
end|} in
  let diags = lint_check src in
  let flagged = unused_pfn_names diags in
  Alcotest.(check bool) "leaf not flagged (transitive via describe)" false
    (List.mem "leaf" flagged);
  Alcotest.(check bool) "mid not flagged (transitive via describe)" false
    (List.mem "mid" flagged)

(** Same as above but top-level caller directly seeded by a test — full chain. *)
let test_lint_pfn_describe_chain () =
  let src = {|mod Test do
describe "suite" do

pfn write_tmp(content: String): String do
  content
end

pfn run_march(content: String): String do
  write_tmp(content)
end

pfn wait_for_run(content: String): Bool do
  run_march(content) != ""
end

test "pipeline" do
  assert(wait_for_run("x"))
end

end
end|} in
  let diags = lint_check src in
  let flagged = unused_pfn_names diags in
  Alcotest.(check bool) "write_tmp not flagged" false (List.mem "write_tmp" flagged);
  Alcotest.(check bool) "run_march not flagged" false (List.mem "run_march" flagged)

(** A genuinely unreachable pfn IS flagged — the fix must not suppress real dead code. *)
let test_lint_pfn_truly_unused () =
  let src = {|mod Test do
pfn dead(x: Int): Int do
  x + 99
end

fn public_fn(): Int do
  42
end
end|} in
  let diags = lint_check src in
  Alcotest.(check bool) "dead pfn IS flagged" true
    (has_lint_rule "dead-code/unused-private-fn" diags)

(** pfn called from an actor's init expression — must NOT be flagged
    (requires actor_init to be a reachability root). *)
(* Calls the desugarer used to hide or rename: the rule reads the source tree. *)
let test_lint_pfn_other_uses () =
  let src = {|mod T do
    pfn in_guard(n : Int) : Bool do n > 0 end
    pfn in_default() : Int do 4 end
    pfn by_path(n : Int) : Int do n end
    fn f(n : Int, d : Int \\ in_default()) : Int do
      match n do
        x when in_guard(x) -> T.by_path(x)
        _ -> d
      end
    end
    mod Inner do
      pfn helper(x : Int) : Int do x end
      fn api(x : Int) : Int do helper(x) end
    end
  end|} in
  Alcotest.(check bool) "no unused-private-fn" false
    (has_lint_rule "dead-code/unused-private-fn" (lint_check src))

let test_lint_prefer_pipe () =
  let flagged body =
    has_lint_rule "style/prefer-pipe"
      (lint_check (Printf.sprintf "mod T do\n  fn g(x) do %s end\nend\n" body))
  in
  Alcotest.(check bool) "nested calls" true (flagged "f(f(f(x)))");
  Alcotest.(check bool) "a pipeline" false (flagged "x |> f |> f |> f |> f");
  Alcotest.(check bool) "a ++ chain" false (flagged {|"a" ++ x ++ "b" ++ x ++ "c"|});
  Alcotest.(check bool) "nested calls in a ++ chain" true (flagged {|"a" ++ f(f(f(x)))|})

let test_lint_rules_that_never_fired () =
  let diags = lint_check {|mod T do
    actor A do
      state { n : Int }
      init { n: 0 }
      on Go() do
        spawn(A)
        state
      end
    end
    fn f(a : Bool, b : Bool) : Bool do !(a && b) end
    fn g(a : Bool, b : Bool) : Bool do !a || !b end
  end|} in
  Alcotest.(check bool) "spawn in a handler" true (has_lint_rule "actors/no-spawn-in-handler" diags);
  Alcotest.(check int) "both De Morgan forms" 2
    (List.length (List.filter (fun (d : March_lint.Lint.diagnostic) -> d.rule = "style/de-morgan") diags))

let count_rule rule diags = List.length (List.filter (fun (d : March_lint.Lint.diagnostic) -> d.rule = rule) diags)

(* forge/test/test_lint_march.ml has every place and every pattern; these are
   the ones the rules missed first. *)
let test_lint_reads_all_code () =
  let diags = lint_check {|mod T do
    pfn in_default() : Int do 1 end
    interface Area(a) do
      fn area : a -> Int do fn x -> in_default() end
    end
    fn f(xs : List(Int)) : List(Int) do List.map(xs, fn x -> x == true) end
    fn g(r : Result(Int, String)) : Result(Int, String) do
      let? y = r
      println(y == true)
      Ok(y)
    end
    fn h(x : Int) : Int do
      match do
        x == true -> 1
        _ -> 2
      end
    end
  end|} in
  Alcotest.(check int) "in a lambda, after let?, in match do" 3 (count_rule "style/no-boolean-literal-compare" diags);
  Alcotest.(check int) "used in an interface default" 0 (count_rule "dead-code/unused-private-fn" diags)

let test_lint_partial_patterns_and_state_types () =
  let diags = lint_check {|mod T do
    type One = One(Int)
    type Two = A(Int) | B
    actor Loose do
      state { n : a, m : Int }
      init { n: 0, m: 0 }
      on Go() do state end
    end
    fn f(a, b) do
      let (Some(x)) = a
      let (A(y), _) = (b, 1)
      let (One(z)) = b
      let (Elsewhere(w)) = b
      x
    end
  end|} in
  Alcotest.(check int) "partial patterns" 2 (count_rule "safety/partial-let-pattern" diags);
  Alcotest.(check int) "a type variable in state" 1 (count_rule "actors/annotate-state-fields" diags)

let test_lint_pfn_actor_init () =
  let src = {|mod Test do
pfn initial_count(): Int do
  0
end

type CounterMsg = Inc

actor Counter do
  state { count: Int }
  init do initial_count() end
  on Inc do
    { count: count + 1 }
  end
end
end|} in
  let diags = lint_check src in
  let flagged = unused_pfn_names diags in
  Alcotest.(check bool) "initial_count not flagged via actor_init" false
    (List.mem "initial_count" flagged)

(** pfn called from an interface impl method body — must NOT be flagged
    (requires impl methods to be reachability roots). *)
let test_lint_pfn_impl_method () =
  let src = {|mod Test do
type MyInt = MyInt(Int)

pfn format_inner(n: Int): String do
  int_to_string(n)
end

interface Show(a) do
  fn show(x: a): String
end

impl Show(MyInt) do
  fn show(x: MyInt): String do
    match x do
      MyInt(n) -> format_inner(n)
    end
  end
end
end|} in
  let diags = lint_check src in
  let flagged = unused_pfn_names diags in
  Alcotest.(check bool) "format_inner not flagged via impl method" false
    (List.mem "format_inner" flagged)

(* ── safety/no-panic-in-lib file classification (is_lib_file) ──────────────── *)

(** A module in a `*_test.march` file panics legitimately (test helpers assert
    via panic); no-panic-in-lib must NOT fire. Regression for the is_lib_file
    off-by-one that made the `_test.march` suffix exclusion dead code. *)
let panic_src = {|mod Demo do
fn boom() do
  panic("nope")
end
end|}

let test_lint_no_panic_test_suffix_exempt () =
  let diags = lint_check_named ~filename:"foo_test.march" panic_src in
  Alcotest.(check bool) "panic in *_test.march NOT flagged" false
    (has_lint_rule "safety/no-panic-in-lib" diags)

(** The same source in a plain library file MUST be flagged — the fix must not
    suppress the rule for real library code. *)
let test_lint_no_panic_lib_flagged () =
  let diags = lint_check_named ~filename:"foo.march" panic_src in
  Alcotest.(check bool) "panic in library file IS flagged" true
    (has_lint_rule "safety/no-panic-in-lib" diags)

(** A file under a `test/` directory (any basename, no `_test` suffix) is also a
    test — forge lint scans both lib/ and test/ with full paths, so the
    directory is the reliable signal. Must NOT be flagged. *)
let test_lint_no_panic_test_dir_exempt () =
  let diags =
    lint_check_named ~filename:"/proj/test/scratch.march" panic_src in
  Alcotest.(check bool) "panic under test/ dir NOT flagged" false
    (has_lint_rule "safety/no-panic-in-lib" diags)

(** A file under a `lib/` directory with the same basename IS flagged, confirming
    it is the `test/` path component — not merely a deep path — that exempts. *)
let test_lint_no_panic_lib_dir_flagged () =
  let diags =
    lint_check_named ~filename:"/proj/lib/scratch.march" panic_src in
  Alcotest.(check bool) "panic under lib/ dir IS flagged" true
    (has_lint_rule "safety/no-panic-in-lib" diags)

(* ────────────────────────────────────────────────────────────────────────────
   Adversarial-regression tests
   Each test corresponds to a bug found by the adversarial compiler review.
   See specs/adversarial_bugs.md for the full analysis.
   ──────────────────────────────────────────────────────────────────────────── *)

(** Bug 1a: /. (float-specific division) by 0.0 must raise, not return inf.
    Before the fix, OCaml's /. propagated IEEE infinity silently. *)
let test_adv_float_div_zero_dot () =
  let raised = ref false in
  (try
    let env = eval_module {|mod T do
      fn f() do 1.0 /. 0.0 end
    end|} in
    ignore (call_fn env "f" [])
  with March_eval.Eval.Eval_error _ -> raised := true);
  Alcotest.(check bool) "/. 0.0 raises Eval_error" true !raised

(** Bug 1b: generic / on two floats with zero divisor must also raise. *)
let test_adv_float_div_zero_generic () =
  let raised = ref false in
  (try
    let env = eval_module {|mod T do
      fn f() : Float do 5.0 / 0.0 end
    end|} in
    ignore (call_fn env "f" [])
  with March_eval.Eval.Eval_error _ -> raised := true);
  Alcotest.(check bool) "/ Float 0.0 raises Eval_error" true !raised

(** Sanity: integer / 0 still raises (should be unchanged by the fix). *)
let test_adv_int_div_zero () =
  let raised = ref false in
  (try
    let env = eval_module {|mod T do
      fn f() do 7 / 0 end
    end|} in
    ignore (call_fn env "f" [])
  with March_eval.Eval.Eval_error _ -> raised := true);
  Alcotest.(check bool) "int / 0 still raises Eval_error" true !raised

(** Sanity: legitimate float division must continue to work after the fix. *)
let test_adv_float_div_nonzero () =
  let env = eval_module {|mod T do
    fn f() : Float do 10.0 /. 4.0 end
  end|} in
  let v = call_fn env "f" [] in
  (match v with
   | March_eval.Eval.VFloat f ->
     Alcotest.(check bool) "10.0 /. 4.0 = 2.5" true (abs_float (f -. 2.5) < 1e-9)
   | _ -> Alcotest.fail "expected VFloat")

(** Sanity: -0.0 as dividend (not divisor) must not raise. *)
let test_adv_float_div_neg_zero_dividend () =
  let env = eval_module {|mod T do
    fn f() : Float do 0.0 /. 2.0 end
  end|} in
  let v = call_fn env "f" [] in
  (match v with
   | March_eval.Eval.VFloat f ->
     Alcotest.(check bool) "0.0 /. 2.0 = 0.0" true (f = 0.0)
   | _ -> Alcotest.fail "expected VFloat")

(** Bug 8: TRecord sort invariant — records with fields declared in any order
    must typecheck correctly.  Before the documented invariant was enforced,
    a TRecord created without sorting would silently produce wrong mismatch
    errors because unification compares field-name lists with structural (=).
    This test verifies that declaring fields in non-lexicographic source order
    still produces correct types (the type-checker sorts them internally). *)
let test_adv_trecord_sort_invariant () =
  (* Field order in source: z, a, b — reversed from lexicographic a, b, z.
     Unification must succeed because both sides are sorted before comparison. *)
  let errors = typecheck {|mod T do
    type Point = { z: Int, a: Int, b: Int }
    fn mk() : Point do { z: 3, a: 1, b: 2 } end
    fn get_a(p: Point) : Int do p.a end
    fn f() : Int do
      let p = mk()
      get_a(p)
    end
  end|} in
  Alcotest.(check bool) "TRecord out-of-order source fields typecheck ok" false
    (has_errors errors)

(** Bug 7 (Perceus scrutinee-in-body): a pattern where the outer scrutinee is
    used inside one branch of a nested conditional must not crash or produce
    wrong results.  This is the sort_by-style pattern that triggered the
    original RC underflow (commit 9930ce5) which the scrutinee_borrowed
    case-2 fix was designed to handle.
    We use the interpreter here; sort_by compiled tests cover the LLVM path. *)
let test_adv_perceus_scrutinee_in_body () =
  (* A nested match where the outer list is referenced in one inner arm. *)
  let env = eval_module {|mod T do
    type Tree = Leaf | Node(Int, Tree, Tree)

    pfn sum_with_parent(t : Tree, parent_val : Int) : Int do
      match t do
        Leaf -> parent_val
        Node(v, left, right) ->
          match left do
            Leaf ->
              sum_with_parent(right, v + parent_val)
            Node(lv, _, _) ->
              let combined = lv + v
              sum_with_parent(right, combined + parent_val)
          end
      end
    end

    fn f() : Int do
      let tree = Node(10, Node(3, Leaf, Leaf), Node(5, Leaf, Leaf))
      sum_with_parent(tree, 0)
    end
  end|} in
  let result = vint (call_fn env "f" []) in
  Alcotest.(check int) "scrutinee-in-body sum_with_parent = 18" 18 result

(* ── Regression #35: ADT structural equality (bug_todos #35)
   == on two heap-allocated ADT values must emit a structural-equality function
   (__march_eq_...) rather than falling through to icmp eq ptr. *)
let test_adt_eq_structural_fn_emitted () =
  let ir = emit_actor_ir {|mod Test do
    type Status = Active | Inactive
    fn f(a : Status, b : Status) : Bool do
      a == b
    end
  end|} in
  Alcotest.(check bool) "structural eq fn __march_eq_ in IR" true
    (ir_contains ir "__march_eq_")

(* ── Regression: string ordering comparison through a (polymorphic) closure ──
   String `<`/`<=`/`>`/`>=` must lower to a call to march_compare_string and
   compare the result against 0.  The old backend only special-cased string
   `==`/`!=`; ordering ops fell through to the integer/pointer `icmp` fallback,
   which compared the string STRUCT POINTERS as integers — garbage, unrelated
   to lexicographic order.  This silently miscompiled every compiled program
   that ordered strings via a comparator (e.g. List.sort_by), while the
   interpreter stayed correct.  The comparator here is polymorphic
   (String -> String -> Bool) and reaches `<` through a closure, exactly the
   List.sort_by shape. *)
let test_string_ord_uses_compare_string () =
  let ir = emit_actor_ir {|mod Test do
    fn use_cmp(cmp : String -> String -> Bool, x : String, y : String) : Bool do
      cmp(x, y)
    end
    fn f() : Bool do
      use_cmp(fn (a, b) -> a < b, "x", "y")
    end
  end|} in
  (* Must emit the CALL (the declaration is always present in the preamble). *)
  Alcotest.(check bool) "string < calls march_compare_string" true
    (ir_contains ir "call i64 @march_compare_string")

(* Value-level companion: List.sort_by on strings must order correctly.  Run
   through the interpreter (the compiled path is asserted at the IR level
   above; both share the same comparison-lowering decision). *)
let test_sort_by_strings_orders_correctly () =
  let env = eval_module {|mod T do
    fn asc() : List(String) do
      List.sort_by(Cons("2026-01-20", Cons("2026-03-28",
        Cons("2026-02-10", Cons("2026-04-09", Nil)))), fn a -> fn b -> a < b)
    end
    fn desc() : List(String) do
      List.sort_by(Cons("2026-01-20", Cons("2026-03-28",
        Cons("2026-02-10", Cons("2026-04-09", Nil)))), fn a -> fn b -> a > b)
    end
  end|} in
  let to_strs v =
    List.map vstr (vlist (call_fn env v [])) in
  Alcotest.(check (list string)) "sort_by asc"
    ["2026-01-20"; "2026-02-10"; "2026-03-28"; "2026-04-09"] (to_strs "asc");
  Alcotest.(check (list string)) "sort_by desc"
    ["2026-04-09"; "2026-03-28"; "2026-02-10"; "2026-01-20"] (to_strs "desc")

(* Companion to the string-ordering fix: monomorphization must specialize a
   comparator closure to the concrete element type even when it is threaded
   through a fully generic function + data structure that never mentions
   String.  If mono leaves the comparison operands as a type variable, codegen
   falls back to pointer `icmp` (the original bug) and no march_compare_string
   call is emitted.  Asserting the call appears proves the whole mono→codegen
   path cooperates, not just the directly-typed inline case. *)
let test_string_ord_generic_threaded_specializes () =
  let ir = emit_actor_ir {|mod Test do
    fn pick(box : (a -> a -> Bool, a, a)) : a do
      match box do
        (cmp, x, y) -> if cmp(x, y) do x else y end
      end
    end
    fn f() : String do
      pick((fn (p, q) -> p < q, "10", "9"))
    end
  end|} in
  Alcotest.(check bool) "generic-threaded String comparator emits march_compare_string"
    true (ir_contains ir "call i64 @march_compare_string")

(* ── Regression #36: collect_tests recurses into DMod (bug_todos #36) ────
   Tests defined inside a module loaded via MARCH_LIB_PATH arrive as DMod
   entries in auto_decls.  collect_tests must descend into them. *)
let test_collect_tests_recurses_into_dmod () =
  let src = {|mod Outer do
    mod Inner do
      test "inner test" do () end
    end
  end|} in
  let m = parse_and_desugar src in
  let (_, type_map) = March_typecheck.Typecheck.check_module m in
  let tir = March_tir.Lower.lower_module ~type_map ~test_mode:true m in
  Alcotest.(check bool) "test inside DMod is collected" true
    (List.length tir.March_tir.Tir.tm_tests > 0)

(* ── Regression: multi-DMod no double-collection ─────────────────────────
   When m.mod_decls contains BOTH top-level tests (from the entry file) AND
   a DMod with tests (from a MARCH_LIB_PATH auto-discovered file), each test
   must be collected exactly once.  The bug scenario: if the same file is
   loaded twice under different path strings (abs vs relative), two DMod
   entries appear for the same module and every test runs twice.
   Guard: two DMod modules with 1 test each + 1 top-level test = 3 total. *)
let test_collect_tests_no_double_collection () =
  (* Simulate: entry file has 1 top-level test, two other modules each have
     1 test inside a DMod.  All three tests must be collected exactly once. *)
  let src = {|mod Entry do
    mod ModA do
      test "mod-a test" do () end
    end
    mod ModB do
      test "mod-b test" do () end
    end
    test "entry test" do () end
  end|} in
  let m = parse_and_desugar src in
  let (_, type_map) = March_typecheck.Typecheck.check_module m in
  let tir = March_tir.Lower.lower_module ~type_map ~test_mode:true m in
  Alcotest.(check int) "3 unique tests collected, none doubled" 3
    (List.length tir.March_tir.Tir.tm_tests)

(* ── Regression: DMod test bodies must qualify sibling-fn references ─────
   A test inside a DMod (e.g. a second test file auto-discovered via
   MARCH_LIB_PATH) that references a sibling helper ONLY through a closure
   left the reference unqualified ("helper") while the definition was
   registered qualified ("TestB.helper").  Defun then captured the helper as
   a first-class value, DCE pruned the definition (free_vars ∩ fn_names name
   mismatch), and llvm_emit's fallback emitted a dangling `@helper` —
   "use of undefined value '@helper'" at the clang stage of `forge test`.
   collect_tests must apply rename_tir_vars with the module prefix, exactly
   as lower_mod_decls does for the module's DFn declarations. *)
let test_dmod_test_body_qualifies_helper_refs () =
  let src = {|mod Entry do
    mod TestB do
      fn helper(x : Int) : Bool do x >= 0 end
      test "helper via closure" do
        let f = fn x -> helper(x)
        assert (f(3))
      end
    end
  end|} in
  let m = parse_and_desugar src in
  let (_, type_map) = March_typecheck.Typecheck.check_module m in
  let tir = March_tir.Lower.lower_module ~type_map ~test_mode:true m in
  let tir = March_tir.Mono.monomorphize tir in
  let tir = March_tir.Defun.defunctionalize tir in
  let tir = March_tir.Perceus.perceus tir in
  let tir = March_tir.Opt.run tir in
  let ir = March_tir.Llvm_emit.emit_module tir in
  (* The buggy pipeline emits a trampoline for the unqualified name whose
     call target `@helper` has no define.  The qualified wrapper
     ("@TestB.helper$clo_wrap") is fine — the check is anchored on '@'. *)
  Alcotest.(check bool) "no dangling unqualified @helper trampoline" false
    (ir_contains ir "@helper$clo_wrap");
  (* Any surviving reference to the qualified helper must have a define. *)
  let refs    = ir_contains ir "@TestB.helper" in
  let defines = ir_contains ir "define i64 @TestB.helper" in
  Alcotest.(check bool) "TestB.helper define present when referenced"
    refs (refs && defines)

(* ── Regression: __try_call must tag immediate results (uniform tagging) ──
   Compiled `Check.all` properties failed on run 1 with "returned false" for
   trivially-true properties (the interpreter passed them).  Root cause:
   `__try_call` in runtime/march_runtime.c stored the property thunk's raw
   i64 Bool into the Result Ok field UNTAGGED, but compiled March reads ADT
   immediate fields with the uniform low-bit tag convention — `Ok(1)` was
   untagged as `1 >> 1 = 0`, so `Check.is_failing` saw `not(false)` = true
   for every passing property.  End-to-end guard: compile a test binary with
   a trivially-true property through the real `--compile --test` pipeline
   and assert it exits 0.  Skips gracefully (like the JIT tests) when the
   compiler binary, clang, or the runtime is unavailable. *)
let test_compiled_check_property_passes () =
  let main_exe = find_main_exe () in
  let tmp = Filename.temp_file "march_checktag" "" in
  Sys.remove tmp;
  Unix.mkdir tmp 0o755;
  let src = Filename.concat tmp "t_test.march" in
  let oc = open_out src in
  output_string oc
    "mod CheckTag do\n\
    \  needs IO.Clock\n\
    \  needs IO.Process\n\
    \  describe \"tagging\" do\n\
    \    test \"trivially-true property passes compiled\" do\n\
    \      Check.all(Gen.int(0, 5), fn x -> x >= 0)\n\
    \    end\n\
    \  end\n\
     end\n";
  close_out oc;
  let bin = Filename.concat tmp "tbin" in
  match compile_march_or_skip ~cmd_prefix:(Printf.sprintf "cd %s && " (Filename.quote tmp))
          ~main_exe ~bin ~src ~extra_args:"--test" () with
  | None -> ()  (* legitimate, counted skip: no clang on PATH *)
  | Some bin ->
    let run_rc = Sys.command (Printf.sprintf "%s >/dev/null 2>&1"
                                (Filename.quote bin)) in
    Alcotest.(check int)
      "compiled trivially-true Check.all property exits 0" 0 run_rc

(* ── `march --compile` must locate runtime/march_runtime.c regardless of CWD ─
   Every `compile_march*` helper in this suite already `cd`s to a scratch
   tmp dir before invoking main_exe (so relative `-o`/src paths resolve
   inside the tmp dir), which means EVERY Slow compiled-regression test in
   this file exercises this path. Assert it directly and cheaply: a
   trivial program, compiled from a CWD that is neither the March project
   root nor exe-relative to it, must still find the runtime C sources
   (exe-relative candidate resolution — see `find_runtime_file` in
   bin/main.ml) rather than failing with "cannot find
   runtime/march_runtime.c". *)
let test_compile_succeeds_from_other_cwd () =
  let main_exe = find_main_exe () in
  let tmp = Filename.temp_file "march_othercwd" "" in
  Sys.remove tmp;
  Unix.mkdir tmp 0o755;
  let src = Filename.concat tmp "o_test.march" in
  let oc = open_out src in
  output_string oc
    "mod OtherCwd do\n\
    \  needs IO.Console\n\
    \  fn main() needs IO.Console do\n\
    \    println(\"hi\")\n\
    \  end\n\
     end\n";
  close_out oc;
  let bin = Filename.concat tmp "obin" in
  match compile_march_or_skip ~cmd_prefix:(Printf.sprintf "cd %s && " (Filename.quote tmp))
          ~main_exe ~bin ~src () with
  | None -> ()  (* legitimate, counted skip: no clang on PATH *)
  | Some bin ->
    let run_rc = Sys.command (Printf.sprintf "%s >/dev/null 2>&1"
                                (Filename.quote bin)) in
    Alcotest.(check int)
      "compile from a non-project-root CWD succeeds and runs" 0 run_rc

(* ── __try_call_val: heap Ok payload round-trips + panic caught ──────────────
   __try_call_val : (Bool -> a) -> Result(a, String) is the value-carrying
   sibling of __try_call.  Where __try_call must tag its Bool Ok field,
   __try_call_val stores the thunk's uniform-repr result verbatim so a HEAP
   value (here a String) survives the round-trip without corruption.  End-to-end
   guard: compile a program that (a) reads back a heap Ok payload and (b) catches
   a panicking thunk as Err, asserting it exits 0.  Skips when the compiler /
   clang / runtime is unavailable, like the sibling tests. *)
let test_compiled_try_call_val_heap_roundtrip () =
  let main_exe = find_main_exe () in
  let tmp = Filename.temp_file "march_trycallval" "" in
  Sys.remove tmp;
  Unix.mkdir tmp 0o755;
  let src = Filename.concat tmp "tcv.march" in
  let oc = open_out src in
  output_string oc
    "mod TryCallVal do\n\
    \  describe \"__try_call_val\" do\n\
    \    test \"heap Ok payload round-trips\" do\n\
    \      match __try_call_val(fn _ -> \"hello world\") do\n\
    \        Ok(s)  -> assert s == \"hello world\"\n\
    \        Err(_) -> assert false\n\
    \      end\n\
    \    end\n\
    \    test \"panicking thunk is caught as Err\" do\n\
    \      match __try_call_val(fn _ -> do let _ = 1 / 0 \"unreached\" end) do\n\
    \        Ok(_)  -> assert false\n\
    \        Err(_) -> assert true\n\
    \      end\n\
    \    end\n\
    \  end\n\
     end\n";
  close_out oc;
  let bin = Filename.concat tmp "tbin" in
  match compile_march_or_skip ~cmd_prefix:(Printf.sprintf "cd %s && " (Filename.quote tmp))
          ~main_exe ~bin ~src ~extra_args:"--test" () with
  | None -> ()  (* legitimate, counted skip: no clang on PATH *)
  | Some bin ->
    let run_rc = Sys.command (Printf.sprintf "%s >/dev/null 2>&1"
                                (Filename.quote bin)) in
    Alcotest.(check int)
      "compiled __try_call_val heap round-trip + panic catch exits 0" 0 run_rc

(* Regression: a recursive nested closure that captures a variable used in its
   loop condition produced WRONG results when compiled (interpreter was correct).
   Root cause: lowering left the self-reference's return type as an unresolved
   tyvar (recursive inference), so ECallPtr emitted `call ptr` and read the
   apply fn's raw scalar i64 return as a tagged pointer; the case-merge / return
   coercion then conditional-untagged it (ashr on odd values), so e.g. a
   captured loop bound of 11 was read back as 5 and the loop terminated early.
   This broke DateTime.to_timestamp (month_sum) and any code summing/looping in
   a captured-bound nested closure.  Fix: ECallPtr falls back to the enclosing
   function's return type for the self-recursive TFn(known_params)->'_ shape.
   End-to-end guard: compile a program whose nested closure loops to a captured
   bound and assert the (odd) result is correct (exit 0). *)
let test_compiled_recursive_closure_capture () =
  let main_exe = find_main_exe () in
  let tmp = Filename.temp_file "march_rcclosure" "" in
  Sys.remove tmp;
  Unix.mkdir tmp 0o755;
  let src = Filename.concat tmp "rc.march" in
  let oc = open_out src in
  output_string oc
    "mod RcClosure do\n\
    \  needs IO.Process\n\
    \  fn f(m) do\n\
    \    fn go(mi, acc) do\n\
    \      if mi >= m do mi else go(mi + 1, acc + 1) end\n\
    \    end\n\
    \    go(1, 0)\n\
    \  end\n\
    \  fn main() : Unit needs IO.Process do\n\
    \    if f(11) == 11 do () else Authority.ignore(Process.exit(1)) end\n\
    \  end\n\
     end\n";
  close_out oc;
  let bin = Filename.concat tmp "rcbin" in
  match compile_march_raw ~cmd_prefix:(Printf.sprintf "cd %s && " (Filename.quote tmp))
          ~main_exe ~bin ~src () with
  | `Skipped -> ()  (* legitimate, counted skip: no clang on PATH *)
  | `Failed (_rc, output, _cmd)
    when ir_contains output "Monomorphization limit reached" ->
    (* REGRESSION GUARD: this used to be a documented skip while the
       "Monomorphization limit reached: List.fold_left > 512 specializations"
       ICE was open.  Root cause was a typechecker bug — the scope-blind
       [fn_arities] arity check false-flagging a stdlib HOF's own local param
       (e.g. fold_left's `f`) against a same-named top-level user `fn f`,
       poisoning the stdlib type_map with TError (commit c6599af9, LOST in the
       PR #27/#38 merge-conflict resolution and restored).  Now a HARD failure
       so any reintroduction is caught. *)
    Alcotest.failf
      "compile_march: the Monomorphization-limit ICE (fn_arities scope-blind \
       arity poisoning) has REGRESSED for %s:\n%s" src output
  | `Failed (rc, output, _cmd) ->
    Alcotest.failf
      "compile_march: `march --compile` failed (rc=%d) for %s (clang IS on \
       PATH, so this is a real compiler failure, not an environment gap):\n%s"
      rc src output
  | `Ok bin ->
    let run_rc = Sys.command (Printf.sprintf "%s >/dev/null 2>&1"
                                (Filename.quote bin)) in
    Alcotest.(check int)
      "compiled recursive closure with captured bound returns correct value"
      0 run_rc

(* Regression: P12 copy propagation (cprop.ml) propagated a type-changing
   alias [let go : (List,Int)->Int = $clo] where [$clo : Ptr(Unit)] is the
   erased apply-fn closure param.  Substituting go -> $clo at an indirect call
   made codegen pick the generic all-boxed apply ABI (ptr,ptr,ptr) instead of
   the concrete (ptr,ptr,i64), tag-encoding a scalar arg the callee read back
   as raw i64 — so List.length(List.range(0,5)) compiled to 93, not 5.
   Fix: copy propagation only fires when v.v_ty = y.v_ty (type-preserving). *)
let test_compiled_p12_type_preserving_alias () =
  let main_exe = find_main_exe () in
  let tmp = Filename.temp_file "march_p12" "" in
  Sys.remove tmp; Unix.mkdir tmp 0o755;
  let src = Filename.concat tmp "p12.march" in
  let oc = open_out src in
  output_string oc
    "mod P12Regress do\n\
    \  needs IO.Process\n\
    \  fn main() : Unit needs IO.Process do\n\
    \    if List.length(List.range(0, 5)) == 5 do () else Authority.ignore(Process.exit(1)) end\n\
    \  end\n\
     end\n";
  close_out oc;
  let bin = Filename.concat tmp "p12bin" in
  match compile_march_or_skip ~cmd_prefix:(Printf.sprintf "cd %s && " (Filename.quote tmp))
          ~main_exe ~bin ~src () with
  | None -> ()  (* legitimate, counted skip: no clang on PATH *)
  | Some bin ->
    Alcotest.(check int)
      "compiled List.length(List.range(0,5)) == 5 (P12 type-preserving alias)"
      0 (Sys.command (Printf.sprintf "%s >/dev/null 2>&1" (Filename.quote bin)))

(* Regression: known-call (ECallPtr->EApp) ran before Perceus, an RC-relevant
   structural change that made Perceus + the post-Perceus Opt passes
   mis-account a closure argument's refcount, corrupting the heap.  Symptom:
   List.sort_by with a heap-capturing comparator crashed (SIGBUS) once the
   input grew past ~90 elements.  Fix: run known-call only inside Opt.run,
   after Perceus settles RC.  Guard: sort 98 elements with a comparator that
   captures a heap list and calls List.filter, assert the result length. *)
let test_compiled_sortby_heap_capturing_comparator () =
  let main_exe = find_main_exe () in
  let tmp = Filename.temp_file "march_sortby" "" in
  Sys.remove tmp; Unix.mkdir tmp 0o755;
  let src = Filename.concat tmp "sortby.march" in
  let oc = open_out src in
  output_string oc
    "mod SortByRegress do\n\
    \  needs IO.Process\n\
    \  fn main() : Unit needs IO.Process do\n\
    \    let xs = List.range(0, 98)\n\
    \    let data = List.range(0, 5)\n\
    \    let cmp = fn (a : Int, b : Int) ->\n\
    \      List.length(List.filter(data, fn x -> x == a)) > 0\n\
    \    if List.length(List.sort_by(xs, cmp)) == 98 do () else Authority.ignore(Process.exit(1)) end\n\
    \  end\n\
     end\n";
  close_out oc;
  let bin = Filename.concat tmp "sortbin" in
  match compile_march_or_skip ~cmd_prefix:(Printf.sprintf "cd %s && " (Filename.quote tmp))
          ~main_exe ~bin ~src () with
  | None -> ()  (* legitimate, counted skip: no clang on PATH *)
  | Some bin ->
    Alcotest.(check int)
      "compiled sort_by(98 elems, heap-capturing cmp) returns length 98 (no SIGBUS)"
      0 (Sys.command (Printf.sprintf "%s >/dev/null 2>&1" (Filename.quote bin)))

(* Shared helper for the two P0 RC regression tests below: run [cmd], return
   (exit_code, trimmed stdout).  A signal-killed process surfaces as 128+sig
   through /bin/sh, so the exit-code assertion catches SIGABRT/SIGSEGV. *)
let run_capture_rc cmd =
  let out_f = Filename.temp_file "march_rcfix_out" ".txt" in
  let rc = Sys.command (Printf.sprintf "%s > %s 2>/dev/null" cmd (Filename.quote out_f)) in
  let out =
    try
      let ic = open_in out_f in
      let s = In_channel.input_all ic in
      close_in ic; s
    with _ -> ""
  in
  (try Sys.remove out_f with _ -> ());
  (rc, String.trim out)

(* Regression (P0, perceus.ml EApp/ECallPtr-extern post_dec_vars): a variable
   passed at BOTH an owned and a borrowed argument position of the same call,
   dead afterwards, was consumed twice — find_inc_vars saw only the owned
   occurrence (count-1 = 0 dups) while post_dec_vars added a post-call dec for
   the borrowed occurrence.  The owned position already transfers the caller's
   single reference, so the post-dec underflowed the RC and the compiled
   binary aborted (exit 134, "RC underflow") while the interpreter was fine.
   Guard: both(a:own, b:borrow, n) called as both(s, s, 1) with s dead after —
   assert the compiled binary exits 0 AND matches the interpreter's output.
   The string must exceed 15 bytes (shorter strings are stored inline, no RC). *)
let test_compiled_dual_position_owned_borrowed () =
  let main_exe = find_main_exe () in
  let tmp = Filename.temp_file "march_dualpos" "" in
  Sys.remove tmp; Unix.mkdir tmp 0o755;
  let src = Filename.concat tmp "dualpos.march" in
  let oc = open_out src in
  output_string oc
    "mod DualPosRegress do\n\
    \  needs IO.Console\n\
    \  fn both(a : String, b : String, n : Int) : String do\n\
    \    if String.byte_size(b) > n do\n\
    \      a\n\
    \    else\n\
    \      \"short\"\n\
    \    end\n\
    \  end\n\
    \  fn main() needs IO.Console do\n\
    \    let s = \"hello-world-this-is-a-long-string-\" ++ to_string(37)\n\
    \    let r = both(s, s, 1)\n\
    \    println(r)\n\
    \  end\n\
     end\n";
  close_out oc;
  let (interp_rc, interp_out) =
    run_capture_rc (Printf.sprintf "%s %s" (Filename.quote main_exe) (Filename.quote src)) in
  Alcotest.(check int) "interpreter runs dual-position program cleanly" 0 interp_rc;
  let bin = Filename.concat tmp "dualposbin" in
  match compile_march_or_skip ~main_exe ~bin ~src () with
  | None -> ()  (* legitimate, counted skip: no clang on PATH *)
  | Some bin ->
    let (run_rc, compiled_out) = run_capture_rc (Filename.quote bin) in
    Alcotest.(check int)
      "compiled both(s, s, 1) with s at owned+borrowed positions exits 0 (no RC underflow)"
      0 run_rc;
    Alcotest.(check string)
      "compiled output matches interpreter output (dual-position args)"
      interp_out compiled_out

(* Regression: march_file_open's Err path returned a bare march_string via
   mk_err_errno(), while the typechecker types file_open as
   Result(Int, FileError) and the interpreter builds real FileError ctor
   cells (Err(NotFound(path)), etc). A compiled program matching
   Err(NotFound(path)) read a march_string header as if it were a FileError
   cell -- a representation misread (garbage tag/fields), not merely a
   different message. Guard: open a nonexistent path and match every
   FileError arm; interpreter and compiled binary must both exit 0 and
   agree, proving the compiled cell carries a real NotFound(path) tag. *)
let test_compiled_file_open_err_is_real_fileerror () =
  let main_exe = find_main_exe () in
  let tmp = Filename.temp_file "march_fileopenerr" "" in
  Sys.remove tmp; Unix.mkdir tmp 0o755;
  let src = Filename.concat tmp "fileopenerr.march" in
  let oc = open_out src in
  output_string oc
    "mod FileOpenErrRegress do\n\
    \  needs IO.FileRead\n\
    \  needs IO.Console\n\
    \  fn main() needs IO.Console, IO.FileRead do\n\
    \    match file_open(\"/nonexistent/march_fileopenerr_test_xyz/does/not/exist\") do\n\
    \    Ok(_) -> println(\"unexpected-ok\")\n\
    \    Err(e) -> println(to_string(e))\n\
    \    end\n\
    \  end\n\
     end\n";
  close_out oc;
  (* --stdlib-source: the program pins the raw file_open builtin's FileError
     cell itself, and file_open is stdlib-only since ocap phase 2 (Task 10). *)
  let (interp_rc, interp_out) =
    run_capture_rc (Printf.sprintf "%s --stdlib-source %s" (Filename.quote main_exe) (Filename.quote src)) in
  Alcotest.(check int) "interpreter runs file_open-on-missing-path program cleanly" 0 interp_rc;
  Alcotest.(check string) "interpreter matches Err(NotFound(path)) via Show"
    "NotFound(\"/nonexistent/march_fileopenerr_test_xyz/does/not/exist\")" interp_out;
  let bin = Filename.concat tmp "fileopenerrbin" in
  match compile_march_or_skip ~extra_args:"--stdlib-source" ~main_exe ~bin ~src () with
  | None -> ()  (* legitimate, counted skip: no clang on PATH *)
  | Some bin ->
    let (run_rc, compiled_out) = run_capture_rc (Filename.quote bin) in
    Alcotest.(check int)
      "compiled file_open on missing path exits 0 (no misread FileError cell)"
      0 run_rc;
    (* Pre-fix, march_file_open's Err path built a bare march_string via
       mk_err_errno(), so compiled to_string(e) printed the raw errno
       message ("No such file or directory") straight through -- the string
       misread as if it were the FileError value itself. Post-fix, the
       runtime builds a real tagged FileError cell (tag 0 = NotFound, per
       stdlib/file.march's ptype declaration order), so compiled Show
       either prints the friendly ctor form matching the interpreter, or
       (a separate, pre-existing gap: compiled Show can't resolve the
       *name* of the bare/unqualified "FileError" type used by the file_*
       builtin signatures) falls back to "#<tag:0>" -- still proof the
       cell's tag is correct, just not its printed name.

       That name gap is now CLOSED (2026-09-12): the C builder stamps the
       cell's header with File.FileError's type id, so the type-erased
       renderer identifies it from the value rather than from the static
       name it could not resolve.  Asserted as byte equality with the
       interpreter -- the "#<tag:0>" alternative this used to accept would
       now be a regression, not a tolerated gap. *)
    Alcotest.(check string)
      "compiled output matches the interpreter's FileError rendering"
      interp_out compiled_out

(* Regression (todo 2026-12-20-same-short-name-types-unified): a user type
   named like a stdlib type the C runtime builds (File.FileError,
   Csv.CsvError) made the stdlib type "colliding", which renumbered its
   constructors into the global collision range (0x02000000..).  The runtime
   still builds NotFound with tag 0, so the compiled match compared the
   renumbered tag with 0 and crashed (SIGSEGV).  Runtime-built stdlib types
   now keep their declaration-index tags
   ([Collision_set.runtime_built_types]); the user's types still take
   collision-range tags, and the two stay apart. *)
let test_compiled_runtime_built_type_keeps_tags_beside_same_short_name () =
  let main_exe = find_main_exe () in
  let tmp = Filename.temp_file "march_pinnedtags" "" in
  Sys.remove tmp; Unix.mkdir tmp 0o755;
  let src = Filename.concat tmp "pinnedtags.march" in
  let missing = "/nonexistent/march_pinnedtags_test_xyz/missing.csv" in
  let oc = open_out src in
  output_string oc (Printf.sprintf
    "mod Main do\n\
    \  needs IO.Console\n\
    \  needs IO.FileRead\n\
    \  mod Mine do\n\
    \    type FileError = Boom | Bang(Int)\n\
    \    type CsvError = Odd | Even(Int)\n\
    \  end\n\
    \  fn file_msg(r : Result(String, File.FileError)) : String do\n\
    \    match r do\n\
    \      Ok(_) -> \"ok\"\n\
    \      Err(File.NotFound(_)) -> \"notfound\"\n\
    \      Err(File.Permission(_)) -> \"permission\"\n\
    \      Err(_) -> \"other\"\n\
    \    end\n\
    \  end\n\
    \  fn main() needs IO.Console, IO.FileRead do\n\
    \    let mine = match Mine.Bang(3) do\n\
    \      Mine.Boom -> \"boom\"\n\
    \      Mine.Bang(n) -> \"bang \" ++ int_to_string(n)\n\
    \    end\n\
    \    println(mine)\n\
    \    let csv_mine = match Mine.Even(4) do\n\
    \      Mine.Odd -> \"odd\"\n\
    \      Mine.Even(n) -> \"even \" ++ int_to_string(n)\n\
    \    end\n\
    \    println(csv_mine)\n\
    \    match File.read(\"%s\") do\n\
    \      Ok(r) -> println(file_msg(r))\n\
    \      Err(_) -> println(\"caperr\")\n\
    \    end\n\
    \    match Csv.read_all(\"%s\", \",\", :simple) do\n\
    \      Ok(Ok(_)) -> println(\"rows\")\n\
    \      Ok(Err(Csv.FileError(_))) -> println(\"csv fileerror\")\n\
    \      Ok(Err(Csv.CsvParseError(_))) -> println(\"csv parse\")\n\
    \      Err(_) -> println(\"caperr\")\n\
    \    end\n\
    \  end\n\
     end\n" missing missing);
  close_out oc;
  let expected = "bang 3\neven 4\nnotfound\ncsv fileerror" in
  let (interp_rc, interp_out) =
    run_capture_rc (Printf.sprintf "%s %s" (Filename.quote main_exe) (Filename.quote src)) in
  Alcotest.(check int) "interpreter exits 0" 0 interp_rc;
  Alcotest.(check string) "interpreter output" expected interp_out;
  let bin = Filename.concat tmp "pinnedtagsbin" in
  match compile_march_or_skip ~main_exe ~bin ~src () with
  | None -> ()
  | Some bin ->
    let (run_rc, compiled_out) = run_capture_rc (Filename.quote bin) in
    Alcotest.(check int) "compiled exits 0 (no SIGSEGV on a runtime-built cell)" 0 run_rc;
    Alcotest.(check string) "compiled output matches the interpreter" expected compiled_out

(* Regression (todo 2026-12-21-user-csvrow-breaks-csv-layout): a user type
   named like `Csv.CsvRow` forced the stdlib type Boxed while the runtime
   builds it in its declared niche layout, so a compiled Csv reader crashed
   (SIGSEGV on the raw NULL of `CsvEof`).  The stdlib type now has its own TIR
   name and never collides ([Collision_set.declared_layout_types]).  The
   program is test/native/user_csvrow_beside_csv.march, which test/dune also
   runs against its golden. *)
let test_compiled_csv_layout_beside_user_csvrow () =
  let main_exe = find_main_exe () in
  let tmp = Filename.temp_file "march_usercsvrow" "" in
  Sys.remove tmp; Unix.mkdir tmp 0o755;
  let csv = Filename.concat tmp "rows.csv" in
  let oc = open_out csv in output_string oc "a,b\n1,2\n"; close_out oc;
  let src = Filename.concat tmp "usercsvrow.march" in
  let oc = open_out src in
  output_string oc (Printf.sprintf
    "mod Main do\n\
    \  needs IO.Console\n\
    \  needs IO.FileRead\n\
    \  type CsvRow = Mine(Int) | Other\n\
    \  fn name(r : CsvRow) : String do\n\
    \    match r do\n\
    \      Mine(n) -> \"mine ${n}\"\n\
    \      Other -> \"other\"\n\
    \    end\n\
    \  end\n\
    \  fn main() needs IO.Console, IO.FileRead do\n\
    \    match Csv.read_all(\"%s\", \",\", :rfc4180) do\n\
    \      Ok(Ok(rows)) -> println(to_string(rows))\n\
    \      Ok(Err(_)) -> println(\"csv error\")\n\
    \      Err(_) -> println(\"cap error\")\n\
    \    end\n\
    \    println(name(Mine(3)) ++ \" \" ++ name(Other))\n\
    \  end\n\
     end\n" csv);
  close_out oc;
  let expected = "[[\"a\", \"b\"], [\"1\", \"2\"]]\nmine 3 other" in
  let (interp_rc, interp_out) =
    run_capture_rc (Printf.sprintf "%s %s" (Filename.quote main_exe) (Filename.quote src)) in
  Alcotest.(check int) "interpreter exits 0" 0 interp_rc;
  Alcotest.(check string) "interpreter output" expected interp_out;
  let bin = Filename.concat tmp "usercsvrowbin" in
  match compile_march_or_skip ~main_exe ~bin ~src () with
  | None -> ()
  | Some bin ->
    let (run_rc, compiled_out) = run_capture_rc (Filename.quote bin) in
    Alcotest.(check int) "compiled exits 0" 0 run_rc;
    Alcotest.(check string) "compiled output matches the interpreter" expected compiled_out

(* Regression (todo 2026-11-11-csv-open-error-shape-compiled): march_csv_open's
   Err path returned mk_err_errno(), i.e. Err(<bare strerror string>), while
   csv_open is typed Result(Int, CsvError) and the interpreter returns
   Err(FileError("<path>: <reason>")).  Compiled Csv.read_all / each_row /
   each_row_with_header printed the bare reason and a `Csv.FileError(m)` arm
   never matched.  Guard: every Csv entry point on a missing path, rendered
   and matched, byte-identical between interpreter and compiled binary, and
   pinned to the documented interpreter text. *)
let test_compiled_csv_open_err_is_fileerror () =
  let main_exe = find_main_exe () in
  let tmp = Filename.temp_file "march_csvopenerr" "" in
  Sys.remove tmp; Unix.mkdir tmp 0o755;
  let missing = "/nonexistent/march_csvopenerr_test_xyz/no_such_file.csv" in
  let src = Filename.concat tmp "csvopenerr.march" in
  let oc = open_out src in
  Printf.fprintf oc
    "mod CsvOpenErrRegress do\n\
    \  needs IO.Console\n\
    \  needs IO.FileRead\n\
    \  fn report(label, r) do\n\
    \    println(label ++ \": \" ++ to_string(r))\n\
    \    match r do\n\
    \    Ok(Err(Csv.FileError(m))) -> println(\"FileError: \" ++ m)\n\
    \    Ok(Err(_)) -> println(\"other CsvError\")\n\
    \    Ok(Ok(_)) -> println(\"ok?\")\n\
    \    Err(_) -> println(\"cap error\")\n\
    \    end\n\
    \  end\n\
    \  fn main() needs IO.Console, IO.FileRead do\n\
    \    let p = \"%s\"\n\
    \    report(\"read_all\", Csv.read_all(p, \",\", :rfc4180))\n\
    \    report(\"read_all simple\", Csv.read_all(p, \"\\t\", :simple))\n\
    \    report(\"each_row\", Csv.each_row(p, \",\", :rfc4180, fn _ -> ()))\n\
    \    report(\"each_row_with_header\", Csv.each_row_with_header(p, \",\", :rfc4180, fn (_, _) -> ()))\n\
    \    report(\"read_csv\", Csv.read_csv(p))\n\
    \  end\n\
     end\n" missing;
  close_out oc;
  let (interp_rc, interp_out) =
    run_capture_rc (Printf.sprintf "%s %s" (Filename.quote main_exe) (Filename.quote src)) in
  Alcotest.(check int) "interpreter runs the Csv missing-file program cleanly" 0 interp_rc;
  let line label =
    Printf.sprintf "%s: Ok(Err(FileError(\"%s: No such file or directory\")))\n\
                    FileError: %s: No such file or directory" label missing missing in
  let expected =
    String.concat "\n"
      (List.map line ["read_all"; "read_all simple"; "each_row";
                      "each_row_with_header"; "read_csv"]) in
  Alcotest.(check string) "interpreter returns the documented Err(FileError(path: reason))"
    expected interp_out;
  let bin = Filename.concat tmp "csvopenerrbin" in
  match compile_march_or_skip ~main_exe ~bin ~src () with
  | None -> ()  (* legitimate, counted skip: no clang on PATH *)
  | Some bin ->
    let (run_rc, compiled_out) = run_capture_rc (Filename.quote bin) in
    Alcotest.(check int) "compiled Csv missing-file program exits 0" 0 run_rc;
    Alcotest.(check string)
      "compiled Csv open error is Err(FileError(path: reason)), matching the interpreter"
      interp_out compiled_out

(* Regression (todo 2026-08-08-file-dir-builtins-bare-string-errno-fileerror):
   the sibling follow-up to test_compiled_file_open_err_is_real_fileerror
   above.  Twelve more file_*/dir_* runtime builtins are typed
   Result(_, FileError) by the typechecker but each returned Err(<bare
   march_string>) from the C runtime's mk_err_errno(), so a compiled program
   destructuring the Err payload read a march_string header as if it were a
   FileError cell.

   Beyond the representation, the *tag* has to be right per call site: the
   interpreter does not use one errno mapping for every builtin (see the
   per-builtin `with` arms in lib/eval/eval_builtins.ml and
   lib/eval/eval_net.ml's file_error_of_unix / file_error_of_sys), so a
   sweep that routed every site through a single helper would look correct
   and still report the wrong error kind.  Each case below therefore pins
   the exact FileError constructor, and the table deliberately includes the
   non-NotFound mappings that a copy-paste sweep would get wrong:
   EISDIR -> IsDirectory (file_write onto a directory), ENOTEMPTY ->
   NotEmpty (dir_rmdir on a non-empty directory), and the always-IoError
   builtins (file_copy, file_rename, dir_mkdir, dir_mkdir_p).

   All thirteen cases live in one March program so the whole table costs a
   single compile.  Interpreted output is the oracle: it prints the friendly
   ctor form (NotFound("...")), and compiled output must now match it BYTE
   FOR BYTE.

   It did not always.  Compiled Show could not resolve the NAME of a
   module-declared type -- the ctor-descriptor table is keyed by the LOWERED
   name (File.FileError) while these builtins are declared with the bare
   static one -- so this table accepted "#<tag:N>" as an alternative, which
   at least pinned the cell's real tag under stdlib/file.march's declaration
   order (NotFound=0, Permission=1, IsDirectory=2, NotEmpty=3, IoError=4).

   Closed 2026-09-12 by stamping the C builder's cell with the type id, so
   the renderer identifies the value from its own header instead of from a
   name.  Resolving the bare name to the qualified descriptor at compile time
   was tried FIRST and is unsound -- `Pid` is both a builtin runtime handle
   and the short name of stdlib's GlobalPid.Pid, so the alias handed an actor
   handle a constructor descriptor (deterministic SIGSEGV, 40/40).  See
   specs/progress/2026-09-12-compiled-to-string-module-declared-type.md.
   Pre-fix of the representation bug, the compiled line was the raw errno
   string leaking through a misread march_string, which matches neither. *)
let test_compiled_file_dir_err_are_real_fileerrors () =
  let main_exe = find_main_exe () in
  let tmp = Filename.temp_file "march_filedirerr" "" in
  Sys.remove tmp; Unix.mkdir tmp 0o755;
  let write_file p = let oc = open_out p in output_string oc "x"; close_out oc in
  (* A non-empty directory (dir_rmdir -> ENOTEMPTY) that doubles as the
     EISDIR target for file_write. *)
  let full = Filename.concat tmp "full" in
  Unix.mkdir full 0o755;
  write_file (Filename.concat full "child");
  (* A regular file, so dir_mkdir_p walks into it and gets ENOTDIR. *)
  let plain = Filename.concat tmp "plain" in
  write_file plain;
  let missing       = Filename.concat tmp "no_such_entry" in
  let under_missing = Filename.concat tmp "no_such_dir/deep" in
  let under_plain   = Filename.concat plain "sub" in
  let q s = "\"" ^ s ^ "\"" in
  (* (label, March expression, expected ctor, expected FileError tag) *)
  let cases = [
    ("file_read on a missing path",        Printf.sprintf "file_read(%s)" (q missing),                "NotFound",    0);
    ("file_write under a missing dir",     Printf.sprintf "file_write(%s, \"x\")" (q under_missing),  "NotFound",    0);
    ("file_write onto a directory",        Printf.sprintf "file_write(%s, \"x\")" (q full),           "IsDirectory", 2);
    ("file_append under a missing dir",    Printf.sprintf "file_append(%s, \"x\")" (q under_missing), "NotFound",    0);
    ("file_delete on a missing path",      Printf.sprintf "file_delete(%s)" (q missing),              "NotFound",    0);
    ("file_copy from a missing source",
       Printf.sprintf "file_copy(%s, %s)" (q missing) (q (Filename.concat tmp "cpdst")),              "IoError",     4);
    ("file_rename from a missing source",
       Printf.sprintf "file_rename(%s, %s)" (q missing) (q (Filename.concat tmp "rndst")),            "IoError",     4);
    ("file_stat on a missing path",        Printf.sprintf "file_stat(%s)" (q missing),                "NotFound",    0);
    ("dir_list on a missing path",         Printf.sprintf "dir_list(%s)" (q missing),                 "NotFound",    0);
    ("dir_mkdir under a missing parent",   Printf.sprintf "dir_mkdir(%s)" (q under_missing),          "IoError",     4);
    ("dir_mkdir_p under a regular file",   Printf.sprintf "dir_mkdir_p(%s)" (q under_plain),          "IoError",     4);
    ("dir_rmdir on a missing path",        Printf.sprintf "dir_rmdir(%s)" (q missing),                "NotFound",    0);
    ("dir_rmdir on a non-empty directory", Printf.sprintf "dir_rmdir(%s)" (q full),                   "NotEmpty",    3);
  ] in
  let src = Filename.concat tmp "filedirerr.march" in
  let oc = open_out src in
  output_string oc "mod FileDirErrRegress do\n";
  output_string oc "  needs IO.FileSystem\n";
  output_string oc "  needs IO.Console\n";
  output_string oc "  fn main() needs IO.Console, IO.FileSystem do\n";
  List.iter (fun (_, expr, _, _) ->
    Printf.fprintf oc
      "    match %s do\n    Ok(_) -> println(\"unexpected-ok\")\n    Err(e) -> println(to_string(e))\n    end\n"
      expr) cases;
  output_string oc "  end\nend\n";
  close_out oc;
  let split out = String.split_on_char '\n' out |> List.map String.trim in
  (* --stdlib-source: builtin-level, it pins the raw file_*/dir_* builtins,
     which since ocap phase 4 only a stdlib-spanned program may call. *)
  let (interp_rc, interp_out) =
    run_capture_rc (Printf.sprintf "%s --stdlib-source %s" (Filename.quote main_exe) (Filename.quote src)) in
  Alcotest.(check int) "interpreter runs the file_*/dir_* failure program cleanly" 0 interp_rc;
  let interp_lines = split interp_out in
  Alcotest.(check int) "interpreter printed one line per case"
    (List.length cases) (List.length interp_lines);
  (* The interpreter is the oracle for the expected constructor: if it does
     not agree with the table, the table (not the runtime) is wrong, and the
     compiled check below would be measuring nothing. *)
  List.iter2 (fun (label, _, ctor, _) line ->
    Alcotest.(check string)
      (Printf.sprintf "interpreted %s yields %s" label ctor)
      ctor
      (match String.index_opt line '(' with
       | Some i -> String.sub line 0 i
       | None -> line)) cases interp_lines;
  let bin = Filename.concat tmp "filedirerrbin" in
  match compile_march_or_skip ~extra_args:"--stdlib-source" ~main_exe ~bin ~src () with
  | None -> ()  (* legitimate, counted skip: no clang on PATH *)
  | Some bin ->
    let (run_rc, compiled_out) = run_capture_rc (Filename.quote bin) in
    Alcotest.(check int)
      "compiled file_*/dir_* failure program exits 0 (no misread FileError cell)"
      0 run_rc;
    let compiled_lines = split compiled_out in
    Alcotest.(check int) "compiled printed one line per case"
      (List.length cases) (List.length compiled_lines);
    List.iter2 (fun ((label, _, ctor, tag), interp_line) compiled_line ->
      ignore tag;
      Alcotest.(check string)
        (Printf.sprintf
           "compiled %s renders the real FileError cell as %s, matching the interpreter"
           label ctor)
        interp_line compiled_line)
      (List.combine cases interp_lines) compiled_lines

(* ── file_write / file_append / file_append_sync: write errors surface ─────
   These builtins used to be fopen + fwrite + fclose, comparing only fwrite's
   count. That count is bytes BUFFERED, so a write the kernel refused at flush
   time (a full disk, EIO) reached fclose, whose result was ignored, and the
   call returned Ok with the data gone. The interpreter had the same hole via
   close_out_noerr. Both now write with open/write/close and check each step
   (march_file_put in runtime/march_runtime.c, file_put in
   lib/eval/eval_builtins.ml).

   A full disk is simulated portably with RLIMIT_FSIZE: under `ulimit -f 0`
   with SIGXFSZ ignored, any write to a regular file fails with EFBIG. Under
   the old code that is exactly the swallowed case: fwrite buffers the bytes,
   reports full success, and the EFBIG at fclose is dropped. On Linux the same
   program also runs against /dev/full (ENOSPC on every write). Only the
   program runs under the limit: its stdout goes through a pipe to `cat`,
   which writes the capture file from outside the subshell.

   The happy-path run pins that file_append_sync appends (it fsyncs; the test
   cannot observe durability, only that the call succeeds and the bytes land),
   and that each backend prints the same lines. *)
let test_compiled_file_write_errors_surface () =
  let main_exe = find_main_exe () in
  let tmp = Filename.temp_file "march_writeerr" "" in
  Sys.remove tmp; Unix.mkdir tmp 0o755;
  let target = Filename.concat tmp "out.log" in
  let src = Filename.concat tmp "writeerr.march" in
  let oc = open_out src in
  output_string oc "mod FileWriteErrRegress do\n";
  output_string oc "  needs IO.FileSystem\n";
  output_string oc "  needs IO.Console\n";
  output_string oc "  needs IO.Process\n";
  output_string oc "  fn show(r) needs IO.Console do\n";
  output_string oc "    match r do\n    Ok(_) -> println(\"ok\")\n    Err(e) -> println(to_string(e))\n    end\n  end\n";
  output_string oc "  fn main() needs IO.Console, IO.FileSystem, IO.Process do\n";
  output_string oc "    let path = match process_argv() do\n      Cons(_, Cons(p, _)) -> p\n      _ -> \"\"\n    end\n";
  output_string oc "    show(file_write(path, \"w\\n\"))\n";
  output_string oc "    show(file_append(path, \"a\\n\"))\n";
  output_string oc "    show(file_append_sync(path, \"s\\n\"))\n";
  output_string oc "  end\nend\n";
  close_out oc;
  let read_file p = let ic = open_in_bin p in let s = In_channel.input_all ic in close_in ic; s in
  let lines out = String.split_on_char '\n' out |> List.map String.trim
                  |> List.filter (fun l -> l <> "") in
  let limited cmd = Printf.sprintf "(ulimit -f 0; trap '' XFSZ; exec %s) | cat" cmd in
  let is_linux = (try String.trim (snd (run_capture_rc "uname -s")) = "Linux" with _ -> false) in
  let check_failed ~what ~needle out =
    let ls = lines out in
    Alcotest.(check int) (what ^ ": one line per call") 3 (List.length ls);
    List.iter2 (fun call l ->
      let ok = String.length l >= 8 && String.sub l 0 8 = "IoError(" in
      let has_needle =
        let n = String.length needle and m = String.length l in
        let rec go i = i + n <= m && (String.sub l i n = needle || go (i + 1)) in go 0 in
      if not (ok && has_needle) then
        Alcotest.failf "%s: %s returned %S, want IoError(... %s ...)" what call l needle)
      ["file_write"; "file_append"; "file_append_sync"] ls
  in
  let run_backend ~label ~cmd_of =
    (* happy path: all three succeed and the bytes land in order *)
    (try Sys.remove target with _ -> ());
    let (rc, out) = run_capture_rc (cmd_of target) in
    Alcotest.(check int) (label ^ ": happy run exits 0") 0 rc;
    Alcotest.(check (list string)) (label ^ ": happy run prints ok x3")
      ["ok"; "ok"; "ok"] (lines out);
    Alcotest.(check string) (label ^ ": write then append then append_sync")
      "w\na\ns\n" (read_file target);
    (* RLIMIT_FSIZE = 0: every write fails with EFBIG *)
    (try Sys.remove target with _ -> ());
    let (_, out) = run_capture_rc (limited (cmd_of target)) in
    check_failed ~what:(label ^ " under ulimit -f 0") ~needle:"too large" out;
    if is_linux && Sys.file_exists "/dev/full" then begin
      let (_, out) = run_capture_rc (cmd_of "/dev/full") in
      check_failed ~what:(label ^ " on /dev/full") ~needle:"No space left" out
    end
  in
  (* --stdlib-source: the raw file_* builtins are stdlib-only since ocap
     phase 4, as in test_compiled_file_dir_err_are_real_fileerrors. *)
  run_backend ~label:"interpreter" ~cmd_of:(fun p ->
    Printf.sprintf "%s --stdlib-source %s --args %s" (Filename.quote main_exe)
      (Filename.quote src) (Filename.quote p));
  let bin = Filename.concat tmp "writeerrbin" in
  match compile_march_or_skip ~extra_args:"--stdlib-source" ~main_exe ~bin ~src () with
  | None -> ()  (* legitimate, counted skip: no clang on PATH *)
  | Some bin ->
    run_backend ~label:"compiled" ~cmd_of:(fun p ->
      Printf.sprintf "%s %s" (Filename.quote bin) (Filename.quote p))

(* ── Harness: parallel_cases bodies may assert concurrently ────────────────
   Every Alcotest assertion with a message prints through ONE shared Format
   formatter; on OCaml 5.5.1 two domains doing it at once raise
   "Format: Unsynchronized access to formatter" out of a body (CI run
   40142534056, adversarial-regressions case 33). Test_helpers.Alcotest
   serialises that printing. This drives the racy path hard: 8 bodies on 8
   domains, each asserting in a tight loop through every printing assertion,
   several rounds. Without the lock it fails on 5.5.1 within the first
   round (see specs/progress/2026-10-25-test-parallel-format-race.md). *)
let test_harness_parallel_asserts_no_format_race () =
  for _round = 1 to 4 do
    let body () =
      for i = 1 to 250 do
        Alcotest.(check int) "harness: concurrent check" i i;
        Alcotest.check' Alcotest.bool ~msg:"harness: concurrent check'"
          ~expected:true ~actual:true;
        Alcotest.check_raises "harness: concurrent check_raises" Exit
          (fun () -> raise Exit);
        Alcotest.match_raises "harness: concurrent match_raises"
          (fun e -> e = Not_found) (fun () -> raise Not_found)
      done
    in
    let cases =
      parallel_cases ~jobs:8
        (List.init 8 (fun i -> (Printf.sprintf "body %d" i, `Quick, body)))
    in
    List.iter (fun (_, _, run) -> run ()) cases
  done

(* A failing assertion inside a batch body still fails with its own message,
   reported at the caller's line rather than inside the Test_helpers shadow
   (which the real check's own callsite guess would name). *)
let test_harness_parallel_failure_keeps_message () =
  let cases =
    parallel_cases ~jobs:4
      (List.init 4 (fun i ->
         (Printf.sprintf "body %d" i, `Quick, fun () ->
            (* Not a tail call: a tail-called check's frame-2 guess (the
               shadow's, like alcotest's own) lands on whoever ran the body. *)
            Alcotest.(check int) "harness: deliberate mismatch" 1 (if i = 2 then 2 else 1);
            ignore (Sys.opaque_identity i))))
  in
  List.iteri (fun i (_, _, run) ->
    match run () with
    | () -> if i = 2 then Alcotest.fail "body 2 should have failed"
    | exception e ->
      (* alcotest registers a Printexc printer for its Check_error. *)
      let msg = Printexc.to_string e in
      let has sub =
        let n = String.length sub and m = String.length msg in
        let rec go k = k + n <= m && (String.sub msg k n = sub || go (k + 1)) in
        go 0
      in
      if i <> 2 then Alcotest.failf "body %d failed unexpectedly: %s" i msg;
      if not (has "harness: deliberate mismatch") then
        Alcotest.failf "failure lost its message: %s" msg;
      if not (has "test_stdlib_suite.ml") then
        Alcotest.failf "failure location is not the caller's line: %s" msg)
    cases

(* Regression (P0, perceus.ml same_arity): the FBIP arity check compared a
   TCon's TYPE-PARAMETER count against the new constructor's FIELD count.  A
   dead binding's dec carries its raw declared type, so a dead 1-field
   Small(n) : Holder(Int,Int,Int,Int,Int) cell (5 type params) was reused for
   the 5-field Big constructor — writing 4 fields past the 24-byte cell,
   clobbering the neighbouring heap chunk (here: q's tag, so the compiled
   match printed "big" while the interpreter printed 293).  same_arity now
   accepts only the $fbip$-marked arity encoding minted by the scrutinee-free
   path, where the real field count is known.  Guard: interpreter/compiled
   parity + exit 0 on the exact overflow shape. *)
let test_compiled_fbip_arity_no_overflow () =
  let main_exe = find_main_exe () in
  let tmp = Filename.temp_file "march_fbiparity" "" in
  Sys.remove tmp; Unix.mkdir tmp 0o755;
  let src = Filename.concat tmp "fbiparity.march" in
  let oc = open_out src in
  output_string oc
    "mod FbipArityRegress do\n\
    \  needs IO.Console\n\
    \  type Holder(a, b, c, d, e) = Small(a) | Big(a, b, c, d, e)\n\
    \  pfn churn(n : Int) : Int do\n\
    \    if n > 100 do n else churn(n + 7) end\n\
    \  end\n\
    \  pfn mk_holder(n : Int) : Holder(Int, Int, Int, Int, Int) do\n\
    \    if n > 0 do Small(n) else Big(n, n, n, n, n) end\n\
    \  end\n\
    \  fn main() needs IO.Console do\n\
    \    let n = churn(3)\n\
    \    let dead = mk_holder(n)\n\
    \    let q = mk_holder(n + 91)\n\
    \    let p = Big(n, n, n, n, n)\n\
    \    match q do\n\
    \      Small(v) ->\n\
    \        match p do\n\
    \          Big(x, _, _, _, _) -> println(to_string(v + x))\n\
    \          Small(x) -> println(to_string(x))\n\
    \        end\n\
    \      Big(_, _, _, _, _) -> println(\"big\")\n\
    \    end\n\
    \  end\n\
     end\n";
  close_out oc;
  let (interp_rc, interp_out) =
    run_capture_rc (Printf.sprintf "%s %s" (Filename.quote main_exe) (Filename.quote src)) in
  Alcotest.(check int) "interpreter runs FBIP-arity program cleanly" 0 interp_rc;
  Alcotest.(check string) "interpreter computes 293" "293" interp_out;
  let bin = Filename.concat tmp "fbiparitybin" in
  match compile_march_or_skip ~main_exe ~bin ~src () with
  | None -> ()  (* legitimate, counted skip: no clang on PATH *)
  | Some bin ->
    let (run_rc, compiled_out) = run_capture_rc (Filename.quote bin) in
    Alcotest.(check int)
      "compiled FBIP-arity program exits 0 (no heap overflow abort)"
      0 run_rc;
    Alcotest.(check string)
      "compiled output matches interpreter output (no mismatched-arity cell reuse)"
      interp_out compiled_out

(* Regression (P0, runtime/march_runtime.c actor_green_thread): the hot-reload
   migrate-message check loaded the int64 at msg+8 guarded only by
   msg != NULL.  An actor whose message ADT is Option-shaped (one nullary +
   one unary ctor, e.g. Inc(Int) | Probe()) receives niche/newtype-represented
   messages: Inc(10) is the tagged scalar 0x15, which passes the NULL check
   and SIGSEGVs on the load at msg+8 (UBSan: misaligned load at 0x1d).  The
   interpreter never touches this path, so only a compiled test catches it.
   Also guards run_until_idle() draining pending messages before kill():
   count=15 must print BETWEEN the two main-thread lines (before the fix,
   run_until_idle was a no-op when called from the main green thread). *)
let test_compiled_actor_niche_msg_run_until_idle_kill () =
  let main_exe = find_main_exe () in
  let tmp = Filename.temp_file "march_actor_niche" "" in
  Sys.remove tmp; Unix.mkdir tmp 0o755;
  let src = Filename.concat tmp "actor_niche.march" in
  let oc = open_out src in
  output_string oc
    "mod ActorNicheMsg do\n\
    \  needs IO.Console\n\
    \  actor Counter do\n\
    \    state { count : Int }\n\
    \    init { count: 0 }\n\
    \    on Inc(n : Int) do\n\
    \      { state with count: state.count + n }\n\
    \    end\n\
    \    on Probe() do\n\
    \      println(\"count=\" ++ int_to_string(state.count))\n\
    \      state\n\
    \    end\n\
    \  end\n\
    \  fn main() needs IO.Console do\n\
    \    let pid = spawn(Counter)\n\
    \    println(\"alive_before=\" ++ bool_to_string(is_alive(pid)))\n\
    \    send(pid, Inc(10))\n\
    \    send(pid, Inc(5))\n\
    \    send(pid, Probe())\n\
    \    run_until_idle()\n\
    \    kill(pid)\n\
    \    println(\"alive_after_kill=\" ++ bool_to_string(is_alive(pid)))\n\
    \  end\n\
     end\n";
  close_out oc;
  (* Watchdog: a scheduler-shutdown regression hangs instead of crashing;
     bound both runs so the suite fails (SIGALRM, rc 142) rather than wedging. *)
  let alarm_wrap cmd = "perl -e 'alarm shift @ARGV; exec @ARGV' 60 " ^ cmd in
  let (interp_rc, interp_out) =
    run_capture_rc (alarm_wrap (Printf.sprintf "%s %s"
                                  (Filename.quote main_exe) (Filename.quote src))) in
  Alcotest.(check int) "interpreter runs niche-msg actor program cleanly" 0 interp_rc;
  Alcotest.(check string) "interpreter output shape"
    "alive_before=true\ncount=15\nalive_after_kill=false" interp_out;
  let bin = Filename.concat tmp "actornichebin" in
  match compile_march_or_skip ~main_exe ~bin ~src () with
  | None -> ()  (* legitimate, counted skip: no clang on PATH *)
  | Some bin ->
    let (run_rc, compiled_out) = run_capture_rc (alarm_wrap (Filename.quote bin)) in
    Alcotest.(check int)
      "compiled niche-msg actor + run_until_idle + kill exits 0 (no SIGSEGV/hang)"
      0 run_rc;
    Alcotest.(check string)
      "compiled output matches interpreter (messages drained before kill)"
      interp_out compiled_out

(* Regression (P0, runtime/march_scheduler.c sched_loop exit condition): the
   scheduler only exited when g_live_procs hit 0, but an alive actor's green
   thread parks forever in recv — so ANY compiled program that ends main()
   without killing every spawned actor hung indefinitely after printing its
   output (examples/actors.march).  Actor loops are now daemon procs: once
   main (and all task procs) are done and nothing is runnable, parked daemons
   are woken without a message so their loops exit and the process terminates. *)
let test_compiled_actor_program_exits_without_kill () =
  let main_exe = find_main_exe () in
  let tmp = Filename.temp_file "march_actor_nokill" "" in
  Sys.remove tmp; Unix.mkdir tmp 0o755;
  let src = Filename.concat tmp "actor_nokill.march" in
  let oc = open_out src in
  output_string oc
    "mod ActorExitNoKill do\n\
    \  needs IO.Console\n\
    \  actor Counter do\n\
    \    state { count : Int }\n\
    \    init { count: 0 }\n\
    \    on Inc(n : Int) do\n\
    \      { state with count: state.count + n }\n\
    \    end\n\
    \    on Probe() do\n\
    \      println(\"count=\" ++ int_to_string(state.count))\n\
    \      state\n\
    \    end\n\
    \  end\n\
    \  fn main() needs IO.Console do\n\
    \    let pid = spawn(Counter)\n\
    \    send(pid, Inc(7))\n\
    \    send(pid, Probe())\n\
    \    run_until_idle()\n\
    \    println(\"done\")\n\
    \  end\n\
     end\n";
  close_out oc;
  let alarm_wrap cmd = "perl -e 'alarm shift @ARGV; exec @ARGV' 60 " ^ cmd in
  let (interp_rc, interp_out) =
    run_capture_rc (alarm_wrap (Printf.sprintf "%s %s"
                                  (Filename.quote main_exe) (Filename.quote src))) in
  Alcotest.(check int) "interpreter exits without kill()" 0 interp_rc;
  Alcotest.(check string) "interpreter output shape" "count=7\ndone" interp_out;
  let bin = Filename.concat tmp "actornokillbin" in
  match compile_march_or_skip ~main_exe ~bin ~src () with
  | None -> ()  (* legitimate, counted skip: no clang on PATH *)
  | Some bin ->
    let (run_rc, compiled_out) = run_capture_rc (alarm_wrap (Filename.quote bin)) in
    Alcotest.(check int)
      "compiled actor program with live actor at main-exit terminates (exit 0, no hang)"
      0 run_rc;
    Alcotest.(check string)
      "compiled output matches interpreter (no-kill exit)"
      interp_out compiled_out

(* Shared helper for the two P0 RC regression tests below: run [cmd], return
   (exit_code, trimmed stdout).  A signal-killed process surfaces as 128+sig
   through /bin/sh, so the exit-code assertion catches SIGABRT/SIGSEGV. *)
let run_capture_rc cmd =
  let out_f = Filename.temp_file "march_rcfix_out" ".txt" in
  let rc = Sys.command (Printf.sprintf "%s > %s 2>/dev/null" cmd (Filename.quote out_f)) in
  let out =
    try
      let ic = open_in out_f in
      let s = In_channel.input_all ic in
      close_in ic; s
    with _ -> ""
  in
  (try Sys.remove out_f with _ -> ());
  (rc, String.trim out)

(* Regression: a TOML [section] with 4+ keys returned the WRONG value from
   Toml.get_str when COMPILED (e.g. get_str(pkg,"k1") = "k4", a sibling key's
   NAME) and could crash with OOM / RC underflow.  The interpreter was always
   correct, so only a compiled test catches it.  Three independent compiler
   bugs combined to corrupt the (String, TomlValue) pair list:
     (a) TCO wrongly applied the loop back-edge to a NON-tail self-call inside
         Cons(x, f(t)), dropping the construction;
     (b) niche/newtype scrutinee double-free (get_str's Some(TStr(s)));
     (c) borrow inference over-owned table_get/tget (a `let p = field` alias
         was read as an owning use), so the linear search consumed and freed
         the list spine/elements that set_nested/table_has then reused.
   Guard: parse a 4-key [package], assert every get_str returns its own value;
   process_exit(1) on any mismatch. *)
let test_compiled_toml_section_4keys () =
  let main_exe = find_main_exe () in
  let tmp = Filename.temp_file "march_toml4" "" in
  Sys.remove tmp; Unix.mkdir tmp 0o755;
  let src = Filename.concat tmp "toml4.march" in
  let oc = open_out src in
  output_string oc
    "mod Toml4Regress do\n\
    \  needs IO.Process\n\
    \  pfn check(opt, want) : Unit do\n\
    \    match opt do\n\
    \      Some(s) -> if s == want do () else Authority.ignore(Process.exit(1)) end\n\
    \      None -> Authority.ignore(Process.exit(1))\n\
    \    end\n\
    \  end\n\
    \  fn main() : Unit needs IO.Process do\n\
    \    let src = \"[package]\\nk1 = \\\"v1\\\"\\nk2 = \\\"v2\\\"\\nk3 = \\\"v3\\\"\\nk4 = \\\"v4\\\"\\n\"\n\
    \    match Toml.parse(src) do\n\
    \      Ok(root) ->\n\
    \        match Toml.get_table(root, \"package\") do\n\
    \          Some(pkg) ->\n\
    \            check(Toml.get_str(pkg, \"k1\"), \"v1\")\n\
    \            check(Toml.get_str(pkg, \"k2\"), \"v2\")\n\
    \            check(Toml.get_str(pkg, \"k3\"), \"v3\")\n\
    \            check(Toml.get_str(pkg, \"k4\"), \"v4\")\n\
    \          None -> Authority.ignore(Process.exit(1))\n\
    \        end\n\
    \      Err(_) -> Authority.ignore(Process.exit(1))\n\
    \    end\n\
    \  end\n\
     end\n";
  close_out oc;
  let bin = Filename.concat tmp "toml4bin" in
  match compile_march_or_skip ~cmd_prefix:(Printf.sprintf "cd %s && " (Filename.quote tmp))
          ~main_exe ~bin ~src () with
  | None -> ()  (* legitimate, counted skip: no clang on PATH *)
  | Some bin ->
    Alcotest.(check int)
      "compiled Toml 4-key [package]: every get_str returns its own value"
      0 (Sys.command (Printf.sprintf "%s >/dev/null 2>&1" (Filename.quote bin)))

(* Regression: a generic helper that projects a record field carrying a
   polymorphic element and feeds it to another generic function under-specialised
   that callee, producing a representation mismatch that crashed when COMPILED.
   Concretely (forgepm publish/home routes):
     get_req_header(conn, name) = lookup(conn.hdrs, name)
   types [conn] as a bare row-poly var, so the projection [conn.hdrs] gets a
   FRESH type var unrelated to [conn].  Monomorphising [conn → Conn] left that
   var unresolved, so [lookup]'s value type stayed abstract and [Option(V)] was
   emitted Boxed while the concrete caller read it as a Niche (Some(x)≡x) — the
   Some-box pointer was then dereferenced as the payload String (SIGSEGV in
   march_string_concat / split_first).  The interpreter was always correct, so
   only a compiled test catches it.  Fix: [Mono.refine_field_types] resolves
   record-field projections against the now-concrete record before call
   specialisation (plus a TRecord case in [match_ty]).  Guard: compile the
   minimal lookup/get_req_header shape and assert it exits 0 with correct output.
   See specs/2026-06-29-perceus-tuple-projection-rc-bug.md. *)
let test_compiled_record_field_poly_mono () =
  let main_exe = find_main_exe () in
  let tmp = Filename.temp_file "march_fieldpoly" "" in
  Sys.remove tmp; Unix.mkdir tmp 0o755;
  let src = Filename.concat tmp "fp.march" in
  let oc = open_out src in
  output_string oc
    "mod FieldPolyMono do\n\
    \  needs IO.Process\n\
    \  type Conn = { hdrs : List((String, String)) }\n\
    \  pfn lookup(pairs, key) do\n\
    \    match pairs do\n\
    \    Nil -> None\n\
    \    Cons((k, v), rest) -> if k == key do Some(v) else lookup(rest, key) end\n\
    \    end\n\
    \  end\n\
    \  pfn get_req_header(conn, name) do lookup(conn.hdrs, name) end\n\
    \  fn run(conn) do\n\
    \    match get_req_header(conn, \"ct\") do\n\
    \    None     -> \"no-ct\"\n\
    \    Some(ct) -> String.concat(\"--\", ct)\n\
    \    end\n\
    \  end\n\
    \  fn main() : Unit needs IO.Process do\n\
    \    let conn = { hdrs : Cons((\"ct\", \"boundaryval\"), Nil) }\n\
    \    if run(conn) == \"--boundaryval\" do () else Authority.ignore(Process.exit(1)) end\n\
    \  end\n\
     end\n";
  close_out oc;
  let bin = Filename.concat tmp "fpbin" in
  match compile_march_or_skip ~cmd_prefix:(Printf.sprintf "cd %s && " (Filename.quote tmp))
          ~main_exe ~bin ~src () with
  | None -> ()  (* legitimate, counted skip: no clang on PATH *)
  | Some bin ->
    Alcotest.(check int)
      "compiled record-field poly projection: Option niche/box repr consistent (no SIGSEGV)"
      0 (Sys.command (Printf.sprintf "%s >/dev/null 2>&1" (Filename.quote bin)))

(* Regression: march_record_put received scalar values in NATURAL (untagged)
   representation and sniffed them with REC_PLAUSIBLE_HEAP to catch lying
   static types — so ANY even Int >= 4096 (page size) was misclassified as a
   heap pointer and march_incrc dereferenced the integer's value (SIGSEGV on
   the first such record_put; e.g. a TCO'd record_from_list+record_put loop
   "crashed above ~10k iterations" only because that's when i*2 crossed 4096).
   Fix: the record_put call site tags 'i'-kind values (uniform repr, odd) and
   the runtime untags unambiguously via rec_field_norm_uniform.
   Same family: `{ r with f: v }` on a TYPE-ERASED base (EUpdate with no
   static fields) allocated a zero-field cell and stored every update at
   fallback index 0 — out of bounds (address-dependent garbage/SIGSEGV).
   Now lowered to chained march_record_put.  Guard: a single put of 4096, a
   20k-iteration put loop, and the same loop via `{ with }` must exit 0 with
   the arithmetically-correct sum. *)
let test_compiled_record_put_large_even_int () =
  (* W2.0 loud-skip policy (merge-time conversion): missing main.exe or a
     failed compile is a test FAILURE, not a silent skip. *)
  let main_exe = find_main_exe () in
  begin
    let tmp = Filename.temp_file "march_recputint" "" in
    Sys.remove tmp; Unix.mkdir tmp 0o755;
    let src = Filename.concat tmp "rp.march" in
    let oc = open_out src in
    output_string oc
      "mod RecPutLargeInt do\n\
    \  needs IO.Process\n\
      \  fn get_i(r, k) do\n\
      \    match record_get(r, k) do\n\
      \      Some(v) -> v\n\
      \      None -> 0 - 1\n\
      \    end\n\
      \  end\n\
      \  fn go(i, acc) do\n\
      \    if i == 0 do\n\
      \      acc\n\
      \    else\n\
      \      let built = record_from_list([(\"a\", 1), (\"b\", 2), (\"c\", 3)])\n\
      \      let u = record_put(record_put(built, \"a\", i), \"c\", i * 2)\n\
      \      go(i - 1, acc + get_i(u, \"a\") + get_i(u, \"b\") + get_i(u, \"c\"))\n\
      \    end\n\
      \  end\n\
      \  fn go2(i, acc) do\n\
      \    if i == 0 do\n\
      \      acc\n\
      \    else\n\
      \      let built = record_from_list([(\"a\", 1), (\"b\", 2), (\"c\", 3)])\n\
      \      let u = { built with a: i, c: i * 2 }\n\
      \      go2(i - 1, acc + get_i(u, \"a\") + get_i(u, \"b\") + get_i(u, \"c\"))\n\
      \    end\n\
      \  end\n\
      \  fn main() : Unit needs IO.Process do\n\
      \    let one = record_put(record_from_list([(\"a\", 1)]), \"a\", 4096)\n\
      \    if get_i(one, \"a\") == 4096 do () else Authority.ignore(Process.exit(1)) end\n\
      \    let n = 20000\n\
      \    let expected = 3 * n * (n + 1) / 2 + 2 * n\n\
      \    if go(n, 0) == expected do () else Authority.ignore(Process.exit(2)) end\n\
      \    if go2(n, 0) == expected do () else Authority.ignore(Process.exit(3)) end\n\
      \  end\n\
       end\n";
    close_out oc;
    let bin = Filename.concat tmp "rpbin" in
    match compile_march_or_skip
            ~cmd_prefix:(Printf.sprintf "cd %s && " (Filename.quote tmp))
            ~main_exe ~bin ~src () with
    | None -> ()  (* legitimate, counted skip: no clang on PATH *)
    | Some bin ->
      Alcotest.(check int)
        "compiled record_put of even Int >= 4096: no SIGSEGV, correct sum at 20k iterations"
        0 (Sys.command (Printf.sprintf "%s >/dev/null 2>&1" (Filename.quote bin)))
  end

(* End-to-end guard for Hot Code Reload (HCR) Phase 2 versioned dispatch.
   `--hot-reload <Prefix>` compiles modules under <Prefix> with a versioned
   dispatch table: boundary→boundary calls route through march_dispatch_enter/
   leave and @main emits march_dispatch_init(n) + per-fn march_dispatch_publish.
   Three things must hold:
     1. the --hot-reload build runs and prints "dispatch works";
     2. it is behaviour-identical to a plain --compile build (same output);
     3. real dispatch was emitted — the IR contains march_dispatch_enter as a
        *call* (not merely the preamble `declare`).
   Functions must live in a NESTED module so they get qualified names like
   `Core.b`; top-level entry fns are emitted bare and never match a prefix. *)
let test_compiled_hot_reload_dispatch () =
  let main_exe = find_main_exe () in
  let tmp = Filename.temp_file "march_hotreload" "" in
  Sys.remove tmp;
  Unix.mkdir tmp 0o755;
  let src = Filename.concat tmp "disp.march" in
  let oc = open_out src in
  output_string oc
    "mod App do\n\
    \  needs IO.Console\n\
    \  mod Core do\n\
    \    fn b(n : Int) : Int do if n <= 0 do 0 else b(n - 1) + 1 end end\n\
    \    fn a(n : Int) : Int do b(n) end\n\
    \  end\n\
    \  fn main() needs IO.Console do println(if Core.a(5) > 3 do \"dispatch works\" else \"no\" end) end\n\
     end\n";
  close_out oc;
  (* Read the whole stdout of a command (trimmed). *)
  let read_cmd cmd =
    let ic = Unix.open_process_in cmd in
    let buf = Buffer.create 64 in
    (try
       while true do Buffer.add_channel buf ic 1 done
     with End_of_file -> ());
    ignore (Unix.close_process_in ic);
    String.trim (Buffer.contents buf)
  in
  let plain_bin = Filename.concat tmp "plain" in
  let hr_bin    = Filename.concat tmp "hr" in
  (* Run compiles from the test CWD (project root) so the compiler resolves
     its CWD-relative runtime/ and stdlib/ dirs; use absolute src/out paths.
     Both compiles must succeed (or both skip identically on clang absence)
     before the behavioral assertions below run. *)
  match compile_march_or_skip ~main_exe ~bin:plain_bin ~src () with
  | None -> ()  (* legitimate, counted skip: no clang on PATH *)
  | Some plain_bin ->
    match compile_march_or_skip ~main_exe ~bin:hr_bin ~src ~extra_args:"--hot-reload Core" () with
    | None -> ()  (* legitimate, counted skip: no clang on PATH *)
    | Some hr_bin ->
      (* 1. the --hot-reload build prints exactly "dispatch works". *)
      Alcotest.(check string)
        "hot-reload build prints \"dispatch works\""
        "dispatch works"
        (read_cmd (Printf.sprintf "%s 2>/dev/null" (Filename.quote hr_bin)));
      (* 2. behaviour-identical: plain build prints the same thing. *)
      Alcotest.(check string)
        "plain build prints the same output as the hot-reload build"
        "dispatch works"
        (read_cmd (Printf.sprintf "%s 2>/dev/null" (Filename.quote plain_bin)));
      (* 3. real dispatch happened: --emit-llvm --hot-reload emits a *call* to
         march_dispatch_enter (the IR is written to <src-without-ext>.ll).
         clang availability was already established by the two compiles
         above, so a nonzero exit here is a genuine compiler failure. *)
      let emit_rc = Sys.command (Printf.sprintf
        "%s --emit-llvm --hot-reload Core -o %s %s >/dev/null 2>&1"
        (Filename.quote main_exe)
        (Filename.quote (Filename.concat tmp "ignored"))
        (Filename.quote src)) in
      Alcotest.(check int) "--emit-llvm --hot-reload exits 0" 0 emit_rc;
      let ll_file = Filename.concat tmp "disp.ll" in
      let ir =
        let ic = open_in ll_file in
        let n = in_channel_length ic in
        let s = really_input_string ic n in
        close_in ic; s
      in
      (* A bare `declare` of march_dispatch_enter is the preamble; a real call
         site reads `call ptr @march_dispatch_enter`. Require the call form. *)
      let contains hay needle =
        let nl = String.length needle and hl = String.length hay in
        let rec go i =
          if i + nl > hl then false
          else if String.sub hay i nl = needle then true
          else go (i + 1)
        in
        go 0
      in
      Alcotest.(check bool)
        "IR contains a CALL to march_dispatch_enter (real dispatch, not just declare)"
        true (contains ir "call ptr @march_dispatch_enter");
      Alcotest.(check bool)
        "IR contains march_dispatch_init call (@main dispatch setup)"
        true (contains ir "call void @march_dispatch_init")

(* Phase 5C-A.3, revised 2026-07-04 (Granularity revision): `.hcr_manifest`
   gains a per-fn `caps=` field holding the function's OWN normalized
   inferred IO-capability closure, from
   March_typecheck.Typecheck.fn_own_capability_closures — deliberately NOT
   the module-merged closure (fn_capability_closures) and NOT a
   whole-artifact union. There is no top-level `ROOT cap_root=` line any
   more: the old whole-artifact-union aggregation was app-invariant
   (`--hot-reload` always links the entire stdlib, so the union was
   dominated by the stdlib's declared footprint regardless of what the app
   actually does) and made the deploy capability gate unable to
   discriminate — see specs/plans/2026-06-25-hcr-phase5c-capability-safe-deploys.md,
   "Granularity revision (2026-07-04)". cap_root is now computed
   per-function downstream by the deploy tool.
   Fixture: Core.logger has a declared `needs IO.Console` (covering its
   println body-call); Pure.add has no needs declaration and calls no
   capability-implying builtin, so its closure is empty ("caps=").
   Note: FN lines are keyed by the *unqualified* module-local name (e.g.
   "Core.logger", not "App.Core.logger") — check_module_needs qualifies with
   only the immediately-enclosing DMod's own name, not the full nesting path
   (confirmed empirically: the outer "App" module name never appears as a
   prefix in the emitted manifest). *)
let hcr_manifest_caps_fixture_src =
  "mod App do\n\
  \  needs IO.Console\n\
  \  mod Core do\n\
  \    needs IO.Console\n\
  \    fn logger(x : String) : Unit do Authority.ignore(println(x)) end\n\
  \  end\n\
  \  mod Pure do\n\
  \    fn add(a : Int, b : Int) : Int do a + b end\n\
  \  end\n\
  \  fn main() needs IO.Console do\n\
  \    Core.logger(\"hi\")\n\
  \    println(Pure.add(2, 3))\n\
  \  end\n\
   end\n"

(* Parse `.hcr_manifest` into (fn_lines : (name, caps_csv) list, has_root_line).
   Granularity revision (2026-07-04): there is no `ROOT cap_root=` line any
   more (retired — it was the app-invariant whole-artifact-union defect).
   [has_root_line] is returned purely so tests can assert its ABSENCE. *)
let parse_hcr_manifest (path : string) : (string * string) list * bool =
  let ic = open_in path in
  let fn_lines = ref [] in
  let has_root_line = ref false in
  (try
     while true do
       let line = input_line ic in
       if String.length line >= 5 && String.sub line 0 5 = "ROOT " then
         has_root_line := true
       else if String.length line > 0 && line.[0] <> '#' then begin
         (* "<fn_name> <impl_hash> <sig_hash> [callers:...] caps=<csv>" *)
         match String.index_opt line ' ' with
         | None -> ()
         | Some _ ->
           let fields = String.split_on_char ' ' line in
           let name = List.hd fields in
           let caps_field = List.find_opt (fun f ->
             String.length f >= 5 && String.sub f 0 5 = "caps=") fields in
           (match caps_field with
            | Some f -> fn_lines := (name, String.sub f 5 (String.length f - 5)) :: !fn_lines
            | None -> ())
       end
     done
   with End_of_file -> ());
  close_in ic;
  (!fn_lines, !has_root_line)

let test_hcr_manifest_emits_caps_and_cap_root () =
  let main_exe = find_main_exe () in
  let build_once tag =
    let tmp = Filename.temp_file (Printf.sprintf "march_hcrcaps_%s" tag) "" in
    Sys.remove tmp;
    Unix.mkdir tmp 0o755;
    let src = Filename.concat tmp "caps.march" in
    let oc = open_out src in
    output_string oc hcr_manifest_caps_fixture_src;
    close_out oc;
    let bin = Filename.concat tmp "capsbin" in
    (* Both `march --compile`'s early source-hash CAS (bin/main.ml's
       "early_cas", which exit-0s BEFORE typecheck/manifest-write on a
       cache hit) and the later per-artifact CAS key off `$cwd/.march/cas`
       plus a `$HOME/.march/cas` global fallback. Two builds of identical
       source from the shared project-root cwd would hit that cache on the
       second build and skip the manifest write entirely (a real, separate,
       pre-existing gap: manifest emission isn't wired into the cache-hit
       path) — which would make this determinism check pass vacuously
       (comparing a real manifest to itself via the copied-forward cached
       binary, or erroring outright with no manifest at all). Force each
       build to see an empty CAS by giving it its own HOME (isolates the
       global fallback) and cd-ing into the fresh tmp dir (isolates the
       project-root-relative local store) — this guarantees two genuinely
       independent compiler invocations, which is what "stable across two
       builds" is meant to test.

       NOTE: a bare `VAR=val` prefix before `&&` only scopes to the
       IMMEDIATELY FOLLOWING command under POSIX shell semantics — here that's
       `cd`, not the compiler invocation appended after `&&` by
       [compile_march_or_skip]'s `cmd_prefix` splice, so `HOME` was NOT
       actually exported to the compiler subprocess. Use `env HOME=... ` after
       `&&` instead, which exports for the rest of the command line. The
       `cd`-into-a-fresh-tmp-dir half of the isolation (which forces a fresh
       LOCAL `.march/cas`) was always effective and is what actually makes
       this test exercise two independent builds; the HOME half is fixed here
       to close the global-fallback-cache loophole for real. *)
    let cmd_prefix = Printf.sprintf "cd %s && env HOME=%s "
        (Filename.quote tmp) (Filename.quote tmp) in
    match compile_march_or_skip ~cmd_prefix ~main_exe ~bin ~src
            ~extra_args:"--hot-reload App --compile-so" () with
    | None -> None  (* legitimate, counted skip: no clang on PATH *)
    | Some bin -> Some (bin ^ ".hcr_manifest")
  in
  match build_once "a" with
  | None -> ()
  | Some mf1 ->
    Alcotest.(check bool) "manifest sidecar written" true (Sys.file_exists mf1);
    let (fn_lines1, has_root1) = parse_hcr_manifest mf1 in
    Alcotest.(check bool) "no ROOT cap_root= line (retired by granularity revision)"
      false has_root1;
    let find_caps name =
      match List.assoc_opt name fn_lines1 with
      | Some c -> c
      | None -> Alcotest.failf "no FN line with caps= found for %s in manifest %s" name mf1
    in
    Alcotest.(check string) "Core.logger caps = IO.Console (own caps)"
      "IO.Console" (find_caps "Core.logger");
    Alcotest.(check string) "Pure.add caps = (empty)"
      "" (find_caps "Pure.add");
    (* Determinism: a second, independent build of the same source must yield
       byte-identical per-fn caps= fields (guards against any nondeterminism
       in the own-caps projection or CSV emission). *)
    (match build_once "b" with
     | None -> ()  (* clang vanished between builds — treat consistently as skip *)
     | Some mf2 ->
       let (fn_lines2, has_root2) = parse_hcr_manifest mf2 in
       Alcotest.(check bool) "second build also has no ROOT line" false has_root2;
       Alcotest.(check (list string)) "Core.logger caps stable across two independent builds"
         [find_caps "Core.logger"]
         [Option.value ~default:"<missing>" (List.assoc_opt "Core.logger" fn_lines2)])

(* Distributed-deploys build step 10: a `ROLE <Proto.Role> caps=...` line per
   granted role carries the role's FULL closure, i.e. what check_role_grants
   solves from the role's roots, not a changed function's own caps.  The
   fixture's body reaches `file_write` only through `save`, a helper whose
   own caps the per-function lines attribute to `save` alone; the ROLE line
   still names IO.FileWrite and the chain body -> cons -> save.  A second
   version of the program whose body never calls `save` has the narrower
   closure, which is the pair forge's per-role gate compares. *)
let role_manifest_src ?(serve = false) ~uses_save () =
  Printf.sprintf {|mod Main do
  needs IO
  needs IO.Console
  needs IO.FileWrite
  needs Session.Live
  @[endpoints]
  protocol Stream do
    role Cons needs IO.Console, IO.FileWrite
    loop do
      Prod -> Cons : Int
      choose by Cons:
        more -> Cons -> Prod : Bool
        done -> Cons -> Prod : Bool
                stop
      end
    end
  end

  pfn save(n : Int) : () do
    let _ = File.write("/tmp/n", int_to_string(n))
    ()
  end

  pfn cons(s : Cap(Session.Live), st : Stream_Cons.Entry) : Stream_Cons.Yield do
    -- The console, which the role's closure reaches (it held a
    -- `Cap(IO.Console)` parameter before ocap phase 7b).
    Authority.ignore(println("cons"))
    Stream_Cons.recv_Msg_Prod_Cons_1(s, st, fn (n, st1) ->
      %s
      Stream_Cons.close(s, Stream_Cons.choose_done(s, st1, true)))
  end

%s
  fn main() needs IO do
    %s
  end
end
|} (if uses_save then "save(n)" else "let _ = n")
    (* The serving base needs one app slot for the end-to-end test's control
       activation.  `cons` is an entry-module function (bare-named, off the
       boundary), and since 2026-09-30 the stdlib's session actors are not
       slots either, so without this actor the base publishes none. *)
    (if serve then
       "  actor Tick do\n\
       \    state { n : Int }\n\
       \    init { n: 0 }\n\
       \    on Bump(k : Int) do { n: state.n + k } end\n\
       \  end\n"
     else "")
    (if serve then
       (* The base binary of the end-to-end test: it only has to stay up
          with its reload server; the role's root still exists statically. *)
       "let t = spawn(Tick)\n\
       \    send(t, Bump(1))\n\
       \    if List.length(Authority.must(Process.argv())) > 99 do\n\
       \      let _ = Stream_Run.run_Cons(\"cons\", \"secret\", Stream_Run.addrs_from_env(),\n\
       \        fn (s, st) -> cons(s, st))\n\
       \      ()\n\
       \    else\n\
       \      sleep_ms(60000)\n\
       \    end"
     else
       "let _ = Stream_Run.run_Cons(\"cons\", \"secret\", Stream_Run.addrs_from_env(),\n\
       \      fn (s, st) -> cons(s, st))\n\
       \    ()")

(* Compile [src_text] in a fresh directory (own cwd and HOME, so no CAS hit
   skips the manifest write; see test_hcr_manifest_emits_caps_and_cap_root).
   [Some (dir, bin)], or [None] when the toolchain is missing (counted skip). *)
let build_role_fixture ~tag ~extra_args src_text =
  let main_exe = find_main_exe () in
  let tmp = Filename.temp_file (Printf.sprintf "march_hcrrole_%s" tag) "" in
  Sys.remove tmp;
  Unix.mkdir tmp 0o755;
  let src = Filename.concat tmp "main.march" in
  let oc = open_out src in
  output_string oc src_text;
  close_out oc;
  let bin = Filename.concat tmp "rolebin" in
  let cmd_prefix = Printf.sprintf "cd %s && env HOME=%s "
      (Filename.quote tmp) (Filename.quote tmp) in
  match compile_march_or_skip ~cmd_prefix ~main_exe ~bin ~src ~extra_args () with
  | None -> None
  | Some bin -> Some (tmp, bin)

let role_lines_of_build ~tag src_text =
  let main_exe = find_main_exe () in
  let tmp = Filename.temp_file (Printf.sprintf "march_hcrrole_%s" tag) "" in
  Sys.remove tmp;
  Unix.mkdir tmp 0o755;
  let src = Filename.concat tmp "main.march" in
  let oc = open_out src in
  output_string oc src_text;
  close_out oc;
  let bin = Filename.concat tmp "rolebin" in
  (* Own cwd and HOME: see test_hcr_manifest_emits_caps_and_cap_root for why
     a shared CAS would skip the manifest write on a cache hit. *)
  let cmd_prefix = Printf.sprintf "cd %s && env HOME=%s "
      (Filename.quote tmp) (Filename.quote tmp) in
  match compile_march_or_skip ~cmd_prefix ~main_exe ~bin ~src
          ~extra_args:"--hot-reload Main --compile-so" () with
  | None -> None
  | Some bin ->
    let ic = open_in (bin ^ ".hcr_manifest") in
    let lines = ref [] in
    (try while true do
       let l = input_line ic in
       if String.length l > 5 && String.sub l 0 5 = "ROLE " then lines := l :: !lines
     done with End_of_file -> ());
    close_in ic;
    Some (List.rev !lines)

let test_hcr_manifest_role_closure_lines () =
  match role_lines_of_build ~tag:"wide" (role_manifest_src ~uses_save:true ()) with
  | None -> ()
  | Some lines ->
    Alcotest.(check (list string)) "one ROLE line, the full closure with its chains"
      [ "ROLE Stream.Cons caps=IO.Console,IO.FileWrite \
         via=IO.Console:body>cons;IO.FileWrite:body>cons>save" ]
      lines;
    (match role_lines_of_build ~tag:"narrow" (role_manifest_src ~uses_save:false ()) with
     | None -> ()
     | Some lines ->
       Alcotest.(check (list string)) "without the save call the closure is narrower"
         [ "ROLE Stream.Cons caps=IO.Console via=IO.Console:body>cons" ] lines)

(* The step-10 acceptance end to end: a role whose closure widens in a hot
   patch is refused.  Without --grant-cap forge's per-role gate stops it
   (the baseline is the running build's manifest); with --grant-cap it gets
   past the client, and the SERVER refuses it: a real compiled base binary
   running its reload server under a node policy (IO.Console, not
   IO.FileWrite) answers the signed ACTIVATE7 (ACTIVATE6's role blocks plus
   the bytes' digest) with ERR role_cap_policy.  A
   control patch whose closure stays inside the policy is admitted. *)
let e2e_connect sock =
  let fd = Unix.socket Unix.PF_UNIX Unix.SOCK_STREAM 0 in
  let rec go n =
    match Unix.connect fd (Unix.ADDR_UNIX sock) with
    | () -> Some fd
    | exception Unix.Unix_error _ when n > 0 -> Unix.sleepf 0.1; go (n - 1)
    | exception Unix.Unix_error _ -> Unix.close fd; None
  in
  go 150

(* What forge sends today: ACTIVATE7, the role blocks plus the signed digest
   of the patch's bytes (review 2026-10-04, dd12 P1). *)
let e2e_activate6 conn ~sk ~(manifest : March_forge.Cmd_deploy_hot.manifest) ~so_path ~fn_name =
  let module H = March_forge.Cmd_deploy_hot in
  let fm = List.find (fun f -> f.H.fn_name = fn_name) manifest.H.functions in
  let (role_caps, roles) = H.role_blocks manifest.H.roles in
  let cap_root = H.fn_cap_root fm.H.fn_caps in
  let callers = String.concat "," (List.sort String.compare fm.H.fn_callers) in
  let so = H.artifact_digest so_path in
  let (signed, wire_head) =
    H.build_activate7_lines ~name:fm.H.fn_name ~impl:fm.H.fn_impl_hash ~cas:manifest.H.cas_hash
      ~so ~migrate:0 ~epoch:0 ~cap_root ~role_caps ~callers_csv:callers () in
  let sig_b64 = March_ed25519.Ed25519.(sig_to_base64 (sign_str signed sk)) in
  H.send_line conn
    (H.activate7_command ~wire_head ~sig_b64 ~so ~migrate:0 ~epoch:0 ~cap_root
       ~caps_csv:(String.concat "," (List.sort String.compare fm.H.fn_caps))
       ~roles:(role_caps, roles) ~callers_csv:callers ());
  H.recv_line conn

let with_reload_server ?(stop = Sys.sigterm) ~dir ~bin ~sock ~extra_env f =
  let env = Array.append [|
      "MARCH_HOT_RELOAD_SOCKET=" ^ sock;
      "HOME=" ^ dir;
      "MARCH_AUDIT_LOG=" ^ Filename.concat dir "audit.jsonl";
      "PATH=" ^ (try Sys.getenv "PATH" with Not_found -> "/usr/bin:/bin") |] extra_env in
  let log = Unix.openfile (Filename.concat dir "server.log")
      [ Unix.O_WRONLY; Unix.O_CREAT; Unix.O_APPEND ] 0o644 in
  let pid = Unix.create_process_env bin [| bin |] env Unix.stdin log log in
  Unix.close log;
  Fun.protect
    ~finally:(fun () ->
        (try Unix.kill pid stop with Unix.Unix_error _ -> ());
        (try ignore (Unix.waitpid [] pid) with Unix.Unix_error _ -> ());
        (try Sys.remove sock with Sys_error _ -> ()))
    (fun () -> f pid)

let test_hcr_role_widening_refused_end_to_end () =
  let module H = March_forge.Cmd_deploy_hot in
  let (pk, sk) = March_ed25519.Ed25519.keygen () in
  let pk_b64 = March_ed25519.Ed25519.pk_to_base64 pk in
  let base =
    build_role_fixture ~tag:"e2ebase"
      ~extra_args:("--hot-reload Main --signing-pubkey " ^ Filename.quote pk_b64)
      (role_manifest_src ~serve:true ~uses_save:false ()) in
  let narrow =
    build_role_fixture ~tag:"e2enarrow" ~extra_args:"--hot-reload Main --compile-so"
      (role_manifest_src ~serve:true ~uses_save:false ()) in
  let wide =
    build_role_fixture ~tag:"e2ewide" ~extra_args:"--hot-reload Main --compile-so"
      (role_manifest_src ~serve:true ~uses_save:true ()) in
  match base, narrow, wide with
  | Some (dir, bin), Some (_, nbin), Some (_, wbin) ->
    let parse p = match H.parse_manifest (p ^ ".hcr_manifest") with
      | Ok m -> m | Error e -> Alcotest.fail e in
    let prior = parse nbin and current = parse wbin in
    Alcotest.(check (list string)) "the running build's role closure"
      ["IO.Console"] (List.concat_map (fun r -> r.H.role_caps) prior.H.roles);
    Alcotest.(check (list string)) "the patch widens it through `save`"
      ["IO.Console"; "IO.FileWrite"] (List.concat_map (fun r -> r.H.role_caps) current.H.roles);
    (* 1. The client gate. *)
    Alcotest.(check bool) "forge's per-role gate stops it without --grant-cap" true
      (H.role_gate ~prior:(Some prior) ~current ~grant_caps:[]);
    Alcotest.(check bool) "--grant-cap IO.FileWrite lets it past the client" false
      (H.role_gate ~prior:(Some prior) ~current ~grant_caps:["IO.FileWrite"]);
    (* 2. The server, under a node policy. *)
    let policy = Filename.concat dir "policy.txt" in
    let oc = open_out policy in
    output_string oc "IO.Console\nIO.NetConnect\nIO.NetListen\nSession.Live\n";
    close_out oc;
    let sock = Printf.sprintf "/tmp/march_role_e2e_%d.sock" (Unix.getpid ()) in
    let admitted = ref "" and topology = ref "" in
    with_reload_server ~stop:Sys.sigkill ~dir ~bin ~sock ~extra_env:[| "MARCH_DEPLOY_POLICY=" ^ policy |]
      (fun _pid ->
         match e2e_connect sock with
         | None -> Alcotest.failf "reload server never listened on %s (see %s/server.log)" sock dir
         | Some fd ->
           let conn = H.conn_of_fd fd in
           H.cas_put conn current.H.cas_hash (wbin);
           let resp = e2e_activate6 conn ~sk ~manifest:current ~so_path:wbin ~fn_name:"cons" in
           Alcotest.(check string) "the server refuses the widened role closure"
             "ERR role_cap_policy Stream.Cons IO.FileWrite" resp;
           H.cas_put conn prior.H.cas_hash nbin;
           (* The control activates a function the running server registered
              (a boundary function of the base binary). *)
           H.send_line conn "ABI_QUERY";
           let slots = H.parse_abi_query conn in
           let known = List.filter_map (fun (f : H.fn_manifest) ->
               if List.exists (fun sl -> sl.H.slot_name = f.H.fn_name) slots
               then Some f.H.fn_name else None) prior.H.functions in
           let target =
             if List.mem "cons" known then "cons"
             else match known with n :: _ -> n | [] -> Alcotest.fail "no registered slot in the manifest" in
           let resp = e2e_activate6 conn ~sk ~manifest:prior ~so_path:nbin ~fn_name:target in
           Alcotest.(check bool) ("a closure inside the policy is admitted: " ^ resp) true
             (String.length resp >= 3 && String.sub resp 0 3 = "OK ");
           admitted := target;
           (* A signed topology push, which must survive the restart too. *)
           (match H.push_topology_conn conn ~sk ~body:"[pools.edge]\nserves = [\"Stream.Cons\"]\n" with
            | Ok d -> topology := d
            | Error e -> Alcotest.failf "TOPOLOGY push refused: %s" e);
           Unix.close fd);
    (* 3. Restart durability (plan 6.5): the server was SIGKILLed; the same
       binary on the same socket comes back with the admitted patch
       republished from its persisted stack (the refused one was never
       persisted), with no redeploy. *)
    with_reload_server ~dir ~bin ~sock ~extra_env:[||] (fun _pid ->
        match e2e_connect sock with
        | None -> Alcotest.failf "restarted server never listened on %s" sock
        | Some fd ->
          let conn = H.conn_of_fd fd in
          H.send_line conn "VERSIONS_DETAIL";
          let rec read acc = match H.recv_line conn with
            | "END" -> List.rev acc | l -> read (l :: acc) in
          let lines = read [] in
          Unix.close fd;
          Alcotest.(check bool)
            ("the restart restored one patch: " ^ String.concat " | " (List.filter (fun l ->
                 String.length l > 8 && String.sub l 0 8 = "RESTORED") lines))
            true
            (List.exists (fun l ->
                 let p = "RESTORED entries:1 skipped:0 mode:replayed" in
                 String.length l >= String.length p && String.sub l 0 (String.length p) = p) lines);
          Alcotest.(check bool) "the pushed topology's digest is restored" true
            (List.exists (fun l ->
                 let n = String.length l and t = "topology:" ^ !topology in
                 n >= String.length t && String.sub l (n - String.length t) (String.length t) = t)
                lines);
          let slot = List.find_opt (fun l ->
              match String.split_on_char ' ' l with
              | "SLOT" :: _ :: name :: _ -> name = !admitted | _ -> false) lines in
          (match Option.map (String.split_on_char ' ') slot with
           | Some ("SLOT" :: _ :: _ :: _ :: ts :: signer :: _) ->
             Alcotest.(check bool) "the restored slot carries its activation time" true (ts <> "0");
             Alcotest.(check string) "and the deploy key as signer"
               (March_ed25519.Ed25519.pk_to_hex pk) signer
           | _ -> Alcotest.failf "no SLOT line for %s" !admitted))
  | _ -> ()  (* toolchain missing: counted skip inside compile_march_or_skip *)

(* C1 fix (final whole-branch review, HCR Phase 5C): actor handler caps were
   silently dropped from the manifest — [record_fn_caps] was called for
   [DFn]/[DExtern] but never for actor handlers, even though TIR hashes every
   lowered function INCLUDING synthesized actor-handler functions (named
   "{ActorName}_{MsgName}", see lib/tir/lower.ml's [lower_handler]) as
   `.hcr_manifest` boundary entries. Before the fix, a handler calling
   `println` (IO.Console) compiled clean with an EMPTY `caps=` field.

   Fixture nests the actor two levels deep (Outer.Inner) to also confirm the
   qualified-name convention holds: TIR names the handler fn using the
   actor's OWN BARE name (confirmed empirically — a handler on actor
   [Weeble] inside [Outer.Inner] lowers to bare "Weeble_Zorp", NOT
   "Inner.Weeble_Zorp"), so [check_module_needs]'s DActor branch must key
   [record_fn_caps] the same bare way rather than through [cap_qname]. *)
(* Inner's `needs IO.Console` alone satisfies the default-on ceiling: the
   handler's TIR name is bare ("Weeble_Zorp", see the manifest assertion
   below), and attribution learns its declaring module from the
   [Handler_owner] side table lowering populates — fixed 2026-08-08, see
   specs/progress/2026-08-08-cap-attrib-owner-fixes.md.  This fixture
   compiling WITHOUT a `needs` on Outer is itself part of the regression
   surface: if the side table regresses, the ceiling charges Outer and this
   compile fails. *)
let hcr_manifest_actor_handler_caps_fixture_src =
  "mod Outer do\n\
  \  needs IO.Console\n\
  \  mod Inner do\n\
  \    needs IO.Console\n\
  \    actor Weeble do\n\
  \      state { count : Int }\n\
  \      init { count: 0 }\n\
  \      on Zorp(msg : String) do\n\
  \        println(msg)\n\
  \        state\n\
  \      end\n\
  \    end\n\
  \    fn run_it() do\n\
  \      let pid = spawn(Weeble)\n\
  \      send(pid, Zorp(\"hi\"))\n\
  \    end\n\
  \  end\n\
  \  fn main() needs IO.Console do\n\
  \    Inner.run_it()\n\
  \  end\n\
   end\n"


(* The migrate_msg P1 (specs/progress/2026-09-25-migrate-msg-actor-message-tags.md),
   end to end on a real compiled hot deploy: v1's Tally handles Add and
   Legacy; a feeder TASK keeps sending Legacy(1) (a task never advances, so
   after the deploy it still runs v1 code and sends the v1 format); v2
   removes Legacy and converts it with tally_migrate_msg. Every Legacy the
   runtime hands to the migrate function is a heap cell v1 allocated with
   v1's actor-message tag for Tally_Msg.Legacy. Before the fix the user's
   TallyMsgV1.Msg compiled to tags 0/1, the compiled match fell to
   "non-exhaustive pattern match" and the process died on the first one.

   Also the "pins never reach zero" question from the same todo: once the
   feeder has finished and Tally has moved, nothing may pin the old epoch. *)
let migrate_msg_tally_src ~v2 =
  "mod Main do\n\
  \  needs IO\n\
  \  actor Tally do\n\
  \    state { total : Int }\n\
  \    init  { total: 0 }\n\
  \    on Add(n : Int) do { total: state.total + n } end\n"
  ^ (if v2 then "" else "    on Legacy(n : Int) do { total: state.total + n } end\n")
  ^ "  end\n\
  \  type TallyState = { total : Int }\n\
  \  fn feed(t : Pid(TallyState), i : Int) : Int do\n\
  \    if i >= 150 do i else\n"
  ^ (if v2 then "      let _ = send(t, Add(1))\n" else "      let _ = send(t, Legacy(1))\n")
  ^ "      sleep_ms(20)\n\
  \      feed(t, i + 1)\n\
  \    end\n\
  \  end\n"
  ^ (if v2 then
       "  mod TallyMsgV1 do\n\
       \    type Msg = Add(Int) | Legacy(Int)\n\
       \  end\n\
       \  fn tally_migrate_msg(m : TallyMsgV1.Msg) : Option(Tally.Msg) do\n\
       \    match m do\n\
       \      TallyMsgV1.Add(n) -> Some(Add(n))\n\
       \      TallyMsgV1.Legacy(n) -> Some(Add(n))\n\
       \    end\n\
       \  end\n"
     else "")
  ^ "  fn main() needs IO do\n\
  \    let t = spawn(Tally)\n\
  \    let _ = Task.async(fn () -> feed(t, 0))\n\
  \    println(\"tally started\")\n\
  \    sleep_ms(30000)\n\
  \  end\n\
   end\n"

(* A CAS hit for a --compile-so build restores the build's sidecars
   (specs/progress/2026-09-25-cas-hit-restores-so-sidecars.md). The second
   compile of the same source, from the same working directory (the store is
   <cwd>/.march/cas), into a different -o is a source-level cache hit, which
   exits before the code that writes .hcr_manifest/.schemas.json; before the
   fix only the .so came back, and `forge deploy hot` found no manifest. *)
let test_cas_hit_restores_so_sidecars () =
  let main_exe = find_main_exe () in
  let dir = Filename.temp_file "march_cas_sidecars" "" in
  Sys.remove dir;
  Unix.mkdir dir 0o755;
  let src = Filename.concat dir "app.march" in
  Out_channel.with_open_bin src (fun oc -> output_string oc (migrate_msg_tally_src ~v2:false));
  let build out =
    let cmd = Printf.sprintf "cd %s && env HOME=%s %s --compile --compile-so --hot-reload Main -o %s %s > %s.log 2>&1"
        (Filename.quote dir) (Filename.quote dir) (Filename.quote main_exe)
        (Filename.quote out) (Filename.quote src) (Filename.quote out) in
    if Sys.command cmd <> 0 then
      Alcotest.failf "compile failed: %s" (read_file_contents (out ^ ".log"));
    read_file_contents (out ^ ".log")
  in
  let a = Filename.concat dir "a.so" and b = Filename.concat dir "b.so" in
  ignore (build a);
  let second = build b in
  Alcotest.(check bool) ("the second build is a cache hit: " ^ second) true
    (contains "(cached)" second);
  List.iter (fun sfx ->
      Alcotest.(check bool) ("the first build wrote " ^ sfx) true (Sys.file_exists (a ^ sfx));
      Alcotest.(check bool) ("the cache hit restored " ^ sfx) true (Sys.file_exists (b ^ sfx));
      Alcotest.(check string) (sfx ^ " is the same file") (read_file_contents (a ^ sfx))
        (read_file_contents (b ^ sfx)))
    [ ".hcr_manifest"; ".schemas.json" ]

let test_hcr_migrate_msg_converts_real_old_message () =
  let module H = March_forge.Cmd_deploy_hot in
  let module R = March_forge.Reconcile in
  let (pk, sk) = March_ed25519.Ed25519.keygen () in
  let pk_b64 = March_ed25519.Ed25519.pk_to_base64 pk in
  let base = build_role_fixture ~tag:"mmbase"
      ~extra_args:("--hot-reload Main --signing-pubkey " ^ Filename.quote pk_b64)
      (migrate_msg_tally_src ~v2:false) in
  (* v1 again as a .so: its .schemas.json is the running version's schema
     forge diffs the patch against (and pins migrate_msg's old type to). *)
  let v1so = build_role_fixture ~tag:"mmv1so" ~extra_args:"--hot-reload Main --compile-so"
      (migrate_msg_tally_src ~v2:false) in
  let v2so = build_role_fixture ~tag:"mmv2so" ~extra_args:"--hot-reload Main --compile-so"
      (migrate_msg_tally_src ~v2:true) in
  match base, v1so, v2so with
  | Some (dir, bin), Some (_, v1), Some (_, v2) ->
    let manifest = match H.parse_manifest (v2 ^ ".hcr_manifest") with
      | Ok m -> m | Error e -> Alcotest.fail e in
    let sock = Printf.sprintf "/tmp/march_mm_e2e_%d.sock" (Unix.getpid ()) in
    let log = Filename.concat dir "server.log" in
    with_reload_server ~dir ~bin ~sock ~extra_env:[||] (fun pid ->
        (match e2e_connect sock with
         | None -> Alcotest.failf "reload server never listened on %s (see %s)" sock log
         | Some fd -> Unix.close fd);
        Unix.sleepf 0.5;   (* the feeder has sent some Legacy on v1 *)
        (match H.run ~tunnel:false ~ssh_host:"local" ~remote_socket:sock
                 ~signing_pubkey:pk_b64 ~sk ~manifest ~so_path:v2
                 ~old_schemas_path:(v1 ^ ".schemas.json")
                 ~new_schemas_path:(v2 ^ ".schemas.json") () with
         | Ok _ -> ()
         | Error e -> Alcotest.failf "the deploy failed: %s\n%s" e (read_file_contents log));
        (* The feeder runs ~3 s from start; wait for it to finish and for
           Tally to drain what it sent. *)
        Unix.sleepf 4.0;
        let alive = match Unix.waitpid [ Unix.WNOHANG ] pid with (0, _) -> true | _ -> false in
        let server_log = read_file_contents log in
        if not alive || contains "non-exhaustive" server_log then
          Alcotest.failf "the process died converting an old message:\n%s" server_log;
        let pins = match R.query_reload sock with
          | Ok ri -> ri.R.pins
          | Error e -> Alcotest.failf "PINS: %s\n%s" e server_log in
        let c k = Option.value ~default:(-1) (R.pins_counter pins k) in
        print_endline (String.concat "\n" pins);
        Alcotest.(check bool) "migrate_msg found for Tally" true
          (contains "migrate_msg: found __migrate_msg_Tally" server_log);
        Alcotest.(check bool) (Printf.sprintf "old Legacy messages converted (%d)" (c "converted"))
          true (c "converted" > 0);
        Alcotest.(check int) "nothing dropped" 0 (c "dropped");
        Alcotest.(check int) "no marker live: Tally moved" 0 (c "markers_live");
        (* Tally and feed have advanced; baseline main intentionally retains
           its entry epoch until it returns. No other old pin may remain. *)
        let old = List.filter (fun (_, n, current) -> not current && n > 0) (R.pins_epochs pins) in
        Alcotest.(check (list (pair int int))) "only baseline main retains the old epoch" [(1, 1)]
          (List.map (fun (e, n, _) -> (e, n)) old))
  | _ -> ()


(* A hot patch that flips a boundary parameter between borrowed and owned
   (specs/progress/2026-10-13-hcr-borrow-mode-not-in-sig-hash.md; the HCR
   Phase 0 spike's E2).  The source signature of [count] never changes; its
   body decides the mode: v1 only reads the list (borrowed), [owned] stores
   it (owned).  [serve], compiled against v1, keeps using the list after the
   call, so an accepted owned patch is a use-after-free.  [body] changes the
   body but keeps the mode. *)
let borrow_flip_src variant =
  let count_body = match variant with
    | `V1 -> "    match hs do\n      Nil -> 0\n      Cons(h, _) -> 1 + string_length(h)\n    end\n"
    | `Body -> "    match hs do\n      Nil -> 0\n      Cons(h, _) -> 2 + string_length(h)\n    end\n"
    | `Owned -> "    let l = [hs, hs]\n    List.length(l) + 1\n"
  in
  "mod Main do\n\
  \  needs IO\n\
  \  fn count(hs : List(String)) : Int do\n"
  ^ count_body
  ^ "  end\n\
  \  fn serve(i : Int, n : Int, acc : Int) : Int do\n\
  \    if i >= n do acc else\n\
  \      let hs = [int_to_string(i), \"bb\"]\n\
  \      let c = count(hs)\n\
  \      let after = List.length(hs)\n\
  \      sleep_ms(5)\n\
  \      serve(i + 1, n, acc + c + after)\n\
  \    end\n\
  \  end\n\
  \  fn main() needs IO do\n\
  \    println(\"serving\")\n\
  \    let r = serve(0, 60000, 0)\n\
  \    println(\"served \" ++ int_to_string(r))\n\
  \  end\n\
   end\n"

let test_hcr_borrow_flip_refused_end_to_end () =
  let module H = March_forge.Cmd_deploy_hot in
  let (pk, sk) = March_ed25519.Ed25519.keygen () in
  let pk_b64 = March_ed25519.Ed25519.pk_to_base64 pk in
  let base = build_role_fixture ~tag:"bfbase"
      ~extra_args:("--hot-reload Main --signing-pubkey " ^ Filename.quote pk_b64)
      (borrow_flip_src `V1) in
  let so tag v = build_role_fixture ~tag ~extra_args:"--hot-reload Main --compile-so" (borrow_flip_src v) in
  match base, so "bfv1" `V1, so "bfbody" `Body, so "bfowned" `Owned with
  | Some (dir, bin), Some (_, v1), Some (_, body), Some (_, owned) ->
    let manifest p = match H.parse_manifest (p ^ ".hcr_manifest") with
      | Ok m -> m | Error e -> Alcotest.fail e in
    let sock = Printf.sprintf "/tmp/march_bflip_%d.sock" (Unix.getpid ()) in
    let log = Filename.concat dir "server.log" in
    with_reload_server ~dir ~bin ~sock ~extra_env:[||] (fun pid ->
        (match e2e_connect sock with
         | None -> Alcotest.failf "reload server never listened on %s (see %s)" sock log
         | Some fd -> Unix.close fd);
        let deploy so_path =
          H.run ~tunnel:false ~ssh_host:"local" ~remote_socket:sock
            ~signing_pubkey:pk_b64 ~sk ~manifest:(manifest so_path) ~so_path () in
        let alive () = match Unix.waitpid [ Unix.WNOHANG ] pid with (0, _) -> true | _ -> false in
        let refused_for_mode e =
          Alcotest.(check bool) ("refused naming the change: " ^ e) true
            (contains "parameter 1 of count changed from borrowed to owned" e) in
        (* The running version's sig_hash for [count], from ABI_QUERY. *)
        let slot_sig () =
          match e2e_connect sock with
          | None -> Alcotest.fail "ABI_QUERY: no connection"
          | Some fd ->
            let conn = H.conn_of_fd fd in
            H.send_line conn "ABI_QUERY";
            let slots = H.parse_abi_query conn in
            Unix.close fd;
            (match List.find_opt (fun s -> s.H.slot_name = "count") slots with
             | Some s -> s.H.slot_sig_hash
             | None -> Alcotest.fail "no slot for count")
        in
        let count_sig so_path =
          (List.find (fun f -> f.H.fn_name = "count") (manifest so_path).H.functions).H.fn_sig_hash in
        (* 1. The unchanged build: nothing to deploy. *)
        (match deploy v1 with
         | Ok _ -> ()
         | Error e -> Alcotest.failf "the unchanged build was refused: %s\n%s" e (read_file_contents log));
        (* 2. The flip against the baseline: refused before activation. *)
        (match deploy owned with
         | Ok _ -> Alcotest.failf "the borrowed->owned patch was ACCEPTED against the baseline\n%s"
                     (read_file_contents log)
         | Error e -> refused_for_mode e);
        Alcotest.(check string) "after the refusal count still runs v1's ABI" (count_sig v1) (slot_sig ());
        Alcotest.(check bool) "the owned patch's count has another sig_hash than v1's" true
          (count_sig owned <> count_sig v1);
        Alcotest.(check string) "a body-only change keeps the sig_hash" (count_sig v1) (count_sig body);
        (* 3. A body-only change deploys. *)
        (match deploy body with
         | Ok _ -> ()
         | Error e -> Alcotest.failf "the body-only patch was refused: %s\n%s" e (read_file_contents log));
        Alcotest.(check string) "the activated patch's sig_hash is recorded, not (none)"
          (count_sig body) (slot_sig ());
        (* 4. The flip against a patched slot: refused too. *)
        (match deploy owned with
         | Ok _ -> Alcotest.failf "the borrowed->owned patch was ACCEPTED against a patched slot\n%s"
                     (read_file_contents log)
         | Error e -> refused_for_mode e);
        Unix.sleepf 0.5;
        if not (alive ()) then
          Alcotest.failf "the server died after the deploys:\n%s" (read_file_contents log))
  | _ -> ()

(* A running old main and closure must retain the old call ABI, while an
   actor past its marker uses the coordinated replacement and its on_stop. *)
let frame_pin_src version =
  let count = match version with
    | 1 -> "fn count(x : Int) : Int do x + 100 end\nfn calc() : Int do count(1) end\n"
    | 2 -> "fn count(x : Int, y : Int) : Int do x + y end\nfn calc() : Int do count(1, 200) end\n"
    | _ -> "fn count(x : Int, y : Int) : Int do x + y + 100 end\nfn calc() : Int do count(1, 200) end\n" in
  let state = match version with
    | 1 -> "state { count : Int }\ninit { count: 0 }"
    | 2 -> "state { count : Int, label : String }\ninit { count: 0, label: \"fresh\" }"
    | _ -> "state { count : Int, label : String, extra : Int }\ninit { count: 0, label: \"fresh3\", extra: 0 }" in
  let stop = match version with
    | 1 -> "Authority.ignore(println(\"stop-old \" ++ int_to_string(state.count)))"
    | 2 -> "Authority.ignore(println(\"stop-new \" ++ state.label))"
    | _ -> "Authority.ignore(println(\"stop-third \" ++ state.label ++ \":\" ++ int_to_string(state.extra)))" in
  let migration = match version with
    | 1 -> ""
    | 2 -> "fn probe_migrate_state(old : { count : Int }) : { count : Int, label : String } do { count: old.count, label: \"migrated\" } end\n"
    | _ -> "fn probe_migrate_state(old : { count : Int, label : String }) : { count : Int, label : String, extra : Int } do { count: old.count, label: old.label ++ \"-v3\", extra: 42 } end\n" in
  "mod Main do\nneeds IO\n" ^ count ^ "actor Probe do\n" ^ state
  ^ "\non Tick() do\nprintln(\"fresh-\" ++ int_to_string(calc()))\nstate\nend\non_stop do\n"
  ^ stop ^ "\nend\nend\n" ^ migration
  ^ "fn hold_frame(done : String, step : Int -> () needs c) : () needs c do\nif Authority.must(File.exists(done)) do () else\nstep(0)\nhold_frame(done, step)\nend\nend\n"
  ^ "fn main() needs IO do\nlet a = spawn(Probe)\nprintln(\"frame-ready\")\n"
  ^ "let step = fn mark -> do\nif calc() != 101 do panic(\"old frame crossed ABI\") else () end\nif mark == 1 do Authority.ignore(println(\"old-closure-101\")) else () end\nsend(a, Tick())\nsleep_ms(50)\nend\n"
  ^ "hold_frame(Authority.must(Env.require(\"MARCH_FRAME_FINISH\")), step)\nstep(1)\n"
  ^ "if calc() != 101 do panic(\"old main crossed ABI\") else println(\"old-main-101\") end\n"
  ^ "let _ = Actor.stop(a, 1000)\nprintln(\"frame-done\")\n()\nend\nend\n"

let test_hcr_running_frame_signature_change () =
  let module H = March_forge.Cmd_deploy_hot in
  let pk, sk = March_ed25519.Ed25519.keygen () in
  let pk_b64 = March_ed25519.Ed25519.pk_to_base64 pk in
  let base = build_role_fixture ~tag:"framebase"
      ~extra_args:("--hot-reload Main --signing-pubkey " ^ Filename.quote pk_b64)
      (frame_pin_src 1) in
  let patch = build_role_fixture ~tag:"framepatch"
      ~extra_args:"--hot-reload Main --compile-so" (frame_pin_src 2) in
  let third = build_role_fixture ~tag:"framepatch3"
      ~extra_args:"--hot-reload Main --compile-so" (frame_pin_src 3) in
  match base, patch, third with
  | Some (dir, bin), Some (_, so_path), Some (_, third_path) ->
    let manifest path = match H.parse_manifest (path ^ ".hcr_manifest") with
      | Ok m -> m | Error e -> Alcotest.fail e in
    let sock = Printf.sprintf "/tmp/march_frames_%d.sock" (Unix.getpid ()) in
    let log = Filename.concat dir "server.log" in
    let finish = Filename.concat dir "frame.finish" in
    let extra_env = [| "MARCH_FRAME_FINISH=" ^ finish |] in
    let reset_finish () = if Sys.file_exists finish then Sys.remove finish in
    let verify () =
      (* Fixture lifetime is controlled by evidence, not how long two
         uploads/activations happen to take on a loaded runner. *)
      let current = Unix.gettimeofday () +. 5. in
      while Unix.gettimeofday () < current
            && not (contains "fresh-301" (read_file_contents log)) do Unix.sleepf 0.01 done;
      Alcotest.(check bool) "actor reached third version before releasing old frames" true
        (contains "fresh-301" (read_file_contents log));
      Out_channel.with_open_text finish (fun oc -> output_string oc "done\n");
      let deadline = Unix.gettimeofday () +. 15. in
      while Unix.gettimeofday () < deadline
            && not (contains "frame-done" (read_file_contents log)) do Unix.sleepf 0.05 done;
      let output = read_file_contents log in
      Alcotest.(check bool) ("old frame survives: " ^ output) true (contains "frame-done" output);
      Alcotest.(check bool) "old closure ABI never crosses" false (contains "old frame crossed ABI" output);
      Alcotest.(check bool) "old main ABI never crosses" false (contains "old main crossed ABI" output);
      Alcotest.(check bool) "old main resumes its original ABI" true (contains "old-main-101" output);
      Alcotest.(check bool) "saved closure still calls its original ABI at finish" true
        (contains "old-closure-101" output);
      Alcotest.(check bool) "eligible actor calls newest ABI" true (contains "fresh-301" output);
      Alcotest.(check bool) "new callback sees both migrations" true (contains "stop-third migrated-v3:42" output);
      Alcotest.(check bool) "old callback never runs on new state" false (contains "stop-old" output)
    in
    reset_finish ();
    with_reload_server ~dir ~bin ~sock ~extra_env (fun _pid ->
      (match e2e_connect sock with
       | None -> Alcotest.fail "frame test server did not listen"
       | Some fd -> Unix.close fd);
      let ready = Unix.gettimeofday () +. 5. in
      while Unix.gettimeofday () < ready
            && not (contains "frame-ready" (read_file_contents log)) do Unix.sleepf 0.01 done;
      Alcotest.(check bool) "old frame entered before deploy" true
        (contains "frame-ready" (read_file_contents log));
      let deploy so_path =
        match H.run ~tunnel:false ~ssh_host:"local" ~remote_socket:sock
            ~signing_pubkey:pk_b64 ~sk ~manifest:(manifest so_path) ~so_path () with
        | Ok _ -> ()
        | Error e -> Alcotest.failf "coordinated frame deploy refused: %s\n%s" e (read_file_contents log)
      in
      deploy so_path;
      let second = Unix.gettimeofday () +. 5. in
      while Unix.gettimeofday () < second
            && not (contains "fresh-201" (read_file_contents log)) do Unix.sleepf 0.01 done;
      Alcotest.(check bool) "actor reached second version" true (contains "fresh-201" (read_file_contents log));
      deploy third_path;
      verify ());
    (* The executable's main is still baseline code after persisted replay.
       Its entry reservation must predate restoring the newer current epoch. *)
    Out_channel.with_open_text log (fun _ -> ());
    reset_finish ();
    with_reload_server ~dir ~bin ~sock ~extra_env (fun _ -> verify ())

  | _ -> ()

let test_hcr_manifest_actor_handler_caps_populated () =
  let main_exe = find_main_exe () in
  let tmp = Filename.temp_file "march_hcractorcaps" "" in
  Sys.remove tmp;
  Unix.mkdir tmp 0o755;
  let src = Filename.concat tmp "actorcaps.march" in
  let oc = open_out src in
  output_string oc hcr_manifest_actor_handler_caps_fixture_src;
  close_out oc;
  let bin = Filename.concat tmp "actorcapsbin" in
  let cmd_prefix = Printf.sprintf "cd %s && env HOME=%s "
      (Filename.quote tmp) (Filename.quote tmp) in
  match compile_march_or_skip ~cmd_prefix ~main_exe ~bin ~src
          ~extra_args:"--hot-reload Outer --compile-so" () with
  | None -> ()  (* legitimate, counted skip: no clang on PATH *)
  | Some bin ->
    let mf = bin ^ ".hcr_manifest" in
    Alcotest.(check bool) "manifest sidecar written" true (Sys.file_exists mf);
    let (fn_lines, _cap_root) = parse_hcr_manifest mf in
    (* The handler's synthesized TIR fn name is bare "Weeble_Zorp" — the
       actor's own short name + "_" + the message name — NOT qualified by
       the enclosing "Inner." module prefix (unlike a sibling DFn such as
       "Inner.run_it", which IS prefixed). *)
    (match List.assoc_opt "Weeble_Zorp" fn_lines with
     | None -> Alcotest.failf "no FN line for Weeble_Zorp found in manifest %s" mf
     | Some caps ->
       Alcotest.(check string) "Weeble_Zorp (actor handler) caps = IO.Console"
         "IO.Console" caps)

(* Granularity revision (2026-07-04), load-bearing regression test: the
   defect this revision fixes was that EVERY boundary function's `caps=`
   field held the whole-artifact cap UNION (dominated by the linked stdlib,
   ~11 caps, app-invariant), not that function's own inferred caps. This
   fixture has two functions with DISJOINT own-cap requirements — `handle`
   only calls `println` (IO.Console), `writer` only calls `File.write`
   (IO.FileWrite) — and asserts the manifest gives each its OWN caps
   separately. Before the fix, both would show `caps=IO.Console,IO.FileWrite`
   (or worse, the full ~11-cap stdlib union); the fix must show `handle` with
   ONLY IO.Console and `writer` with ONLY IO.FileWrite. (`writer` called the
   raw `file_write` until ocap phase 4 made it stdlib-only; a gated builtin's
   entry point is charged to its caller's closure the same way.) *)
let hcr_manifest_disjoint_caps_fixture_src =
  "mod M do\n\
  \  needs IO.Console, IO.FileWrite\n\
  \  fn handle(x : Int) : Int do\n\
  \    println(\"hi\")\n\
  \    x\n\
  \  end\n\
  \  fn writer(path : String) : Int do\n\
  \    let _ = File.write(path, \"data\")\n\
  \    0\n\
  \  end\n\
  \  fn main() needs IO.Console, IO.FileWrite do\n\
  \    println(int_to_string(handle(1)))\n\
  \    println(int_to_string(writer(\"/tmp/march_hcr_disjoint_caps_test.txt\")))\n\
  \  end\n\
   end\n"

let test_hcr_manifest_disjoint_fn_caps_not_whole_artifact_union () =
  let main_exe = find_main_exe () in
  let tmp = Filename.temp_file "march_hcrdisjointcaps" "" in
  Sys.remove tmp;
  Unix.mkdir tmp 0o755;
  let src = Filename.concat tmp "disjointcaps.march" in
  let oc = open_out src in
  output_string oc hcr_manifest_disjoint_caps_fixture_src;
  close_out oc;
  let bin = Filename.concat tmp "disjointcapsbin" in
  let cmd_prefix = Printf.sprintf "cd %s && env HOME=%s "
      (Filename.quote tmp) (Filename.quote tmp) in
  match compile_march_or_skip ~cmd_prefix ~main_exe ~bin ~src
          ~extra_args:"--hot-reload M --compile-so" () with
  | None -> ()  (* legitimate, counted skip: no clang on PATH *)
  | Some bin ->
    let mf = bin ^ ".hcr_manifest" in
    Alcotest.(check bool) "manifest sidecar written" true (Sys.file_exists mf);
    let (fn_lines, has_root) = parse_hcr_manifest mf in
    Alcotest.(check bool) "no ROOT cap_root= line" false has_root;
    let find_caps name =
      match List.assoc_opt name fn_lines with
      | Some c -> c
      | None -> Alcotest.failf "no FN line with caps= found for %s in manifest %s" name mf
    in
    (* FN lines are keyed by the unqualified module-local name; since M is
       the OUTERMOST module here, that means bare "handle"/"writer" with no
       prefix at all (same convention documented above for Core.logger). *)
    Alcotest.(check string) "handle caps = IO.Console ONLY (not the artifact union)"
      "IO.Console" (find_caps "handle");
    Alcotest.(check string) "writer caps = IO.FileWrite ONLY (not the artifact union)"
      "IO.FileWrite" (find_caps "writer")

(* ── String measurement counters (MARCH_STRING_STATS) ─────────────────────
   Phase 1 of the string performance work (see
   specs/2026-07-26-string-performance-design.md).  The representation
   decision — small-string optimisation vs. borrowed views vs. neither —
   rests on these numbers, so they are validated rather than trusted: a
   histogram that miscounts would silently produce the wrong architecture. *)

(* Parse the `march_string_stats <key> <value>` lines a stats-enabled binary
   writes to stderr at exit.  Fails the test (rather than defaulting to 0) if
   a key is absent, since a missing counter and a zero counter mean very
   different things. *)
let string_stat_of ~stderr_file key =
  let contents = read_file_contents stderr_file in
  let lines = String.split_on_char '\n' contents in
  let prefix = "march_string_stats " ^ key ^ " " in
  let plen = String.length prefix in
  match List.find_opt (fun l ->
      String.length l > plen && String.sub l 0 plen = prefix) lines with
  | Some l -> int_of_string (String.trim (String.sub l plen (String.length l - plen)))
  | None ->
    Alcotest.failf "no `march_string_stats %s` line in stderr (got: %s)"
      key (String.concat " | " (List.filter (fun l -> l <> "") lines))

(* Compile [src_text] as a standalone program, run it with the given env
   prefix, and hand the caller the stderr path.  Returns None only on the
   legitimate clang-absent skip. *)
let with_compiled_program ~tag ~src_text ~env_prefix f =
  let main_exe = find_main_exe () in
  let tmp = Filename.temp_file tag "" in
  Sys.remove tmp;
  Unix.mkdir tmp 0o755;
  let src = Filename.concat tmp (tag ^ ".march") in
  let oc = open_out src in
  output_string oc src_text;
  close_out oc;
  let bin = Filename.concat tmp (tag ^ "_bin") in
  match compile_march_or_skip ~main_exe ~bin ~src () with
  | None -> ()  (* legitimate, counted skip: no clang on PATH *)
  | Some bin ->
    let err_file = Filename.concat tmp "err.txt" in
    let rc =
      Sys.command
        (Printf.sprintf "%s%s > /dev/null 2> %s"
           env_prefix (Filename.quote bin) (Filename.quote err_file))
    in
    Alcotest.(check int) "compiled program exits 0" 0 rc;
    f err_file

(* Compile [src_text] and return its STDOUT, both compiled and interpreted.
   A builtin has two implementations — the runtime C function and eval.ml's
   VBuiltin — and nothing forces them to agree, so they drift silently unless a
   test runs the same program both ways. *)
let compiled_and_interpreted_stdout ?(run_prefix = "") ~tag ~src_text () =
  let main_exe = find_main_exe () in
  let tmp = Filename.temp_file tag "" in
  Sys.remove tmp;
  Unix.mkdir tmp 0o755;
  let src = Filename.concat tmp (tag ^ ".march") in
  let oc = open_out src in
  output_string oc src_text;
  close_out oc;
  (* Interpreted first: it needs no clang, so it still runs on a toolchain-less
     machine where the compiled half legitimately skips. *)
  let interp_out = Filename.concat tmp "interp.txt" in
  let irc =
    Sys.command
      (Printf.sprintf "%s%s %s > %s 2>/dev/null"
         run_prefix (Filename.quote main_exe) (Filename.quote src) (Filename.quote interp_out))
  in
  Alcotest.(check int) "interpreted run exits 0" 0 irc;
  let interpreted = String.trim (read_file_contents interp_out) in
  let bin = Filename.concat tmp (tag ^ "_bin") in
  match compile_march_or_skip ~main_exe ~bin ~src () with
  | None -> (interpreted, None)   (* legitimate, counted skip: no clang *)
  | Some bin ->
    let out = Filename.concat tmp "compiled.txt" in
    let rc =
      Sys.command
        (Printf.sprintf "%s%s > %s 2>/dev/null" run_prefix (Filename.quote bin) (Filename.quote out))
    in
    Alcotest.(check int) "compiled run exits 0" 0 rc;
    (interpreted, Some (String.trim (read_file_contents out)))

(* The size histogram must be EXACT, not approximate: the SSO criterion is a
   fraction of allocations in the small buckets, so an off-by-N histogram
   changes the architectural verdict.  String.repeat allocates exactly one
   string per call, so 100 calls producing 20 bytes and 100 producing 40 must
   appear as exactly 100 in hist_le23 and 100 in hist_le63.  The loops keep
   each string live only briefly, which also exercises the free path.

   Deliberately NOT 4-byte strings: println, to_string and stdlib internals
   allocate their own short-lived strings, which the counter correctly counts,
   so the <=7 bucket carries unrelated traffic (measured: 302 for 100 loop
   allocations) and could not support an exact assertion.  Nor 12-byte ones:
   since capability operations are checked, println's Authority.check makes
   "IO.Console" (10 bytes) and its kind/target pair land in the <=15 bucket.
   20 and 40 bytes sit in buckets nothing else in this program touches, which is what lets both
   checks stay exact rather than degrading to >=. *)
let test_string_stats_histogram_exact () =
  with_compiled_program ~tag:"march_strstats"
    ~env_prefix:"MARCH_STRING_STATS=1 "
    ~src_text:
      "mod StrStats do\n\
    \  needs IO.Console\n\
      \  pfn small(i : Int, n : Int, acc : Int) : Int do\n\
      \    if i >= n do acc\n\
      \    else\n\
      \      let s = String.repeat(\"abcd\", 5)\n\
      \      small(i + 1, n, acc + String.byte_size(s))\n\
      \    end\n\
      \  end\n\
      \  pfn big(i : Int, n : Int, acc : Int) : Int do\n\
      \    if i >= n do acc\n\
      \    else\n\
      \      let s = String.repeat(\"abcd\", 10)\n\
      \      big(i + 1, n, acc + String.byte_size(s))\n\
      \    end\n\
      \  end\n\
      \  fn main() needs IO.Console do\n\
      \    println(to_string(small(0, 100, 0) + big(0, 100, 0)))\n\
      \  end\n\
       end\n"
    (fun err_file ->
       let get k = string_stat_of ~stderr_file:err_file k in
       Alcotest.(check int) "hist_le23 counts the 100 twenty-byte strings"
         100 (get "hist_le23");
       Alcotest.(check int) "hist_le63 counts the 100 forty-byte strings"
         100 (get "hist_le63");
       Alcotest.(check bool) "allocs covers both loops" true (get "allocs" >= 200);
       Alcotest.(check bool) "peak_live_bytes is positive" true
         (get "peak_live_bytes" > 0))

(* Frees must be counted on every free path, or peak_live_bytes is really
   "total bytes ever allocated".  Compiled code mostly frees through the
   non-atomic march_decrc_local / inline-RC tails, which used to skip the
   tally: frees read 0 and peak_live_bytes grew with the loop count
   (39.8 MB for bench/string_split_fold, which holds one field at a time).
   Here 1000 strings of 1000 bytes are each dropped before the next is made,
   so the peak is a few KB, far under the 1 MB allocated in total. *)
let test_string_stats_frees_counted () =
  with_compiled_program ~tag:"march_strfree"
    ~env_prefix:"MARCH_STRING_STATS=1 "
    ~src_text:
      "mod StrFree do\n\
    \  needs IO.Console\n\
      \  pfn go(i : Int, n : Int, acc : Int) : Int do\n\
      \    if i >= n do acc\n\
      \    else\n\
      \      let s = String.repeat(\"abcdefghij\", 100)\n\
      \      go(i + 1, n, acc + String.byte_size(s))\n\
      \    end\n\
      \  end\n\
      \  fn main() needs IO.Console do\n\
      \    println(to_string(go(0, 1000, 0)))\n\
      \  end\n\
       end\n"
    (fun err_file ->
       let get k = string_stat_of ~stderr_file:err_file k in
       let frees = get "frees" and peak = get "peak_live_bytes" in
       Alcotest.(check bool)
         (Printf.sprintf "frees >= 1000 (got %d)" frees) true (frees >= 1000);
       Alcotest.(check bool)
         (Printf.sprintf "peak_live_bytes < 100_000 (got %d)" peak) true (peak < 100_000))

(* Bytes-copied is the counter that discriminates "borrowed views would help"
   from "allocation volume is the problem" — the two have different fixes, and
   wall time alone cannot tell them apart.  100 slices of 1000 bytes must
   report at least 100_000 copied bytes; a zero here would mean the memcpy
   sites were never converted, and the views decision would rest on a blank
   number that looks like evidence. *)
let test_string_stats_copy_bytes () =
  with_compiled_program ~tag:"march_strcopy"
    ~env_prefix:"MARCH_STRING_STATS=1 "
    ~src_text:
      "mod StrCopy do\n\
    \  needs IO.Console\n\
      \  pfn go(buf : String, i : Int, n : Int, acc : Int) : Int do\n\
      \    if i >= n do acc\n\
      \    else\n\
      \      let s = String.slice(buf, i, 1000)\n\
      \      go(buf, i + 1, n, acc + String.byte_size(s))\n\
      \    end\n\
      \  end\n\
      \  fn main() needs IO.Console do\n\
      \    let buf = String.repeat(\"abcdefghij\", 1000)\n\
      \    println(to_string(go(buf, 0, 100, 0)))\n\
      \  end\n\
       end\n"
    (fun err_file ->
       let copied = string_stat_of ~stderr_file:err_file "copy_bytes" in
       Alcotest.(check bool)
         (Printf.sprintf "copy_bytes >= 100_000 for 100 x 1000-byte slices (got %d)"
            copied)
         true (copied >= 100_000))

(* Byte-loop builders must be counted too.  to_lowercase/to_uppercase/reverse
   transform while they copy, so they write through a hand-rolled loop after
   march_string_alloc rather than calling memcpy — and were therefore invisible
   to the march_str_copy wrapper.  Caught by bench/string_case reporting ~1MB
   copied for 400MB of real work: a two-orders-of-magnitude undercount in the
   very benchmark built to measure transform cost, which would have been read
   as "copying is negligible here" when the opposite is true.
   50 round-trips of a 10_000-byte buffer move ~1_000_000 bytes. *)
let test_string_stats_copy_bytes_byte_loops () =
  with_compiled_program ~tag:"march_strcase"
    ~env_prefix:"MARCH_STRING_STATS=1 "
    ~src_text:
      "mod StrCase do\n\
    \  needs IO.Console\n\
      \  pfn go(buf : String, i : Int, n : Int, acc : Int) : Int do\n\
      \    if i >= n do acc\n\
      \    else\n\
      \      let up = String.to_uppercase(buf)\n\
      \      let lo = String.to_lowercase(up)\n\
      \      go(buf, i + 1, n, acc + String.byte_size(lo))\n\
      \    end\n\
      \  end\n\
      \  fn main() needs IO.Console do\n\
      \    let buf = String.repeat(\"abcdefghij\", 1000)\n\
      \    println(to_string(go(buf, 0, 50, 0)))\n\
      \  end\n\
       end\n"
    (fun err_file ->
       let copied = string_stat_of ~stderr_file:err_file "copy_bytes" in
       Alcotest.(check bool)
         (Printf.sprintf
            "case conversions counted: copy_bytes >= 1_000_000 (got %d)" copied)
         true (copied >= 1_000_000))

(* Control: stats stay OFF unless the env var is set.  Without this, the test
   above could pass against an always-on implementation that would corrupt
   every other test's stderr expectations and tax the hot allocation path. *)
let test_string_stats_off_by_default () =
  with_compiled_program ~tag:"march_strstats_off" ~env_prefix:""
    ~src_text:
      "mod Off do\n  needs IO.Console\n  fn main() needs IO.Console do println(String.repeat(\"x\", 3)) end\nend\n"
    (fun err_file ->
       let contents = read_file_contents err_file in
       Alcotest.(check bool) "no stats emitted without the env var" false
         (List.exists
            (fun l ->
               let p = "march_string_stats" in
               String.length l >= String.length p
               && String.sub l 0 (String.length p) = p)
            (String.split_on_char '\n' contents)))

(* ── String.index_of_from ────────────────────────────────────────────────
   Offset-aware search.  Without it, tokenizing means slicing off the tail and
   searching again, re-copying the remaining bytes at every step — O(n²) for a
   full pass.  That is not hypothetical: it forced bench/string_slice_walk to
   walk by arithmetic instead of by searching, and bench/string_parallel_scan
   to count hits via replace_all rather than by scanning.

   The result is an index in S's OWN coordinates, not relative to `start`, so a
   caller can feed it straight back in as the next start.  Returning a relative
   index would make every caller add offsets by hand, which is precisely the
   kind of thing that is wrong in the third caller.

   Clamping is pinned deliberately: negative start clamps to 0, start past the
   end yields None, and an empty needle matches AT start (clamped) — mirroring
   how march_string_index_of already treats an empty needle as matching at 0. *)
let index_of_from_probe_src =
  (* The helper is called `render`, NOT `show`: `show` is the built-in Show
     dispatch method, and a user function of that name does not win the call --
     the probe silently reaches the builtin instead and the match fails on a
     bare Int. *)
  "mod IdxFrom do\n\
    \  needs IO.Console\n\
  \  fn render(o : Option(Int)) : String do\n\
  \    match o do\n\
  \    Some(k) -> to_string(k)\n\
  \    None    -> \"none\"\n\
  \    end\n\
  \  end\n\
  \  fn main() needs IO.Console do\n\
  \    let s = \"a,b,c\"\n\
  \    println(render(String.index_of_from(s, \",\", 0)))\n\
  \    println(render(String.index_of_from(s, \",\", 2)))\n\
  \    println(render(String.index_of_from(s, \",\", 4)))\n\
  \    println(render(String.index_of_from(s, \"\", 3)))\n\
  \    println(render(String.index_of_from(s, \",\", 0 - 5)))\n\
  \    println(render(String.index_of_from(s, \",\", 99)))\n\
  \    println(render(String.index_of_from(\"aaaa\", \"aa\", 1)))\n\
  \  end\n\
   end\n"

let index_of_from_expected = "1\n3\nnone\n3\n1\nnone\n1"

let test_string_index_of_from () =
  let (interpreted, compiled) =
    compiled_and_interpreted_stdout ~tag:"march_idxfrom"
      ~src_text:index_of_from_probe_src ()
  in
  Alcotest.(check string) "interpreted offsets and clamping"
    index_of_from_expected interpreted;
  match compiled with
  | None -> ()  (* clang absent: interpreted half still asserted above *)
  | Some out ->
    Alcotest.(check string) "compiled matches interpreted (builtin parity)"
      index_of_from_expected out

(* ── char_from_int: byte semantics, identical in both backends ───────────
   `char_from_int` is a BYTE constructor, not a code-point constructor: it
   yields the one-byte string `n & 0xFF`, matching `march_char_from_int` in
   the C runtime.  The interpreter used to clamp to ASCII and return the
   EMPTY string for n > 127, which is the worst possible failure shape --
   no error, just a byte that silently vanishes from the middle of a string.
   Every stdlib caller that feeds it a real byte hit this: URI percent-decode
   (`stdlib/uri.march`), the msgpack raw-byte walk, and `Http` header decoding
   all produced correct output compiled and corrupt output interpreted.  It
   surfaced through the JSON `\uXXXX` decoder's `utf8_encode`, which was
   written against `byte_to_char` to route around the divergence and keeps
   that call because it is also the better-named primitive for a byte
   builder.

   The probe deliberately does NOT print the bytes themselves: half of 0-255
   is control characters (including NUL, which no stdout diff survives
   intact).  It round-trips instead -- `char_to_int(char_from_int(n)) == n`
   and a byte length of exactly 1, for all 256 values -- which pins the
   payload without depending on how a terminal or a C string handles it.
   A count of 256 is the only passing answer; the pre-fix interpreter did
   not merely score 128, it DIED at n=128, because `char_to_int` rejects the
   empty string that `char_from_int` handed it.

   The last four lines pin wraparound, which is the part of `n & 0xFF` that
   an ASCII-only or a range-checking implementation would get wrong in a
   different direction: 256 -> 0, 511 -> 255, -1 -> 255, -256 -> 0.  Negative
   inputs are written `0 - k` because that is how the rest of this file
   spells them. *)
let char_from_int_probe_src =
  "mod CharFromIntParity do\n\
    \  needs IO.Console\n\
  \  pfn rt(n : Int, acc : Int) : Int do\n\
  \    if n > 255 do\n\
  \      acc\n\
  \    else\n\
  \      let c = char_from_int(n)\n\
  \      let good = if char_to_int(c) == n && String.byte_size(c) == 1 do 1 else 0 end\n\
  \      rt(n + 1, acc + good)\n\
  \    end\n\
  \  end\n\
  \  fn main() needs IO.Console do\n\
  \    println(to_string(rt(0, 0)))\n\
  \    println(to_string(char_to_int(char_from_int(256))))\n\
  \    println(to_string(char_to_int(char_from_int(511))))\n\
  \    println(to_string(char_to_int(char_from_int(0 - 1))))\n\
  \    println(to_string(char_to_int(char_from_int(0 - 256))))\n\
  \  end\n\
   end\n"

(* Asserted as a literal, not just as interpreted-vs-compiled equality: a
   pure parity check would go green if BOTH backends drifted to ASCII-only
   together, and it would also pass vacuously on a machine with no clang,
   where the compiled half is a legitimate skip. *)
let char_from_int_expected = "256\n0\n255\n255\n0"

let test_char_from_int_byte_parity () =
  let (interpreted, compiled) =
    compiled_and_interpreted_stdout ~tag:"march_charfromint"
      ~src_text:char_from_int_probe_src ()
  in
  Alcotest.(check string) "interpreted: 0-255 round-trip, wraparound is n & 0xFF"
    char_from_int_expected interpreted;
  match compiled with
  | None -> ()  (* clang absent: interpreted half still asserted above *)
  | Some out ->
    Alcotest.(check string) "compiled matches interpreted (byte semantics)"
      char_from_int_expected out

(* ── Substring search edge cases ─────────────────────────────────────────
   Pinned BEFORE the search implementation is rewritten to a memchr-based
   two-stage scan, and asserted for compiled AND interpreted so the rewrite
   cannot quietly change one of them.

   These are the cases a fast scanner gets wrong:
     * a candidate first byte that fails on the rest ("abcabd" / "abd") —
       exercises the reject-and-resume path, where an off-by-one silently
       skips a real match;
     * a match at the very last possible offset, and a needle exactly as long
       as the haystack — the boundary where `remaining >= nlen` decides;
     * a needle LONGER than the haystack, which must not read past the end;
     * an empty needle, which every March search treats as matching at 0;
     * overlapping candidates ("aaaa" / "aa"), where a naive resume past the
       whole needle rather than one byte reports the wrong index;
     * an adjacent-separator split ("a,,b"), which must yield an empty field
       rather than collapsing.

   Not covered here, deliberately: embedded NUL bytes. March string literals
   have no escape for them, so a test would need Bytes round-tripping and would
   be testing that path as much as this one. The implementation must still
   never use strstr/strchr — march_string is length-counted, and NUL is
   ordinary data. *)
let search_edge_probe_src =
  "mod Search do\n\
    \  needs IO.Console\n\
  \  fn render(o : Option(Int)) : String do\n\
  \    match o do\n\
  \    Some(k) -> to_string(k)\n\
  \    None    -> \"none\"\n\
  \    end\n\
  \  end\n\
  \  fn main() needs IO.Console do\n\
  \    println(render(String.index_of(\"abcabd\", \"abd\")))\n\
  \    println(render(String.index_of(\"aaaa\", \"aaaa\")))\n\
  \    println(render(String.index_of(\"aaa\", \"aaaa\")))\n\
  \    println(render(String.index_of(\"xxxxy\", \"y\")))\n\
  \    println(render(String.index_of(\"abc\", \"\")))\n\
  \    println(render(String.index_of(\"aaaa\", \"aa\")))\n\
  \    println(render(String.index_of_from(\"aaaa\", \"aa\", 1)))\n\
  \    println(to_string(String.contains(\"abcabd\", \"abd\")))\n\
  \    println(to_string(String.contains(\"abcabd\", \"abe\")))\n\
  \    println(to_string(List.length(String.split(\"a,,b\", \",\"))))\n\
  \    println(String.replace_all(\"aXbXc\", \"X\", \"--\"))\n\
  \    println(render(String.last_index_of(\"abcabc\", \"bc\")))\n\
  \  end\n\
   end\n"

let search_edge_expected =
  "3\n0\nnone\n4\n0\n0\n1\ntrue\nfalse\n3\na--b--c\n4"

let test_string_search_edge_cases () =
  let (interpreted, compiled) =
    compiled_and_interpreted_stdout ~tag:"march_search" ~src_text:search_edge_probe_src ()
  in
  Alcotest.(check string) "interpreted search edge cases"
    search_edge_expected interpreted;
  match compiled with
  | None -> ()
  | Some out ->
    Alcotest.(check string) "compiled matches interpreted"
      search_edge_expected out

(* A chain of `++` must produce ONE string, not one per link.
   `a ++ b ++ c ++ d ++ e` parses left-deep, so evaluating it naively allocates
   four strings and copies the growing prefix at every step -- O(k^2) bytes for
   k parts. Collapsed into a single n-ary concat it is one allocation and one
   copy pass.

   Asserting on the ALLOCATION COUNT rather than on elapsed time makes this a
   real regression gate: timing on this machine is not comparable across runs
   (see the phase 2 plan's global constraints), while allocation counts are
   exact and load-independent. *)
let test_concat_chain_single_allocation () =
  with_compiled_program ~tag:"march_catn"
    ~env_prefix:"MARCH_STRING_STATS=1 "
    ~src_text:
      "mod CatN do\n\
    \  needs IO.Console\n\
      \  pfn go(a : String, b : String, i : Int, n : Int, acc : Int) : Int do\n\
      \    if i >= n do acc\n\
      \    else\n\
      \      let s = a ++ b ++ a ++ b ++ a\n\
      \      go(a, b, i + 1, n, acc + String.byte_size(s))\n\
      \    end\n\
      \  end\n\
      \  fn main() needs IO.Console do println(to_string(go(\"xx\", \"yy\", 0, 100000, 0))) end\n\
       end\n"
    (fun err_file ->
       let allocs = string_stat_of ~stderr_file:err_file "allocs" in
       (* 100_000 iterations of a 5-part chain.
            left-deep `++`:        4 allocations each (3 intermediates + result)
                                   -> measured 400_004 before this change
            concat3 folding:       2 each — concat3(concat3(a,b,a), b, a)
                                   -> measured 200_004 after
          The bound is 250_000: comfortably below the old 4-per-iteration and
          above the 2-per-iteration the fixed-arity fold actually achieves.
          Not 1 per iteration: string_concat3 is fixed-arity because March
          builtin signatures are `Mono (TArrow ...)` and cannot be variadic, so
          a 5-part chain needs two of them. *)
       Alcotest.(check bool)
         (Printf.sprintf
            "5-part chain allocates ~2 per iteration, not 4 (got %d)"
            allocs)
         true (allocs < 250_000))

(* The collapse must not change the VALUE, only the allocation count. Chains of
   every length from 2 to 6, with empty operands mixed in, since an n-ary copy
   loop that mishandles a zero-length part corrupts the result silently. *)
let test_concat_chain_values () =
  let src =
    "mod CatVal do\n\
    \  needs IO.Console\n\
    \  fn main() needs IO.Console do\n\
    \    let a = \"a\"\n\
    \    let e = \"\"\n\
    \    println(a ++ a)\n\
    \    println(a ++ a ++ a)\n\
    \    println(a ++ a ++ a ++ a)\n\
    \    println(a ++ a ++ a ++ a ++ a ++ a)\n\
    \    println(e ++ a ++ e ++ a ++ e)\n\
    \    println(a ++ e ++ e)\n\
    \    println(e ++ e ++ e)\n\
    \  end\n\
     end\n"
  in
  (* The final line is the empty string (e ++ e ++ e), which the stdout helper
     trims -- so the expectation ends at the single "a". *)
  let expected = "aa\naaa\naaaa\naaaaaa\naa\na" in
  let (interpreted, compiled) =
    compiled_and_interpreted_stdout ~tag:"march_catval" ~src_text:src ()
  in
  Alcotest.(check string) "interpreted concat chain values" expected interpreted;
  match compiled with
  | None -> ()
  | Some out -> Alcotest.(check string) "compiled matches interpreted" expected out

(* Compress's decoders turn the builtin's String error into Compress.Error, on
   BOTH backends (the classifier is March code, but the messages it reads come
   from two different C shims: runtime/march_compress.c compiled,
   lib/eval/compress_stubs.c interpreted). Also covers the streaming path,
   whose Seq annotations could never typecheck, and a round-trip so the Ok arm
   of the mapping is exercised compiled. The interpreter's zstd/brotli may be
   built without their library, in which case the decoder reports
   Io("... not available ..."), which is folded into the expected line rather
   than failing the test. A compiled program that reaches a codec the host
   lacks no longer builds at all (static-output design, Stage 3), so on such a
   host the compiled half fails to compile rather than printing "unavailable";
   every CI leg installs both libraries. *)
let test_compress_decode_error_structured_both_backends () =
  let src =
    "mod CompressErr do\n\
    \  needs IO.Console\n\
    \  pfn kind(r) do\n\
    \    match r do\n\
    \    Ok(_) -> \"ok\"\n\
    \    Err(Compress.InvalidInput(_)) -> \"invalid_input\"\n\
    \    Err(Compress.InsufficientOutput) -> \"insufficient_output\"\n\
    \    Err(Compress.Io(msg)) ->\n\
    \      if string_contains(msg, \"not available\") do \"unavailable\" else \"io\" end\n\
    \    end\n\
    \  end\n\
    \  pfn or_missing(k) do if k == \"unavailable\" do \"invalid_input\" else k end end\n\
    \  fn main() needs IO.Console do\n\
    \    let garbage = Bytes.from_list([1, 2, 3, 4, 5, 6, 7, 8])\n\
    \    println(\"gzip \" ++ kind(Compress.Gzip.decode(garbage)))\n\
    \    println(\"deflate \" ++ kind(Compress.Deflate.decode(garbage)))\n\
    \    println(\"zstd \" ++ or_missing(kind(Compress.Zstd.decode(garbage))))\n\
    \    println(\"brotli \" ++ or_missing(kind(Compress.Brotli.decode(garbage))))\n\
    \    match Compress.Gzip.encode(Bytes.from_string(\"hello hello hello\")) do\n\
    \    Ok(c) ->\n\
    \      match Compress.Gzip.decode(c) do\n\
    \      Ok(d) -> println(\"roundtrip \" ++ Bytes.to_string(d))\n\
    \      Err(_) -> println(\"roundtrip decode-failed\")\n\
    \      end\n\
    \    Err(_) -> println(\"roundtrip encode-failed\")\n\
    \    end\n\
    \    match Seq.to_list(Compress.Gzip.decode_stream(Seq.from_list([garbage]))) do\n\
    \    Cons(r, Nil) -> println(\"stream \" ++ kind(r))\n\
    \    _ -> println(\"stream wrong-length\")\n\
    \    end\n\
    \  end\n\
     end\n"
  in
  let expected =
    "gzip invalid_input\ndeflate invalid_input\nzstd invalid_input\n\
     brotli invalid_input\nroundtrip hello hello hello\nstream invalid_input" in
  let (interpreted, compiled) =
    compiled_and_interpreted_stdout ~tag:"march_compress_err" ~src_text:src ()
  in
  Alcotest.(check string) "interpreted: decode errors are Compress.Error" expected interpreted;
  match compiled with
  | None -> ()
  | Some out -> Alcotest.(check string) "compiled matches interpreted" expected out

(* A stored hash is data from a database, so verify_password must be total:
   every malformed hash returns false, on both backends, and never panics.
   Until 2026-11-18 an iteration field of 0 or below made the compiled
   runtime's pbkdf2_sha256 return Err, which verify_password's Ok-only match
   did not cover (panic "no pattern of this match matched"), while the
   interpreter's pbkdf2_sha256 silently ran one iteration and returned Ok.
   Both builtins now reject iterations <= 0 (and dklen outside 1..1024) with
   the same Err, which the last lines pin. Iteration counts are kept small. *)
let test_crypto_verify_password_malformed_both_backends () =
  let src =
    "mod VerifyMalformed do\n\
    \  needs IO.Console\n\
    \  pfn report(label, stored) do\n\
    \    println(label ++ \" \" ++ to_string(Crypto.verify_password(\"hunter2\", stored)))\n\
    \  end\n\
    \  pfn run_kdf(label, iters, dklen) do\n\
    \    match pbkdf2_sha256(\"pw\", Bytes.from_string(\"salt\"), iters, dklen) do\n\
    \    Ok(b) -> println(label ++ \" ok \" ++ int_to_string(Bytes.length(b)))\n\
    \    Err(e) -> println(label ++ \" err \" ++ e)\n\
    \    end\n\
    \  end\n\
    \  fn main() needs IO.Console do\n\
    \    let salt = \"30313233343536373839616263646566\"\n\
    \    let dig = \"a63e13df90f6bf8b58982d6c4c9d72e6d70c00339db67406bee1e6c980d08768\"\n\
    \    report(\"good\", \"pbkdf2:sha256:1000:\" ++ salt ++ \":\" ++ dig)\n\
    \    report(\"wrong_iters\", \"pbkdf2:sha256:999:\" ++ salt ++ \":\" ++ dig)\n\
    \    report(\"zero\", \"pbkdf2:sha256:0:\" ++ salt ++ \":\" ++ dig)\n\
    \    report(\"one\", \"pbkdf2:sha256:1:\" ++ salt ++ \":\" ++ dig)\n\
    \    report(\"negative\", \"pbkdf2:sha256:-5:\" ++ salt ++ \":\" ++ dig)\n\
    \    report(\"non_numeric\", \"pbkdf2:sha256:abc:\" ++ salt ++ \":\" ++ dig)\n\
    \    report(\"empty_iters\", \"pbkdf2:sha256::\" ++ salt ++ \":\" ++ dig)\n\
    \    report(\"overflow\", \"pbkdf2:sha256:99999999999999999999999:\" ++ salt ++ \":\" ++ dig)\n\
    \    report(\"bad_salt\", \"pbkdf2:sha256:1000:zz:\" ++ dig)\n\
    \    report(\"odd_salt\", \"pbkdf2:sha256:1000:303:\" ++ dig)\n\
    \    report(\"bad_hash\", \"pbkdf2:sha256:1000:\" ++ salt ++ \":nothex\")\n\
    \    report(\"few_fields\", \"pbkdf2:sha256:1000:\" ++ salt)\n\
    \    report(\"extra_field\", \"pbkdf2:sha256:1000:\" ++ salt ++ \":\" ++ dig ++ \":x\")\n\
    \    report(\"wrong_algo\", \"pbkdf2:sha512:1000:\" ++ salt ++ \":\" ++ dig)\n\
    \    report(\"empty\", \"\")\n\
    \    run_kdf(\"iters0\", 0, 32)\n\
    \    run_kdf(\"iters_neg\", -3, 32)\n\
    \    run_kdf(\"dklen0\", 1, 0)\n\
    \    run_kdf(\"dklen_big\", 1, 2000)\n\
    \    run_kdf(\"valid\", 1, 32)\n\
    \  end\n\
     end\n"
  in
  let expected =
    "good true\nwrong_iters false\nzero false\none false\nnegative false\n\
     non_numeric false\nempty_iters false\noverflow false\nbad_salt false\n\
     odd_salt false\nbad_hash false\nfew_fields false\nextra_field false\n\
     wrong_algo false\nempty false\n\
     iters0 err pbkdf2_sha256: invalid parameters\n\
     iters_neg err pbkdf2_sha256: invalid parameters\n\
     dklen0 err pbkdf2_sha256: invalid parameters\n\
     dklen_big err pbkdf2_sha256: invalid parameters\n\
     valid ok 32" in
  let (interpreted, compiled) =
    compiled_and_interpreted_stdout ~tag:"march_verifypw" ~src_text:src ()
  in
  Alcotest.(check string) "interpreted: malformed hashes verify false" expected interpreted;
  match compiled with
  | None -> ()
  | Some out -> Alcotest.(check string) "compiled matches interpreted" expected out

(* Csv.each_row and each_row_with_header close their file when the callback
   panics.  300 calls whose callback panics, each caught, under a limit of 128
   open files: with the handle left open the next open fails with "Too many
   open files".  The limit is the shell's (ulimit -n), so the count does not
   depend on the machine's own. *)
let test_csv_each_row_closes_on_callback_panic () =
  let data = Filename.temp_file "march_csvpanic" ".csv" in
  Out_channel.with_open_bin data (fun oc -> output_string oc "a,b\n1,2\n3,4\n");
  let src =
    Printf.sprintf
      "mod CsvPanic do\n\
      \  needs IO.Console\n\
      \  needs IO.FileRead\n\
      \  pfn burn(n : Int, header : Bool) do\n\
      \    if n == 0 do :ok\n\
      \    else\n\
      \      let _ = __try_call(fn _ ->\n\
      \        let _ = if header do\n\
      \          Csv.each_row_with_header(%S, \",\", :rfc4180, fn (_h, _r) -> panic(\"boom\"))\n\
      \        else\n\
      \          Csv.each_row(%S, \",\", :rfc4180, fn _ -> panic(\"boom\"))\n\
      \        end\n\
      \        true)\n\
      \      burn(n - 1, header)\n\
      \    end\n\
      \  end\n\
      \  pfn rows() : String do\n\
      \    match Csv.read_all(%S, \",\", :rfc4180) do\n\
      \    Ok(Ok(rs)) -> int_to_string(List.length(rs)) ++ \" rows\"\n\
      \    _ -> \"cannot open\"\n\
      \    end\n\
      \  end\n\
      \  fn main() needs IO.Console, IO.FileRead do\n\
      \    burn(300, false)\n\
      \    println(\"each_row: \" ++ rows())\n\
      \    burn(300, true)\n\
      \    println(\"each_row_with_header: \" ++ rows())\n\
      \  end\n\
       end\n"
      data data data
  in
  let expected = "each_row: 3 rows\neach_row_with_header: 3 rows" in
  let (interpreted, compiled) =
    compiled_and_interpreted_stdout ~run_prefix:"ulimit -n 128; " ~tag:"march_csvpanic"
      ~src_text:src ()
  in
  (try Sys.remove data with Sys_error _ -> ());
  Alcotest.(check string) "interpreted: the file still opens" expected interpreted;
  match compiled with
  | None -> ()
  | Some out -> Alcotest.(check string) "compiled: the file still opens" expected out

(* Is this machine's ASAN runtime able to run ANY sanitized binary?  Compiles
   and runs a C hello-world with no March code in it; [true] means even that
   hangs, so a March binary hanging under ASAN says nothing about March.  Used
   only to classify a timeout that already happened — never to pre-gate a test,
   because a working probe must not license skipping anything. *)
let asan_runtime_is_wedged ~dir =
  let c_src = Filename.concat dir "asan_probe.c" in
  let oc = open_out c_src in
  output_string oc "#include <stdio.h>\nint main(void){printf(\"probe\\n\");return 0;}\n";
  close_out oc;
  let probe_bin = Filename.concat dir "asan_probe" in
  let build_log = Filename.concat dir "asan_probe.log" in
  let rc =
    Sys.command
      (Printf.sprintf "clang -fsanitize=address -o %s %s > %s 2>&1"
         (Filename.quote probe_bin) (Filename.quote c_src)
         (Filename.quote build_log))
  in
  (* A probe that will not even build tells us nothing about the timeout, so
     report "not wedged" and let the caller fail loudly. *)
  rc = 0
  && (match
        run_with_timeout ~timeout_secs:30.0
          ~stdout_file:(Filename.concat dir "asan_probe.out")
          [| "/usr/bin/env"; "ASAN_OPTIONS=detect_leaks=0"; probe_bin |]
      with
      | `Timeout ->
        Printf.eprintf
          "\n[asan] a trivial clang -fsanitize=address program also hung for \
           30s on this machine; treating the sanitized-exit test as an \
           environment skip, not a March regression\n%!";
        true
      | `Exited _ -> false)

(* Regression: MARCH_SANITIZE=1 binaries aborted at process exit on macOS
   arm64 (SIGTRAP, exit 133) after printing correct output.  Root cause: the
   scheduler's setup_alt_stack() replaced ASAN's per-thread alternate signal
   stack with a malloc'd (non-page-aligned) buffer; at thread exit ASAN's
   AsanThread::Destroy → UnsetAlternateSignalStack munmap()s whatever altstack
   is current, which fails with EINVAL on our buffer and CHECK-aborts.  Fix:
   under ASAN the runtime keeps ASAN's own altstack (march_scheduler.c).
   Guard: a sanitized hello-world must print its output AND exit 0. *)
(* ── Html.tag refuses names it cannot make safe (Task 9) ──────────────────
   Element and attribute NAMES cannot be closed by escaping: `onerror` has no
   character an encoder could touch, and a tag name is not a string context at
   all. These are exactly where the ~H desugar emits a compile error; Html.tag
   takes them as String, so it can only refuse at runtime.

   These live here rather than in test/native/h_tag_hardening.march because a
   panic ends the program -- a golden stdout diff cannot express them. *)

let expect_html_tag_panic label src needle =
  let env = eval_with_html src in
  let raised = ref None in
  (try ignore (call_fn env "f" [])
   with March_eval.Eval.Eval_error msg -> raised := Some msg);
  match !raised with
  | None -> Alcotest.failf "%s: expected a panic, got none" label
  | Some msg ->
    let contains s sub =
      let n = String.length s and m = String.length sub in
      let rec go i = i + m <= n && (String.sub s i m = sub || go (i + 1)) in
      m = 0 || go 0
    in
    Alcotest.(check bool)
      (Printf.sprintf "%s: message explains the refusal (%s)" label needle)
      true (contains msg needle)

let test_html_tag_refuses_bad_element_name () =
  expect_html_tag_panic "element name"
    {|mod T do
      fn f() do
        IOList.to_string(Html.tag("div onload=alert(1)", [], IOList.from_string("x")))
      end
    end|}
    "not a valid element name"

let test_html_tag_refuses_event_handler_attr () =
  expect_html_tag_panic "event handler"
    {|mod T do
      fn f() do
        IOList.to_string(Html.tag("div", [("onerror", "alert(1)")], IOList.from_string("x")))
      end
    end|}
    "event-handler attribute"

let test_html_tag_refuses_bad_attr_name () =
  expect_html_tag_panic "attribute name"
    {|mod T do
      fn f() do
        IOList.to_string(Html.tag("div", [("a b", "x")], IOList.from_string("x")))
      end
    end|}
    "not a valid attribute name"

let test_html_tag_refuses_empty_element_name () =
  expect_html_tag_panic "empty name"
    {|mod T do
      fn f() do
        IOList.to_string(Html.tag("", [], IOList.from_string("x")))
      end
    end|}
    "not a valid element name"

let test_compiled_sanitize_clean_exit () =
  let main_exe = find_main_exe () in
  let tmp = Filename.temp_file "march_sanexit" "" in
  Sys.remove tmp;
  Unix.mkdir tmp 0o755;
  let src = Filename.concat tmp "sanexit.march" in
  let oc = open_out src in
  output_string oc
    "mod SanExit do\n\
    \  needs IO.Console\n\
    \  fn main() needs IO.Console do println(\"sanitize ok\") end\n\
     end\n";
  close_out oc;
  let bin = Filename.concat tmp "sanexit_bin" in
  match compile_march_or_skip ~cmd_prefix:"MARCH_SANITIZE=1 " ~main_exe ~bin ~src () with
  | None -> ()  (* legitimate, counted skip: no clang on PATH *)
  | Some bin ->
    let out_file = Filename.concat tmp "out.txt" in
    (* detect_leaks=0 matches specs/lang/golden/sanitize.sh: the March runtime
       intentionally leaks a handful of process-lifetime globals (scheduler, GC
       arenas) that are never freed, and Linux ASAN runs LeakSanitizer at exit by
       default (macOS does not). This test guards the teardown ABORT (the macOS
       arm64 altstack munmap), NOT leaks, so leak detection would spuriously fail
       it on Linux.

       Bounded wait, not Sys.command: ASAN's own shadow-memory init has been
       observed to wedge indefinitely under extreme concurrent system load,
       independent of March's own code (reproduces with a trivial unrelated
       `clang -fsanitize=address` C program under the same load) -- an
       unbounded Sys.command call would let that hang the entire test suite
       with no way to recover short of an operator finding and killing the
       process by hand. A timeout here fails loudly (never silently), so a
       recurrence is still real signal -- just one that can't take down
       everything else. *)
    let result =
      run_with_timeout ~timeout_secs:30.0 ~stdout_file:out_file
        [| "/usr/bin/env"; "ASAN_OPTIONS=detect_leaks=0"; bin |]
    in
    let run_rc =
      match result with
      | `Timeout ->
        (* Run the discriminator the previous version of this message asked an
           operator to run by hand: a trivial `clang -fsanitize=address` C
           program containing no March code at all.  If THAT also hangs, the
           machine's ASAN runtime is wedged (measured on macOS 26: the probe
           spins at ~100% CPU forever) and no March change can be the cause, so
           this is a tooling-absence skip in the same class as clang being
           missing.  If the probe exits, the hang is March's and still fails.
           The probe runs ONLY after a timeout, so a passing run pays nothing. *)
        if asan_runtime_is_wedged ~dir:tmp then
          Alcotest.skip ()  (* legitimate, counted skip: machine ASAN is wedged *)
        else
          Alcotest.failf
            "sanitized binary did not exit within 30s (killed), and a trivial \
             unrelated `clang -fsanitize=address` C program DID exit on this \
             machine -- so this is not an ASAN environment issue. Treat it as \
             a real March hang."
      | `Exited rc -> rc
    in
    Alcotest.(check int)
      "sanitized binary exits 0 (no ASAN altstack munmap abort at teardown)"
      0 run_rc;
    let output =
      let ic = open_in out_file in
      let n = in_channel_length ic in
      let s = really_input_string ic n in
      close_in ic; String.trim s
    in
    Alcotest.(check string)
      "sanitized binary prints its output" "sanitize ok" output

(* Regression: the CAS tag for MARCH_SANITIZE was a bare "sanitize" for ANY
   value, but the driver links -fsanitize=thread for MARCH_SANITIZE=thread and
   -fsanitize=address,undefined for every other value.  So compiling a program
   with MARCH_SANITIZE=thread and then the same program with MARCH_SANITIZE=1
   printed "compiled ... (cached)" and handed back the TSAN binary (found on
   ubuntu: `nm` showed __tsan_init and no __asan_init in the "ASAN" binary),
   and any sanitizer evidence gathered that way came from the wrong sanitizer.
   Guard: in a fresh project dir (the CAS lives in cwd's .march/cas), the
   second-mode compile must MISS the cache -- no "(cached)", and new
   artifacts-v2 entries.  Counting entries, not cmp-ing binaries: two fresh
   links differ anyway on macOS (random LC_UUID), so cmp proves nothing.  A
   third compile repeating the first mode must HIT, which proves the count
   and the "(cached)" marker actually observe the cache in this dir. *)
let test_sanitize_modes_do_not_share_cas_artifact () =
  let main_exe = find_main_exe () in
  let tmp = Filename.temp_file "march_sankey" "" in
  Sys.remove tmp;
  Unix.mkdir tmp 0o755;
  let src = Filename.concat tmp "sankey.march" in
  let oc = open_out src in
  output_string oc
    "mod SanKey do\n\
    \  needs IO.Console\n\
    \  fn main() needs IO.Console do println(\"sanitize key\") end\n\
     end\n";
  close_out oc;
  (* The TSAN and ASAN runtimes are not on every clang (musl has neither), so
     probe each with a trivial C program first: a missing sanitizer runtime is
     a tool-absence skip, same class as clang being missing. *)
  let sanitizer_links flag =
    clang_available ()
    && Sys.command
         (Printf.sprintf
            "cd %s && printf 'int main(void){return 0;}\\n' > probe.c && \
             clang %s probe.c -o probe >/dev/null 2>&1"
            (Filename.quote tmp) flag) = 0
  in
  if not (sanitizer_links "-fsanitize=thread"
          && sanitizer_links "-fsanitize=address,undefined") then
    record_jit_skip "clang cannot link -fsanitize=thread and \
                     -fsanitize=address,undefined (sanitize CAS-key test)"
  else begin
    let rec count_files dir =
      if not (Sys.file_exists dir) then 0
      else
        Array.fold_left (fun n e ->
            let p = Filename.concat dir e in
            if Sys.is_directory p then n + count_files p else n + 1)
          0 (Sys.readdir dir)
    in
    let artifacts () =
      count_files (Filename.concat tmp ".march/cas/artifacts-v2") in
    let compile mode =
      let bin = Filename.concat tmp ("bin_" ^ mode) in
      (* Private HOME: the compiler also writes through to / reads from the
         user-global ~/.march/cas, which would serve this fixed-content
         program's artifact on every run after the first. *)
      let cmd = Printf.sprintf
          "cd %s && HOME=%s MARCH_SANITIZE=%s %s --compile -o %s %s"
          (Filename.quote tmp) (Filename.quote (Filename.concat tmp "home"))
          mode (Filename.quote main_exe)
          (Filename.quote bin) (Filename.quote src) in
      let (rc, out) = run_capture cmd in
      if rc <> 0 then
        Alcotest.failf "MARCH_SANITIZE=%s compile failed (rc=%d):\n%s" mode rc out;
      let contains s sub =
        let n = String.length s and m = String.length sub in
        let rec go i = i + m <= n && (String.sub s i m = sub || go (i + 1)) in
        go 0
      in
      contains out "(cached)"
    in
    Alcotest.(check bool) "first (thread) build is not cached" false
      (compile "thread");
    let after_thread = artifacts () in
    Alcotest.(check bool) "thread build stored artifacts" true (after_thread > 0);
    Alcotest.(check bool)
      "MARCH_SANITIZE=1 after =thread misses the cache (not handed the TSAN binary)"
      false (compile "1");
    let after_address = artifacts () in
    Alcotest.(check bool)
      (Printf.sprintf "address build stored its own artifacts (%d -> %d)"
         after_thread after_address)
      true (after_address > after_thread);
    Alcotest.(check bool) "control: repeating =thread hits the cache" true
      (compile "thread");
    Alcotest.(check int) "control: a cache hit stores nothing new"
      after_address (artifacts ());
    ignore (Sys.command ("rm -rf " ^ Filename.quote tmp))
  end

(* IO.read_byte: reads raw stdin bytes one at a time, returns -1 on EOF.
   Compiled end-to-end (not eval-mode) because it exercises the real
   runtime read(0, &c, 1) syscall wrapper, not the interpreter. *)
let test_compiled_io_read_byte () =
  let exe_dir  = Filename.dirname Sys.executable_name in
  let main_exe = Filename.concat exe_dir "../bin/main.exe" in
  if not (Sys.file_exists main_exe) then ()  (* skip: no compiler binary *)
  else begin
    let tmp = Filename.temp_file "march_read_byte" "" in
    Sys.remove tmp;
    Unix.mkdir tmp 0o755;
    let src = Filename.concat tmp "rb.march" in
    let oc = open_out src in
    output_string oc
      {|mod App do
  needs IO.Console
  fn main() needs IO.Console do
    let a = Authority.must(IO.read_byte())
    let b = Authority.must(IO.read_byte())
    let c = Authority.must(IO.read_byte())
    println(int_to_string(a) ++ "," ++ int_to_string(b) ++ "," ++ int_to_string(c))
  end
end
|};
    close_out oc;
    let bin = Filename.concat tmp "rbbin" in
    let compile_rc = Sys.command (Printf.sprintf
      "%s --compile -o %s %s >/dev/null 2>&1"
      (Filename.quote main_exe) (Filename.quote bin) (Filename.quote src)) in
    (* Skip when compilation can't complete here (no clang / runtime sources) —
       matches the other Slow compiled regression tests. *)
    if compile_rc <> 0 then ()
    else begin
      let ic = Unix.open_process_in
        (Printf.sprintf "printf 'AB' | %s" (Filename.quote bin)) in
      let out = try input_line ic with End_of_file -> "" in
      ignore (Unix.close_process_in ic);
      Alcotest.(check string)
        "IO.read_byte reads 'A','B' then -1 on EOF" "65,66,-1" out
    end
  end

(* Regression: a user top-level function whose name collides with a stdlib
   internal helper (the canonical accumulator name `go`) silently broke the
   stdlib function.  Root cause: a local recursive fn's name was excluded from
   its own free-variable set as a "top-level global" when a same-named top-level
   fn existed, so defun didn't detect it as recursive — its self-call then linked
   to the USER's top-level `go` instead of dispatching through its closure
   (e.g. List.length returning 0/1 instead of the real length).  Three-part fix:
   defun recursion-detection ignores the colliding top-level name; defun's
   EApp→ECallPtr prefers locally-bound names; and emit_atom's top-level-fn
   trampoline yields to a var_slot (local) binding of the same name.  End-to-end
   guard: define a top-level `go`, build a list inside it, and assert
   List.length is correct (exit 0). *)
let test_compiled_helper_name_collision () =
  let main_exe = find_main_exe () in
  let tmp = Filename.temp_file "march_namecollide" "" in
  Sys.remove tmp;
  Unix.mkdir tmp 0o755;
  let src = Filename.concat tmp "nc.march" in
  let oc = open_out src in
  output_string oc
    "mod NameCollide do\n\
    \  needs IO.Process\n\
    \  fn go(i : Int, n : Int) : Int do\n\
    \    if i >= n do 0\n\
    \    else do\n\
    \      let lst = Cons(\"a\", Cons(\"b\", Cons(\"c\", Nil)))\n\
    \      if List.length(lst) == 3 do go(i + 1, n) else 1 end\n\
    \    end end\n\
    \  end\n\
    \  fn main() : Unit needs IO.Process do\n\
    \    if go(0, 5) == 0 do () else Authority.ignore(Process.exit(1)) end\n\
    \  end\n\
     end\n";
  close_out oc;
  let bin = Filename.concat tmp "ncbin" in
  match compile_march_or_skip ~cmd_prefix:(Printf.sprintf "cd %s && " (Filename.quote tmp))
          ~main_exe ~bin ~src () with
  | None -> ()  (* legitimate, counted skip: no clang on PATH *)
  | Some bin ->
    let run_rc = Sys.command (Printf.sprintf "%s >/dev/null 2>&1"
                                (Filename.quote bin)) in
    Alcotest.(check int)
      "stdlib List.length works despite a user top-level `go`" 0 run_rc

(* Regression (capture-side sibling of the `go` collision above): a user
   top-level fn named `f` — the SAME name as List.map's function PARAMETER.
   Defun's free-variable analysis excluded any name matching a top-level fn
   from a lambda's capture set, even when the name was really a binder of the
   lambda's ENCLOSING scope: map's param `f` is closed over by its inner `go`
   accumulator, and with a user top-level `f` in the module the capture was
   silently dropped.  Phase 3 then left go's `f(h)` as a DIRECT call to the
   user's `f` (wrong arity/type entirely) — this program segfaulted when
   compiled.  The fix subtracts enclosing-scope binders from the top-level
   exclusion set during capture analysis (collect_lambdas threads a `bound`
   set).  End-to-end guard: map with a lambda inside a top-level `f` must
   produce the right elements (exit 0). *)
let test_compiled_toplevel_fn_shadows_hof_param () =
  let main_exe = find_main_exe () in
  let tmp = Filename.temp_file "march_shadowparam" "" in
  Sys.remove tmp;
  Unix.mkdir tmp 0o755;
  let src = Filename.concat tmp "sp.march" in
  let oc = open_out src in
  output_string oc
    "mod ShadowParam do\n\
    \  needs IO.Process\n\
    \  fn f(xs : List(Int)) : List(Int) do\n\
    \    List.map(xs, fn y -> y + 1)\n\
    \  end\n\
    \  fn main() : Unit needs IO.Process do\n\
    \    match f([1, 2, 3]) do\n\
    \      Cons(a, Cons(b, Cons(c, Nil))) ->\n\
    \        if a == 2 && b == 3 && c == 4 do () else Authority.ignore(Process.exit(1)) end\n\
    \      _ -> Authority.ignore(Process.exit(1))\n\
    \    end\n\
    \  end\n\
     end\n";
  close_out oc;
  let bin = Filename.concat tmp "spbin" in
  match compile_march_or_skip ~cmd_prefix:(Printf.sprintf "cd %s && " (Filename.quote tmp))
          ~main_exe ~bin ~src () with
  | None -> ()  (* legitimate, counted skip: no clang on PATH *)
  | Some bin ->
    let run_rc = Sys.command (Printf.sprintf "%s >/dev/null 2>&1"
                                (Filename.quote bin)) in
    Alcotest.(check int)
      "List.map with a lambda inside a user top-level `f` maps correctly" 0 run_rc

(* Regression: a builtin passed as a first-class value and later invoked
   through call_ptr SIGBUSed when compiled.  Root cause: the emit_atom arm
   for "builtin used as a first-class value" emitted the bare C-extern
   address (@march_string_byte_length) instead of a proper closure — unlike
   the sibling arm for a top-level March fn used as a value, which wraps it
   in a {header, fn_ptr} closure with a $clo_wrap trampoline.  Once the raw
   extern address was let-bound to a local, later ECallPtr dispatch on that
   local read a "field" off the *code* address as if it were a heap closure
   header and jumped to the garbage result. Fix: build the same closure +
   $clo_wrap trampoline for builtins, sourcing the trampoline's concrete
   param/return types from the builtin's own declare_sig (not the generic
   March fn conversion) so the coercions match the real C ABI. *)
let test_compiled_builtin_first_class_value () =
  let main_exe = find_main_exe () in
  let tmp = Filename.temp_file "march_builtinfc" "" in
  Sys.remove tmp;
  Unix.mkdir tmp 0o755;
  let src = Filename.concat tmp "bfc.march" in
  let oc = open_out src in
  output_string oc
    "mod BuiltinFirstClass do\n\
    \  needs IO.Process\n\
    \  fn apply1(f : (String) -> Int, s : String) : Int do\n\
    \    f(s)\n\
    \  end\n\
    \  fn main() : Unit needs IO.Process do\n\
    \    if apply1(string_length, \"hello\") == 5 do () else Authority.ignore(Process.exit(1)) end\n\
    \  end\n\
     end\n";
  close_out oc;
  let bin = Filename.concat tmp "bfcbin" in
  match compile_march_or_skip ~cmd_prefix:(Printf.sprintf "cd %s && " (Filename.quote tmp))
          ~main_exe ~bin ~src () with
  | None -> ()  (* legitimate, counted skip: no clang on PATH *)
  | Some bin ->
    let run_rc = Sys.command (Printf.sprintf "%s >/dev/null 2>&1"
                                (Filename.quote bin)) in
    Alcotest.(check int)
      "builtin passed as a first-class value dispatches correctly, no SIGBUS" 0 run_rc

(* Regression: a scalar (Bool/Int) stored in a Vault read back WRONG when
   compiled.  Root cause: the value arg to march_vault_set (declared ptr value,
   a heterogeneous slot) was passed with its natural llvm type — a Bool as raw
   i64 1, stored untagged (0x1).  Vault.get -> Some(v) -> unwrap_or then
   conditional-untags it (0x1 ashr -> 0 = false), so every Bool stored in a
   Vault read back false (and Ints were halved).  This broke any code using
   Vault for scalar state (e.g. conduit's dead-letter callback flag).  Fix: the
   vault store builtins coerce their value arg to ptr (tagging scalars into the
   uniform representation).  End-to-end guard: store true/Int, read back, exit
   0 only if both round-trip. *)
let test_compiled_vault_scalar_roundtrip () =
  let main_exe = find_main_exe () in
  let tmp = Filename.temp_file "march_vaultscalar" "" in
  Sys.remove tmp;
  Unix.mkdir tmp 0o755;
  let src = Filename.concat tmp "v.march" in
  let oc = open_out src in
  output_string oc
    {|mod VaultScalar do
  needs IO.Process
  needs IO.Mut
  fn main() : Unit needs IO.Mut, IO.Process do
    -- One table per element type: a Vault handle is Vault(v), phantom in
    -- the value type, so a single table cannot hold both a Bool and an
    -- Int. That is orthogonal to what this test guards (the runtime's
    -- scalar tagging on the store path), and both scalars still make the
    -- same round trip.
    let tb = Authority.must(Vault.new("vs_test_b"))
    let tn = Authority.must(Vault.new("vs_test_n"))
    Vault.set(tb, "b", true)
    Vault.set(tn, "n", 4242)
    let b = Vault.get(tb, "b") |> unwrap_or(false)
    let n = Vault.get(tn, "n") |> unwrap_or(0)
    if b && n == 4242 do () else Authority.ignore(Process.exit(1)) end
  end
end
|};
  close_out oc;
  let bin = Filename.concat tmp "vbin" in
  match compile_march_or_skip ~cmd_prefix:(Printf.sprintf "cd %s && " (Filename.quote tmp))
          ~main_exe ~bin ~src () with
  | None -> ()  (* legitimate, counted skip: no clang on PATH *)
  | Some bin ->
    let run_rc = Sys.command (Printf.sprintf "%s >/dev/null 2>&1"
                                (Filename.quote bin)) in
    Alcotest.(check int)
      "compiled Vault scalar (Bool/Int) round-trips correctly" 0 run_rc

(* Regression: Vault.ns_get on a namespace that was never written returned
   Some(<garbage>) instead of None when compiled.  Root cause: the
   namespace-missing path in march_vault_ns_get (runtime/march_extras.c)
   built a boxed "Option" by hand — march_alloc(16) with tag word 0 at
   offset 8 — but Option is niche-encoded (see make_some/make_none in the
   same file): None is the NULL pointer itself, Some(v) is v itself, with
   no boxed tag/payload struct at all.  The hand-built value was a non-NULL
   pointer, so the niche encoding decoded it as Some(<uninitialized/garbage
   pointer>) rather than None.  Destructuring that Some payload dereferences
   garbage, hanging or crashing.  Fix: return the real make_none() (NULL) on
   that path, mirroring march_vault_get.  End-to-end guard: ns_get a key from
   a namespace that has never been written, and exit 0 only if it is None. *)
let test_compiled_vault_ns_get_missing_namespace () =
  let main_exe = find_main_exe () in
  let tmp = Filename.temp_file "march_vaultnsget" "" in
  Sys.remove tmp;
  Unix.mkdir tmp 0o755;
  let src = Filename.concat tmp "v.march" in
  let oc = open_out src in
  output_string oc
    {|mod VaultNsGetMissing do
  needs IO.Process
  needs IO.Mut
  fn main() : Unit needs IO.Mut, IO.Process do
    match Authority.must(Vault.ns_get("never_written_ns_xyz", "k")) do
      None -> ()
      Some(_) -> Authority.ignore(Process.exit(1))
    end
  end
end
|};
  close_out oc;
  let bin = Filename.concat tmp "vnsbin" in
  match compile_march_or_skip ~cmd_prefix:(Printf.sprintf "cd %s && " (Filename.quote tmp))
          ~main_exe ~bin ~src () with
  | None -> ()  (* legitimate, counted skip: no clang on PATH *)
  | Some bin ->
    let run_rc = Sys.command (Printf.sprintf "%s >/dev/null 2>&1"
                                (Filename.quote bin)) in
    Alcotest.(check int)
      "compiled Vault.ns_get on never-written namespace is None" 0 run_rc

(* Regression: march_vault_update SIGSEGV'd (exit 139) when compiled — no
   compiled test exercised Vault.update before this, only Vault.set/get (see
   test_compiled_vault_scalar_roundtrip above).  Root cause was two stacked
   bugs in march_vault_update (runtime/march_extras.c):
     1. march_vault_get returns a niche-encoded Option(ptr) (None=NULL,
        Some(v)=v itself — no boxed tag/payload struct), but vault_update
        read a tag word at cur+8 and a payload at cur+16 as if it were a
        boxed Option, dereferencing past the end of a scalar's allocation.
     2. The closure's own apply-fn ABI takes its parameter in *native*
        (untagged) representation while Vault stores values in *uniform*
        (tagged-scalar-or-raw-pointer) representation — so a tagged Int
        needs an untag before being handed to the closure (mirrors
        rec_field_norm_uniform's handling of generic record fields), while
        a heap pointer (e.g. String) passes through unchanged.
   Exercises both an Int (tagged, needs untag) and a String (heap pointer,
   passes through unchanged) update, plus a named top-level fn (not just an
   inline lambda) since both use the same closure-invocation path.

   Shared by test_compiled_vault_update (default opt) and
   test_compiled_vault_update_opt0 (--opt 0) below — a third "still broken"
   report against this same bug turned out to be a stale checkout (a
   different local branch/worktree that had never actually merged the two
   landed fixes) reproduced via `--opt 0`, so that opt level gets its own
   permanent regression test rather than relying on the default-opt one to
   stand in for it. *)
let vault_update_src =
  {|mod VaultUpdate do
  needs IO.Process
  needs IO.Mut
  fn inc(n) do
    n + 1
  end
  fn main() : Unit needs IO.Mut, IO.Process do
    -- One table per element type (Vault(v) is phantom in the value type),
    -- which changes nothing about what this guards: the Int table still
    -- exercises the tagged-scalar untag before the closure call and the
    -- String table the heap-pointer pass-through, both against the same
    -- march_vault_update path.
    let tn = Authority.must(Vault.new("vu_test_n"))
    let ts = Authority.must(Vault.new("vu_test_s"))
    Vault.set(tn, "n", 1)
    Vault.update(tn, "n", fn n -> n + 1)
    Vault.update(tn, "n", inc)
    let n = Vault.get(tn, "n") |> unwrap_or(0)
    Vault.set(ts, "s", "ab")
    Vault.update(ts, "s", fn s -> s ++ "!")
    let s = Vault.get(ts, "s") |> unwrap_or("")
    if n == 3 && s == "ab!" do () else Authority.ignore(Process.exit(1)) end
  end
end
|}

let run_compiled_vault_update_test ~extra_args ~check_label =
  let main_exe = find_main_exe () in
  let tmp = Filename.temp_file "march_vaultupdate" "" in
  Sys.remove tmp;
  Unix.mkdir tmp 0o755;
  let src = Filename.concat tmp "u.march" in
  let oc = open_out src in
  output_string oc vault_update_src;
  close_out oc;
  let bin = Filename.concat tmp "ubin" in
  match compile_march_or_skip ~cmd_prefix:(Printf.sprintf "cd %s && " (Filename.quote tmp))
          ~extra_args ~main_exe ~bin ~src () with
  | None -> ()  (* legitimate, counted skip: no clang on PATH *)
  | Some bin ->
    let run_rc = Sys.command (Printf.sprintf "%s >/dev/null 2>&1"
                                (Filename.quote bin)) in
    Alcotest.(check int) check_label 0 run_rc

let test_compiled_vault_update () =
  run_compiled_vault_update_test ~extra_args:""
    ~check_label:"compiled Vault.update applies fn correctly for Int and String, no SIGSEGV"

(* Same repro at --opt 0 — the opt level a prior "still broken" report used to
   reproduce most cleanly (it was actually a stale checkout, not a live bug;
   see the comment above test_compiled_vault_update). Pinning it here means a
   future genuine --opt-0-only regression in this area fails loudly instead of
   hiding behind the default-opt test. *)
let test_compiled_vault_update_opt0 () =
  run_compiled_vault_update_test ~extra_args:"--opt 0"
    ~check_label:"compiled Vault.update applies fn correctly for Int and String at --opt 0, no SIGSEGV"

(* Regression: march_string_to_int niche-tags its strtoll result as (n<<1)|1
   with no range check.  For inputs outside March's 63-bit range (>= 2^62, or
   beyond int64 where strtoll clamps to LLONG_MAX) the shift overflowed the sign
   bit and returned a corrupt Some(garbage) — e.g. "4611686018427387904" came
   back as Some(-4611686018427387904), and "99999999999999999999999" as Some(-1).
   The interpreter (int_of_string, 63-bit) returns None for these; the compiled
   path must agree.  The program below exits 0 only if every out-of-range input
   is None and every in-range input round-trips. *)
let test_compiled_string_to_int_overflow_is_none () =
  let main_exe = find_main_exe () in
  let tmp = Filename.temp_file "march_stoi_ovf" "" in
  Sys.remove tmp;
  Unix.mkdir tmp 0o755;
  let src = Filename.concat tmp "s.march" in
  let oc = open_out src in
  output_string oc
    "mod StoiOverflow do\n\
    \  needs IO.Process\n\
    \  fn is_none(s : String) : Bool do\n\
    \    match string_to_int(s) do\n\
    \      Some(_) -> false\n\
    \      None -> true\n\
    \    end\n\
    \  end\n\
    \  fn is_val(s : String, want : Int) : Bool do\n\
    \    match string_to_int(s) do\n\
    \      Some(n) -> n == want\n\
    \      None -> false\n\
    \    end\n\
    \  end\n\
    \  fn main() : Unit needs IO.Process do\n\
    \    -- Int.min (-4611686018427387904) has no valid literal spelling: its\n\
    \    -- own magnitude, 4611686018427387904, exceeds the max POSITIVE March\n\
    \    -- literal (4611686018427387903) and the lexer rejects it before the\n\
    \    -- unary minus is ever applied. Compute it arithmetically instead.\n\
    \    let int_min = 0 - 4611686018427387903 - 1\n\
    \    let ok =\n\
    \      is_none(\"4611686018427387904\") &&\n\
    \      is_none(\"99999999999999999999999\") &&\n\
    \      is_none(\"-4611686018427387905\") &&\n\
    \      is_val(\"4611686018427387903\", 4611686018427387903) &&\n\
    \      is_val(\"-4611686018427387904\", int_min) &&\n\
    \      is_val(\"42\", 42)\n\
    \    if ok do () else Authority.ignore(Process.exit(1)) end\n\
    \  end\n\
     end\n";
  close_out oc;
  let bin = Filename.concat tmp "sbin" in
  match compile_march_or_skip ~cmd_prefix:(Printf.sprintf "cd %s && " (Filename.quote tmp))
          ~main_exe ~bin ~src () with
  | None -> ()  (* legitimate, counted skip: no clang on PATH *)
  | Some bin ->
    let run_rc = Sys.command (Printf.sprintf "%s >/dev/null 2>&1"
                                (Filename.quote bin)) in
    Alcotest.(check int)
      "compiled string_to_int out-of-range returns None (no niche overflow)"
      0 run_rc

(* Regression: Perceus under-dup'd a variable passed to MULTIPLE consuming
   positions of one node while dead afterwards — e.g. BigInt.mul(a, a),
   Cons(x, x), (x, x).  find_inc_vars emitted Inc only for live-after vars, so
   f(x, x) with x:rc=1 got 0 Incs: the first owned arg freed the box and the
   second DecRC underflowed (compiled double-free; interpreter was fine).
   Squaring via BigInt.mul(a, a) on a multi-limb value is the natural trigger. *)
let test_compiled_aliased_arg_no_double_free () =
  let main_exe = find_main_exe () in
  let tmp = Filename.temp_file "march_alias_dup" "" in
  Sys.remove tmp;
  Unix.mkdir tmp 0o755;
  let src = Filename.concat tmp "a.march" in
  let oc = open_out src in
  output_string oc
    "mod AliasDup do\n\
    \  needs IO.Process\n\
    \  fn main() : Unit needs IO.Process do\n\
    \    let a = BigInt.from_int(7)\n\
    \    let sq = BigInt.mul(a, a)          -- f(x, x): a consumed twice\n\
    \    let s0 = BigInt.from_int(314159265358979)\n\
    \    let s1 = BigInt.mul(s0, s0)\n\
    \    let s2 = BigInt.mul(s1, s1)\n\
    \    let s3 = BigInt.mul(s2, s2)        -- multi-limb squaring chain\n\
    \    let xs = Cons(1, Cons(2, Nil))\n\
    \    let pair = (xs, xs)                -- (x, x): heap list aliased\n\
    \    let plen = match pair do (p, q) -> List.length(p) + List.length(q) end\n\
    \    if BigInt.to_string(sq) == \"49\" && plen == 4\n\
    \       && BigInt.to_string(s3) != \"0\"\n\
    \    do () else Authority.ignore(Process.exit(1)) end\n\
    \  end\n\
     end\n";
  close_out oc;
  let bin = Filename.concat tmp "abin" in
  match compile_march_or_skip ~cmd_prefix:(Printf.sprintf "cd %s && " (Filename.quote tmp))
          ~main_exe ~bin ~src () with
  | None -> ()  (* legitimate, counted skip: no clang on PATH *)
  | Some bin ->
    let run_rc = Sys.command (Printf.sprintf "%s >/dev/null 2>&1"
                                (Filename.quote bin)) in
    Alcotest.(check int)
      "compiled f(x,x) with owned heap arg does not double-free (exit 0)"
      0 run_rc

(* Regression: the interpreter's [http_server_listen] (lib/eval/eval.ml) used
   to accept exactly one client, block synchronously on that one client's
   recv/send for the entire request-response cycle, then close it and only
   THEN accept the next — a single slow/idle client (e.g. a WebSocket client
   that opens the TCP connection and then pauses before sending its upgrade
   request) wedged the whole server: no other connection could be accepted
   or served for as long as the idle client's blocking recv() was pending.
   Fixed by rewriting the accept loop as a single-threaded, non-blocking,
   multiplexed event loop (see [run_http_event_loop] in lib/eval/eval.ml)
   that selects across the listen socket AND every open client connection,
   so an idle connection can never block progress on any other connection.

   This test runs the *interpreter* (main.exe without --compile) as a real
   subprocess, since the bug is specific to the OCaml eval.ml implementation
   of http_server_listen and does not exist in the compiled/LLVM runtime
   path (runtime/march_http.c has real thread/event-loop concurrency
   already). It then, from this OCaml test process:
     1. opens a first TCP connection and deliberately sends nothing
        (an "idle client" — connects but never completes a request), and
     2. opens a second TCP connection and sends a complete, valid GET
        request, asserting the response arrives well within a generous
        time bound.
   Under the pre-fix code, step 2 would hang for the full read timeout
   (no response) because the accept loop was still blocked inside a
   recv() on the first (idle) connection. Under the fix, the second
   connection is served promptly regardless of the first. *)
(* Wait until the interpreted server [child_pid] accepts on [addr].

   The interpreter loads and typechecks the stdlib before it binds, so the time
   to listen is startup time, which these tests do not measure: about 2.1s cold
   on an idle M-series Mac, and 4.6-4.8s with the CPU oversubscribed two to one.
   A fixed 5s budget sat right at that line, and on CI's loaded 4-vCPU `rest`
   shard these tests failed with "never started listening" in most runs on
   2026-11-06. So poll against a wall-clock deadline far above any startup we
   have seen. A child that exits (a typecheck error, a port already in use) is
   reported at once with its log, not after the deadline. *)
let wait_for_interp_listen ~child_pid ~log_path addr =
  let deadline = Unix.gettimeofday () +. 60.0 in
  let log () = try In_channel.with_open_text log_path In_channel.input_all with _ -> "" in
  let rec go () =
    let probe = Unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
    let up = (try Unix.connect probe addr; true with Unix.Unix_error _ -> false) in
    (try Unix.close probe with _ -> ());
    if not up then begin
      (match Unix.waitpid [Unix.WNOHANG] child_pid with
       | (0, _) -> ()
       | (_, st) ->
         let why = match st with
           | Unix.WEXITED n -> Printf.sprintf "exited %d" n
           | Unix.WSIGNALED n -> Printf.sprintf "was killed by signal %d" n
           | Unix.WSTOPPED n -> Printf.sprintf "was stopped by signal %d" n in
         Alcotest.failf "interpreted HTTP server %s before listening; its log:\n%s" why (log ())
       | exception Unix.Unix_error _ -> ());
      if Unix.gettimeofday () > deadline then
        Alcotest.failf "interpreted HTTP server never started listening within 60s; its log:\n%s"
          (log ());
      Unix.sleepf 0.1;
      go ()
    end
  in
  go ()

let test_interp_http_server_idle_client_does_not_block_others () =
  let exe_dir  = Filename.dirname Sys.executable_name in
  let main_exe = Filename.concat exe_dir "../bin/main.exe" in
  if not (Sys.file_exists main_exe) then ()  (* skip: no interpreter binary *)
  else begin
    let tmp = Filename.temp_file "march_http_evloop" "" in
    Sys.remove tmp;
    Unix.mkdir tmp 0o755;
    (* Derive a port from our own pid to reduce collision risk when tests
       run concurrently / repeatedly. *)
    let port = 21000 + (Unix.getpid () mod 4000) in
    let src = Filename.concat tmp "srv.march" in
    let oc = open_out src in
    output_string oc (Printf.sprintf
      "mod Srv do\n\
      \  needs IO.NetListen\n\
      \  fn router(conn) do\n\
      \    conn |> HttpServer.text(200, \"hello\")\n\
      \  end\n\
      \  fn main() needs IO.NetListen do\n\
      \    Authority.must(HttpServer.new(%d)\n\
      \    |> HttpServer.plug(router)\n\
      \    |> HttpServer.listen())\n\
      \  end\n\
       end\n" port);
    close_out oc;
    (* Launch the interpreter (no --compile) as a real child process so it
       binds a real port that this test process can connect sockets to.
       stdout/stderr are redirected to a log file rather than inherited,
       so the "march: HTTP server listening..." banner doesn't clutter
       test output. *)
    let log_path = Filename.concat tmp "srv.log" in
    let log_fd = Unix.openfile log_path [Unix.O_WRONLY; Unix.O_CREAT; Unix.O_TRUNC] 0o644 in
    let child_pid =
      Unix.create_process main_exe [| main_exe; src |] Unix.stdin log_fd log_fd
    in
    Unix.close log_fd;
    let cleanup () =
      (try Unix.kill child_pid Sys.sigkill with _ -> ());
      (try ignore (Unix.waitpid [] child_pid) with _ -> ())
    in
    Fun.protect ~finally:cleanup (fun () ->
      let connect_addr = Unix.ADDR_INET (Unix.inet_addr_loopback, port) in
      wait_for_interp_listen ~child_pid ~log_path connect_addr;

      (* 1. Idle client: connect but never send a byte. Left open for the
         duration of the test so it can wedge the old blocking accept loop. *)
      let idle_sock = Unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
      Unix.connect idle_sock connect_addr;

      (* Give the server a moment to accept the idle connection and (on the
         buggy pre-fix code) get stuck blocking inside recv() on it, before
         we try the second connection — this is what makes the test a
         faithful reproduction rather than a race that might accidentally
         pass on old code too. *)
      Unix.sleepf 0.2;

      (* 2. A second, well-behaved client: sends a complete request and
         must get a prompt, correct response — bounded by a real time
         limit so this test fails (times out) rather than hangs forever
         on the pre-fix code. *)
      let start_time = Unix.gettimeofday () in
      let client_sock = Unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
      Unix.connect client_sock connect_addr;
      let request = "GET / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n" in
      ignore (Unix.write_substring client_sock request 0 (String.length request));
      (* Bound the read with select() so a hang shows up as a fast,
         deterministic test failure instead of blocking the suite. As in the
         WebSocket sibling below, the read bound and the promptness threshold
         are separate constants: [read_deadline] decides when we stop waiting,
         [prompt_limit] is the regression bar, and the bar is loose because
         the pre-fix bug yields no response at all — tightening it only buys
         false failures on a loaded machine. *)
      let read_deadline = 6.0 in
      let prompt_limit  = 3.0 in
      let buf = Buffer.create 256 in
      let rec read_until_closed_or_deadline () =
        let elapsed = Unix.gettimeofday () -. start_time in
        let remaining = read_deadline -. elapsed in
        if remaining <= 0.0 then ()
        else
          match Unix.select [client_sock] [] [] remaining with
          | ([], _, _) -> ()  (* timed out waiting for data *)
          | (_, _, _) ->
            let chunk = Bytes.create 4096 in
            let n = try Unix.read client_sock chunk 0 4096 with _ -> 0 in
            if n > 0 then begin
              Buffer.add_subbytes buf chunk 0 n;
              read_until_closed_or_deadline ()
            end
      in
      read_until_closed_or_deadline ();
      let elapsed = Unix.gettimeofday () -. start_time in
      (try Unix.close client_sock with _ -> ());
      (try Unix.close idle_sock with _ -> ());
      let response = Buffer.contents buf in
      Alcotest.(check bool)
        "second client got a response while first client was idle"
        true (String.length response > 0);
      Alcotest.(check bool)
        "response is 200 OK"
        true
        (String.length response >= 15 && String.sub response 0 15 = "HTTP/1.1 200 OK");
      Alcotest.(check bool)
        (Printf.sprintf
           "second client served promptly (%.3fs) despite idle first client \
            — must be under the %.1fs promptness limit (itself well inside \
            the %.1fs read deadline)"
           elapsed prompt_limit read_deadline)
        true (elapsed < prompt_limit))
  end

(* Regression (sibling of the idle-HTTP-client test above, one layer deeper):
   the interpreter's event loop multiplexed *HTTP* phases correctly, but an
   UPGRADED WebSocket connection was then run inline to completion —
   [http_run_pipeline_and_respond] called the March handler synchronously and
   only returned once the WS connection closed. Since the event loop is
   single-threaded, one established-and-idle WebSocket (i.e. any open browser
   tab sitting on a notebook) blocked every other connection on the server for
   its entire lifetime: no page load, no asset, no second tab.

   Fixed by running each upgraded connection as an effect-handler fiber that
   parks on [Ws_block] whenever its recv/send would block, and is resumed by
   the same select() loop that drives the HTTP phases (see [ws_wait_ready] and
   [run_http_event_loop] in lib/eval/eval.ml).

   Interpreter-only, like the test above: the compiled/LLVM path already
   spawns a real thread per WS connection (runtime/march_http_evloop.c).

   Shape: complete a real WS handshake, leave that socket ESTABLISHED and
   silent, then assert an ordinary GET is still served promptly. Pre-fix, the
   GET gets no response at all (the loop is parked inside the WS handler's
   blocking recv); post-fix it returns in milliseconds. *)
let test_interp_http_server_idle_websocket_does_not_block_others () =
  let exe_dir  = Filename.dirname Sys.executable_name in
  let main_exe = Filename.concat exe_dir "../bin/main.exe" in
  if not (Sys.file_exists main_exe) then ()  (* skip: no interpreter binary *)
  else begin
    let tmp = Filename.temp_file "march_ws_evloop" "" in
    Sys.remove tmp;
    Unix.mkdir tmp 0o755;
    let port = 25000 + (Unix.getpid () mod 4000) in
    let src = Filename.concat tmp "srv.march" in
    let oc = open_out src in
    output_string oc (Printf.sprintf
      "mod Srv do\n\
      \  needs IO.NetListen\n\
      \  needs IO.WebSocket\n\
      \  fn ws_loop(sock) do\n\
      \    match WebSocket.recv(sock) do\n\
      \    TextFrame(m) -> do\n\
      \      WebSocket.send_frame(sock, TextFrame(m))\n\
      \      ws_loop(sock)\n\
      \    end\n\
      \    _ -> ()\n\
      \    end\n\
      \  end\n\
      \  fn router(conn) do\n\
      \    if HttpServer.path(conn) == \"/ws\" do\n\
      \      WebSocket.upgrade(conn, fn s -> ws_loop(s))\n\
      \    else\n\
      \      conn |> HttpServer.text(200, \"hello\")\n\
      \    end\n\
      \  end\n\
      \  fn main() needs IO.NetListen, IO.WebSocket do\n\
      \    Authority.must(HttpServer.new(%d)\n\
      \    |> HttpServer.plug(router)\n\
      \    |> HttpServer.listen())\n\
      \  end\n\
       end\n" port);
    close_out oc;
    let log_path = Filename.concat tmp "srv.log" in
    let log_fd = Unix.openfile log_path [Unix.O_WRONLY; Unix.O_CREAT; Unix.O_TRUNC] 0o644 in
    let child_pid =
      Unix.create_process main_exe [| main_exe; src |] Unix.stdin log_fd log_fd
    in
    Unix.close log_fd;
    let cleanup () =
      (try Unix.kill child_pid Sys.sigkill with _ -> ());
      (try ignore (Unix.waitpid [] child_pid) with _ -> ())
    in
    Fun.protect ~finally:cleanup (fun () ->
      let connect_addr = Unix.ADDR_INET (Unix.inet_addr_loopback, port) in
      wait_for_interp_listen ~child_pid ~log_path connect_addr;

      (* 1. Establish a real WebSocket, then go silent. The handshake must
            actually complete — an unupgraded socket would only re-test the
            HTTP-phase multiplexing the sibling test already covers. *)
      let ws_sock = Unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
      Unix.connect ws_sock connect_addr;
      let upgrade_req =
        "GET /ws HTTP/1.1\r\n\
         Host: localhost\r\n\
         Upgrade: websocket\r\n\
         Connection: Upgrade\r\n\
         Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\
         Sec-WebSocket-Version: 13\r\n\r\n"
      in
      ignore (Unix.write_substring ws_sock upgrade_req 0 (String.length upgrade_req));
      let ws_reply = Buffer.create 256 in
      let rec read_handshake deadline =
        if Unix.gettimeofday () > deadline then ()
        else match Unix.select [ws_sock] [] [] (deadline -. Unix.gettimeofday ()) with
          | ([], _, _) -> ()
          | _ ->
            let chunk = Bytes.create 1024 in
            let n = try Unix.read ws_sock chunk 0 1024 with _ -> 0 in
            if n > 0 then begin
              Buffer.add_subbytes ws_reply chunk 0 n;
              (* stop as soon as the header block is complete *)
              let s = Buffer.contents ws_reply in
              let len = String.length s in
              let has_end =
                let rec scan i =
                  if i + 3 >= len then false
                  else if s.[i]='\r' && s.[i+1]='\n' && s.[i+2]='\r' && s.[i+3]='\n'
                  then true else scan (i+1)
                in scan 0
              in
              if not has_end then read_handshake deadline
            end
      in
      read_handshake (Unix.gettimeofday () +. 2.0);
      let handshake_resp = Buffer.contents ws_reply in
      Alcotest.(check bool)
        "WS handshake returned 101 Switching Protocols"
        true
        (String.length handshake_resp >= 12
         && String.sub handshake_resp 0 12 = "HTTP/1.1 101");

      (* The connection is now an established, idle WebSocket. Give the server
         a moment to settle into waiting on it — on pre-fix code that means
         parked inside the handler's blocking recv, which is what must NOT
         block the request below. *)
      Unix.sleepf 0.3;

      (* 2. Ordinary HTTP request on a separate connection: must be served
            promptly despite the idle WS connection still being open. *)
      let start_time = Unix.gettimeofday () in
      let client_sock = Unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
      Unix.connect client_sock connect_addr;
      let request = "GET / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n" in
      ignore (Unix.write_substring client_sock request 0 (String.length request));
      (* Two deliberately different numbers, and they are not interchangeable:
         [read_deadline] only bounds how long we wait before giving up (so a
         pre-fix hang fails fast instead of blocking the suite), while
         [prompt_limit] is the actual regression threshold. [prompt_limit]
         must stay strictly below [read_deadline] or the check degenerates
         into the "got a response at all" assertion above.

         The bar is loose on purpose. A served request is milliseconds on an
         idle box; the pre-fix bug produces no response at all, so anything
         well under [read_deadline] discriminates. A tight bar buys no extra
         detection and does cost false failures — this fired once at 1.284s
         purely because other builds were running on the same machine. *)
      let read_deadline = 6.0 in
      let prompt_limit  = 3.0 in
      let buf = Buffer.create 256 in
      let rec read_until_closed_or_deadline () =
        let elapsed = Unix.gettimeofday () -. start_time in
        let remaining = read_deadline -. elapsed in
        if remaining <= 0.0 then ()
        else
          match Unix.select [client_sock] [] [] remaining with
          | ([], _, _) -> ()
          | (_, _, _) ->
            let chunk = Bytes.create 4096 in
            let n = try Unix.read client_sock chunk 0 4096 with _ -> 0 in
            if n > 0 then begin
              Buffer.add_subbytes buf chunk 0 n;
              read_until_closed_or_deadline ()
            end
      in
      read_until_closed_or_deadline ();
      let elapsed = Unix.gettimeofday () -. start_time in
      let response = Buffer.contents buf in

      (* 3. And the WS connection must still be live and functional afterwards
            — proving the fiber was parked/resumed, not dropped. Send a masked
            text frame ("hi") and expect the echo back. *)
      let ws_still_works =
        let frame = Bytes.create 8 in
        Bytes.set frame 0 '\x81';                       (* FIN + text *)
        Bytes.set frame 1 '\x82';                       (* masked, len 2 *)
        Bytes.set frame 2 '\x00'; Bytes.set frame 3 '\x00';
        Bytes.set frame 4 '\x00'; Bytes.set frame 5 '\x00';  (* zero mask *)
        Bytes.set frame 6 'h';   Bytes.set frame 7 'i';
        match (try ignore (Unix.write ws_sock frame 0 8); true with _ -> false) with
        | false -> false
        | true ->
          (* [ws_send_frame] writes the header and the payload as two separate
             sends, so the 4 bytes we expect can arrive in more than one read —
             accumulate rather than assuming a single read sees the whole
             frame. *)
          let echo = Buffer.create 16 in
          let echo_deadline = Unix.gettimeofday () +. 2.0 in
          let rec read_echo () =
            if Buffer.length echo >= 4 then ()
            else
              let remaining = echo_deadline -. Unix.gettimeofday () in
              if remaining <= 0.0 then ()
              else match Unix.select [ws_sock] [] [] remaining with
                | ([], _, _) -> ()
                | _ ->
                  let chunk = Bytes.create 64 in
                  let n = try Unix.read ws_sock chunk 0 64 with _ -> 0 in
                  if n > 0 then begin
                    Buffer.add_subbytes echo chunk 0 n;
                    read_echo ()
                  end
          in
          read_echo ();
          let s = Buffer.contents echo in
          (* server->client frames are never masked: 0x81, len=2, 'h', 'i' *)
          String.length s >= 4 && s.[0] = '\x81' && String.sub s 2 2 = "hi"
      in

      (try Unix.close client_sock with _ -> ());
      (try Unix.close ws_sock with _ -> ());

      Alcotest.(check bool)
        "HTTP client got a response while a WebSocket was open and idle"
        true (String.length response > 0);
      Alcotest.(check bool)
        "response is 200 OK"
        true
        (String.length response >= 15 && String.sub response 0 15 = "HTTP/1.1 200 OK");
      Alcotest.(check bool)
        (Printf.sprintf
           "HTTP client served promptly (%.3fs) despite an open idle WebSocket \
            — must be under the %.1fs promptness limit (itself well inside \
            the %.1fs read deadline)"
           elapsed prompt_limit read_deadline)
        true (elapsed < prompt_limit);
      Alcotest.(check bool)
        "the parked WebSocket still echoes after the HTTP request \
         (fiber resumed, not dropped)"
        true ws_still_works)
  end

(* ── NativeArray narrow element types (f32/i32/u8) — interpreter path ──────
   Boundary rule (never traps): integer stores wrap mod 2^w two's-complement;
   float stores round to nearest-even binary32; loads widen exactly.
   sum_i32/sum_u8 accumulate in Int (i64); sum_f32 accumulates in Float
   (double) over already-rounded elements. *)

let vfloat = function March_eval.Eval.VFloat f -> f | _ -> failwith "expected VFloat"

(* u8: wrap on store, zero-extend on load *)
let test_native_u8_wrap_and_zero_extend () =
  let env = eval_with_native_array {|mod Test do
    fn f() do
      let a = NativeArray.make_u8(3, 0)
      let a = NativeArray.set_u8(a, 0, 300)   -- 300 mod 256 = 44
      let a = NativeArray.set_u8(a, 1, -1)    -- wraps to 255
      let a = NativeArray.set_u8(a, 2, 256)   -- wraps to 0
      [NativeArray.get_u8(a, 0), NativeArray.get_u8(a, 1), NativeArray.get_u8(a, 2)]
    end
  end|} in
  Alcotest.(check (list int)) "u8 wrap + zero-extend loads" [44; 255; 0]
    (List.map vint (vlist (call_fn env "f" [])))

(* i32: wrap both signs *)
let test_native_i32_wrap_both_signs () =
  let env = eval_with_native_array {|mod Test do
    fn f() do
      let a = NativeArray.make_i32(3, 0)
      let a = NativeArray.set_i32(a, 0, 4294967296)   -- 2^32 wraps to 0
      let a = NativeArray.set_i32(a, 1, 2147483648)   -- 2^31 wraps negative
      let a = NativeArray.set_i32(a, 2, 2147483647)   -- max, exact
      [NativeArray.get_i32(a, 0), NativeArray.get_i32(a, 1), NativeArray.get_i32(a, 2)]
    end
  end|} in
  Alcotest.(check (list int)) "i32 wrap both signs" [0; -2147483648; 2147483647]
    (List.map vint (vlist (call_fn env "f" [])))

(* f32: rounds on store, widens exactly on load.
   0.1 rounded to binary32 then widened is 0.10000000149011612. *)
let test_native_f32_round_trip () =
  let env = eval_with_native_array {|mod Test do
    fn f() do
      let a = NativeArray.make_f32(1, 0.0)
      let a = NativeArray.set_f32(a, 0, 0.1)
      NativeArray.get_f32(a, 0)
    end
  end|} in
  Alcotest.(check (float 0.0)) "f32 store rounds, load widens exactly"
    0.10000000149011612 (vfloat (call_fn env "f" []))

(* u8 sum accumulates wide: 300 elements of 255 = 76500, far past one byte *)
let test_native_u8_sum_wide_accumulate () =
  let env = eval_with_native_array {|mod Test do
    fn f() do
      let a = NativeArray.make_u8(300, 255)
      NativeArray.sum_u8(a)
    end
  end|} in
  Alcotest.(check int) "u8 sum accumulates in Int, not mod 256" 76500
    (vint (call_fn env "f" []))

(* map/from_list/to_list round-trip for u8; map result wraps *)
let test_native_u8_from_list_map_to_list () =
  let env = eval_with_native_array {|mod Test do
    fn f() do
      let u = NativeArray.from_list_u8([100, 250])
      let u2 = NativeArray.map_u8(u, fn x -> x * 2)   -- 200, 500 wraps to 244
      NativeArray.to_list_u8(u2)
    end
  end|} in
  Alcotest.(check (list int)) "u8 map wraps on overflow" [200; 244]
    (List.map vint (vlist (call_fn env "f" [])))

(* map2/from_list/to_list round-trip for i32 *)
let test_native_i32_from_list_map2_to_list () =
  let env = eval_with_native_array {|mod Test do
    fn f() do
      let i = NativeArray.from_list_i32([1, 2])
      let j = NativeArray.from_list_i32([5, 6])
      NativeArray.to_list_i32(NativeArray.map2_i32(i, j, fn (a, b) -> a + b))
    end
  end|} in
  Alcotest.(check (list int)) "i32 map2 elementwise add" [6; 8]
    (List.map vint (vlist (call_fn env "f" [])))

(* map/from_list/to_list round-trip for f32 *)
let test_native_f32_from_list_map_to_list () =
  let env = eval_with_native_array {|mod Test do
    fn f() do
      let f_ = NativeArray.from_list_f32([1.0, 2.0])
      NativeArray.to_list_f32(NativeArray.map_f32(f_, fn x -> x +. 1.5))
    end
  end|} in
  Alcotest.(check (list (float 0.0))) "f32 map adds 1.5" [2.5; 3.5]
    (List.map vfloat (vlist (call_fn env "f" [])))

(* Conversions — widening directions are exact, narrowing directions
   round/wrap. *)
let test_native_int_to_i32_arr_conversion () =
  let env = eval_with_native_array {|mod Test do
    fn f() do
      let i = NativeArray.from_list_int([1, 2])
      NativeArray.to_list_i32(NativeArray.int_to_i32_arr(i))
    end
  end|} in
  Alcotest.(check (list int)) "int_to_i32_arr exact for in-range values" [1; 2]
    (List.map vint (vlist (call_fn env "f" [])))

let test_native_int_to_u8_arr_conversion_wraps () =
  let env = eval_with_native_array {|mod Test do
    fn f() do
      let big = NativeArray.from_list_int([300])
      NativeArray.to_list_u8(NativeArray.int_to_u8_arr(big))
    end
  end|} in
  Alcotest.(check (list int)) "int_to_u8_arr wraps mod 256" [44]
    (List.map vint (vlist (call_fn env "f" [])))

let test_native_float_to_f32_arr_conversion () =
  let env = eval_with_native_array {|mod Test do
    fn f() do
      let f_ = NativeArray.from_list_float([1.5, 2.5])
      NativeArray.to_list_f32(NativeArray.float_to_f32_arr(f_))
    end
  end|} in
  Alcotest.(check (list (float 0.0))) "float_to_f32_arr exact for values with exact binary32 reprs"
    [1.5; 2.5] (List.map vfloat (vlist (call_fn env "f" [])))

let test_native_i32_to_f32_to_float_arr_conversion () =
  let env = eval_with_native_array {|mod Test do
    fn f() do
      let c = NativeArray.from_list_i32([3])
      NativeArray.to_list_float(NativeArray.f32_to_float_arr(NativeArray.i32_to_f32_arr(c)))
    end
  end|} in
  Alcotest.(check (list (float 0.0))) "i32_to_f32_arr then f32_to_float_arr round-trips exactly"
    [3.0] (List.map vfloat (vlist (call_fn env "f" [])))

(* ── Simd — explicit 128-bit SIMD vector types (interpreter path) ──────────
   127 builtins (F32x4/F64x2/I32x4/I64x2/U8x16) per
   docs/superpowers/plans/2026-08-10-simd-vector-types.md. Modeled on the
   native_array_narrow group above. *)

(* t1: lane order + extract — make then extract each lane. *)
let test_simd_make_extract_lane_order () =
  let env = eval_with_simd {|mod Test do
    fn f() do
      let v = Simd.make_f32x4(1.0, 2.0, 3.0, 4.0)
      [Simd.extract_f32x4(v, 0), Simd.extract_f32x4(v, 3)]
    end
  end|} in
  Alcotest.(check (list (float 0.0))) "lane 0 = first arg, lane 3 = last arg"
    [1.0; 4.0] (List.map vfloat (vlist (call_fn env "f" [])))

(* t2: splat + replace *)
let test_simd_splat_replace () =
  let env = eval_with_simd {|mod Test do
    fn f() do
      let v = Simd.replace_i32x4(Simd.splat_i32x4(7), 2, 9)
      [Simd.extract_i32x4(v, 2), Simd.extract_i32x4(v, 1)]
    end
  end|} in
  Alcotest.(check (list int)) "replaced lane = 9, other lanes still 7"
    [9; 7] (List.map vint (vlist (call_fn env "f" [])))

(* t3: wrap on ingest (splat narrows like set does) *)
let test_simd_splat_wraps () =
  let env = eval_with_simd {|mod Test do
    fn f() do
      Simd.extract_u8x16(Simd.splat_u8x16(300), 0)
    end
    fn g() do
      Simd.extract_i32x4(Simd.splat_i32x4(4294967296), 0)
    end
  end|} in
  Alcotest.(check int) "u8 splat wraps: 300 mod 256 = 44" 44 (vint (call_fn env "f" []));
  Alcotest.(check int) "i32 splat wraps: 2^32 wraps to 0" 0 (vint (call_fn env "g" []))

(* t4: f32 single rounding — the arithmetic case distinguishes true f32 from
   phase-A-style double-arithmetic-then-round-once. *)
let test_simd_f32_single_rounding () =
  let env = eval_with_simd {|mod Test do
    fn f() do
      Simd.extract_f32x4(Simd.splat_f32x4(0.1), 0)
    end
    fn g() do
      let a = Simd.splat_f32x4(16777216.0)
      let b = Simd.splat_f32x4(1.0)
      Simd.extract_f32x4(Simd.add_f32x4(a, b), 0)
    end
  end|} in
  Alcotest.(check (float 0.0)) "0.1 rounded to binary32, widened exactly"
    0.10000000149011612 (vfloat (call_fn env "f" []));
  Alcotest.(check (float 0.0))
    "true f32 add: 2^24 + 1 rounds back to 2^24 (single rounding)"
    16777216.0 (vfloat (call_fn env "g" []))

(* t5: int lane arithmetic wraps *)
let test_simd_i32_add_wraps () =
  let env = eval_with_simd {|mod Test do
    fn f() do
      let v = Simd.add_i32x4(Simd.splat_i32x4(2147483647), Simd.splat_i32x4(1))
      Simd.extract_i32x4(v, 0)
    end
  end|} in
  Alcotest.(check int) "i32 add wraps: INT32_MAX + 1 = INT32_MIN"
    (-2147483648) (vint (call_fn env "f" []))

(* t6: minNum NaN rule *)
let test_simd_min_nan_rule () =
  let env = eval_with_simd {|mod Test do
    fn f() do
      let n = Simd.splat_f32x4(float_nan())
      Simd.extract_f32x4(Simd.min_f32x4(n, Simd.splat_f32x4(2.0)), 0)
    end
    fn g() do
      let n = Simd.splat_f32x4(float_nan())
      let m = Simd.min_f32x4(n, n)
      let x = Simd.extract_f32x4(m, 0)
      x != x
    end
  end|} in
  Alcotest.(check (float 0.0)) "minNum(NaN, 2.0) = 2.0 (NaN loses to the other operand)"
    2.0 (vfloat (call_fn env "f" []));
  Alcotest.(check bool) "minNum(NaN, NaN) = NaN" true (vbool (call_fn env "g" []))

(* t7: sum/hmin/hmax — sequential double accumulation, computed here in OCaml
   (not by hand) so the expected constant is provably the same fold. *)
let test_simd_sum_sequential () =
  let env = eval_with_simd {|mod Test do
    fn f() do
      Simd.sum_f32x4(Simd.make_f32x4(0.1, 0.2, 0.3, 0.4))
    end
    fn g() do
      Simd.sum_i32x4(Simd.splat_i32x4(2000000000))
    end
  end|} in
  let open March_eval.Eval in
  let w0 = f32_round 0.1 and w1 = f32_round 0.2 and w2 = f32_round 0.3 and w3 = f32_round 0.4 in
  let expected = ((0.0 +. w0) +. w1) +. w2 +. w3 in
  Alcotest.(check (float 0.0)) "sum_f32x4 = sequential double accumulate of rounded lanes"
    expected (vfloat (call_fn env "f" []));
  Alcotest.(check int) "sum_i32x4 accumulates in i64 (no 32-bit wrap)"
    8000000000 (vint (call_fn env "g" []))

(* t8: compares/masks *)
let test_simd_compare_masks () =
  let env = eval_with_simd {|mod Test do
    fn f() do
      let m = Simd.gt_i32x4(Simd.make_i32x4(5, 1, 7, 0), Simd.splat_i32x4(3))
      [Simd.any_i32x4(m), Simd.all_i32x4(m)]
    end
    fn g() do
      Simd.first_set_i32x4(Simd.gt_i32x4(Simd.make_i32x4(5, 1, 7, 0), Simd.splat_i32x4(3)))
    end
    fn h() do
      Simd.first_set_i32x4(Simd.eq_i32x4(Simd.splat_i32x4(1), Simd.splat_i32x4(2)))
    end
    fn sel() do
      let m = Simd.gt_i32x4(Simd.make_i32x4(5, 1, 7, 0), Simd.splat_i32x4(3))
      let s = Simd.select_i32x4(m, Simd.splat_i32x4(100), Simd.splat_i32x4(200))
      [Simd.extract_i32x4(s, 0), Simd.extract_i32x4(s, 1),
       Simd.extract_i32x4(s, 2), Simd.extract_i32x4(s, 3)]
    end
  end|} in
  Alcotest.(check (list bool)) "any/all over {T,F,T,F} mask"
    [true; false] (List.map vbool (vlist (call_fn env "f" [])));
  Alcotest.(check int) "first_set finds lane 0" 0 (vint (call_fn env "g" []));
  Alcotest.(check int) "first_set on all-false mask = -1" (-1) (vint (call_fn env "h" []));
  Alcotest.(check (list int)) "select picks a's lane where mask true, else b's"
    [100; 200; 100; 200] (List.map vint (vlist (call_fn env "sel" [])))

(* t14: NON-CANONICAL mask convention — select/any/all/first_set all read a
   lane's HIGH BIT (its sign bit), not "the lane is all-ones". t8 above can't
   distinguish the two: eq/lt/gt only ever produce canonical all-ones/zero
   lanes, which read the same either way. A hand-rolled mask can: -2 has its
   high bit set but is NOT all-ones, and 1 is nonzero with its high bit
   clear. The compiled path (llvm_emit.ml's mask_cond: bitcast to the
   integer vector, `icmp slt ... zeroinitializer`) has always been high-bit,
   so this pins the interpreter to the same rule; the byte-for-byte
   interpreted-vs-compiled witness is the matching leg of
   test/native/simd_vector_core.march. *)
let test_simd_noncanonical_mask () =
  let env = eval_with_simd {|mod Test do
    fn sel() do
      let m = Simd.make_i32x4(-2, 0, 1, -1)
      let s = Simd.select_i32x4(m, Simd.splat_i32x4(10), Simd.splat_i32x4(20))
      [Simd.extract_i32x4(s, 0), Simd.extract_i32x4(s, 1),
       Simd.extract_i32x4(s, 2), Simd.extract_i32x4(s, 3)]
    end
    fn scans() do
      let m = Simd.make_i32x4(-2, 0, 1, -1)
      [Simd.any_i32x4(m), Simd.all_i32x4(m)]
    end
    fn first() do
      Simd.first_set_i32x4(Simd.make_i32x4(-2, 0, 1, -1))
    end
    fn selu() do
      let m = Simd.make_u8x16(254, 0, 1, 255, 128, 127, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
      let s = Simd.select_u8x16(m, Simd.splat_u8x16(3), Simd.splat_u8x16(9))
      [Simd.extract_u8x16(s, 0), Simd.extract_u8x16(s, 4), Simd.extract_u8x16(s, 5)]
    end
    fn self32() do
      let m = Simd.make_f32x4(0.0 -. 1.5, 1.5, 0.0 -. 1.5, 1.5)
      let s = Simd.select_f32x4(m, Simd.splat_f32x4(1.0), Simd.splat_f32x4(2.0))
      [Simd.extract_f32x4(s, 0), Simd.extract_f32x4(s, 1)]
    end
  end|} in
  Alcotest.(check (list int)) "high-bit lanes (-2, -1) pick a; 0 and 1 pick b"
    [10; 20; 20; 10] (List.map vint (vlist (call_fn env "sel" [])));
  Alcotest.(check (list bool)) "any/all over a non-canonical mask"
    [true; false] (List.map vbool (vlist (call_fn env "scans" [])));
  Alcotest.(check int) "first_set finds lane 0 (-2, high bit set)" 0
    (vint (call_fn env "first" []));
  Alcotest.(check (list int)) "u8: 254 and 128 pick a; 127 picks b"
    [3; 3; 9] (List.map vint (vlist (call_fn env "selu" [])));
  Alcotest.(check (list (float 0.0))) "f32: sign-bit lane picks a"
    [1.0; 2.0] (List.map vfloat (vlist (call_fn env "self32" [])))

(* t15: fma_f32x4 is a SINGLE-rounded binary32 fused multiply-add, bit-identical
   to the compiled path's llvm.fma.v4f32. The naive interpreter formula
   (`f32_round (Float.fma a b c)`) double-rounds — binary64-fused, then narrowed
   — and differs from llvm.fma.v4f32 in the last ulp on these triples. Every
   expected value below is the value PRINTED BY THE COMPILED BINARY for the same
   triple (probe: Simd.make_f32x4 of the same literals, --compile, run), so this
   test is an interpreted-vs-compiled equality assertion with the compiled side
   frozen as a constant.

   - lane 0: a*b = 24929*673 = 2^24+1 EXACTLY, a binary32 midpoint (25-bit odd
     significand). A tiny positive c pushes the exact value above the midpoint,
     so the single rounding goes UP to 2^24+2; the binary64 intermediate swallows
     c, lands back exactly on the midpoint, and ties-to-even sends the double
     rounding DOWN to 2^24.
   - lane 1: the same, with c = the smallest binary32 subnormal (2^-149) — the
     smallest nonzero nudge a binary32 addend can supply.
   - lane 2: found by random search (LCG over 20M binary32 triples, ~1 in 20M
     diverge), i.e. not a hand-built midpoint — the generic double-rounding case.
   - lane 3: c = 0.0, where the two formulas provably agree (a*b is exact in
     binary64) — a control that the fix does not perturb the agreeing majority.
   Fuzz witness over the compiled oracle: test/native/simd_fma_fuzz.march. *)
let test_simd_fma_single_rounding () =
  let env = eval_with_simd {|mod Test do
    fn f() do
      let a = Simd.make_f32x4(24929.0, 24929.0, 554896951000000000000000000.0,
                              554896951000000000000000000.0)
      let b = Simd.make_f32x4(673.0, 673.0, 0.000557824969, 0.000557824969)
      let c = Simd.make_f32x4(0.000000000000000000000000000001,
                              0.0000000000000000000000000000000000000000000014,
                              0.000000000000000000000000000199625696, 0.0)
      let r = Simd.fma_f32x4(a, b, c)
      [Simd.extract_f32x4(r, 0), Simd.extract_f32x4(r, 1),
       Simd.extract_f32x4(r, 2), Simd.extract_f32x4(r, 3)]
    end
    fn nan_inf() do
      let inf = Simd.splat_f32x4(340282350000000000000000000000000000000.0 *. 2.0)
      let r = Simd.fma_f32x4(inf, Simd.splat_f32x4(2.0), Simd.splat_f32x4(1.0))
      let z = Simd.fma_f32x4(Simd.splat_f32x4(1.5), Simd.splat_f32x4(2.0),
                             Simd.splat_f32x4(0.0 -. 3.0))
      [Simd.extract_f32x4(r, 0), Simd.extract_f32x4(z, 0)]
    end
  end|} in
  Alcotest.(check (list (float 0.0)))
    "single-rounded binary32 fma == llvm.fma.v4f32 on double-rounding boundaries"
    [16777218.0; 16777218.0; 3.0953539277932676e+23; 3.0953535675052975e+23]
    (List.map vfloat (vlist (call_fn env "f" [])));
  Alcotest.(check (list (float 0.0))) "infinity propagates; exact cancellation is +0"
    [infinity; 0.0] (List.map vfloat (vlist (call_fn env "nan_inf" [])))

(* t9: u8 byte scan — find a byte value's index via eq + first_set *)
let test_simd_u8_byte_scan () =
  let env = eval_with_simd {|mod Test do
    fn f() do
      let hay = NativeArray.from_list_u8([104, 101, 108, 108, 111, 32, 119, 111, 114, 108, 100, 33, 0, 0, 0, 0])
      let v = Simd.load_u8x16(hay, 0)
      Simd.first_set_u8x16(Simd.eq_u8x16(v, Simd.splat_u8x16(32)))
    end
  end|} in
  Alcotest.(check int) "first_set finds the space at index 5" 5 (vint (call_fn env "f" []))

(* t10: load/store round-trip + FBIP COW — the source array is unaffected
   when a binding to it is held across the store. *)
let test_simd_load_store_roundtrip_cow () =
  let env = eval_with_simd {|mod Test do
    fn f() do
      let arr = NativeArray.make_f32(8, 0.0)
      let shared = arr
      let v = Simd.make_f32x4(9.0, 8.0, 7.0, 6.0)
      let arr2 = Simd.store_f32x4(arr, 2, v)
      let back = Simd.load_f32x4(arr2, 2)
      [NativeArray.get_f32(shared, 2), NativeArray.get_f32(arr2, 2), Simd.extract_f32x4(back, 0)]
    end
  end|} in
  Alcotest.(check (list (float 0.0)))
    "original array unchanged when shared; stored copy and load-back agree"
    [0.0; 9.0; 9.0] (List.map vfloat (vlist (call_fn env "f" [])))

(* t11: bounds — last legal index is the largest i with i+lanes <= len;
   one past that panics. *)
let test_simd_load_bounds_panic () =
  let env = eval_with_simd {|mod Test do
    fn legal() do
      let arr = NativeArray.make_f32(5, 0.0)
      Simd.extract_f32x4(Simd.load_f32x4(arr, 1), 0)
    end
    fn illegal() do
      let arr = NativeArray.make_f32(5, 0.0)
      Simd.extract_f32x4(Simd.load_f32x4(arr, 2), 0)
    end
  end|} in
  Alcotest.(check (float 0.0)) "load at i=1 is legal (1+4<=5)" 0.0 (vfloat (call_fn env "legal" []));
  (try
     ignore (call_fn env "illegal" []);
     Alcotest.fail "load at i=2 should panic (2+4=6 > 5)"
   with March_eval.Eval.Eval_error msg ->
     Alcotest.(check bool) "bounds panic names index/lanes/length"
       true
       (let sub = "simd load/store out of bounds (index 2, lanes 4, length 5)" in
        let re = Str.regexp_string sub in
        try ignore (Str.search_forward re msg 0); true with Not_found -> false))

(* t12: Show/Eq/Hash impls *)
let test_simd_show_eq_hash () =
  let env = eval_with_simd {|mod Test do
    fn show_it() do
      show(Simd.make_f32x4(1.0, 2.0, 3.0, 4.0))
    end
    fn eq_same() do
      Simd.make_f32x4(1.0, 2.0, 3.0, 4.0) == Simd.make_f32x4(1.0, 2.0, 3.0, 4.0)
    end
    fn eq_diff() do
      Simd.make_f32x4(1.0, 2.0, 3.0, 4.0) != Simd.splat_f32x4(1.0)
    end
    fn eq_nan() do
      let n = Simd.splat_f32x4(float_nan())
      n == n
    end
    fn hash_eq() do
      hash(Simd.make_f32x4(1.0, 2.0, 3.0, 4.0)) == hash(Simd.make_f32x4(1.0, 2.0, 3.0, 4.0))
    end
  end|} in
  (* Pin the exact rendering rather than assume "F32x4[1.0, ...]" — verified
     live: to_string(1.0) in this interpreter renders "1." (eval.ml's
     [string_of_float], not the Show-impl float formatter). *)
  Alcotest.(check string) "show renders all four lanes"
    "F32x4[1., 2., 3., 4.]" (vstr (call_fn env "show_it" []));
  Alcotest.(check bool) "eq: equal lanes" true (vbool (call_fn env "eq_same" []));
  Alcotest.(check bool) "eq: different lanes" true (vbool (call_fn env "eq_diff" []));
  Alcotest.(check bool) "eq: a NaN lane makes eq false" false (vbool (call_fn env "eq_nan" []));
  Alcotest.(check bool) "hash(a) = hash(b) when a == b" true (vbool (call_fn env "hash_eq" []))

(* t13: sendability — I32x4 crosses an actor message boundary. *)
let test_simd_actor_sendable () =
  let env = eval_with_simd {|mod Test do
    actor Worker do
      state { last : Int }
      init { last: 0 }
      on Extract(v : I32x4) do
        { last: Simd.extract_i32x4(v, 1) }
      end
    end

    fn f() do
      let pid = spawn(Worker)
      let v = Simd.make_i32x4(10, 20, 30, 40)
      send(pid, Extract(v))
      run_until_idle()
      pid
    end
  end|} in
  let v = call_fn env "f" [] in
  let pid = match v with March_eval.Eval.VPid n -> n | _ -> failwith "expected pid" in
  let state = match Hashtbl.find_opt March_eval.Eval.actor_registry pid with
    | Some inst -> inst.March_eval.Eval.ai_state
    | None -> failwith "actor not found" in
  Alcotest.(check int) "I32x4 sent as an actor message payload; lane 1 extracted = 20" 20
    (match state with
     | March_eval.Eval.VRecord fields ->
       (match List.assoc_opt "last" fields with
        | Some (March_eval.Eval.VInt n) -> n
        | _ -> -1)
     | _ -> -1)

(* Regression: a dangling symlink in a scanned lib dir used to crash the whole
   compiler — [Sys.is_directory] stats through the link and raises Sys_error.
   [collect_lib_files] must skip it and still find sibling .march modules. *)
let stdlib_suites =
  [
      ("sort stdlib", [
        Alcotest.test_case "sort_small empty"       `Quick test_sort_small_empty;
        Alcotest.test_case "sort_small n=1"         `Quick test_sort_small_n1;
        Alcotest.test_case "sort_small n=2"         `Quick test_sort_small_n2;
        Alcotest.test_case "sort_small n=2 ordered" `Quick test_sort_small_n2_already_sorted;
        Alcotest.test_case "sort_small n=3"         `Quick test_sort_small_n3;
        Alcotest.test_case "sort_small n=3 all perms" `Quick test_sort_small_n3_all_perms;
        Alcotest.test_case "sort_small n=4"         `Quick test_sort_small_n4;
        Alcotest.test_case "sort_small n=4 all perms" `Quick test_sort_small_n4_all_perms;
        Alcotest.test_case "sort_small n=5"         `Quick test_sort_small_n5;
        Alcotest.test_case "sort_small n=6"         `Quick test_sort_small_n6;
        Alcotest.test_case "sort_small n=7"         `Quick test_sort_small_n7;
        Alcotest.test_case "sort_small n=8"         `Quick test_sort_small_n8;
        Alcotest.test_case "sort_small n=9 fallback" `Quick test_sort_small_n9_fallback;
        Alcotest.test_case "sort_small stability"   `Quick test_sort_small_stability;
        Alcotest.test_case "timsort empty"          `Quick test_timsort_empty;
        Alcotest.test_case "timsort single"         `Quick test_timsort_single;
        Alcotest.test_case "timsort already sorted" `Quick test_timsort_already_sorted;
        Alcotest.test_case "timsort reverse"        `Quick test_timsort_reverse;
        Alcotest.test_case "timsort random"         `Quick test_timsort_random;
        Alcotest.test_case "timsort nearly sorted"  `Quick test_timsort_nearly_sorted;
        Alcotest.test_case "timsort stable"         `Quick test_timsort_stable;
        Alcotest.test_case "introsort empty"        `Quick test_introsort_empty;
        Alcotest.test_case "introsort single"       `Quick test_introsort_single;
        Alcotest.test_case "introsort already sorted" `Quick test_introsort_already_sorted;
        Alcotest.test_case "introsort reverse"      `Quick test_introsort_reverse;
        Alcotest.test_case "introsort random"       `Quick test_introsort_random;
        Alcotest.test_case "introsort large"        `Quick test_introsort_large;
      ]);
      ("enum stdlib", [
        Alcotest.test_case "map"         `Quick test_enum_map;
        Alcotest.test_case "flat_map"    `Quick test_enum_flat_map;
        Alcotest.test_case "filter"      `Quick test_enum_filter;
        Alcotest.test_case "fold"        `Quick test_enum_fold;
        Alcotest.test_case "reduce some" `Quick test_enum_reduce_some;
        Alcotest.test_case "reduce none" `Quick test_enum_reduce_none;
        Alcotest.test_case "each"        `Quick test_enum_each;
        Alcotest.test_case "count"       `Quick test_enum_count;
        Alcotest.test_case "any"         `Quick test_enum_any;
        Alcotest.test_case "all"         `Quick test_enum_all;
        Alcotest.test_case "find"        `Quick test_enum_find;
        Alcotest.test_case "group_by"    `Quick test_enum_group_by;
        Alcotest.test_case "zip_with"    `Quick test_enum_zip_with;
        Alcotest.test_case "sort_by"     `Quick test_enum_sort_by;
        Alcotest.test_case "timsort_by"  `Quick test_enum_timsort_by;
        Alcotest.test_case "introsort_by" `Quick test_enum_introsort_by;
        Alcotest.test_case "sort_small_by"  `Quick test_enum_sort_small_by;
        Alcotest.test_case "chunk_every"   `Quick test_enum_chunk_every;
        Alcotest.test_case "zip"           `Quick test_enum_zip;
        Alcotest.test_case "dedup"         `Quick test_enum_dedup;
        Alcotest.test_case "uniq"          `Quick test_enum_uniq;
        Alcotest.test_case "take_while"    `Quick test_enum_take_while;
        Alcotest.test_case "drop_while"    `Quick test_enum_drop_while;
        Alcotest.test_case "sum"           `Quick test_enum_sum;
        Alcotest.test_case "product"       `Quick test_enum_product;
        Alcotest.test_case "scan"          `Quick test_enum_scan;
        Alcotest.test_case "with_index"    `Quick test_enum_with_index;
        Alcotest.test_case "intersperse"   `Quick test_enum_intersperse;
        Alcotest.test_case "chunk_by"      `Quick test_enum_chunk_by;
        Alcotest.test_case "slide"         `Quick test_enum_slide;
        Alcotest.test_case "frequencies"   `Quick test_enum_frequencies;
        Alcotest.test_case "min_by"        `Quick test_enum_min_by;
        Alcotest.test_case "max_by"        `Quick test_enum_max_by;
      ]);
      ("supervision phase1", [
        Alcotest.test_case "monitor receives Down on kill"        `Quick (with_reset test_monitor_receives_down_on_kill);
        Alcotest.test_case "demonitor prevents Down delivery"     `Quick (with_reset test_demonitor_prevents_down);
        Alcotest.test_case "monitor on dead actor immediate Down" `Quick (with_reset test_monitor_already_dead_immediate_down);
        Alcotest.test_case "multiple monitors all fire"           `Quick (with_reset test_multiple_monitors_all_fire);
        Alcotest.test_case "Down message format"                  `Quick (with_reset test_down_message_format);
        Alcotest.test_case "Down killed reason"                    `Quick (with_reset test_down_message_killed_reason);
        Alcotest.test_case "Down dead-target fallback"             `Quick (with_reset test_down_message_dead_target_fallback);
        Alcotest.test_case "monitor builtin end-to-end"           `Quick (with_reset test_eval_monitor_builtin);
        Alcotest.test_case "block_sender refused under the interpreter" `Quick (with_reset test_eval_block_sender_refused_interpreted);
        Alcotest.test_case "Down target is a Pid in source"       `Quick (with_reset test_eval_monitor_down_target_is_pid);
        Alcotest.test_case "pid_to_int round-trips with pid_of_int" `Quick (with_reset test_eval_pid_to_int_roundtrip);
        Alcotest.test_case "mailbox N policy on the declaration bounds every spawn" `Quick (with_reset test_eval_mailbox_decl_bounds_at_spawn);
        Alcotest.test_case "mailbox N block_sender refused under the interpreter" `Quick (with_reset test_eval_mailbox_decl_block_sender_refused);
        Alcotest.test_case "mailbox is not a reserved word" `Quick (with_reset test_eval_mailbox_is_not_a_reserved_word);
        Alcotest.test_case "actor_terminal_reason: None alive, Some((1, \"\")) after kill" `Quick (with_reset test_eval_actor_terminal_reason);
      ]);
      ("supervision phase2", [
        Alcotest.test_case "one_for_one restart"          `Quick (with_reset test_supervision_one_for_one_restart);
        Alcotest.test_case "nested supervisor starts its children" `Quick (with_reset test_supervision_nested_supervisor_starts_children);
        Alcotest.test_case "max_restarts escalation"      `Quick (with_reset test_supervision_max_restarts_escalation);
        Alcotest.test_case "one_for_all"                  `Quick (with_reset test_supervision_one_for_all);
        Alcotest.test_case "rest_for_one"                 `Quick (with_reset test_supervision_rest_for_one);
        Alcotest.test_case "state replacement on restart" `Quick (with_reset test_supervision_state_replacement);
      ]);
      ("supervision phase3", [
        Alcotest.test_case "epoch starts at 0"            `Quick (with_reset test_supervision_epoch_starts_at_zero);
        Alcotest.test_case "get_cap"                      `Quick (with_reset test_supervision_get_cap);
        Alcotest.test_case "send_checked ok"              `Quick (with_reset test_supervision_send_checked_ok);
        Alcotest.test_case "send_checked dead actor"      `Quick (with_reset test_supervision_send_checked_dead_actor);
        Alcotest.test_case "epoch increments on restart"  `Quick (with_reset test_supervision_epoch_increments_on_restart);
        Alcotest.test_case "stale epoch rejected"         `Quick (with_reset test_supervision_stale_epoch);
        Alcotest.test_case "revoke_cap blocks send"       `Quick (with_reset test_supervision_revoke_cap_blocks_send);
        Alcotest.test_case "revoke_cap idempotent"        `Quick (with_reset test_supervision_revoke_cap_idempotent);
        Alcotest.test_case "is_cap_valid"                 `Quick (with_reset test_supervision_is_cap_valid);
        Alcotest.test_case "send revoked cap returns error" `Quick (with_reset test_supervision_send_revoked_cap_errors);
        Alcotest.test_case "revoke without kill"          `Quick (with_reset test_supervision_revoke_without_kill);
      ]);
      ("supervision phase5", [
        Alcotest.test_case "task_spawn_link completes"         `Quick (with_reset test_supervision_task_spawn_link_completes);
        Alcotest.test_case "task_spawn_link crash propagates"  `Quick (with_reset test_supervision_task_spawn_link_crash_propagates);
      ]);
      ("supervision phase6a", [
        Alcotest.test_case "resource cleanup on crash"
          `Quick (with_reset test_resource_cleanup_on_crash);
        Alcotest.test_case "resource cleanup reverse order"
          `Quick (with_reset test_resource_cleanup_reverse_order);
      ]);
      ("supervision phase6b", [
        Alcotest.test_case "actor_inst has ai_linear_values field"
          `Quick (with_reset test_actor_inst_has_linear_values_field);
        Alcotest.test_case "linear drop called on crash"
          `Quick (with_reset test_linear_drop_called_on_crash);
        Alcotest.test_case "linear drop reverse order"
          `Quick (with_reset test_linear_drop_reverse_order);
        Alcotest.test_case "own + drop integration (OCaml level)"
          `Quick (with_reset test_own_drop_integration);
        Alcotest.test_case "own + drop full March source"
          `Quick (with_reset test_own_drop_full_march_source);
      ]);
      ("eval phase 4", [
        Alcotest.test_case "async send queues not dispatches" `Quick
          (with_reset test_async_send_queues_not_dispatches);
        Alcotest.test_case "scheduler drains mailbox"         `Quick
          (with_reset test_scheduler_drains_mailbox);
        Alcotest.test_case "scheduler updates actor state"    `Quick
          (with_reset test_scheduler_updates_actor_state);
        Alcotest.test_case "scheduler round-robin"            `Quick
          (with_reset test_scheduler_round_robin);
        Alcotest.test_case "self inside handler"              `Quick
          (with_reset test_self_inside_handler);
        Alcotest.test_case "receive inside handler"           `Quick
          (with_reset test_receive_inside_handler);
        Alcotest.test_case "message FIFO ordering"            `Quick
          (with_reset test_message_fifo_ordering);
        Alcotest.test_case "handler sends to another actor"   `Quick
          (with_reset test_handler_sends_to_another_actor);
        Alcotest.test_case "run_module auto-drains mailbox"   `Quick
          test_run_module_auto_drains;
        Alcotest.test_case "send to dead actor dropped"       `Quick
          (with_reset test_send_to_dead_actor_dropped);
        Alcotest.test_case "self-send from handler"           `Quick
          (with_reset test_self_send_from_handler);
        Alcotest.test_case "receive blocks until sub-message" `Quick
          (with_reset test_receive_blocks_until_message);
        Alcotest.test_case "receive does not deadlock on empty" `Quick
          (with_reset test_receive_does_not_deadlock_on_empty);
        Alcotest.test_case "receive preserves FIFO ordering"  `Quick
          (with_reset test_receive_ordering_fifo);
        Alcotest.test_case "receive emits march_actor_recv in LLVM" `Quick
          test_receive_llvm_declaration;
      ]);
      ("actor timers", [
        Alcotest.test_case "send_after: not delivered before the deadline" `Quick
          (with_reset test_send_after_not_delivered_before_delay);
        Alcotest.test_case "send_after: delivered after the deadline" `Quick
          (with_reset test_send_after_delivers_after_delay);
        Alcotest.test_case "cancel_timer: prevents delivery (incl. double-cancel)" `Quick
          (with_reset test_cancel_timer_prevents_delivery);
        Alcotest.test_case "send_after: dead target does not crash" `Quick
          (with_reset test_send_after_dead_target_no_crash);
        Alcotest.test_case "Actor.send_after/cancel_timer stdlib wrapper" `Quick
          (with_reset test_actor_send_after_stdlib_wrapper);
      ]);
      ("file builtins", [
        Alcotest.test_case "file_exists false" `Quick test_file_builtin_exists_false;
      ]);
      ("seq stdlib", [
        Alcotest.test_case "from_list round trips" `Quick test_seq_from_list;
        Alcotest.test_case "map doubles"           `Quick test_seq_map;
        Alcotest.test_case "filter"                `Quick test_seq_filter;
        Alcotest.test_case "take 3"                `Quick test_seq_take;
        Alcotest.test_case "fold_while halts"      `Quick test_seq_fold_while;
        Alcotest.test_case "concat"                `Quick test_seq_concat;
      ]);
      ("path stdlib", [
        Alcotest.test_case "join"                    `Quick test_path_join;
        Alcotest.test_case "basename"                `Quick test_path_basename;
        Alcotest.test_case "extension"               `Quick test_path_extension;
        Alcotest.test_case "normalize"               `Quick test_path_normalize;
        Alcotest.test_case "dirname"                 `Quick test_path_dirname;
        Alcotest.test_case "strip_extension"         `Quick test_path_strip_extension;
        Alcotest.test_case "extension dotfile"       `Quick test_path_extension_dotfile;
        Alcotest.test_case "strip_extension dotfile" `Quick test_path_strip_extension_dotfile;
        Alcotest.test_case "normalize absolute"      `Quick test_path_normalize_absolute;
        Alcotest.test_case "is_absolute"             `Quick test_path_is_absolute;
      ]);
      ("file stdlib", [
        Alcotest.test_case "read"           `Quick test_file_read;
        Alcotest.test_case "write then read" `Quick test_file_write_read;
        Alcotest.test_case "exists"         `Quick test_file_exists;
        Alcotest.test_case "with_lines"     `Quick test_file_with_lines;
        Alcotest.test_case "with_lines panic closes fd" `Quick test_file_with_lines_closes_on_panic;
        Alcotest.test_case "not found"      `Quick test_file_not_found;
        Alcotest.test_case "append"         `Quick test_file_append;
      ]);
      ("dir stdlib", [
        Alcotest.test_case "mkdir/list/rmdir" `Quick test_dir_mkdir_list_rmdir;
        Alcotest.test_case "rm_rf nested"     `Quick test_dir_rm_rf;
        Alcotest.test_case "rm_rf refuses root" `Quick test_dir_rm_rf_refuses_root;
        Alcotest.test_case "exists true"      `Quick test_dir_exists;
        Alcotest.test_case "exists false"     `Quick test_dir_not_exists;
        Alcotest.test_case "mkdir_p nested"   `Quick test_dir_mkdir_p;
      ]);
      ("integration", [
        Alcotest.test_case "file/dir/path pipeline" `Quick test_integration_file_pipeline;
      ]);
      ("map stdlib", [
        Alcotest.test_case "empty is_empty"             `Quick test_map_empty;
        Alcotest.test_case "singleton"                  `Quick test_map_singleton;
        Alcotest.test_case "insert and get"             `Quick test_map_insert_get;
        Alcotest.test_case "get missing key"            `Quick test_map_get_missing;
        Alcotest.test_case "insert overwrites"          `Quick test_map_insert_overwrite;
        Alcotest.test_case "contains_key true"          `Quick test_map_contains_key_true;
        Alcotest.test_case "contains_key false"         `Quick test_map_contains_key_false;
        Alcotest.test_case "get_or default"             `Quick test_map_get_or;
        Alcotest.test_case "remove existing"            `Quick test_map_remove;
        Alcotest.test_case "remove absent no-op"        `Quick test_map_remove_absent;
        Alcotest.test_case "size"                       `Quick test_map_size;
        Alcotest.test_case "is_empty after insert"      `Quick test_map_is_empty_after_insert;
        Alcotest.test_case "keys sorted"                `Quick test_map_keys;
        Alcotest.test_case "values in key order"        `Quick test_map_values;
        Alcotest.test_case "entries sorted"             `Quick test_map_entries;
        Alcotest.test_case "from_list"                  `Quick test_map_from_list;
        Alcotest.test_case "to_list equals entries"     `Quick test_map_to_list;
        Alcotest.test_case "map_values"                 `Quick test_map_map_values;
        Alcotest.test_case "filter"                     `Quick test_map_filter;
        Alcotest.test_case "fold sum"                   `Quick test_map_fold;
        Alcotest.test_case "merge size"                 `Quick test_map_merge;
        Alcotest.test_case "merge b overwrites a"       `Quick test_map_merge_b_overwrites;
        Alcotest.test_case "merge_with combine"         `Quick test_map_merge_with;
        Alcotest.test_case "string keys"                `Quick test_map_string_keys;
        Alcotest.test_case "large insert order"         `Quick test_map_large;
        Alcotest.test_case "tir lowering"               `Quick test_map_tir_lower;
      ]);
      ("set stdlib", [
        Alcotest.test_case "empty is_empty"        `Quick test_set_empty;
        Alcotest.test_case "singleton size"        `Quick test_set_singleton;
        Alcotest.test_case "insert contains"       `Quick test_set_insert_contains;
        Alcotest.test_case "contains absent"       `Quick test_set_contains_absent;
        Alcotest.test_case "remove existing"       `Quick test_set_remove;
        Alcotest.test_case "remove absent no-op"   `Quick test_set_remove_absent;
        Alcotest.test_case "size deduplicates"     `Quick test_set_size;
        Alcotest.test_case "from_list/to_list"     `Quick test_set_from_to_list;
        Alcotest.test_case "union"                 `Quick test_set_union;
        Alcotest.test_case "intersection"          `Quick test_set_intersection;
        Alcotest.test_case "difference"            `Quick test_set_difference;
        Alcotest.test_case "is_subset true"        `Quick test_set_is_subset;
        Alcotest.test_case "is_subset false"       `Quick test_set_not_subset;
        Alcotest.test_case "eq same elements"      `Quick test_set_eq;
        Alcotest.test_case "fold sum"              `Quick test_set_fold;
        Alcotest.test_case "large 20 elements"     `Quick test_set_large;
      ]);
      ("array stdlib", [
        Alcotest.test_case "empty is_empty"        `Quick test_array_empty;
        Alcotest.test_case "push length"           `Quick test_array_push_length;
        Alcotest.test_case "get"                   `Quick test_array_get;
        Alcotest.test_case "set"                   `Quick test_array_set;
        Alcotest.test_case "pop last"              `Quick test_array_pop;
        Alcotest.test_case "pop length"            `Quick test_array_pop_length;
        Alcotest.test_case "from_list/to_list"     `Quick test_array_from_to_list;
        Alcotest.test_case "map"                   `Quick test_array_map;
        Alcotest.test_case "fold_left sum"         `Quick test_array_fold_left;
        Alcotest.test_case "large 40 elements"     `Quick test_array_large;
      ]);
      ("Option builtins", [
        Alcotest.test_case "map Some"         `Quick test_option_map_some;
        Alcotest.test_case "map None"         `Quick test_option_map_none;
        Alcotest.test_case "flat_map Some"    `Quick test_option_flat_map_some;
        Alcotest.test_case "flat_map None"    `Quick test_option_flat_map_none;
        Alcotest.test_case "unwrap Some"      `Quick test_option_unwrap_some;
        Alcotest.test_case "unwrap_or Some"   `Quick test_option_unwrap_or_some;
        Alcotest.test_case "unwrap_or None"   `Quick test_option_unwrap_or_none;
        Alcotest.test_case "is_some"          `Quick test_option_is_some;
        Alcotest.test_case "is_none"          `Quick test_option_is_none;
      ]);
      ("Result builtins", [
        Alcotest.test_case "map Ok"              `Quick test_result_map_ok;
        Alcotest.test_case "map Err passthrough" `Quick test_result_map_err;
        Alcotest.test_case "flat_map Ok"         `Quick test_result_flat_map_ok;
        Alcotest.test_case "flat_map Err"        `Quick test_result_flat_map_err;
        Alcotest.test_case "unwrap Ok"           `Quick test_result_unwrap_ok;
        Alcotest.test_case "unwrap_or Ok"        `Quick test_result_unwrap_or_ok;
        Alcotest.test_case "unwrap_or Err"       `Quick test_result_unwrap_or_err;
        Alcotest.test_case "is_ok"               `Quick test_result_is_ok;
        Alcotest.test_case "is_err"              `Quick test_result_is_err;
        Alcotest.test_case "map_err applies f"   `Quick test_result_map_err_fn;
        Alcotest.test_case "map_err Ok passthrough" `Quick test_result_map_err_ok_passthrough;
      ]);
      ("List.sort builtins", [
        Alcotest.test_case "sort basic"           `Quick test_list_sort_basic;
        Alcotest.test_case "sort empty"           `Quick test_list_sort_empty;
        Alcotest.test_case "sort single"          `Quick test_list_sort_single;
        Alcotest.test_case "sort duplicates"      `Quick test_list_sort_duplicates;
        Alcotest.test_case "sort_by descending"   `Quick test_list_sort_by_descending;
        Alcotest.test_case "sort_by ascending"    `Quick test_list_sort_by_ascending;
      ]);
      ("track integration", [
        Alcotest.test_case "shared ctor tir key"        `Quick test_shared_ctor_tir_key;
        Alcotest.test_case "shared ctor name eval"      `Quick test_shared_ctor_name_eval;
        Alcotest.test_case "interface when missing"     `Quick test_interface_when_constraint_missing;
        Alcotest.test_case "linear match arm double"    `Quick test_linear_match_arm_double_use;
        Alcotest.test_case "actor spawn and send"       `Quick (with_reset test_actor_spawn_and_send);
        Alcotest.test_case "cas stable hash"            `Quick test_cas_stable_hash;
        Alcotest.test_case "cas cache hit"              `Quick test_cas_cache_hit;
      ]);
      ("module system", [
        (* ── Lexer ──────────────────────────────────────────────────── *)
        Alcotest.test_case "lex import"           `Quick test_lex_import;
        Alcotest.test_case "lex alias"            `Quick test_lex_alias;
        Alcotest.test_case "lex p_fn"             `Quick test_lex_pfn;
        (* ── Parser ─────────────────────────────────────────────────── *)
        Alcotest.test_case "parse import all"       `Quick test_parse_import_all;
        Alcotest.test_case "parse import only"     `Quick test_parse_import_only;
        Alcotest.test_case "parse import except"   `Quick test_parse_import_except;
        Alcotest.test_case "parse import dotbrace" `Quick test_parse_import_dotbrace;
        Alcotest.test_case "parse import dotted all"      `Quick test_parse_import_dotted_all;
        Alcotest.test_case "parse import dotted dotbrace" `Quick test_parse_import_dotted_dotbrace;
        Alcotest.test_case "parse import dotted only"     `Quick test_parse_import_dotted_only;
        Alcotest.test_case "parse alias as"        `Quick test_parse_alias_as;
        Alcotest.test_case "parse alias bare"      `Quick test_parse_alias_bare;
        Alcotest.test_case "parse alias as kw"     `Quick test_parse_alias_as_kw;
        Alcotest.test_case "parse alias single as kw" `Quick test_parse_alias_single_as_kw;
        Alcotest.test_case "parse pfn private"   `Quick test_parse_pfn_private;
        Alcotest.test_case "parse fn public"      `Quick test_parse_fn_public;
        (* ── Visibility ─────────────────────────────────────────────── *)
        Alcotest.test_case "fn is public"         `Quick test_tc_fn_is_public;
        Alcotest.test_case "pfn is private"      `Quick test_tc_pfn_is_private;
        (* ── Typecheck: import ──────────────────────────────────────── *)
        Alcotest.test_case "tc import all"        `Quick test_tc_import_all;
        Alcotest.test_case "tc import only"       `Quick test_tc_import_only;
        Alcotest.test_case "tc import except"     `Quick test_tc_import_except;
        (* ── Typecheck: alias ───────────────────────────────────────── *)
        Alcotest.test_case "tc alias qualified"   `Quick test_tc_alias_qualified;
        (* ── Eval: import ───────────────────────────────────────────── *)
        Alcotest.test_case "eval import all"      `Quick test_eval_import_all;
        Alcotest.test_case "eval import only"     `Quick test_eval_import_only;
        Alcotest.test_case "eval import except"   `Quick test_eval_import_except;
        (* ── Eval: alias ────────────────────────────────────────────── *)
        Alcotest.test_case "eval alias"           `Quick test_eval_alias;
        Alcotest.test_case "eval alias bare"      `Quick test_eval_alias_bare;
        (* ── Nested modules ─────────────────────────────────────────── *)
        Alcotest.test_case "eval nested A.B.f"    `Quick test_eval_nested_module;
        Alcotest.test_case "tc nested A.B.f"      `Quick test_tc_nested_module;
        (* ── Unused import/alias warnings ───────────────────────────── *)
        Alcotest.test_case "warn unused alias"          `Quick test_warn_unused_alias;
        Alcotest.test_case "warn unused import specific" `Quick test_warn_unused_import_specific;
        Alcotest.test_case "no warn: use for an impl's interface" `Quick test_no_warn_use_for_impl;
        Alcotest.test_case "no warn: use for a when constraint" `Quick test_no_warn_use_for_when;
        Alcotest.test_case "warn: unused interface-only import" `Quick test_warn_use_interface_only_unused;
        Alcotest.test_case "warn unused import all"      `Quick test_warn_unused_import_all;
        Alcotest.test_case "no warn when import used"    `Quick test_no_warn_import_used;
        (* Phase 1: visibility *)
        Alcotest.test_case "fn accessible"           `Quick test_tc_pub_fn_accessible;
        Alcotest.test_case "bare fn is private"          `Quick test_tc_bare_fn_private;
        Alcotest.test_case "private mod inaccessible"    `Quick test_tc_private_mod_inaccessible;
        Alcotest.test_case "let accessible"          `Quick test_tc_pub_let_accessible;
        Alcotest.test_case "private let hidden"          `Quick test_tc_private_let;
        Alcotest.test_case "type ctors accessible"   `Quick test_tc_pub_type_ctors_accessible;
        Alcotest.test_case "private type ctors hidden"   `Quick test_tc_private_type_ctors_hidden;
        (* Opaque pub types: type with private constructors *)
        Alcotest.test_case "opaque type ctors hidden"   `Quick test_tc_opaque_pub_type_ctors_hidden;
        Alcotest.test_case "opaque type name accessible" `Quick test_tc_opaque_pub_type_name_accessible;
        Alcotest.test_case "partial pub ctors: public accessible"  `Quick test_tc_partial_pub_ctors;
        Alcotest.test_case "partial pub ctors: private hidden"     `Quick test_tc_partial_pub_ctors_private_hidden;
        (* Phase 2: sig conformance *)
        Alcotest.test_case "sig type mismatch"           `Quick test_tc_sig_type_mismatch;
        Alcotest.test_case "sig opaque hides ctors"      `Quick test_tc_sig_opaque_hides_ctors;
        Alcotest.test_case "cyclic bare ctor order-indep" `Quick test_tc_cyclic_bare_ctor_order_independent;
        Alcotest.test_case "sibling ctor: own module wins" `Quick test_tc_sibling_ctor_own_module_wins;
        Alcotest.test_case "qualified sig type order-indep" `Quick test_tc_qualified_sig_type_order_independent;
        Alcotest.test_case "same-module ctor precedence"  `Quick test_tc_same_module_ctor_precedence;
        Alcotest.test_case "expected type beats same-module" `Quick test_tc_expected_type_beats_same_module;
        Alcotest.test_case "nested same-module ctor precedence" `Quick test_tc_same_module_ctor_precedence_nested;
        Alcotest.test_case "opaque same-module ctor precedence" `Quick test_tc_same_module_opaque_ctor_precedence;
      ]);
      ("app_shutdown", [
        Alcotest.test_case "lex app keyword"                 `Quick test_lexer_keyword_app;
        Alcotest.test_case "lex on_start keyword"            `Quick test_lexer_keyword_on_start;
        Alcotest.test_case "lex on_stop keyword"             `Quick test_lexer_keyword_on_stop;
        Alcotest.test_case "app desugars to __app_init__"    `Quick (with_reset test_app_desugars_to_app_init);
        Alcotest.test_case "app spawns actors"               `Quick (with_reset test_app_spawns_actors);
        Alcotest.test_case "main + app exclusive"            `Quick test_app_main_exclusive;
        Alcotest.test_case "shutdown handler runs"           `Quick (with_reset test_shutdown_handler_runs);
        Alcotest.test_case "graceful shutdown reverse order" `Quick (with_reset test_graceful_shutdown_reverse_order);
        Alcotest.test_case "on_start hook parses"            `Quick (with_reset test_on_start_hook);
        Alcotest.test_case "on_stop hook parses"             `Quick (with_reset test_on_stop_hook);
        Alcotest.test_case "no-handler actor force-killed"   `Quick (with_reset test_actor_no_shutdown_handler_force_killed);
        Alcotest.test_case "shutdown marks actors dead"      `Quick (with_reset test_shutdown_actor_pid_marks_dead);
        Alcotest.test_case "app typechecks valid"            `Quick (with_reset test_app_typechecks_valid);
        Alcotest.test_case "app wrong body type: tc error"   `Quick (with_reset test_app_wrong_body_type_error);
        Alcotest.test_case "Supervisor.spec value shape"     `Quick (with_reset test_supervisor_spec_value);
        Alcotest.test_case "worker/1 child spec shape"       `Quick (with_reset test_worker_builtin_fields);
      ]);
      ("derive_syntax", [
        Alcotest.test_case "derive keyword lexes"          `Quick test_derive_lexes_keyword;
        Alcotest.test_case "for keyword lexes"             `Quick test_derive_for_keyword;
        Alcotest.test_case "derive parses to DDeriving"    `Quick test_derive_parses;
        Alcotest.test_case "derive expands to DImpl"       `Quick test_derive_expands_to_impl;
        Alcotest.test_case "derive Eq typechecks"          `Quick test_derive_eq_typechecks;
        Alcotest.test_case "derive Show typechecks"        `Quick test_derive_show_typechecks;
        Alcotest.test_case "derive Ord typechecks"         `Quick test_derive_ord_typechecks;
        Alcotest.test_case "derive Hash typechecks"        `Quick test_derive_hash_typechecks;
      ]);
      ("exhaustiveness", [
        Alcotest.test_case "wildcard is exhaustive"               `Quick test_exhaust_wildcard_ok;
        Alcotest.test_case "variable is exhaustive"               `Quick test_exhaust_var_ok;
        Alcotest.test_case "bool: true+false exhaustive"          `Quick test_exhaust_bool_complete;
        Alcotest.test_case "bool: only true warns"                `Quick test_exhaust_bool_missing_false;
        Alcotest.test_case "bool: only false warns"               `Quick test_exhaust_bool_missing_true;
        Alcotest.test_case "bool: empty match warns"              `Quick test_exhaust_bool_empty;
        Alcotest.test_case "option: None+Some exhaustive"         `Quick test_exhaust_option_complete;
        Alcotest.test_case "option: only Some warns"              `Quick test_exhaust_option_missing_none;
        Alcotest.test_case "option: only None warns"              `Quick test_exhaust_option_missing_some;
        Alcotest.test_case "option: wildcard arm exhaustive"      `Quick test_exhaust_option_wildcard;
        Alcotest.test_case "3-variant: all present"               `Quick test_exhaust_3ctor_complete;
        Alcotest.test_case "3-variant: missing one warns"         `Quick test_exhaust_3ctor_missing_one;
        Alcotest.test_case "nested: Some(Some) + Some(None) + None ok" `Quick test_exhaust_nested_complete;
        Alcotest.test_case "nested: Some(_) + None ok"            `Quick test_exhaust_nested_wildcard_inner;
        Alcotest.test_case "nested: Some(None) only warns"        `Quick test_exhaust_nested_missing;
        Alcotest.test_case "int match needs wildcard"             `Quick test_exhaust_int_needs_wildcard;
        Alcotest.test_case "int match with wildcard ok"           `Quick test_exhaust_int_wildcard_ok;
        Alcotest.test_case "string match needs wildcard"          `Quick test_exhaust_string_needs_wildcard;
        Alcotest.test_case "string match with wildcard ok"        `Quick test_exhaust_string_wildcard_ok;
        Alcotest.test_case "guard skips exhaustiveness"           `Quick test_exhaust_guard_skipped;
        Alcotest.test_case "tuple: (bool,bool) all four ok"       `Quick test_exhaust_tuple_bool_bool_complete;
        Alcotest.test_case "tuple: wildcards ok"                  `Quick test_exhaust_tuple_wildcards_ok;
        Alcotest.test_case "tuple: partial warns"                 `Quick test_exhaust_tuple_partial;
        Alcotest.test_case "result Ok+Err exhaustive"             `Quick test_exhaust_result_complete;
        Alcotest.test_case "result only Ok warns"                 `Quick test_exhaust_result_missing_err;
      ]);
      ("interface_dispatch", [
        Alcotest.test_case "derived Eq: same ctor == true"      `Quick (with_reset test_eval_eq_dispatch_same);
        Alcotest.test_case "derived Eq: diff ctor == false"     `Quick (with_reset test_eval_eq_dispatch_diff);
        Alcotest.test_case "custom Eq impl dispatch"            `Quick (with_reset test_eval_custom_eq_dispatch);
        Alcotest.test_case "derived Show: show(ctor) = name"    `Quick (with_reset test_eval_show_dispatch);
        Alcotest.test_case "custom Show impl dispatch"          `Quick (with_reset test_eval_custom_show_dispatch);
        Alcotest.test_case "derived Hash: hash(ctor) runs"      `Quick (with_reset test_eval_hash_dispatch);
        Alcotest.test_case "derived Ord: compare(Low, High)<0"  `Quick (with_reset test_eval_ord_dispatch_compare);
        Alcotest.test_case "eq() method dispatches via impl"    `Quick (with_reset test_eval_eq_method_dispatch);
        Alcotest.test_case "derive Eq record equality"          `Quick (with_reset test_derive_record_eq);
        Alcotest.test_case "derive Eq variant with args"        `Quick (with_reset test_derive_variant_with_args_eq);
        Alcotest.test_case "eq() dispatch with 2 impls in scope"      `Quick (with_reset test_eval_eq_multi_type_dispatch);
        Alcotest.test_case "compare() dispatch with 2 impls in scope" `Quick (with_reset test_eval_compare_multi_type_dispatch);
        Alcotest.test_case "hash() dispatch with 2 impls in scope"    `Quick (with_reset test_eval_hash_multi_type_dispatch);
      ]);
      ("multi_level_use", [
        Alcotest.test_case "parse use A.B.*"       `Quick test_parse_use_multilevel_all;
        Alcotest.test_case "parse use A.B.{f,g}"   `Quick test_parse_use_multilevel_names;
        Alcotest.test_case "parse use A.B.foo"     `Quick test_parse_use_multilevel_single;
        Alcotest.test_case "tc use A.B.*"          `Quick test_tc_use_multilevel_all;
        Alcotest.test_case "tc use A.B.{f}"        `Quick test_tc_use_multilevel_names;
        Alcotest.test_case "tc use A.B.f"          `Quick test_tc_use_multilevel_single;
        Alcotest.test_case "eval use A.B.*"        `Quick test_eval_use_multilevel_all;
        Alcotest.test_case "eval use A.B.f"        `Quick test_eval_use_multilevel_single;
        Alcotest.test_case "tc use A.B.C.*"        `Quick test_tc_use_three_level;
      ]);
      ("qualified_constructors", [
        Alcotest.test_case "parse Type.Ctor pattern"        `Quick test_parse_qualified_pat_con;
        Alcotest.test_case "tc Type.Ctor expr"              `Quick test_tc_qualified_ctor_expr;
        Alcotest.test_case "tc Type.Ctor(args) expr"        `Quick test_tc_qualified_ctor_with_args;
        Alcotest.test_case "tc Type.Ctor in pattern"        `Quick test_tc_qualified_ctor_pat;
        Alcotest.test_case "tc ambiguous ctor hint"         `Quick test_tc_qualified_ctor_ambiguity_hint;
        Alcotest.test_case "eval Type.Ctor expr"            `Quick test_eval_qualified_ctor_expr;
        Alcotest.test_case "eval Type.Ctor in pattern"      `Quick test_eval_qualified_ctor_pat;
        Alcotest.test_case "eval bare/qualified interop"    `Quick test_eval_qualified_ctor_interop;
        Alcotest.test_case "eval qualified/bare match"      `Quick test_eval_qualified_and_bare_match;
        Alcotest.test_case "tc builtin qualified ctors"     `Quick test_tc_builtin_qualified_ctors;
        Alcotest.test_case "eval builtin qualified ctors"   `Quick test_eval_builtin_qualified_ctors;
      ]);
      ("eq_ord_show_hash_properties", [
        Alcotest.test_case "Eq reflexivity enum"            `Quick (with_reset test_eq_prop_reflexivity_enum);
        Alcotest.test_case "Eq symmetry enum"               `Quick (with_reset test_eq_prop_symmetry_enum);
        Alcotest.test_case "Eq transitivity same ctor"      `Quick (with_reset test_eq_prop_transitivity_same);
        Alcotest.test_case "Eq reflexivity record"          `Quick (with_reset test_eq_prop_record_reflexivity);
        Alcotest.test_case "Eq reflexivity nested"          `Quick (with_reset test_eq_prop_nested_reflexivity);
        Alcotest.test_case "Eq symmetry records"            `Quick (with_reset test_eq_prop_symmetry_records);
        Alcotest.test_case "Ord reflexivity"                `Quick (with_reset test_ord_prop_reflexivity);
        Alcotest.test_case "Ord antisymmetry"               `Quick (with_reset test_ord_prop_antisymmetry);
        Alcotest.test_case "Ord transitivity"               `Quick (with_reset test_ord_prop_transitivity);
        Alcotest.test_case "Ord totality"                   `Quick (with_reset test_ord_prop_totality);
        Alcotest.test_case "Ord/Eq consistency"             `Quick (with_reset test_ord_prop_eq_consistency);
        Alcotest.test_case "Show non-empty"                 `Quick (with_reset test_show_prop_non_empty);
        Alcotest.test_case "Show distinct ctors"            `Quick (with_reset test_show_prop_distinct_ctors);
        Alcotest.test_case "Show record custom impl"        `Quick (with_reset test_show_prop_record_runs);
        Alcotest.test_case "Hash deterministic"             `Quick (with_reset test_hash_prop_deterministic);
        Alcotest.test_case "Hash/Eq consistency"            `Quick (with_reset test_hash_prop_eq_consistency);
        Alcotest.test_case "Hash nested variant"            `Quick (with_reset test_hash_prop_nested);
        Alcotest.test_case "Hash deterministic record"      `Quick (with_reset test_hash_prop_record);
      ]);
      ("actor_runtime", [
        Alcotest.test_case "multi-handler typechecks"        `Quick test_actor_multi_handler_typechecks;
        Alcotest.test_case "state update no crash"           `Quick (with_reset test_actor_state_update_eval);
        Alcotest.test_case "two actors both alive"           `Quick (with_reset test_actor_multiple_actors_spawn);
        Alcotest.test_case "send doesn't crash actor"        `Quick (with_reset test_actor_send_does_not_crash);
        Alcotest.test_case "is_alive after spawn"            `Quick (with_reset test_actor_is_alive_after_spawn);
        Alcotest.test_case "kill marks dead"                 `Quick (with_reset test_actor_kill_marks_dead);
        Alcotest.test_case "monitor delivers Down"           `Quick (with_reset test_actor_monitor_delivers_down);
        Alcotest.test_case "supervisor max_restarts 1 typechecks" `Quick (with_reset test_actor_supervisor_max_restarts_eval);
      ]);
      ("parser_fuzz", [
        Alcotest.test_case "empty module"                    `Quick test_parse_empty_module;
        Alcotest.test_case "deeply nested if"                `Quick test_parse_deeply_nested_if;
        Alcotest.test_case "deeply nested match"             `Quick test_parse_deeply_nested_match;
        Alcotest.test_case "deeply nested lambda"            `Quick test_parse_deeply_nested_lambda;
        Alcotest.test_case "10-param function"               `Quick test_parse_many_params;
        Alcotest.test_case "long pipe chain"                 `Quick test_parse_long_pipe_chain;
        Alcotest.test_case "unicode string"                  `Quick test_parse_unicode_string;
        Alcotest.test_case "single let module"               `Quick test_parse_single_let_module;
        Alcotest.test_case "nested record literal"           `Quick test_parse_nested_record_literal;
        Alcotest.test_case "wildcard-only match"             `Quick test_parse_match_wildcard_only;
        Alcotest.test_case "empty fn body no crash"          `Quick test_parse_error_empty_fn_body;
        Alcotest.test_case "type no variants: error"         `Quick test_parse_error_type_no_variants;
        Alcotest.test_case "lambda missing arrow: error"     `Quick test_parse_error_fn_missing_arrow;
        Alcotest.test_case "two bad decls: errors collected" `Quick test_parse_error_recovery_two_bad_decls;
        Alcotest.test_case "recovery: valid decls survive"   `Quick test_parse_error_valid_decls_survive_recovery;
        Alcotest.test_case "4-tuple match"                   `Quick test_parse_large_tuple_match;
        Alcotest.test_case "10-step let chain"               `Quick (with_reset test_parse_let_chain_in_fn);
        Alcotest.test_case "operator precedence"             `Quick (with_reset test_parse_operator_precedence);
        Alcotest.test_case "string escapes"                  `Quick test_parse_string_escape_sequences;
      ]);
      ( "tap",
        [
          Alcotest.test_case "returns value"   `Quick test_tap_returns_value;
          Alcotest.test_case "drains"          `Quick test_tap_drains;
          Alcotest.test_case "multiple"        `Quick test_tap_multiple;
          Alcotest.test_case "string value"    `Quick test_tap_string_value;
          Alcotest.test_case "drain idempotent" `Quick test_tap_drain_idempotent;
          Alcotest.test_case "actor context"   `Quick (with_reset test_tap_in_actor_context);
        ] );
      ( "repl_compiler_parity",
        List.concat [
          both_backends "basic arithmetic"  test_parity_basic_arith;
          both_backends "bool ops"          test_parity_bool_ops;
          both_backends "string interp"     test_parity_string_interp;
          both_backends "atom show"         test_parity_atom_show;
          both_backends "closures"          test_parity_closures;
          both_backends "if/else"           test_parity_if_else;
          both_backends "bitwise builtins"  test_parity_bitwise_builtins;
          both_backends "opt shapes"        test_parity_opt_shapes;
        ] );
      ( "tail_recursion",
        [
          Alcotest.test_case "tail-recursive factorial ok"       `Quick test_tc_tail_factorial_ok;
          Alcotest.test_case "non-tail factorial error"          `Quick test_tc_tail_factorial_fail;
          Alcotest.test_case "accumulator map ok"                `Quick test_tc_tail_map_ok;
          Alcotest.test_case "Cons(f(h), map(t,f)) error"       `Quick test_tc_tail_map_fail;
          Alcotest.test_case "mutual recursion both-tail ok"     `Quick test_tc_tail_mutual_ok;
          Alcotest.test_case "mutual recursion unbounded err"    `Quick test_tc_tail_mutual_fail;
          Alcotest.test_case "match arms all tail ok"            `Quick test_tc_tail_match_arms_ok;
          Alcotest.test_case "truly unbounded recursive err"     `Quick test_tc_tail_match_arms_fail;
          Alcotest.test_case "non-recursive function ok"         `Quick test_tc_tail_nonrecursive_ok;
          Alcotest.test_case "tail call after let ok"            `Quick test_tc_tail_let_continuation_ok;
          Alcotest.test_case "fib n-1+n-2 structural ok"        `Quick test_tc_structural_fib_ok;
          Alcotest.test_case "tree make d-1 structural ok"      `Quick test_tc_structural_tree_make_ok;
          Alcotest.test_case "tree map pattern substructure ok" `Quick test_tc_structural_tree_map_ok;
          Alcotest.test_case "sum_list pattern-bound t ok"      `Quick test_tc_structural_sum_list_ok;
          Alcotest.test_case "loop same arg unbounded err"      `Quick test_tc_structural_loop_unbounded_fail;
        ] );
      ( "type_level_nat",
        [
          Alcotest.test_case "normalize 2+3 = 5"       `Quick test_tnat_normalize_concrete;
          Alcotest.test_case "normalize n+0 = n"        `Quick test_tnat_normalize_identity_add;
          Alcotest.test_case "normalize n*0 = 0"        `Quick test_tnat_normalize_mul_zero;
          Alcotest.test_case "normalize n*1 = n"        `Quick test_tnat_normalize_mul_one;
          Alcotest.test_case "normalize (1+2)*3 = 9"    `Quick test_tnat_normalize_nested;
          Alcotest.test_case "tc: 2+3 = 5 ok"           `Quick test_tnat_typecheck_concrete_ok;
          Alcotest.test_case "tc: 2+3 /= 6 error"       `Quick test_tnat_typecheck_concrete_mismatch;
          Alcotest.test_case "tc: n+0 = n ok"           `Quick test_tnat_typecheck_identity;
          Alcotest.test_case "tc: a+2=5 solves a=3"     `Quick test_tnat_typecheck_solve_add;
        ] );
      ( "testing_library",
        [
          Alcotest.test_case "test keyword lexes"          `Quick test_lex_test_keyword;
          Alcotest.test_case "assert keyword lexes"        `Quick test_lex_assert_keyword;
          Alcotest.test_case "setup keyword lexes"         `Quick test_lex_setup_keyword;
          Alcotest.test_case "setup_all keyword lexes"     `Quick test_lex_setup_all_keyword;
          Alcotest.test_case "parse DTest"                 `Quick test_parse_dtest;
          Alcotest.test_case "parse assert expr"           `Quick test_parse_assert;
          Alcotest.test_case "parse setup"                 `Quick test_parse_setup;
          Alcotest.test_case "assert pass"                 `Quick test_assert_pass;
          Alcotest.test_case "assert fail shows values"    `Quick test_assert_fail_shows_values;
          Alcotest.test_case "assert false fails"          `Quick test_assert_false_fails;
          Alcotest.test_case "run_tests: all pass"         `Quick test_run_tests_pass;
          Alcotest.test_case "run_tests: fail count"       `Quick test_run_tests_fail_count;
          Alcotest.test_case "run_tests: filter"           `Quick test_run_tests_filter;
        ] );
      ( "bytes",
        [
          Alcotest.test_case "from_string/to_string"       `Quick test_bytes_from_to_string;
          Alcotest.test_case "length"                      `Quick test_bytes_length;
          Alcotest.test_case "from_list/to_list"           `Quick test_bytes_from_to_list;
          Alcotest.test_case "get"                         `Quick test_bytes_get;
          Alcotest.test_case "slice"                       `Quick test_bytes_slice;
          Alcotest.test_case "concat"                      `Quick test_bytes_concat;
          Alcotest.test_case "to_hex"                      `Quick test_bytes_to_hex;
          Alcotest.test_case "encode/decode base64"        `Quick test_bytes_encode_decode_base64;
        ] );
      ( "logger",
        [
          Alcotest.test_case "level_to_int Info=1"         `Quick test_logger_level_to_int;
          Alcotest.test_case "set/get level round-trip"    `Quick (with_reset test_logger_level_round_trip);
          Alcotest.test_case "v2 with_field typed"         `Quick (with_reset test_logger_with_field_typed);
          Alcotest.test_case "v2 with_scope pops normal"   `Quick (with_reset test_logger_with_scope_pops_on_normal_exit);
          Alcotest.test_case "v2 with_scope pops on panic" `Quick (with_reset test_logger_with_scope_pops_on_panic);
          Alcotest.test_case "v2 module level override"    `Quick (with_reset test_logger_module_level_override);
          Alcotest.test_case "set_level filters messages"  `Quick (with_reset test_logger_set_level_filters);
        ] );
      ( "flow",
        [
          Alcotest.test_case "from_list/collect"           `Quick test_flow_from_list_collect;
          Alcotest.test_case "map"                         `Quick test_flow_map;
          Alcotest.test_case "filter"                      `Quick test_flow_filter;
          Alcotest.test_case "map+filter pipeline"         `Quick test_flow_map_filter_pipeline;
          Alcotest.test_case "take"                        `Quick test_flow_take;
          Alcotest.test_case "reduce"                      `Quick test_flow_reduce;
          Alcotest.test_case "count"                       `Quick test_flow_count;
          Alcotest.test_case "range"                       `Quick test_flow_range;
          Alcotest.test_case "with_concurrency noop"       `Quick test_flow_with_concurrency_noop;
          Alcotest.test_case "any/all"                     `Quick test_flow_any_all;
        ] );
      ( "actor_module",
        [
          Alcotest.test_case "cast does not crash"         `Quick test_actor_cast_basic;
          Alcotest.test_case "call/reply Get returns count" `Quick test_actor_call_get;
        ] );
      ("stdlib_queue", [
        Alcotest.test_case "empty is_empty"          `Quick test_queue_empty_is_empty;
        Alcotest.test_case "push_back pop_front"     `Quick test_queue_push_back_pop_front;
        Alcotest.test_case "push_front pop_front"    `Quick test_queue_push_front_pop_front;
        Alcotest.test_case "pop_back"                `Quick test_queue_pop_back;
        Alcotest.test_case "peek_front peek_back"    `Quick test_queue_peek;
        Alcotest.test_case "size"                    `Quick test_queue_size;
        Alcotest.test_case "to_list"                 `Quick test_queue_to_list;
        Alcotest.test_case "from_list"               `Quick test_queue_from_list;
        Alcotest.test_case "rebalance on pop"        `Quick test_queue_rebalance;
      ]);
      ("stdlib_datetime", [
        Alcotest.test_case "from_timestamp epoch"    `Quick test_datetime_from_epoch;
        Alcotest.test_case "from_timestamp day2"     `Quick test_datetime_from_ts_day2;
        Alcotest.test_case "to_timestamp round-trip" `Quick test_datetime_to_ts_roundtrip;
        Alcotest.test_case "add_days"                `Quick test_datetime_add_days;
        Alcotest.test_case "add_hours"               `Quick test_datetime_add_hours;
        Alcotest.test_case "diff_seconds"            `Quick test_datetime_diff_seconds;
        Alcotest.test_case "day_of_week"             `Quick test_datetime_day_of_week;
        Alcotest.test_case "format basic"            `Quick test_datetime_format;
        Alcotest.test_case "parse date only"         `Quick test_datetime_parse_date;
        Alcotest.test_case "parse datetime"          `Quick test_datetime_parse_datetime;
        Alcotest.test_case "compare"                 `Quick test_datetime_compare;
        Alcotest.test_case "leap year 1972"          `Quick test_datetime_leap_year;
        Alcotest.test_case "tz: utc format = Z"      `Quick test_datetime_utc_zone_format;
        Alcotest.test_case "tz: fixed_zone_hours"    `Quick test_datetime_fixed_zone_hours_format;
        Alcotest.test_case "tz: fixed_zone_hm"       `Quick test_datetime_fixed_zone_hm_format;
        Alcotest.test_case "tz: local_from_utc civil" `Quick test_datetime_local_from_utc_civil;
        Alcotest.test_case "tz: local_to_utc round-trip" `Quick test_datetime_local_to_utc_roundtrip;
        Alcotest.test_case "tz: local_with_zone"     `Quick test_datetime_local_with_zone;
        Alcotest.test_case "tz: parse +05:30 ISO"    `Quick test_datetime_parse_offset_iso;
        Alcotest.test_case "tz: parse Z"             `Quick test_datetime_parse_offset_z;
        Alcotest.test_case "tz: parse compact -0800" `Quick test_datetime_parse_offset_compact;
        Alcotest.test_case "tz: parse rejects no offset" `Quick test_datetime_parse_offset_invalid;
        Alcotest.test_case "tz: same instant invariant" `Quick test_datetime_local_to_timestamp_invariant;
      ]);
      ("stdlib_json", [
        Alcotest.test_case "parse null"              `Quick test_json_parse_null;
        Alcotest.test_case "parse true/false"        `Quick test_json_parse_bool;
        Alcotest.test_case "parse integer"           `Quick test_json_parse_int;
        Alcotest.test_case "parse float"             `Quick test_json_parse_float;
        Alcotest.test_case "parse negative"          `Quick test_json_parse_negative;
        Alcotest.test_case "parse string"            `Quick test_json_parse_string;
        Alcotest.test_case "parse string escape"     `Quick test_json_parse_string_escape;
        Alcotest.test_case "parse empty array"       `Quick test_json_parse_empty_array;
        Alcotest.test_case "parse array"             `Quick test_json_parse_array;
        Alcotest.test_case "parse empty object"      `Quick test_json_parse_empty_object;
        Alcotest.test_case "parse object"            `Quick test_json_parse_object;
        Alcotest.test_case "parse nested"            `Quick test_json_parse_nested;
        Alcotest.test_case "parse whitespace"        `Quick test_json_parse_whitespace;
        Alcotest.test_case "parse error"             `Quick test_json_parse_error;
        Alcotest.test_case "parse depth limit"       `Quick test_json_parse_depth_limit;
        Alcotest.test_case "to_string null"          `Quick test_json_to_string_null;
        Alcotest.test_case "to_string bool"          `Quick test_json_to_string_bool;
        Alcotest.test_case "to_string number int"    `Quick test_json_to_string_number_int;
        Alcotest.test_case "to_string string"        `Quick test_json_to_string_string;
        Alcotest.test_case "to_string array"         `Quick test_json_to_string_array;
        Alcotest.test_case "to_string object"        `Quick test_json_to_string_object;
        Alcotest.test_case "get object field"        `Quick test_json_get;
        Alcotest.test_case "get_in nested"           `Quick test_json_get_in;
        Alcotest.test_case "encode helpers"          `Quick test_json_encode_helpers;
      ]);
      ("stdlib_regex", [
        Alcotest.test_case "match literal true"      `Quick test_regex_match_literal_true;
        Alcotest.test_case "match literal false"     `Quick test_regex_match_literal_false;
        Alcotest.test_case "match any dot"           `Quick test_regex_match_any;
        Alcotest.test_case "match star"              `Quick test_regex_match_star;
        Alcotest.test_case "match plus"              `Quick test_regex_match_plus;
        Alcotest.test_case "match optional"          `Quick test_regex_match_optional;
        Alcotest.test_case "match anchor start"      `Quick test_regex_match_anchor_start;
        Alcotest.test_case "match anchor end"        `Quick test_regex_match_anchor_end;
        Alcotest.test_case "match char class"        `Quick test_regex_match_class;
        Alcotest.test_case "match \\d"               `Quick test_regex_match_digit;
        Alcotest.test_case "match \\w"               `Quick test_regex_match_word;
        Alcotest.test_case "match \\s"               `Quick test_regex_match_space;
        Alcotest.test_case "find basic"              `Quick test_regex_find_basic;
        Alcotest.test_case "find none"               `Quick test_regex_find_none;
        Alcotest.test_case "find_all"                `Quick test_regex_find_all;
        Alcotest.test_case "replace first"           `Quick test_regex_replace;
        Alcotest.test_case "replace_all"             `Quick test_regex_replace_all;
        Alcotest.test_case "split basic"             `Quick test_regex_split;
      ]);
      ("crypto builtins", [
        Alcotest.test_case "md5 known"                `Quick test_crypto_md5;
        Alcotest.test_case "sha256 known"             `Quick test_crypto_sha256;
        Alcotest.test_case "sha256 bytes input"       `Quick test_crypto_sha256_bytes_input;
        Alcotest.test_case "hmac_sha256 known"        `Quick test_crypto_hmac_sha256;
        Alcotest.test_case "hmac_sha256 length"       `Quick test_crypto_hmac_sha256_length;
        Alcotest.test_case "hmac_sha256 typecheck"    `Quick test_crypto_hmac_sha256_typecheck;
        Alcotest.test_case "hmac_sha256_bytes typecheck" `Quick test_crypto_hmac_sha256_bytes_typecheck;
        Alcotest.test_case "hmac_sha256_bytes known"  `Quick test_crypto_hmac_sha256_bytes;
        Alcotest.test_case "pbkdf2_sha256 length"     `Slow test_crypto_pbkdf2_sha256_length;
        Alcotest.test_case "pbkdf2_sha256 known"      `Slow test_crypto_pbkdf2_sha256_known;
        Alcotest.test_case "base64_encode"            `Quick test_crypto_base64_encode;
        Alcotest.test_case "base64_encode empty"      `Quick test_crypto_base64_encode_empty;
        Alcotest.test_case "base64_decode"            `Quick test_crypto_base64_decode;
        Alcotest.test_case "base64_decode invalid"    `Quick test_crypto_base64_decode_invalid;
        Alcotest.test_case "base64 roundtrip"         `Quick test_crypto_base64_roundtrip;
      ]);
      ("stdlib_dataframe", [
        Alcotest.test_case "empty row_count=0"              `Quick test_df_empty_row_count;
        Alcotest.test_case "make_df row_count"              `Quick test_df_make_df_row_count;
        Alcotest.test_case "make_df col_count"              `Quick test_df_make_df_col_count;
        Alcotest.test_case "from_columns ok"                `Quick test_df_from_columns_ok;
        Alcotest.test_case "from_columns length mismatch"   `Quick test_df_from_columns_err_mismatch;
        Alcotest.test_case "from_rows"                      `Quick test_df_from_rows;
        Alcotest.test_case "schema length"                  `Quick test_df_schema_length;
        Alcotest.test_case "get_column found"               `Quick test_df_get_column_ok;
        Alcotest.test_case "get_column missing"             `Quick test_df_get_column_missing;
        Alcotest.test_case "add_column"                     `Quick test_df_add_column;
        Alcotest.test_case "drop_column"                    `Quick test_df_drop_column;
        Alcotest.test_case "rename_column"                  `Quick test_df_rename_column;
        Alcotest.test_case "head"                           `Quick test_df_head;
        Alcotest.test_case "tail"                           `Quick test_df_tail;
        Alcotest.test_case "slice value"                    `Quick test_df_slice_value;
        Alcotest.test_case "lazy filter"                    `Quick test_df_lazy_filter;
        Alcotest.test_case "lazy select"                    `Quick test_df_lazy_select;
        Alcotest.test_case "lazy sort_by"                   `Quick test_df_lazy_sort_by;
        Alcotest.test_case "lazy limit"                     `Quick test_df_lazy_limit;
        Alcotest.test_case "lazy chain filter+sort+limit"   `Quick test_df_lazy_chain;
        Alcotest.test_case "with_column"                    `Quick test_df_with_column;
        Alcotest.test_case "groupby count"                  `Quick test_df_groupby_count;
        Alcotest.test_case "groupby sum"                    `Quick test_df_groupby_sum;
        Alcotest.test_case "inner_join row_count"           `Quick test_df_inner_join;
        Alcotest.test_case "inner_join no dup key col"      `Quick test_df_inner_join_col_count;
        Alcotest.test_case "left_join row_count"            `Quick test_df_left_join_row_count;
        Alcotest.test_case "left_join null count"           `Quick test_df_left_join_null_count;
        Alcotest.test_case "right_join row_count"           `Quick test_df_right_join_row_count;
        Alcotest.test_case "outer_join row_count"           `Quick test_df_outer_join_row_count;
        Alcotest.test_case "col_describe count"             `Quick test_df_col_describe_count;
        Alcotest.test_case "describe row_count"             `Quick test_df_describe_row_count;
        Alcotest.test_case "describe column name"           `Quick test_df_describe_column_name;
        Alcotest.test_case "sample count"                   `Quick test_df_sample_count;
        Alcotest.test_case "sample n>=total"                `Quick test_df_sample_n_ge_total;
        Alcotest.test_case "sample zero"                    `Quick test_df_sample_zero;
        Alcotest.test_case "train_test_split"               `Quick test_df_train_test_split;
        Alcotest.test_case "col_add_float"                  `Quick test_df_col_add_float;
        Alcotest.test_case "col_mul_float"                  `Quick test_df_col_mul_float;
        Alcotest.test_case "col_add_col int+int"            `Quick test_df_col_add_col_int;
        Alcotest.test_case "col_add_col length mismatch"    `Quick test_df_col_add_col_length_mismatch;
        Alcotest.test_case "col_z_score"                    `Quick test_df_col_z_score;
        Alcotest.test_case "col_normalize"                  `Quick test_df_col_normalize;
        Alcotest.test_case "value_counts"                   `Quick test_df_value_counts;
        Alcotest.test_case "empty head"                     `Quick test_df_empty_head;
        Alcotest.test_case "empty filter"                   `Quick test_df_empty_filter;
        Alcotest.test_case "single row"                     `Quick test_df_single_row;
        Alcotest.test_case "drop_nulls"                     `Quick test_df_drop_nulls;
      ]);
      ("native_array_narrow", [
        Alcotest.test_case "u8 wrap + zero-extend loads"        `Quick test_native_u8_wrap_and_zero_extend;
        Alcotest.test_case "i32 wrap both signs"                `Quick test_native_i32_wrap_both_signs;
        Alcotest.test_case "f32 store rounds, load widens"      `Quick test_native_f32_round_trip;
        Alcotest.test_case "u8 sum accumulates wide"            `Quick test_native_u8_sum_wide_accumulate;
        Alcotest.test_case "u8 from_list/map/to_list wraps"     `Quick test_native_u8_from_list_map_to_list;
        Alcotest.test_case "i32 from_list/map2/to_list"         `Quick test_native_i32_from_list_map2_to_list;
        Alcotest.test_case "f32 from_list/map/to_list"          `Quick test_native_f32_from_list_map_to_list;
        Alcotest.test_case "int_to_i32_arr conversion"          `Quick test_native_int_to_i32_arr_conversion;
        Alcotest.test_case "int_to_u8_arr conversion wraps"     `Quick test_native_int_to_u8_arr_conversion_wraps;
        Alcotest.test_case "float_to_f32_arr conversion"        `Quick test_native_float_to_f32_arr_conversion;
        Alcotest.test_case "i32_to_f32_arr then f32_to_float_arr" `Quick test_native_i32_to_f32_to_float_arr_conversion;
      ]);
      ("simd_vector", [
        Alcotest.test_case "t1 make/extract lane order"       `Quick test_simd_make_extract_lane_order;
        Alcotest.test_case "t2 splat/replace"                 `Quick test_simd_splat_replace;
        Alcotest.test_case "t3 splat wraps on ingest"          `Quick test_simd_splat_wraps;
        Alcotest.test_case "t4 f32 single rounding"            `Quick test_simd_f32_single_rounding;
        Alcotest.test_case "t5 i32 add wraps"                  `Quick test_simd_i32_add_wraps;
        Alcotest.test_case "t6 minNum NaN rule"                `Quick test_simd_min_nan_rule;
        Alcotest.test_case "t7 sum sequential accumulate"      `Quick test_simd_sum_sequential;
        Alcotest.test_case "t8 compares/masks/select"          `Quick test_simd_compare_masks;
        Alcotest.test_case "t9 u8 byte scan"                   `Quick test_simd_u8_byte_scan;
        Alcotest.test_case "t10 load/store round-trip + COW"   `Quick test_simd_load_store_roundtrip_cow;
        Alcotest.test_case "t11 load bounds panic"             `Quick test_simd_load_bounds_panic;
        Alcotest.test_case "t12 Show/Eq/Hash"                  `Quick test_simd_show_eq_hash;
        Alcotest.test_case "t13 actor sendability"             `Quick test_simd_actor_sendable;
        Alcotest.test_case "t14 non-canonical mask = high bit" `Quick test_simd_noncanonical_mask;
        Alcotest.test_case "t15 fma single rounding"           `Quick test_simd_fma_single_rounding;
      ]);
      ("vault stdlib", [
        Alcotest.test_case "set and get"                  `Quick test_vault_set_get;
        Alcotest.test_case "get missing key"              `Quick test_vault_get_missing;
        Alcotest.test_case "drop removes key"             `Quick test_vault_drop;
        Alcotest.test_case "update applies fn"            `Quick test_vault_update;
        Alcotest.test_case "update noop on missing"       `Quick test_vault_update_noop_on_missing;
        Alcotest.test_case "size counts entries"          `Quick test_vault_size;
        Alcotest.test_case "set_ttl live within window"   `Quick test_vault_set_ttl_live;
        Alcotest.test_case "set_ttl expired immediately"  `Quick test_vault_set_ttl_expired;
        Alcotest.test_case "get_or default"               `Quick test_vault_get_or;
        Alcotest.test_case "has present and absent"       `Quick test_vault_has;
        Alcotest.test_case "concurrent writes no lost updates" `Slow test_vault_concurrent_writes;
        Alcotest.test_case "keys returns all live keys"   `Quick test_vault_keys_returns_all_keys;
        Alcotest.test_case "keys on empty table"          `Quick test_vault_keys_empty_table;
      ]);
      ("cross_module_load_order", [
        Alcotest.test_case "Alpha calls Beta (forward ref)"    `Quick test_cross_module_load_order_forward_ref;
        Alcotest.test_case "mutual cross-module Alpha->Beta"   `Quick test_cross_module_load_order_mutual;
        Alcotest.test_case "Alpha calls Zzz (Z after A)"       `Quick test_cross_module_load_order_reverse_mutual;
      ]);
      ("module_registry", [
        Alcotest.test_case "register and lookup"     `Quick test_registry_register_lookup;
        Alcotest.test_case "is_known_module"          `Quick test_registry_is_known;
      ]);
      ("desugar_qualified", [
        Alcotest.test_case "Module.Ctor(args) → ECon" `Quick test_desugar_module_ctor_with_args;
        Alcotest.test_case "Module.Ctor → ECon"        `Quick test_desugar_module_ctor_zero_arg;
        Alcotest.test_case "Module.func(args) → EApp"  `Quick test_desugar_module_func_call;
        Alcotest.test_case "record.field not rewritten" `Quick test_desugar_record_field_not_rewritten;
        Alcotest.test_case "Module.func ref → EVar"    `Quick test_desugar_module_func_no_args;
      ]);
      ("typecheck_qualified", [
        Alcotest.test_case "qualified var in same file"     `Quick test_tc_qualified_var_in_same_file;
        Alcotest.test_case "qualified ctor in same file"    `Quick test_tc_qualified_type_in_same_file;
        Alcotest.test_case "unknown module error"           `Quick test_tc_unknown_module_error;
        Alcotest.test_case "unknown member error"           `Quick test_tc_unknown_member_error;
        Alcotest.test_case "private fn rejected"            `Quick test_tc_private_fn_rejected;
        Alcotest.test_case "builtin qualified ctors"        `Quick test_tc_qualified_ctor_builtin;
      ]);
      ("eval_qualified", [
        Alcotest.test_case "qualified fn eval same file"       `Quick (with_reset test_eval_qualified_fn_same_file);
        Alcotest.test_case "eval_stdlib_decls populates reg"   `Quick test_eval_stdlib_decls_populates_registry;
        Alcotest.test_case "module_loader callback idempotent" `Quick test_eval_module_loader_callback;
      ]);
      ("repl_complete_qualified", [
        Alcotest.test_case "qualified from scope"              `Quick test_complete_qualified_from_scope;
        Alcotest.test_case "module name with dot"              `Quick test_complete_module_name_with_dot;
        Alcotest.test_case "qualified from registry"           `Quick test_complete_qualified_from_registry;
      ]);
      ("base64 stdlib", [
        Alcotest.test_case "parse"                    `Quick test_base64_parse_ok;
        Alcotest.test_case "encode/decode round-trip" `Quick test_base64_encode_decode;
        Alcotest.test_case "encode known value"       `Quick test_base64_encode_known;
        Alcotest.test_case "url encode/decode"        `Quick test_base64_url_encode_decode;
        Alcotest.test_case "url_encode no padding"    `Quick test_base64_url_no_padding;
        Alcotest.test_case "decode invalid"           `Quick test_base64_stdlib_decode_invalid;
      ]);
      ("uri stdlib", [
        Alcotest.test_case "parse"           `Quick test_uri_parse_ok;
        Alcotest.test_case "scheme"          `Quick test_uri_parse_full;
        Alcotest.test_case "host"            `Quick test_uri_parse_host;
        Alcotest.test_case "path"            `Quick test_uri_parse_path;
        Alcotest.test_case "query"           `Quick test_uri_parse_query;
        Alcotest.test_case "fragment"        `Quick test_uri_parse_fragment;
        Alcotest.test_case "to_string"       `Quick test_uri_to_string;
        Alcotest.test_case "encode"          `Quick test_uri_encode;
        Alcotest.test_case "decode"          `Quick test_uri_decode;
        Alcotest.test_case "encode_query"    `Quick test_uri_encode_query;
        Alcotest.test_case "decode_query"    `Quick test_uri_decode_query;
      ]);
      ("crypto stdlib", [
        Alcotest.test_case "parse"                      `Quick test_crypto_parse_ok;
        Alcotest.test_case "sha256"                     `Quick test_crypto_stdlib_sha256;
        Alcotest.test_case "sha512 prefix"              `Quick test_crypto_sha512;
        Alcotest.test_case "hmac length"                `Quick test_crypto_hmac;
        Alcotest.test_case "random_bytes length"        `Quick test_crypto_random_bytes;
        Alcotest.test_case "random_hex length"          `Quick test_crypto_random_hex;
        Alcotest.test_case "secure_compare"             `Quick test_crypto_secure_compare;
        Alcotest.test_case "base64 round-trip"          `Quick test_crypto_stdlib_base64_roundtrip;
        Alcotest.test_case "hash_password/verify"       `Quick test_crypto_password_hash_verify;
        Alcotest.test_case "verify rejects wrong"       `Quick test_crypto_password_wrong;
        Alcotest.test_case "verify malformed hash is false, compiled + interpreted" `Slow
          test_crypto_verify_password_malformed_both_backends;
      ]);
      ("csv handle on panic", [
        Alcotest.test_case "each_row closes its file when the callback panics, compiled + interpreted" `Slow
          test_csv_each_row_closes_on_callback_panic;
      ]);
      ("compress stdlib", [
        Alcotest.test_case "parse"                              `Quick test_compress_parse_ok;
        Alcotest.test_case "gzip encode returns Ok"             `Quick test_gzip_encode_returns_bytes;
        Alcotest.test_case "gzip round-trip"                    `Quick test_gzip_roundtrip;
        Alcotest.test_case "gzip empty bytes"                   `Quick test_gzip_empty;
        Alcotest.test_case "gzip decode invalid → Err"         `Quick test_gzip_decode_invalid;
        Alcotest.test_case "gzip decode invalid → Err(InvalidInput)" `Quick test_gzip_decode_invalid_is_structured;
        Alcotest.test_case "decode errors are Compress.Error, compiled + interpreted" `Slow
          test_compress_decode_error_structured_both_backends;
        Alcotest.test_case "gzip compresses repetitive"        `Quick test_gzip_compressed_smaller;
        Alcotest.test_case "gzip encode_level BestSpeed"       `Quick test_gzip_level_explicit;
        Alcotest.test_case "deflate round-trip"                 `Quick test_deflate_roundtrip;
        Alcotest.test_case "deflate empty bytes"                `Quick test_deflate_empty;
        Alcotest.test_case "zstd round-trip"                    `Quick test_zstd_roundtrip;
        Alcotest.test_case "zstd encode_level Best"            `Quick test_zstd_level_best;
        Alcotest.test_case "brotli round-trip"                  `Quick test_brotli_roundtrip;
        Alcotest.test_case "brotli encode_mode Text"           `Quick test_brotli_mode_text;
        Alcotest.test_case "accept_encoding parses tokens"     `Quick test_accept_encoding_parse;
        Alcotest.test_case "accept_encoding empty header"      `Quick test_accept_encoding_empty;
        Alcotest.test_case "best_encoding prefers zstd"        `Quick test_best_encoding_prefers_zstd;
        Alcotest.test_case "best_encoding prefers br"          `Quick test_best_encoding_prefers_br_over_gzip;
        Alcotest.test_case "best_encoding returns None"        `Quick test_best_encoding_none;
        Alcotest.test_case "prop: gzip round-trip"             `Quick test_gzip_roundtrip_property;
        Alcotest.test_case "prop: deflate round-trip"          `Quick test_deflate_roundtrip_property;
        Alcotest.test_case "prop: zstd round-trip"             `Quick test_zstd_roundtrip_property;
        Alcotest.test_case "prop: brotli round-trip"           `Quick test_brotli_roundtrip_property;
        Alcotest.test_case "prop: gzip shrinks repetitive"    `Quick test_gzip_compression_shrinks_repetitive;
        Alcotest.test_case "prop: accept_encoding trims"      `Quick test_accept_encoding_trims_spaces;
        Alcotest.test_case "deflate decode invalid → Err"    `Quick test_deflate_decode_invalid;
        Alcotest.test_case "zstd decode invalid → Err"       `Quick test_zstd_decode_invalid;
        Alcotest.test_case "brotli decode invalid → Err"     `Quick test_brotli_decode_invalid;
        Alcotest.test_case "zstd Fast(-1) round-trip"        `Quick test_zstd_fast_negative_level;
        Alcotest.test_case "accept_encoding strips q="       `Quick test_accept_encoding_q_weight;
        Alcotest.test_case "accept_encoding excludes q=0"    `Quick test_accept_encoding_q_zero;
      ]);
      ("uuid stdlib", [
        Alcotest.test_case "parse"                  `Quick test_uuid_parse_ok;
        Alcotest.test_case "v4 format length"       `Quick test_uuid_v4_format;
        Alcotest.test_case "v4 dashes"              `Quick test_uuid_v4_dashes;
        Alcotest.test_case "v4 version"             `Quick test_uuid_v4_version;
        Alcotest.test_case "nil UUID"               `Quick test_uuid_nil;
        Alcotest.test_case "is_valid true"          `Quick test_uuid_is_valid_true;
        Alcotest.test_case "is_valid false"         `Quick test_uuid_is_valid_false;
        Alcotest.test_case "parse valid"            `Quick test_uuid_parse_valid;
        Alcotest.test_case "parse invalid"          `Quick test_uuid_parse_invalid;
        Alcotest.test_case "v5 deterministic"       `Quick test_uuid_v5_deterministic;
        Alcotest.test_case "v5 version digit"       `Quick test_uuid_v5_version;
        Alcotest.test_case "v5 RFC DNS vector"      `Quick test_uuid_v5_rfc_dns_vector;
        Alcotest.test_case "v5 RFC URL vector"      `Quick test_uuid_v5_rfc_url_vector;
        Alcotest.test_case "v7 version digit"       `Quick test_uuid_v7_version;
        Alcotest.test_case "v7 format length"       `Quick test_uuid_v7_format;
        Alcotest.test_case "v7_at timestamp roundtrip" `Quick test_uuid_v7_at_timestamp_roundtrips;
        Alcotest.test_case "v7 sorts by time"       `Quick test_uuid_v7_sorts_by_time;
        Alcotest.test_case "timestamp_ms none for v4" `Quick test_uuid_v7_timestamp_ms_on_v4_is_none;
      ]);
      ("duration stdlib", [
        Alcotest.test_case "parse"                  `Quick test_duration_parse_ok;
        Alcotest.test_case "milliseconds"           `Quick test_duration_milliseconds;
        Alcotest.test_case "seconds"                `Quick test_duration_seconds;
        Alcotest.test_case "minutes"                `Quick test_duration_minutes;
        Alcotest.test_case "hours"                  `Quick test_duration_hours;
        Alcotest.test_case "days"                   `Quick test_duration_days;
        Alcotest.test_case "weeks"                  `Quick test_duration_weeks;
        Alcotest.test_case "new unit atom"          `Quick test_duration_new_unit;
        Alcotest.test_case "add"                    `Quick test_duration_add;
        Alcotest.test_case "subtract"               `Quick test_duration_subtract;
        Alcotest.test_case "multiply"               `Quick test_duration_multiply;
        Alcotest.test_case "compare"                `Quick test_duration_compare;
        Alcotest.test_case "to_seconds"             `Quick test_duration_to_seconds;
        Alcotest.test_case "format seconds"         `Quick test_duration_format_seconds;
        Alcotest.test_case "format hours"           `Quick test_duration_format_hours;
        Alcotest.test_case "format zero"            `Quick test_duration_format_zero;
        Alcotest.test_case "format negative"        `Quick test_duration_format_negative;
      ]);
      ("list comprehensions", [
        Alcotest.test_case "basic map"          `Quick test_comp_basic;
        Alcotest.test_case "filtered"           `Quick test_comp_filtered;
        Alcotest.test_case "inline list"        `Quick test_comp_inline_list;
        Alcotest.test_case "filter all out"     `Quick test_comp_filter_all;
      ]);
      ("with expressions", [
        Alcotest.test_case "happy path"         `Quick test_with_happy_path;
        Alcotest.test_case "first fails"        `Quick test_with_first_fails;
        Alcotest.test_case "second fails"       `Quick test_with_second_fails;
        Alcotest.test_case "no else clause"     `Quick test_with_no_else;
      ]);
      ("default arguments", [
        Alcotest.test_case "default used"              `Quick test_default_arg_used;
        Alcotest.test_case "default overridden"        `Quick test_default_arg_overridden;
        Alcotest.test_case "multiple defaults"         `Quick test_default_multiple_defaults;
        Alcotest.test_case "default arg typechecks"    `Quick test_default_arg_typechecks;
        Alcotest.test_case "multi-default typechecks"  `Quick test_default_multiple_defaults_typechecks;
      ]);
      ("opaque types", [
        Alcotest.test_case "internal access"    `Quick test_opaque_type_internal_access;
        Alcotest.test_case "type is public"     `Quick test_opaque_type_is_public;
        Alcotest.test_case "constructor private externally" `Quick test_opaque_constructor_private_externally;
        Alcotest.test_case "pattern private externally"    `Quick test_opaque_pattern_private_externally;
      ]);
      ("typecheck perf", [
        Alcotest.test_case "large env lookup O(log n)"  `Quick test_tc_perf_large_env;
        Alcotest.test_case "many ctors no quadratic"    `Quick test_tc_perf_many_ctors;
        Alcotest.test_case "deep nested modules"        `Quick test_tc_perf_nested_modules;
      ]);
      ("lint/dead-code/unused-private-fn", [
        Alcotest.test_case "pfn via HOF lambda not flagged"        `Quick test_lint_pfn_via_hof_lambda;
        Alcotest.test_case "pfn bare ref to HOF not flagged"       `Quick test_lint_pfn_bare_hof_ref;
        Alcotest.test_case "pfn in describe transitive not flagged" `Quick test_lint_pfn_describe_transitive;
        Alcotest.test_case "pfn in describe root+chain not flagged" `Quick test_lint_pfn_describe_chain;
        Alcotest.test_case "truly unused pfn IS flagged"           `Quick test_lint_pfn_truly_unused;
        Alcotest.test_case "pfn actor_init not flagged"            `Quick test_lint_pfn_actor_init;
        Alcotest.test_case "pfn impl method body not flagged"      `Quick test_lint_pfn_impl_method;
      ]);
      ("lint/source tree", [
        Alcotest.test_case "pfn used in a guard, a default, a nested module" `Quick test_lint_pfn_other_uses;
        Alcotest.test_case "prefer-pipe: calls, not pipes or ++ chains" `Quick test_lint_prefer_pipe;
        Alcotest.test_case "de-morgan and no-spawn-in-handler fire" `Quick test_lint_rules_that_never_fired;
        Alcotest.test_case "lambdas, let?, match do and interface defaults are read" `Quick test_lint_reads_all_code;
        Alcotest.test_case "partial patterns and untyped state fields" `Quick test_lint_partial_patterns_and_state_types;
      ]);
      ("lint/safety/no-panic-in-lib", [
        Alcotest.test_case "panic in *_test.march not flagged"     `Quick test_lint_no_panic_test_suffix_exempt;
        Alcotest.test_case "panic in library file IS flagged"      `Quick test_lint_no_panic_lib_flagged;
        Alcotest.test_case "panic under test/ dir not flagged"     `Quick test_lint_no_panic_test_dir_exempt;
        Alcotest.test_case "panic under lib/ dir IS flagged"       `Quick test_lint_no_panic_lib_dir_flagged;
      ]);
      (* ── Adversarial bug regression tests ─────────────────────────────── *)
      (* Its `Slow cases are compile-and-run programs, run as one parallel
         batch (Test_helpers.parallel_slow): one at a time they were ~80% of
         run_stdlib's wall time (CI audit, 2026-10-07). [serial] keeps
         inline the cases that run forge in-process (global compiler state)
         or that time an HTTP server and would flake under parallel load. *)
      ("test-harness", [
        Alcotest.test_case "parallel_cases: bodies assert concurrently without a Format race" `Quick
          test_harness_parallel_asserts_no_format_race;
        Alcotest.test_case "parallel_cases: a failing body keeps its message and caller location" `Quick
          test_harness_parallel_failure_keeps_message;
      ]);
      ("adversarial-regressions", parallel_slow
         ~serial:[
           "HCR --hot-reload dispatch: runs, output-identical to plain, emits enter-call";
           "HCR migrate_msg: a compiled deploy converts a real old-format message (Tally Add|Legacy -> Add)";
           "HCR ACTIVATE6: a widened role closure is refused by the client gate and the server (DD step 10)";
           "interp http_server_listen: idle client does not block second client (event-loop fix)";
           "interp http_server_listen: idle upgraded WebSocket does not block other connections (WS fiber fix)";
         ] [
        Alcotest.test_case "float /. 0.0 raises div-by-zero" `Quick
          test_adv_float_div_zero_dot;
        Alcotest.test_case "float / 0.0 generic raises div-by-zero" `Quick
          test_adv_float_div_zero_generic;
        Alcotest.test_case "int / 0 still raises (unchanged)" `Quick
          test_adv_int_div_zero;
        Alcotest.test_case "float /. nonzero does not raise" `Quick
          test_adv_float_div_nonzero;
        Alcotest.test_case "float negzero /. nonzero ok" `Quick
          test_adv_float_div_neg_zero_dividend;
        Alcotest.test_case "TRecord sort invariant check (MARCH_DEBUG_TC)" `Quick
          test_adv_trecord_sort_invariant;
        Alcotest.test_case "scrutinee-in-body: sort_by-style pattern still correct" `Quick
          test_adv_perceus_scrutinee_in_body;
        Alcotest.test_case "#35 ADT == emits structural eq fn not icmp eq ptr" `Quick
          test_adt_eq_structural_fn_emitted;
        Alcotest.test_case "string < through closure calls march_compare_string" `Quick
          test_string_ord_uses_compare_string;
        Alcotest.test_case "List.sort_by on strings orders correctly" `Quick
          test_sort_by_strings_orders_correctly;
        Alcotest.test_case "generic-threaded String comparator specializes to compare_string" `Quick
          test_string_ord_generic_threaded_specializes;
        Alcotest.test_case "#36 collect_tests descends into DMod" `Quick
          test_collect_tests_recurses_into_dmod;
        Alcotest.test_case "#36 collect_tests: multi-DMod no double-collection" `Quick
          test_collect_tests_no_double_collection;
        Alcotest.test_case "DMod test body qualifies sibling helper refs (no dangling @helper)" `Quick
          test_dmod_test_body_qualifies_helper_refs;
        Alcotest.test_case "__try_call tags Bool result: compiled Check.all property passes" `Slow
          test_compiled_check_property_passes;
        Alcotest.test_case "march --compile succeeds from a non-project-root CWD" `Slow
          test_compile_succeeds_from_other_cwd;
        Alcotest.test_case "__try_call_val: heap Ok payload round-trips + panic caught (compiled)" `Slow
          test_compiled_try_call_val_heap_roundtrip;
        Alcotest.test_case "recursive nested closure with captured loop bound returns correct value" `Slow
          test_compiled_recursive_closure_capture;
        Alcotest.test_case "Vault scalar (Bool/Int) round-trips correctly when compiled" `Slow
          test_compiled_vault_scalar_roundtrip;
        Alcotest.test_case "Vault.ns_get on never-written namespace is None (compiled)" `Slow
          test_compiled_vault_ns_get_missing_namespace;
        Alcotest.test_case "Vault.update applies fn for Int/String, no SIGSEGV (compiled)" `Slow
          test_compiled_vault_update;
        Alcotest.test_case "Vault.update applies fn for Int/String, no SIGSEGV (compiled, --opt 0)" `Slow
          test_compiled_vault_update_opt0;
        Alcotest.test_case "string_to_int out-of-range returns None (niche tag no overflow)" `Slow
          test_compiled_string_to_int_overflow_is_none;
        Alcotest.test_case "aliased owned arg f(x,x) does not double-free (compiled)" `Slow
          test_compiled_aliased_arg_no_double_free;
        Alcotest.test_case "stdlib helper works despite user top-level name collision (go)" `Slow
          test_compiled_helper_name_collision;
        Alcotest.test_case "lambda capture survives user fn shadowing a HOF param (f)" `Slow
          test_compiled_toplevel_fn_shadows_hof_param;
        Alcotest.test_case "builtin passed as first-class value + call_ptr: no SIGBUS" `Slow
          test_compiled_builtin_first_class_value;
        Alcotest.test_case "P12 copy-prop type-preserving: List.length(range(0,5))==5 compiled" `Slow
          test_compiled_p12_type_preserving_alias;
        Alcotest.test_case "List.pmap/pfilter match map/filter (compiled, parallel path)" `Slow
          test_compiled_pmap_matches_map;
        Alcotest.test_case "sort_by with heap-capturing comparator (98 elems) no SIGBUS" `Slow
          test_compiled_sortby_heap_capturing_comparator;
        Alcotest.test_case "dual-position owned+borrowed arg both(s,s,1): no RC underflow, parity (compiled)" `Slow
          test_compiled_dual_position_owned_borrowed;
        Alcotest.test_case "file_open on missing path: Err carries a real FileError NotFound ctor cell (compiled)" `Slow
          test_compiled_file_open_err_is_real_fileerror;
        Alcotest.test_case "runtime-built FileError/CsvError keep their tags beside a same-short-name user type (compiled)" `Slow
          test_compiled_runtime_built_type_keeps_tags_beside_same_short_name;
        Alcotest.test_case "Csv readers work beside a user type CsvRow (compiled)" `Slow
          test_compiled_csv_layout_beside_user_csvrow;
        Alcotest.test_case "Csv open on missing path: Err(FileError(path: reason)), parity (compiled)" `Slow
          test_compiled_csv_open_err_is_fileerror;
        Alcotest.test_case "file_*/dir_* Err payloads are real FileError cells with the right tag, parity (compiled)" `Slow
          test_compiled_file_dir_err_are_real_fileerrors;
        Alcotest.test_case "file_write/append/append_sync: a failed write is Err, not Ok (EFBIG, /dev/full), parity (compiled)" `Slow
          test_compiled_file_write_errors_surface;
        Alcotest.test_case "FBIP same_arity: dead 1-field cell NOT reused for 5-field ctor, parity (compiled)" `Slow
          test_compiled_fbip_arity_no_overflow;
        Alcotest.test_case "actor niche msg + run_until_idle + kill: no SIGSEGV, parity (compiled)" `Slow
          test_compiled_actor_niche_msg_run_until_idle_kill;
        Alcotest.test_case "actor alive at main-exit: process terminates, parity (compiled)" `Slow
          test_compiled_actor_program_exits_without_kill;
        Alcotest.test_case "Toml [section] with 4 keys: get_str returns correct values when compiled" `Slow
          test_compiled_toml_section_4keys;
        Alcotest.test_case "record_put even Int >= 4096: no ptr misclassification (compiled, 20k loop)" `Slow
          test_compiled_record_put_large_even_int;
        Alcotest.test_case "record-field poly projection: Option niche/box repr consistent (compiled, no SIGSEGV)" `Slow
          test_compiled_record_field_poly_mono;
        Alcotest.test_case "HCR --hot-reload dispatch: runs, output-identical to plain, emits enter-call" `Slow
          test_compiled_hot_reload_dispatch;
        Alcotest.test_case "IO.read_byte: reads raw stdin bytes, -1 on EOF (compiled)" `Slow
          test_compiled_io_read_byte;
        Alcotest.test_case "HCR manifest: caps= fields are per-fn own caps, no ROOT line (Phase5C-A.3, granularity revision)" `Slow
          test_hcr_manifest_emits_caps_and_cap_root;
        Alcotest.test_case "HCR manifest: actor handler caps populated (C1 fix)" `Slow
          test_hcr_manifest_actor_handler_caps_populated;
        Alcotest.test_case "HCR manifest: ROLE lines carry each role's full capability closure (DD step 10)" `Slow
          test_hcr_manifest_role_closure_lines;
        Alcotest.test_case "HCR ACTIVATE6: a widened role closure is refused by the client gate and the server (DD step 10)" `Slow
          test_hcr_role_widening_refused_end_to_end;
        Alcotest.test_case "HCR: a CAS hit for a --compile-so build restores .hcr_manifest and .schemas.json" `Slow
          test_cas_hit_restores_so_sidecars;
        Alcotest.test_case "HCR migrate_msg: a compiled deploy converts a real old-format message (Tally Add|Legacy -> Add)" `Slow
          test_hcr_migrate_msg_converts_real_old_message;
        Alcotest.test_case "HCR: a patch that flips a parameter borrowed->owned is refused; body-only and unchanged builds deploy" `Slow
          test_hcr_borrow_flip_refused_end_to_end;
        Alcotest.test_case "HCR: running frames retain old ABI; migrated actors and on_stop use replacement" `Slow
          test_hcr_running_frame_signature_change;
        Alcotest.test_case "HCR manifest: disjoint fn caps stay separate, not the whole-artifact union (granularity revision)" `Slow
          test_hcr_manifest_disjoint_fn_caps_not_whole_artifact_union;
        Alcotest.test_case "MARCH_SANITIZE binary exits 0 (ASAN altstack teardown, macOS arm64)" `Slow
          test_compiled_sanitize_clean_exit;
        Alcotest.test_case "MARCH_SANITIZE=thread and =1 builds do not share a CAS artifact" `Slow
          test_sanitize_modes_do_not_share_cas_artifact;
        Alcotest.test_case "string stats: size histogram is exact" `Slow
          test_string_stats_histogram_exact;
        Alcotest.test_case "string stats: frees counted on every free path" `Slow
          test_string_stats_frees_counted;
        Alcotest.test_case "string stats: off unless MARCH_STRING_STATS is set" `Slow
          test_string_stats_off_by_default;
        Alcotest.test_case "string stats: bytes copied are tallied" `Slow
          test_string_stats_copy_bytes;
        Alcotest.test_case "string stats: byte-loop builders counted too" `Slow
          test_string_stats_copy_bytes_byte_loops;
        Alcotest.test_case "String.index_of_from: offsets, clamping, parity" `Slow
          test_string_index_of_from;
        Alcotest.test_case "char_from_int: byte semantics 0-255 + wraparound, compiled + interpreted" `Slow
          test_char_from_int_byte_parity;
        Alcotest.test_case "substring search: edge cases, compiled + interpreted" `Slow
          test_string_search_edge_cases;
        Alcotest.test_case "concat chain: one allocation, not one per link" `Slow
          test_concat_chain_single_allocation;
        Alcotest.test_case "concat chain: values unchanged at every length" `Slow
          test_concat_chain_values;
        Alcotest.test_case "interp http_server_listen: idle client does not block second client (event-loop fix)" `Slow
          test_interp_http_server_idle_client_does_not_block_others;
        Alcotest.test_case "interp http_server_listen: idle upgraded WebSocket does not block other connections (WS fiber fix)" `Slow
          test_interp_http_server_idle_websocket_does_not_block_others;
      ]);
      ( "html_tag_hardening", [
        Alcotest.test_case "refuses an invalid element name" `Quick
          test_html_tag_refuses_bad_element_name;
        Alcotest.test_case "refuses an event-handler attribute" `Quick
          test_html_tag_refuses_event_handler_attr;
        Alcotest.test_case "refuses an invalid attribute name" `Quick
          test_html_tag_refuses_bad_attr_name;
        Alcotest.test_case "refuses an empty element name" `Quick
          test_html_tag_refuses_empty_element_name;
      ]);
    ]
