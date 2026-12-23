(** Exact traces for straight-line actor handlers. Values are reified with
    lexical bindings resolved in evaluation order. Congruence of reflected
    pure calls lets the contract refer to the same model as the body, without
    unfolding the model or replacing actual sends with ghost writes. *)

module A = March_ast.Ast
module RT = Refine_term

(* Intern nodes so comparing let-bound values does not expand the same
   subexpression once per use. Each trace shares one table with its spec. *)
type value = int

type node =
  | Input of string
  | Item
  | Local_pid of int
  | Reply_ref of int
  | Received of int * value
  | Literal of A.literal
  | Data of string * value list
  | Tuple of value list
  | Record of (string * value) list
  | Field of value * string
  | Update of value * (string * value) list
  | Call of string * value list
  | Append of value * value
  | Reverse of value

type arena = { ids : (node, value) Hashtbl.t; nodes : (value, node) Hashtbl.t }

let arena () = { ids = Hashtbl.create 32; nodes = Hashtbl.create 32 }
let shape arena id = Hashtbl.find arena.nodes id

let intern arena node =
  match Hashtbl.find_opt arena.ids node with
  | Some id -> id
  | None ->
    let id = Hashtbl.length arena.ids in
    Hashtbl.add arena.ids node id;
    Hashtbl.add arena.nodes id node;
    id

let nil arena = intern arena (Data (Refine_encode.list_nil (), []))
let cons arena item tail = intern arena (Data (Refine_encode.list_cons (), [item; tail]))

let append arena left right =
  let empty = nil arena in
  if left = empty then right
  else if right = empty then left
  else intern arena (Append (left, right))

let reverse arena id =
  if id = nil arena then id
  else match shape arena id with Reverse xs -> xs | _ -> intern arena (Reverse id)

let rec field arena base name =
  match shape arena base with
  | Record fields ->
    (match List.assoc_opt name fields with Some v -> v | None -> intern arena (Field (base, name)))
  | Update (previous, fields) ->
    (match List.assoc_opt name fields with Some v -> v | None -> field arena previous name)
  | _ -> intern arena (Field (base, name))

let update arena base fields =
  match shape arena base with
  | Record old ->
    let keep = List.filter (fun (name, _) -> not (List.mem_assoc name fields)) old in
    intern arena (Record (List.sort compare (keep @ fields)))
  | _ -> intern arena (Update (base, fields))

type event =
  | Reply of value * value
  | Cast of value * string * value list
  | Cast_each of value * string * value list * value

type failure = Unsupported of A.span * string | Mismatch of A.span * string

exception Cannot_trace of A.span * string

let span = March_typecheck.Typecheck.span_of_expr
let unsupported e why = raise (Cannot_trace (span e, why))

let split predicate =
  List.partition
    (function A.EApp (A.EVar { txt = "actor_effects"; _ }, _, _) -> true | _ -> false)
    (Refine_post.pred_conjuncts predicate)

type sites = (A.span, RT.site_target) Hashtbl.t

let sites : (RT.graph * sites) option ref = ref None

let with_graph (graph : RT.graph) f =
  let tbl = Hashtbl.create 64 in
  List.iter (fun (s : RT.site) -> if s.s_call then Hashtbl.replace tbl s.s_span s.s_target) graph.sites;
  List.iter (fun (sp, target) -> Hashtbl.replace tbl sp target) graph.pred_sites;
  let saved = !sites in
  sites := Some (graph, tbl);
  Fun.protect ~finally:(fun () -> sites := saved) f

let unit_at sp =
  match !sites with
  | Some (graph, tbl) when not (Hashtbl.mem graph.ambiguous sp) ->
    (match Hashtbl.find_opt tbl sp with
     | Some (RT.S_unit id) -> Some graph.units.(id)
     | _ -> None)
  | _ -> None

let stdlib_op sp qualified =
  match unit_at sp with
  | Some u -> u.RT.u_name = qualified && Refine_encode.is_stdlib_source_file u.u_span.file
  | None -> false

let builtin_op sp =
  match !sites with
  | Some (graph, tbl) when not (Hashtbl.mem graph.ambiguous sp) ->
    Hashtbl.find_opt tbl sp = Some RT.S_builtin
  | _ -> false

let message_count name =
  match !sites with
  | None -> 0
  | Some (graph, _) ->
    Array.fold_left (fun count (u : RT.unit_) ->
      if u.u_kind = RT.Handler && RT.bare u.u_name = name then count + 1 else count)
      0 graph.units

