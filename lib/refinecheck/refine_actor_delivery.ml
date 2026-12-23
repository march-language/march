(** A closed, local actor script. The model starts with fresh default
    mailboxes. A successful correlated call takes exactly the reply proved
    for that handler. Cast batches are admitted once in list order and
    observed only after a drain. No actor handle can come from a parameter. *)

open Refine_actor_effect

type actor = { def : A.actor_def; mutable state : value }
type batch = { target : int; message : string; items : value }

type world = {
  arena : arena;
  definitions : (string, A.actor_def list) Hashtbl.t;
  actors : (int, actor) Hashtbl.t;
  mailbox : batch Queue.t;
  producers : (int, int) Hashtbl.t;
  checked_sinks : (int, unit) Hashtbl.t;
  sink_reads : (int, int) Hashtbl.t;
  mutable next_reply : int;
}

let definitions decls =
  let table = Hashtbl.create 16 in
  let rec collect decls = List.iter (function
    | A.DActor (_, n, def, _) ->
      let previous = Option.value ~default:[] (Hashtbl.find_opt table n.txt) in
      Hashtbl.replace table n.txt (def :: previous)
    | A.DMod (_, _, inner, _) | A.DDescribe (_, inner, _) -> collect inner
    | _ -> ()) decls
  in
  collect decls;
  table

let local_definitions = ref (Hashtbl.create 1)

let obligation_predicate = "local_delivery (model, successful calls)"

let with_definitions decls f =
  let saved = !local_definitions in
  local_definitions := definitions decls;
  Fun.protect ~finally:(fun () -> local_definitions := saved) f

let bind_params params values =
  List.map2 (fun (p : A.param) v -> p.param_name.txt, v) params values

let spawn world env expr (name : A.name) args =
  match Hashtbl.find_opt world.definitions name.txt with
  | Some [def] ->
    if def.actor_mailbox <> None || def.actor_supervise <> None || def.actor_remote || def.actor_on_stop <> None then
      unsupported expr "use a fresh local actor with the default unbounded mailbox";
    if List.length args <> List.length def.actor_init_params then
      unsupported expr "actor initialization arity differs";
    let values = List.map (value world.arena env) args in
    let events, state =
      execute world.arena (bind_params def.actor_init_params values) ~spec:false def.actor_init in
    if events <> [] then unsupported expr "actor initialization must be pure";
    let id = Hashtbl.length world.actors in
    Hashtbl.add world.actors id { def; state };
    intern world.arena (Local_pid id)
  | _ -> unsupported expr "expected a uniquely named local actor"

let local_pid world env dest =
  match shape world.arena (value world.arena env dest) with
  | Local_pid id -> id
  | _ -> unsupported dest "expected a PID spawned by this checked client"

let contains_reply_ref arena root =
  let seen = Hashtbl.create 16 in
  let rec visit v =
    if Hashtbl.mem seen v then false
    else begin
      Hashtbl.add seen v ();
      match shape arena v with
      | Reply_ref _ -> true
      | Data (_, args) | Tuple args | Call (_, args) -> List.exists visit args
      | Record fields -> List.exists (fun (_, x) -> visit x) fields
      | Update (base, fields) -> visit base || List.exists (fun (_, x) -> visit x) fields
      | Field (base, _) | Reverse base | Received (_, base) -> visit base
      | Append (left, right) -> visit left || visit right
      | Input _ | Local_pid _ | Item | Literal _ -> false
    end
  in
  visit root

let require_effects expr (handler : A.actor_handler) =
  let clauses = match handler.ah_ensures with Some ens -> fst (split ens) | None -> [] in
  match clauses with
  | [clause] ->
    (match check handler.ah_params ~body:handler.ah_body clause with
     | Ok () -> ()
     | Error (Unsupported (_, why) | Mismatch (_, why)) ->
       unsupported expr (Printf.sprintf "effect guarantee for %s failed: %s" handler.ah_msg.txt why))
  | _ -> unsupported expr ("expected one actor_effects guarantee on " ^ handler.ah_msg.txt)

