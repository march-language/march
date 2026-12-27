(** The actor relations of [march facts] ([typecheck_facts.ml]):

    {v
    actor A MODULE        a user actor
    handler A M F KIND    F is A's code for message M; KIND is call (its first
                          parameter is a Reply), message, or stop (`on_stop`)
    spawns F A            F's body has `spawn(A, ...)`, or a supervisor
                          spec's `worker(A)`
    supervises A B        A's `supervise` block starts B
    sends F A M           F's body sends A the message M and goes on: `send`,
                          `Actor.cast`, `send_checked`, `Actor.send_after`
    calls F A M           F's body calls A with M and waits: `Actor.call`
    makes F A M           F's body builds A's message M, to send it or not
    v}

    The actor comes from the type of the message, not of the pid: a pid's type
    names the actor's state, and two actors may have the same.  [A] or [M] is
    [?] where the source does not say: a function generic in its message sends
    [?] to [?], and a message held in a variable is [?] of a known actor.

    The key [A] itself is a function of the facts ([refs F A] is a spawn); the
    code of its `init` block, which runs inside the spawn, belongs to it. *)

open Typecheck_env
module Ast = March_ast.Ast

let unknown = "?"

let strip_msg (t : string) : string option =
  let sfx = "_Msg" in
  let n = String.length t and k = String.length sfx in
  if n > k && String.sub t (n - k) k = sfx then Some (String.sub t 0 (n - k)) else None

(* The actor a type is a message of: `Stock_Msg`, the request a call's
   constructor builds, or a function that returns one (a constructor passed as
   a value). *)
let rec actor_of_ty ty : string option =
  match Typecheck_types.repr ty with
  | Typecheck_types.TCon ("Actor.Request", m :: _) -> actor_of_ty m
  | Typecheck_types.TArrow (_, r) -> actor_of_ty r
  | Typecheck_types.TCon (t, _) -> strip_msg t
  | _ -> None

let last_segment s =
  match String.rindex_opt s '.' with
  | Some i -> String.sub s (i + 1) (String.length s - i - 1)
  | None -> s