let rec value nodes env e =
  let v = value nodes env in
  let node = intern nodes in
  match e with
  | A.EVar n ->
    (match List.assoc_opt n.txt env with
     | Some x -> x
     | None -> unsupported e ("unknown value " ^ n.txt))
  | A.ELit (A.LitFloat _, _) -> unsupported e "floating-point values"
  | A.ELit (lit, _) -> node (Literal lit)
  | A.EField (record, name, _) -> field nodes (v record) name.txt
  | A.ETuple (items, _) -> node (Tuple (List.map v items))
  | A.ERecord (fields, _) ->
    node (Record (List.map (fun ((n : A.name), x) -> n.txt, v x) fields |> List.sort compare))
  | A.ERecordUpdate (base, fields, _) ->
    let base = v base in
    update nodes base (List.map (fun ((n : A.name), x) -> n.txt, v x) fields)
  | A.ECon (name, args, _) ->
    (match Refine_encode.unique_ctor name.txt with
     | Some (_, ctor) when message_count name.txt = 0 -> node (Data (ctor, List.map v args))
     | _ -> unsupported e ("ambiguous or unsupported constructor " ^ name.txt))
  | A.EApp (_, [xs], sp) when stdlib_op sp "List.reverse" -> reverse nodes (v xs)
  | A.EApp (_, [xs; ys], sp) when stdlib_op sp "List.append" -> append nodes (v xs) (v ys)
  | A.EApp (A.EVar n, args, sp) ->
    (match Reflect_state.resolve_site ~args sp with
     | Some sym when Hashtbl.mem Refine_reflect.templates sym
                     && not (Hashtbl.mem Reflect_state.site_args sp) ->
       (match Reflect_state.sig_of sym with
        | Some sg when sg.fs_nvars = 0 && List.length args = List.length sg.fs_params ->
          node (Call (sym, List.map v args))
        | _ -> unsupported e ("call to " ^ n.txt ^ " with an unsupported signature"))
     | _ -> unsupported e ("call to " ^ n.txt ^ " is outside the checked effect model"))
  | _ -> unsupported e "expression is outside the checked effect model"

let rec message nodes env e =
  match e with
  | A.EBlock ([only], _) -> message nodes env only
  | A.ECon (ctor, args, _)
    when message_count ctor.txt = 1 && not (Refine_encode.is_source_ctor ctor.txt) ->
    ctor.txt, List.map (value nodes env) args
  | A.ECon (ctor, _, _) -> unsupported e ("ambiguous or unknown actor message " ^ ctor.txt)
  | _ -> unsupported e "expected an actor message constructor"

let rec unwrap = function A.EBlock ([e], _) -> unwrap e | e -> e

let event_of nodes env e =
  let v = value nodes env in
  match unwrap e with
  | A.EApp (_, [dest; payload], sp) when stdlib_op sp "Actor.reply" ->
    Some (Reply (v dest, v payload))
  | A.EApp (_, [dest; msg], sp) when stdlib_op sp "Actor.cast" ->
    let ctor, args = message nodes env msg in
    Some (Cast (v dest, ctor, args))
  | A.EApp (_, [items; A.ELam ([param], body, _)], sp) when stdlib_op sp "List.each" ->
    (match unwrap body with
     | A.EApp (_, [dest; msg], call_sp) when stdlib_op call_sp "Actor.cast" ->
       let callback_env = (param.param_name.txt, intern nodes Item) :: env in
       let target = value nodes callback_env dest in
       let ctor, args = message nodes callback_env msg in
       (* The destination must be independent of the iteration variable. *)
       if target = v dest then Some (Cast_each (target, ctor, args, v items))
       else unsupported body "expected one cast to a fixed destination"
     | _ -> unsupported body "expected one Actor.cast in the List.each callback")
  | _ -> None

let execute nodes env ~spec body =
  let unit = intern nodes (Tuple []) in
  let rec visit env acc e =
    match e with
    | A.EBlock (items, _) -> seq env acc items
    | A.ETuple ([], _) -> (acc, unit)
    | _ ->
      match event_of nodes env e with
      | Some event -> (event :: acc, unit)
      | None ->
        if spec then unsupported e "expected Actor.reply, Actor.cast, or List.each with a cast callback";
        (acc, value nodes env e)
  and seq env acc = function
    | [] -> (acc, unit)
    | [last] -> visit env acc last
    | A.ELet ({ bind_pat = A.PatVar n; bind_expr; _ }, _) :: rest ->
      seq ((n.txt, value nodes env bind_expr) :: env) acc rest
    | e :: rest -> seq env (fst (visit env acc e)) rest
  in
  let reversed, result = visit env [] body in
  (List.rev reversed, result)

let trace nodes env ~spec body = fst (execute nodes env ~spec body)

let check params ~body clause =
  let nodes = arena () in
  let input name = name, intern nodes (Input name) in
  let env = input "state" :: List.map (fun (p : A.param) -> input p.param_name.txt) params in
  try
    let expected =
      match clause with
      | A.EApp (_, [spec], _) -> trace nodes env ~spec:true spec
      | _ -> unsupported clause "actor_effects takes one effect block"
    in
    let actual = trace nodes env ~spec:false body in
    let rec compare expected actual =
      match expected, actual with
      | [], [] -> Ok ()
      | exp :: xs, act :: ys when exp = act -> compare xs ys
      | Reply _ :: _, Reply _ :: _ -> Error "reply destination or payload differs from the contract"
      | Cast_each _ :: _, Cast_each _ :: _ -> Error "intent destination, message, or item list differs from the contract"
      | _, [] -> Error "an expected reply or cast is missing"
      | [], _ -> Error "the handler sends an additional reply or cast"
      | _ -> Error "the handler's reply and cast sequence differs from the contract"
    in
    Result.map_error (fun why -> Mismatch (span clause, why)) (compare expected actual)
  with Cannot_trace (sp, why) -> Error (Unsupported (sp, why))