let drain world expr =
  let arena = world.arena in
  let take (batch : batch) =
    let sink = Hashtbl.find world.actors batch.target in
    match shape arena sink.state,
          List.find_opt (fun (h : A.actor_handler) -> h.ah_msg.txt = batch.message) sink.def.actor_handlers with
    | Record [field, old], Some ({ ah_params = [param]; _ } as receiver) ->
      if not (Hashtbl.mem world.checked_sinks batch.target) then begin
        if old <> nil arena then unsupported expr "the sink must start with an empty receipt log";
        Hashtbl.add world.checked_sinks batch.target ()
      end;
      require_effects expr receiver;
      let item = intern arena Item in
      let env = ["state", sink.state; param.param_name.txt, item] in
      let events, returned = execute arena env ~spec:false receiver.ah_body in
      if events <> [] || returned <> update arena sink.state [field, cons arena item old] then
        unsupported expr "the sink must prepend the received item exactly once";
      (* FIFO takes one envelope at a time. Induction on the enqueued list:
         prepending every delivered item gives reverse(reverse(old) ++ items). *)
      let received = append arena (reverse arena old) batch.items in
      sink.state <- update arena sink.state [field, reverse arena received]
    | _ -> unsupported expr "the batch receiver must be a single-field local sink with a one-argument handler"
  in
  while not (Queue.is_empty world.mailbox) do take (Queue.take world.mailbox) done

let call_handler actor request =
  match request with
  | A.ECon (name, [], _) ->
    (match List.find_opt (fun (h : A.actor_handler) -> h.ah_msg.txt = name.txt) actor.def.actor_handlers with
     | Some handler -> handler
     | None -> unsupported request "the request is missing a handler on this local actor")
  | _ -> unsupported request "expected a typed request without payload arguments"

let check_reply_type expr (handler : A.actor_handler) =
  let module T = March_typecheck.Typecheck in
  let type_of e =
    Option.bind !Refine_encode.call_type_map (fun types ->
      Option.map T.repr (Hashtbl.find_opt types (span e)))
  in
  let rec same a b =
    match T.repr a, T.repr b with
    | T.TCon (x, xs), T.TCon (y, ys) when x = y -> same_list xs ys
    | T.TTuple xs, T.TTuple ys -> same_list xs ys
    | T.TRecord xs, T.TRecord ys ->
      List.length xs = List.length ys
      && List.for_all2 (fun (x, a) (y, b) -> x = y && same a b) xs ys
    | _ -> false
  and same_list xs ys = List.length xs = List.length ys && List.for_all2 same xs ys in
  let payloads = ref [] in
  Refine_encode.iter_all (function
    | A.EApp (_, [_; payload], sp) when stdlib_op sp "Actor.reply" ->
      payloads := payload :: !payloads
    | _ -> ()) handler.ah_body;
  match type_of expr, !payloads with
  | Some (T.TCon ("Result", [ok; _])), [payload]
    when Option.fold ~none:false ~some:(same ok) (type_of payload) -> ()
  | _ -> unsupported expr "the call payload type must match the handler's checked reply"

let call world env expr =
  let arena = world.arena in
  match expr with
  | A.EApp (_, [dest; request; deadline], sp) when stdlib_op sp "Actor.call" ->
    ignore (value arena env deadline);
    let id = local_pid world env dest in
    if Queue.fold (fun pending batch -> pending || batch.target = id) false world.mailbox then
      unsupported expr "drain the pending local casts before querying the sink";
    let actor = Hashtbl.find world.actors id in
    let handler = call_handler actor request in
    require_effects expr handler;
    check_reply_type expr handler;
    (match handler.ah_params with
     | [{ A.param_ty = Some (A.TyCon ({ txt = "Reply" | "Actor.Reply"; _ }, [_])); _ } as param] ->
       let ref_id = world.next_reply in
       world.next_reply <- ref_id + 1;
       let reply_ref = intern arena (Reply_ref ref_id) in
       let events, state = execute arena
         ["state", actor.state; param.param_name.txt, reply_ref] ~spec:false handler.ah_body in
       let rec collect = function
         | [Reply (dest, payload)] when dest = reply_ref -> payload
         | Cast_each (dest, message, [item], items) :: rest when shape arena item = Item ->
           if contains_reply_ref arena items then unsupported expr "a reply reference escapes in an intent";
           (match shape arena dest with
            | Local_pid target when id <> target ->
              (match Hashtbl.find_opt world.producers target with
               | Some producer when producer <> id ->
                 unsupported expr "a checked sink must have a single producer"
               | _ -> Hashtbl.replace world.producers target id);
              Queue.add { target; message; items } world.mailbox;
              Hashtbl.remove world.sink_reads target;
              collect rest
            | _ -> unsupported expr "the cast batch must target a fresh local sink");
         | _ -> unsupported expr "expected only local intent batches followed by one correlated reply"
       in
       let reply = collect events in
       if contains_reply_ref arena reply || contains_reply_ref arena state then
         unsupported expr "the correlated reply reference cannot escape the handler";
       if Hashtbl.mem world.producers id then begin
         match shape arena actor.state with
         | Record [_, log] when state = actor.state && reply = reverse arena log ->
           Hashtbl.replace world.sink_reads id ref_id
         | _ -> unsupported expr "the sink query must return the receipt log in delivery order and preserve it"
       end;
       actor.state <- state;
       intern arena (Received (ref_id, reply))
     | _ -> unsupported expr "the call handler must take one Reply channel and no payload arguments")
  | _ -> unsupported expr "use let? with a direct Actor.call to check successful receipt"