(** [facts env ~actors]: the rows.  [actors] is every actor declaration of
    the program with its key and its module, the stdlib's included; [keep]
    says which function keys and actors are the user's. *)
let facts (env : env) ~(actors : (string * string * Ast.actor_def) list) ~(keep : string -> bool)
  : string list list =
  let out = ref [] in
  let add r = out := r :: !out in
  let known = Hashtbl.create 32 in
  List.iter (fun (q, _, _) -> Hashtbl.replace known q []) actors;
  (* A name as [owner] writes it, or as a type spells it, to actor keys.  Two
     actors of one name that [owner]'s module does not settle give both. *)
  let resolve owner (name : string) : string list =
    match March_caps.Cap_rows.resolve_ref ~scopes:env.fn_scopes ~mods:env.module_scopes known owner name with
    | Some q -> [ q ]
    | None ->
      let short = last_segment name in
      List.filter_map (fun (q, _, _) -> if last_segment q = short then Some q else None) actors
      |> List.sort_uniq String.compare
  in
  let ty_of (e : Ast.expr) = Hashtbl.find_opt env.type_map (Typecheck_types.span_of_expr e) in
  (* The actor a message expression is for.  Its type gives the actor's own
     name only, and two files may each declare that actor, so the name is
     narrowed by the message it must handle, then by the module the source
     wrote (`Right.Twin.Ask`) or stands in.  What is still two stays two. *)
  let actors_of owner (e : Ast.expr) : string list =
    match Option.bind (ty_of e) actor_of_ty with
    | None -> []
    | Some a ->
      let written = match e with Ast.ECon (n, _, _) -> Some n.Ast.txt | _ -> None in
      let handles (d : Ast.actor_def) = match written with
        | None -> true
        | Some m ->
          List.exists (fun (h : Ast.actor_handler) -> h.Ast.ah_msg.Ast.txt = last_segment m) d.Ast.actor_handlers in
      let cands =
        List.filter_map (fun (q, _, d) ->
            if last_segment q = last_segment a && handles d then Some q else None) actors
        |> List.sort_uniq String.compare in
      match cands with
      | [] | [ _ ] -> cands
      | _ ->
        let as_written = match written with
          | Some m when String.contains m '.' -> String.sub m 0 (String.rindex m '.')
          | _ -> last_segment a in
        match resolve owner as_written with
        | [ q ] when List.mem q cands -> [ q ]
        | _ -> cands
  in
  let message = function
    | Ast.ECon (n, _, _) -> last_segment n.Ast.txt
    | _ -> unknown
  in
  let sent rel owner msg =
    match actors_of owner msg with
    | [] -> add [ rel; owner; unknown; message msg ]
    | xs -> List.iter (fun a -> add [ rel; owner; a; message msg ]) xs
  in
  let rec walk owner (e : Ast.expr) =
    (match e with
     | Ast.ESpawn ((Ast.ECon (n, _, _) | Ast.EVar n), _) ->
       List.iter (fun a -> add [ "spawns"; owner; a ]) (resolve owner n.Ast.txt)
     (* A supervisor spec's child, in an `app` body or a function. *)
     | Ast.EApp (Ast.EVar { txt = "worker"; _ }, [ (Ast.ECon (n, _, _) | Ast.EVar n) ], _) ->
       List.iter (fun a -> add [ "spawns"; owner; a ]) (resolve owner n.Ast.txt)
     | Ast.ESend (_, msg, _) -> sent "sends" owner msg
     | Ast.EApp (f, _ :: msg :: _, _) ->
       let callee = match f with
         | Ast.EVar n -> n.Ast.txt
         | Ast.EField ((Ast.EVar m | Ast.ECon (m, [], _)), n, _) -> m.Ast.txt ^ "." ^ n.Ast.txt
         | _ -> ""
       in
       (* The callee as the module resolves it, so `import Actor` counts. *)
       let callee =
         Option.value ~default:callee
           (March_caps.Cap_rows.resolve_ref ~scopes:env.fn_scopes ~mods:env.module_scopes env.fn_refs owner callee)
       in
       (match callee with
        | "Actor.call" | "actor_call" | "Actor.call_untyped" | "actor_call_untyped" -> sent "calls" owner msg
        | "Actor.cast" | "actor_cast" | "send_checked" | "Actor.send_after" | "actor_send_after" ->
          sent "sends" owner msg
        | _ -> ())
     | _ -> ());
    (match e with
     | Ast.ECon (n, _, _) ->
       List.iter (fun a -> add [ "makes"; owner; a; last_segment n.Ast.txt ]) (actors_of owner e)
     | _ -> ());
    match e with
    (* The spawned name is not a constructor in use. *)
    | Ast.ESpawn (Ast.ECon (_, args, _), _) -> List.iter (walk owner) args
    | _ -> List.iter (walk owner) (March_desugar.Ghost.children e)
  in
  Hashtbl.iter
    (fun q bodies -> if keep q then List.iter (fun (_, e) -> walk q e) bodies)
    env.fn_row_bodies;
  let is_reply (p : Ast.param) =
    match p.Ast.param_ty with
    | Some (Ast.TyCon (n, _)) -> last_segment n.Ast.txt = "Reply"
    | _ -> false
  in
  List.iter
    (fun (q, modl, (a : Ast.actor_def)) ->
       if keep q then begin
         add [ "actor"; q; modl ];
         List.iter
           (fun (h : Ast.actor_handler) ->
              let kind = match h.Ast.ah_params with p :: _ when is_reply p -> "call" | _ -> "message" in
              add [ "handler"; q; h.Ast.ah_msg.Ast.txt; q ^ "_" ^ h.Ast.ah_msg.Ast.txt; kind ])
           a.Ast.actor_handlers;
         Option.iter
           (fun (h : Ast.actor_handler) ->
              add [ "handler"; q; h.Ast.ah_msg.Ast.txt; q ^ "_" ^ h.Ast.ah_msg.Ast.txt; "stop" ])
           a.Ast.actor_on_stop;
         let child_args = match a.Ast.actor_supervise with
           | Some sc -> List.concat_map (fun (sf : Ast.supervise_field) -> sf.Ast.sf_init_args) sc.Ast.sc_fields
           | None -> [] in
         List.iter (walk q) (a.Ast.actor_init :: child_args);
         Option.iter
           (fun (sc : Ast.supervise_config) ->
              List.iter
                (fun (sf : Ast.supervise_field) ->
                   match sf.Ast.sf_ty with
                   | Ast.TyCon (n, _) ->
                     List.iter (fun b -> add [ "supervises"; q; b ]) (resolve q n.Ast.txt)
                   | _ -> ())
                sc.Ast.sc_fields)
           a.Ast.actor_supervise
       end)
    actors;
  List.sort_uniq compare !out
