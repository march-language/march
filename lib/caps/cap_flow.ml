(* See cap_flow.mli. *)

module A = March_ast.Ast
module ISet = Set.Make (Int)

(* What a value may hold, as seen from one function: functions out of these of
   its parameters, and functions of unknown origin.  Neither: every function
   in it was made in the reach. *)
type value = { params : ISet.t; foreign : bool }

let own = { params = ISet.empty; foreign = false }
let foreign = { params = ISet.empty; foreign = true }
let union a b = { params = ISet.union a.params b.params; foreign = a.foreign || b.foreign }
let union_all = List.fold_left union own

type summary = {
  result : value;      (** what the function's result may hold *)
  invokes : ISet.t;    (** the parameters it, or what it calls, invokes something of *)
  bad : bool;          (** it invokes a [foreign] value *)
}

let bottom = { result = own; invokes = ISet.empty; bad = false }

let traced ~bodies ~resolve ~refs ~is_builtin ~builtin_runs ~no_fn ~fn_param root : bool =
  let in_reach : (string, unit) Hashtbl.t = Hashtbl.create 64 in
  let rec reach k =
    if not (Hashtbl.mem in_reach k) then begin
      Hashtbl.replace in_reach k ();
      List.iter reach (refs k)
    end in
  reach root;
  let reach = Hashtbl.fold (fun k () acc -> k :: acc) in_reach [] in
  (* A function outside the reach is not walked, so nothing is known of it. *)
  let bodies k = if Hashtbl.mem in_reach k then bodies k else [] in
  let summaries : (string, summary) Hashtbl.t = Hashtbl.create 64 in
  let summary k = Option.value ~default:bottom (Hashtbl.find_opt summaries k) in
  (* The functions whose arguments are not all seen here. *)
  let escaped : (string, unit) Hashtbl.t = Hashtbl.create 16 in
  let walk key : summary =
    let invokes = ref ISet.empty and bad = ref false in
    let called : (string, unit) Hashtbl.t = Hashtbl.create 8 in
    let invoke v =
      invokes := ISet.union v.params !invokes;
      if v.foreign then bad := true in
    let bind names v scope = List.map (fun n -> (n, v)) names @ scope in
    let rec eval scope (e : A.expr) : value =
      match e with
      | A.ELit _ | A.EHole _ | A.EDbg (None, _) -> own
      | A.EResultRef _ -> foreign
      | A.EVar n -> (
        match List.assoc_opt n.A.txt scope with
        | Some v -> v
        | None -> name_value n.A.txt)
      | A.EDbg (Some e, _) | A.EAnnot (e, _, _) | A.ERefineMsg (e, _, _) | A.ESigil (_, e, _) ->
        eval scope e
      | A.EApp (f, args, _) -> app scope e f args
      | A.EPipe (l, r, _) -> (
        match r with
        | A.EApp (g, args, _) -> app scope e g (args @ [ l ])
        | _ -> app scope e r [ l ])
      | A.ECon (_, es, _) | A.EAtom (_, es, _) | A.ETuple (es, _) ->
        union_all (List.map (eval scope) es)
      | A.ERecord (fs, _) -> union_all (List.map (fun (_, e) -> eval scope e) fs)
      | A.ERecordUpdate (b, fs, _) ->
        union_all (eval scope b :: List.map (fun (_, e) -> eval scope e) fs)
      | A.EField (e, _, _) -> eval scope e
      | A.ELam (ps, body, _) ->
        (* Whoever calls it may pass anything. *)
        let names = List.map (fun (p : A.param) -> p.A.param_name.A.txt) ps in
        ignore (eval (bind names foreign scope) body);
        own
      | A.ELetFn (name, ps, _, body, _) ->
        let names = List.map (fun (p : A.param) -> p.A.param_name.A.txt) ps in
        ignore (eval (bind names foreign ((name.A.txt, own) :: scope)) body);
        own
      | A.EBlock (es, _) -> block scope es
      | A.ELet (b, _) -> eval scope b.A.bind_expr
      | A.EMatch (scrut, branches, _) ->
        let v = eval scope scrut in
        union_all (List.map (fun (br : A.branch) ->
            let scope = bind (Cap_rows.pat_binders br.A.branch_pat) v scope in
            Option.iter (fun g -> ignore (eval scope g)) br.A.branch_guard;
            eval scope br.A.branch_body) branches)
      | A.EIf (c, t, f, _) ->
        ignore (eval scope c);
        union (eval scope t) (eval scope f)
      | A.ECond (arms, _) ->
        union_all (List.map (fun (c, b) -> ignore (eval scope c); eval scope b) arms)
      | A.ERestrict (es, body, _) ->
        List.iter (fun e -> ignore (eval scope e)) es;
        eval scope body
      | A.ELetQ (p, result, cont, _) | A.ELetStar (p, result, cont, _) ->
        let v = eval scope result in
        union v (eval (bind (Cap_rows.pat_binders p) v scope) cont)
      | A.EAssert (e, _) | A.ESpawn (e, _) -> ignore (eval scope e); own
      | A.ESend (a, b, _) -> ignore (eval scope a); ignore (eval scope b); own
      | A.EProof (p, _) -> List.iter (fun e -> ignore (eval scope e)) (A.proof_children p); own
      | A.EMock _ -> bad := true; foreign
    (* A name that is not a local.  A module-level `let` holds what its
       initialiser makes; a function is a value of the reach's own, but its
       callers are then unknown. *)
    and name_value n =
      match resolve key n with
      | None -> if is_builtin n then own else foreign
      | Some k -> (
        match bodies k with
        | [] -> foreign
        | bs ->
          Hashtbl.replace escaped k ();
          if List.exists (fun (ps, _) -> ps = []) bs then (summary k).result else own)
    and app scope e f args =
      let vs = List.map (eval scope) args in
      let result v = if no_fn e then own else v in
      let call_value v = invoke v; result foreign in
      match f with
      | A.EVar n when List.mem_assoc n.A.txt scope -> call_value (List.assoc n.A.txt scope)
      | A.EVar n -> (
        match resolve key n.A.txt with
        | Some k when bodies k <> [] ->
          let s = summary k in
          if List.for_all (fun (ps, _) -> List.length ps = List.length args) (bodies k) then begin
            Hashtbl.replace called k ();
            let nth i = Option.value ~default:foreign (List.nth_opt vs i) in
            ISet.iter (fun i -> invoke (nth i)) s.invokes;
            result (ISet.fold (fun i acc -> union acc (nth i)) s.result.params
                      { own with foreign = s.result.foreign })
          end else begin
            (* A `let` that holds a function, a default argument. *)
            Hashtbl.replace escaped k ();
            invoke s.result;
            List.iter invoke vs;
            result foreign
          end
        | _ ->
          (* A builtin runs only what it takes as a function.  Anything else
             without a body may run what it is given. *)
          let runs i = not (is_builtin n.A.txt) || builtin_runs n.A.txt i in
          List.iteri (fun i (a, v) -> if runs i && not (no_fn a) then invoke v)
            (List.combine args vs);
          result foreign)
      | A.ELam _ -> ignore (eval scope f); result foreign
      | _ -> call_value (eval scope f)
    and block scope = function
      | [] -> own
      | [ e ] -> eval scope e
      | A.ELet (b, _) :: rest ->
        let v = eval scope b.A.bind_expr in
        block (bind (Cap_rows.pat_binders b.A.bind_pat) v scope) rest
      | (A.ELetFn (name, _, _, _, _) as e) :: rest ->
        ignore (eval scope e);
        block ((name.A.txt, own) :: scope) rest
      | e :: rest -> ignore (eval scope e); block scope rest
    in
    let result = union_all (List.map (fun (ps, body) ->
        let scope = List.mapi (fun i p -> (p, { own with params = ISet.singleton i })) ps in
        eval scope body) (bodies key)) in
    (* Reached, and not by a call seen above (an impl through its interface). *)
    List.iter (fun k -> if not (Hashtbl.mem called k) then Hashtbl.replace escaped k ()) (refs key);
    { result; invokes = !invokes; bad = !bad }
  in
  let changed = ref true and ok = ref true in
  while !changed && !ok do
    changed := false;
    List.iter (fun k ->
        let s = walk k in
        if s.bad then ok := false;
        let old = summary k in
        if not (ISet.equal s.invokes old.invokes && ISet.equal s.result.params old.result.params
                && s.result.foreign = old.result.foreign) then begin
          Hashtbl.replace summaries k s;
          changed := true
        end) reach
  done;
  !ok
  && List.for_all (fun k ->
      let s = summary k in
      if k = root then ISet.for_all fn_param s.invokes
      else ISet.is_empty s.invokes || not (Hashtbl.mem escaped k)) reach