let client world env body =
  let arena = world.arena in
  let rec eval env e =
    match e with
    | A.EBlock (items, _) -> seq env e items
    | A.ELetQ (pat, rhs, cont, _) ->
      let received = call world env rhs in
      (match pat with
       | A.PatVar n -> eval ((n.txt, received) :: env) cont
       | A.PatWild _ -> eval env cont
       | _ -> unsupported e "bind the successful call payload to a name or _")
    | A.ECon ({ txt = "Ok"; _ }, [result], _) ->
      (match Refine_encode.unique_ctor "Ok" with
       | Some (adt, _) when Refine_encode.tc_adt_at (span e) = Some adt ->
         value arena env result
       | _ -> unsupported e "return the successful observation as Result.Ok")
    | _ -> unsupported e "return Ok(...) on the client's successful path"
  and seq env block = function
    | [] -> unsupported block "the client must return an observation"
    | [last] -> eval env last
    | A.ELet ({ bind_pat = A.PatVar n; bind_expr; _ }, _) :: rest ->
      let bound = match bind_expr with
        | A.ESpawn (A.ECon (name, args, _), _) -> spawn world env bind_expr name args
        | _ -> value arena env bind_expr
      in
      seq ((n.txt, bound) :: env) block rest
    | A.EApp (A.EVar { txt = "run_until_idle"; _ }, [], sp) :: rest when builtin_op sp ->
      drain world block;
      seq env block rest
    | e :: _ -> unsupported e "expected a pure binding, spawn, checked call, or run_until_idle()"
  in
  eval env body

let check (fd : A.fn_def) expected =
  let arena = arena () in
  try
    match fd.fn_clauses with
    | [{ fc_params; fc_body; fc_guard = None; _ }] ->
      let env = List.map (function
        | A.FPNamed p -> p.param_name.txt, intern arena (Input p.param_name.txt)
        | _ -> unsupported fc_body "use one clause with named parameters") fc_params in
      let events, expected_value = execute arena env ~spec:false expected in
      if events <> [] then unsupported expected "the expected observation must be pure";
      let world = { arena; definitions = !local_definitions; actors = Hashtbl.create 4; mailbox = Queue.create ();
                    producers = Hashtbl.create 4; checked_sinks = Hashtbl.create 4;
                    sink_reads = Hashtbl.create 4; next_reply = 0 } in
      let observed = client world env fc_body in
      if not (Queue.is_empty world.mailbox) then
        unsupported fc_body "the client can return before draining all intent casts";
      if Hashtbl.length world.checked_sinks = 0 then
        unsupported fc_body "the client did not drain any modeled intent batch";
      let observed_fields = match shape arena observed with
        | Record fields -> fields
        | _ -> unsupported fc_body "return a record of received replies"
      in
      let ids, fields = List.split (List.map (fun (name, v) ->
        match shape arena v with
        | Received (id, payload) -> (id, (name, payload))
        | _ -> unsupported fc_body ("observation field " ^ name ^ " must come from a checked call")) observed_fields) in
      Hashtbl.iter (fun sink _ ->
        match Hashtbl.find_opt world.sink_reads sink with
        | Some id when List.mem id ids -> ()
        | _ -> unsupported fc_body "return the final received reply from every local intent sink") world.producers;
      let observed = intern arena (Record fields) in
      if observed <> expected_value then Error (Mismatch (span expected, "the caller's successful observation differs from the model"))
      else Ok ()
    | _ -> unsupported expected "use one unguarded client clause"
  with Cannot_trace (sp, why) -> Error (Unsupported (sp, why))
