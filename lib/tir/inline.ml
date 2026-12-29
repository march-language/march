(** Function inlining pass.
    Inlines pure, small, non-recursive functions at call sites.
    Alpha-renames inlined bodies to avoid variable capture.
    One level of inlining per iteration; chains handled by the fixed-point loop. *)

(** Maximum TIR node count for a function to be considered for inlining.
    Set higher than the original 15 to capture typical HTTP middleware helpers
    (header accessors, conn builders) that are otherwise too large to inline.
    Single-expression functions (node_count = 1) are always eligible regardless
    of this threshold — they are handled by the size check implicitly. *)
let inline_size_threshold = 50

module SSet = Set.Make (String)
module SMap = Map.Make (String)

(** Hot Code Reload boundary config, set by [Opt.run] for the duration of a
    run. When [Some], reloadable (boundary) functions are excluded from the
    inline-candidate set so a boundary→boundary call survives to codegen as a
    real call site that can route through the versioned dispatch table.
    [None] (the default) keeps the inliner fully aggressive. *)
let boundary_config : Hot_reload.config option ref = ref None

let is_reloadable_name name =
  match !boundary_config with
  | Some config ->
      Hot_reload.needs_dispatch_to config name
  | None -> false

(** A fn no inliner may inline: a reloadable boundary fn (above), or a
    framed fn's layer builder ([Tir_names.is_auth_layer_fn]), whose call the
    emitters turn into a build-once ([Auth_rt]); inlined, the needs clause
    would be parsed on every frame entry. *)
let never_inline name =
  is_reloadable_name name || Tir_names.is_auth_layer_fn name
  (* A `~dl` literal's function is computed once at its own definition
     ([Tir_names.is_once_fn]); inlined, the literal would be parsed again on
     every evaluation. *)
  || Tir_names.is_once_fn name

(** Count TIR nodes (approximate size). *)
let rec node_count : Tir.expr -> int = function
  | Tir.EAtom _ | Tir.ETuple _ | Tir.ERecord _ | Tir.EField _
  | Tir.EUpdate _ | Tir.EAlloc _ | Tir.EStackAlloc _
  | Tir.EIncRC _ | Tir.EDecRC _ | Tir.EFree _ | Tir.EReuse _
  | Tir.EAtomicIncRC _ | Tir.EAtomicDecRC _
  | Tir.EAllocHole _ | Tir.ESetField _ -> 1
  | Tir.EApp (_, args)     -> 1 + List.length args
  | Tir.ECallPtr (_, args) -> 1 + List.length args
  | Tir.ELet (_, rhs, body) -> 1 + node_count rhs + node_count body
  | Tir.ELetRec (fns, body) ->
    1 + List.fold_left (fun a fd -> a + node_count fd.Tir.fn_body) 0 fns
    + node_count body
  | Tir.ECase (_, branches, default) ->
    1 + List.fold_left (fun a b -> a + node_count b.Tir.br_body) 0 branches
    + Option.fold ~none:0 ~some:node_count default
  | Tir.ESeq (e1, e2) -> 1 + node_count e1 + node_count e2

(** Collect direct calls to functions in the current candidate pool. *)
let direct_candidate_calls candidates expr =
  let rec collect acc = function
    | Tir.EApp (fn, _) when Hashtbl.mem candidates fn.Tir.v_name ->
      SSet.add fn.Tir.v_name acc
    | Tir.ELet (_, rhs, body) ->
      collect (collect acc rhs) body
    | Tir.ELetRec (fns, body) ->
      let acc =
        List.fold_left
          (fun calls fn -> collect calls fn.Tir.fn_body)
          acc fns
      in
      collect acc body
    | Tir.ECase (_, branches, default) ->
      let acc =
        List.fold_left
          (fun calls branch -> collect calls branch.Tir.br_body)
          acc branches
      in
      Option.fold ~none:acc ~some:(collect acc) default
    | Tir.ESeq (e1, e2) ->
      collect (collect acc e1) e2
    | _ -> acc
  in
  collect SSet.empty expr

(** Tarjan's SCC algorithm, generic over any [name -> successor names] graph.
    Returns the subset of graph nodes that participate in a call-graph cycle:
    an SCC with more than one member, or a singleton with a direct self-edge.
    Both inliner passes (this module's [recursive_candidate_names], keyed off
    [direct_candidate_calls], and [Single_use_inline.run], keyed off its own
    reference-counting scan) need exactly this "which candidates are
    recursive, so exclude them from inlining" computation — only the way the
    [successors] table gets built differs between them. Keep this the single
    implementation: a subtle SCC bug (an off-by-one in [lowlinks], a missed
    self-loop) is easy to introduce and hard to notice in either caller, and
    having two hand-rolled copies is exactly the "same predicate re-derived
    twice, one goes stale" trap this codebase has been bitten by before. *)
let recursive_names_in_graph (successors : (string, SSet.t) Hashtbl.t)
    : SSet.t =
  let indices : (string, int) Hashtbl.t = Hashtbl.create 16 in
  let lowlinks : (string, int) Hashtbl.t = Hashtbl.create 16 in
  let index = ref 0 in
  let stack = ref [] in
  let on_stack = ref SSet.empty in
  let recursive = ref SSet.empty in
  let rec strongconnect name =
    Hashtbl.add indices name !index;
    Hashtbl.add lowlinks name !index;
    incr index;
    stack := name :: !stack;
    on_stack := SSet.add name !on_stack;
    SSet.iter (fun successor ->
      if not (Hashtbl.mem indices successor) then begin
        strongconnect successor;
        let lowlink = min (Hashtbl.find lowlinks name)
            (Hashtbl.find lowlinks successor) in
        Hashtbl.replace lowlinks name lowlink
      end else if SSet.mem successor !on_stack then begin
        let lowlink = min (Hashtbl.find lowlinks name)
            (Hashtbl.find indices successor) in
        Hashtbl.replace lowlinks name lowlink
      end
    ) (Hashtbl.find successors name);
    if Hashtbl.find lowlinks name = Hashtbl.find indices name then begin
      let rec pop_component component =
        match !stack with
        | member :: rest ->
          stack := rest;
          on_stack := SSet.remove member !on_stack;
          let component = SSet.add member component in
          if String.equal member name then component
          else pop_component component
        | [] -> assert false
      in
      let component = pop_component SSet.empty in
      if SSet.cardinal component > 1
         || SSet.mem name (Hashtbl.find successors name) then
        recursive := SSet.union !recursive component
    end
  in
  Hashtbl.iter (fun name _ ->
    if not (Hashtbl.mem indices name) then strongconnect name
  ) successors;
  !recursive

(** Return candidates that participate in recursive call-graph SCCs. *)
let recursive_candidate_names (candidates : (string, Tir.fn_def) Hashtbl.t)
    : SSet.t =
  let successors : (string, SSet.t) Hashtbl.t = Hashtbl.create 16 in
  Hashtbl.iter (fun name fn ->
    Hashtbl.add successors name (direct_candidate_calls candidates fn.Tir.fn_body)
  ) candidates;
  recursive_names_in_graph successors

(** Alpha-rename: give each parameter and let-bound variable a fresh name. *)
let gensym =
  let ctr = ref 0 in
  fun prefix -> incr ctr; Printf.sprintf "%s_i%d" prefix !ctr

let add_var_name names var = SSet.add var.Tir.v_name names

let add_atom_name names = function
  | Tir.AVar var -> add_var_name names var
  | Tir.ADefRef def -> SSet.add def.Tir.did_name names
  | Tir.ALit _ -> names

let add_atom_names names atoms =
  List.fold_left add_atom_name names atoms

let rec add_expr_names names = function
  | Tir.EAtom atom -> add_atom_name names atom
  | Tir.EApp (callee, args) ->
    add_atom_names (add_var_name names callee) args
  | Tir.ECallPtr (callee, args) ->
    add_atom_names (add_atom_name names callee) args
  | Tir.ELet (var, rhs, body) ->
    add_expr_names (add_expr_names (add_var_name names var) rhs) body
  | Tir.ELetRec (fns, body) ->
    let names =
      List.fold_left
        (fun names fn ->
          let names = SSet.add fn.Tir.fn_name names in
          List.fold_left add_var_name names fn.Tir.fn_params)
        names fns
    in
    List.fold_left
      (fun names fn -> add_expr_names names fn.Tir.fn_body)
      (add_expr_names names body) fns
  | Tir.ECase (atom, branches, default) ->
    let names = add_atom_name names atom in
    let names =
      List.fold_left
        (fun names branch ->
          let names =
            List.fold_left add_var_name names branch.Tir.br_vars
          in
          add_expr_names names branch.Tir.br_body)
        names branches
    in
    Option.fold ~none:names ~some:(add_expr_names names) default
  | Tir.ETuple atoms
  | Tir.EAlloc (_, atoms)
  | Tir.EStackAlloc (_, atoms) ->
    add_atom_names names atoms
  | Tir.ERecord fields ->
    List.fold_left
      (fun names (_, atom) -> add_atom_name names atom)
      names fields
  | Tir.EField (atom, _) ->
    add_atom_name names atom
  | Tir.EUpdate (atom, fields) ->
    List.fold_left
      (fun names (_, value) -> add_atom_name names value)
      (add_atom_name names atom) fields
  | Tir.EFree atom
  | Tir.EIncRC atom
  | Tir.EDecRC atom
  | Tir.EAtomicIncRC atom
  | Tir.EAtomicDecRC atom ->
    add_atom_name names atom
  | Tir.EReuse (reuse, _, args) ->
    add_atom_names (add_atom_name names reuse) args
  | Tir.EAllocHole (tok, _, args, _) ->
    add_atom_names (match tok with Some a -> add_atom_name names a | None -> names) args
  | Tir.ESetField (o, _, v) -> add_atom_name (add_atom_name names o) v
  | Tir.ESeq (first, second) ->
    add_expr_names (add_expr_names names first) second

(* ── Per-host instance numbers ([Tir_names.fn_local_counters]) ────────────
   [gensym] above numbers every renamed binder of the program in one sequence
   that lasts as long as the process, so an inline into one function
   renumbers the instances in every function processed after it.  With the
   switch on, the number comes from the HOST instead: the top-level function
   the body is being copied into ([with_host]), counted from 1 in each host
   and carried across this pass, [Single_use_inline] and the iterations of
   [Opt.run] ([host_counters], cleared by [reset_host_counters] when a
   module's optimisation starts).  A host's instance names then depend on
   that host and on what is inlined into it, and on nothing else.

   Uniqueness inside the host no longer follows from one global sequence, so
   it is checked: a candidate is skipped while the host already uses that
   spelling ([h_used]: every name of the host's own body and parameters, read
   once when the first inline into it happens, plus every instance minted
   since).  That covers a source name that happens to look like an instance
   ([y_i1]), and an inlined body that already carries instances of its own
   ([x_i3], renamed here to [x_i3_i<n>]). *)
type host = {
  h_name : string;
  h_fn   : Tir.fn_def;
  mutable h_used : SSet.t option;   (* [None] until the first inline *)
}

let host_counters : (string, int) Hashtbl.t = Hashtbl.create 64
let reset_host_counters () = Hashtbl.reset host_counters
let current_host : host option ref = ref None

(** Run [f], which inlines into the top-level function [fd].  Without
    [Tir_names.fn_local_counters] this is [f ()]. *)
let with_host (fd : Tir.fn_def) (f : unit -> 'a) : 'a =
  if not !Tir_names.fn_local_counters then f ()
  else begin
    let saved = !current_host in
    current_host := Some { h_name = fd.Tir.fn_name; h_fn = fd; h_used = None };
    Fun.protect ~finally:(fun () -> current_host := saved) f
  end

let host_used (h : host) : SSet.t =
  match h.h_used with
  | Some s -> s
  | None ->
    let s = List.fold_left add_var_name
        (add_expr_names SSet.empty h.h_fn.Tir.fn_body) h.h_fn.Tir.fn_params in
    h.h_used <- Some s; s

let host_gensym (h : host) (prefix : string) : string =
  let k = 1 + Option.value ~default:0 (Hashtbl.find_opt host_counters h.h_name) in
  Hashtbl.replace host_counters h.h_name k;
  Printf.sprintf "%s_i%d" prefix k

let alpha_rename (params : Tir.var list) (body : Tir.expr)
    : (Tir.var list * Tir.expr) =
  let used_names =
    ref
      (List.fold_left add_var_name
         (add_expr_names SSet.empty body) params)
  in
  let host = !current_host in
  let freshen_name env name =
    let rec choose () =
      match host with
      | None ->
        let candidate = gensym name in
        if SSet.mem candidate !used_names then choose () else candidate
      | Some h ->
        let candidate = host_gensym h name in
        if SSet.mem candidate !used_names || SSet.mem candidate (host_used h)
        then choose ()
        else (h.h_used <- Some (SSet.add candidate (host_used h)); candidate)
    in
    let fresh = choose () in
    used_names := SSet.add fresh !used_names;
    (fresh, SMap.add name fresh env)
  in
  let freshen_var env v =
    let fresh, env = freshen_name env v.Tir.v_name in
    ({ v with Tir.v_name = fresh }, env)
  in
  let freshen_vars env vars =
    let renamed, env =
      List.fold_left
        (fun (renamed, env) var ->
          let var, env = freshen_var env var in
          (var :: renamed, env))
        ([], env) vars
    in
    (List.rev renamed, env)
  in
  let subst_var env v =
    match SMap.find_opt v.Tir.v_name env with
    | Some n -> { v with Tir.v_name = n }
    | None   -> v
  in
  let subst_atom env = function
    | Tir.AVar v -> Tir.AVar (subst_var env v)
    | a          -> a
  in
  let rec subst_expr env = function
    | Tir.EAtom a            -> Tir.EAtom (subst_atom env a)
    | Tir.EApp (f, args)     ->
      Tir.EApp (subst_var env f, List.map (subst_atom env) args)
    | Tir.ECallPtr (f, args) ->
      Tir.ECallPtr (subst_atom env f, List.map (subst_atom env) args)
    | Tir.ELet (v, rhs, body) ->
      let rhs = subst_expr env rhs in
      let v, body_env = freshen_var env v in
      Tir.ELet (v, rhs, subst_expr body_env body)
    | Tir.ELetRec (fns, body) ->
      let fns, recursive_env =
        List.fold_left
          (fun (renamed, env) fn ->
            let fresh, env = freshen_name env fn.Tir.fn_name in
            ({ fn with Tir.fn_name = fresh } :: renamed, env))
          ([], env) fns
      in
      let fns = List.rev fns in
      let fns =
        List.map
          (fun fn ->
            let params, fn_env =
              freshen_vars recursive_env fn.Tir.fn_params
            in
            { fn with
              Tir.fn_params = params;
              fn_body = subst_expr fn_env fn.Tir.fn_body })
          fns
      in
      Tir.ELetRec (fns, subst_expr recursive_env body)
    | Tir.ECase (a, branches, default) ->
      let branches =
        List.map
          (fun branch ->
            let vars, branch_env = freshen_vars env branch.Tir.br_vars in
            { branch with
              Tir.br_vars = vars;
              Tir.br_body = subst_expr branch_env branch.Tir.br_body })
          branches
      in
      Tir.ECase
        (subst_atom env a, branches, Option.map (subst_expr env) default)
    | Tir.ETuple atoms       ->
      Tir.ETuple (List.map (subst_atom env) atoms)
    | Tir.ERecord fields     ->
      Tir.ERecord
        (List.map (fun (k, a) -> (k, subst_atom env a)) fields)
    | Tir.EField (a, f)      -> Tir.EField (subst_atom env a, f)
    | Tir.EUpdate (a, fs)    ->
      Tir.EUpdate
        (subst_atom env a,
         List.map (fun (k, v) -> (k, subst_atom env v)) fs)
    | Tir.EAlloc (ty, args)  ->
      Tir.EAlloc (ty, List.map (subst_atom env) args)
    | Tir.EStackAlloc (ty, args) ->
      Tir.EStackAlloc (ty, List.map (subst_atom env) args)
    | Tir.EFree a            -> Tir.EFree (subst_atom env a)
    | Tir.EIncRC a           -> Tir.EIncRC (subst_atom env a)
    | Tir.EDecRC a           -> Tir.EDecRC (subst_atom env a)
    | Tir.EAtomicIncRC a     -> Tir.EAtomicIncRC (subst_atom env a)
    | Tir.EAtomicDecRC a     -> Tir.EAtomicDecRC (subst_atom env a)
    | Tir.EReuse (a, ty, args) ->
      Tir.EReuse
        (subst_atom env a, ty, List.map (subst_atom env) args)
    | Tir.EAllocHole (tok, ty, args, hole) ->
      Tir.EAllocHole (Option.map (subst_atom env) tok, ty,
                      List.map (subst_atom env) args, hole)
    | Tir.ESetField (o, i, v) ->
      Tir.ESetField (subst_atom env o, i, subst_atom env v)
    | Tir.ESeq (e1, e2)      ->
      let e1 = subst_expr env e1 in
      let e2 = subst_expr env e2 in
      Tir.ESeq (e1, e2)
  in
  let params, env = freshen_vars SMap.empty params in
  (params, subst_expr env body)

(** Substitute parameters for call arguments, wrapped in ANF lets. *)
let subst_args ?(fn_name="?") params args body =
  if List.length params <> List.length args then
    failwith (Printf.sprintf
      "inline: arity mismatch in '%s': %d params vs %d args"
      fn_name (List.length params) (List.length args));
  List.fold_right2 (fun param arg acc ->
    Tir.ELet (param, Tir.EAtom arg, acc)
  ) params args body

let expand_call (fd : Tir.fn_def) args =
  if List.length fd.Tir.fn_params <> List.length args then None
  else
    let (new_params, new_body) =
      alpha_rename fd.Tir.fn_params fd.Tir.fn_body
    in
    if List.length new_params <> List.length args then
      failwith (Printf.sprintf
        "inline: alpha_rename changed arity for '%s': %d params -> %d new_params vs %d args"
        fd.Tir.fn_name (List.length fd.Tir.fn_params)
        (List.length new_params) (List.length args));
    Some (subst_args ~fn_name:fd.Tir.fn_name new_params args new_body)

(** The names a function body refers to without binding them: for a
    top-level function, the module functions, externs and builtins it calls
    or mentions.  [alpha_rename] freshens a body's own binders; these it
    cannot touch, because they must keep meaning the global. *)
let free_names (fd : Tir.fn_def) : SSet.t =
  let acc = ref SSet.empty in
  let use bound name = if not (SSet.mem name bound) then acc := SSet.add name !acc in
  let atom bound = function Tir.AVar v -> use bound v.Tir.v_name | _ -> () in
  let atoms bound = List.iter (atom bound) in
  let add_vars bound vs = List.fold_left (fun s (v : Tir.var) -> SSet.add v.Tir.v_name s) bound vs in
  let rec go bound = function
    | Tir.EAtom a | Tir.EField (a, _) | Tir.EFree a | Tir.EIncRC a | Tir.EDecRC a
    | Tir.EAtomicIncRC a | Tir.EAtomicDecRC a -> atom bound a
    | Tir.EApp (f, args) -> use bound f.Tir.v_name; atoms bound args
    | Tir.ECallPtr (f, args) -> atom bound f; atoms bound args
    | Tir.ELet (v, rhs, body) -> go bound rhs; go (SSet.add v.Tir.v_name bound) body
    | Tir.ELetRec (fns, body) ->
      let bound = List.fold_left (fun s (f : Tir.fn_def) -> SSet.add f.Tir.fn_name s) bound fns in
      List.iter (fun (f : Tir.fn_def) -> go (add_vars bound f.Tir.fn_params) f.Tir.fn_body) fns;
      go bound body
    | Tir.ECase (a, branches, default) ->
      atom bound a;
      List.iter (fun (b : Tir.branch) -> go (add_vars bound b.Tir.br_vars) b.Tir.br_body) branches;
      Option.iter (go bound) default
    | Tir.ETuple xs | Tir.EAlloc (_, xs) | Tir.EStackAlloc (_, xs) -> atoms bound xs
    | Tir.ERecord fs -> atoms bound (List.map snd fs)
    | Tir.EUpdate (a, fs) -> atom bound a; atoms bound (List.map snd fs)
    | Tir.EReuse (a, _, xs) -> atom bound a; atoms bound xs
    | Tir.EAllocHole (tok, _, xs, _) -> Option.iter (atom bound) tok; atoms bound xs
    | Tir.ESetField (o, _, v) -> atom bound o; atom bound v
    | Tir.ESeq (a, b) -> go bound a; go bound b
  in
  go (add_vars SSet.empty fd.Tir.fn_params) fd.Tir.fn_body;
  !acc

(** [bound]: the names bound at this point of the caller (its parameters, and
    the lets, branch binders and local functions in scope).  A call is not
    inlined when the callee refers, by name, to something the caller binds
    there: TIR names are not distinct local and global identifiers, so the
    callee's [f] would mean the caller's [f] once inlined.  Renaming the
    callee's own binders ([alpha_rename]) cannot repair that.  This is
    [Single_use_inline]'s capture guard, applied to the general inliner,
    which had none: a lambda calling a top-level [f], inlined into a
    [List.map] clone whose callback parameter is [f], called the callback
    instead (compiled-only wrong value,
    specs/progress/2026-10-11-inline-capture-guard.md).  The guard is
    lexical; [Single_use_inline]'s comment explains why that is enough. *)
let inline_expr ~changed ?(bound = SSet.empty) (fn_env : (string, Tir.fn_def) Hashtbl.t)
    (free : (string, SSet.t) Hashtbl.t) : Tir.expr -> Tir.expr =
  let add_vars bound vs = List.fold_left (fun s (v : Tir.var) -> SSet.add v.Tir.v_name s) bound vs in
  let captures bound name =
    match Hashtbl.find_opt free name with
    | Some names -> not (SSet.is_empty (SSet.inter bound names))
    | None -> false in
  let rec go bound = function
    | Tir.EApp (f, args) ->
      (match Hashtbl.find_opt fn_env f.Tir.v_name with
       | Some fd when not (SSet.mem f.Tir.v_name bound) && not (captures bound f.Tir.v_name) ->
         (match expand_call fd args with
          | Some inlined ->
            changed := true;
            inlined
          | None -> Tir.EApp (f, args))
       | _ -> Tir.EApp (f, args))
    | Tir.ELet (v, rhs, body) -> Tir.ELet (v, go bound rhs, go (SSet.add v.Tir.v_name bound) body)
    | Tir.ELetRec (fns, body) ->
      let bound = List.fold_left (fun s (f : Tir.fn_def) -> SSet.add f.Tir.fn_name s) bound fns in
      Tir.ELetRec (List.map (fun fd ->
        { fd with Tir.fn_body = go (add_vars bound fd.Tir.fn_params) fd.Tir.fn_body }) fns,
        go bound body)
    | Tir.ECase (a, branches, default) ->
      Tir.ECase (a,
        List.map (fun b -> { b with Tir.br_body = go (add_vars bound b.Tir.br_vars) b.Tir.br_body })
          branches,
        Option.map (go bound) default)
    | Tir.ESeq (e1, e2) -> Tir.ESeq (go bound e1, go bound e2)
    | other -> other
  in
  go bound

(** Every name [e] calls directly ([EApp]), nested functions included, each
    once. *)
let called_names (e : Tir.expr) : string list =
  let seen : (string, unit) Hashtbl.t = Hashtbl.create 16 in
  let acc = ref [] in
  let rec go = function
    | Tir.EApp (f, _) ->
      let n = f.Tir.v_name in
      if not (Hashtbl.mem seen n) then (Hashtbl.replace seen n (); acc := n :: !acc)
    | Tir.ELet (_, a, b) | Tir.ESeq (a, b) -> go a; go b
    | Tir.ELetRec (fns, b) ->
      List.iter (fun (f : Tir.fn_def) -> go f.Tir.fn_body) fns; go b
    | Tir.ECase (_, branches, default) ->
      List.iter (fun (b : Tir.branch) -> go b.Tir.br_body) branches;
      Option.iter go default
    | _ -> ()
  in
  go e;
  !acc

(* What a round asks of each function, kept between rounds ([Fn_memo]). *)
let memo_small : bool Fn_memo.t = Fn_memo.create ()
let memo_pure : bool Fn_memo.t = Fn_memo.create ()
let memo_calls : string list Fn_memo.t = Fn_memo.create ()
let memo_free : SSet.t Fn_memo.t = Fn_memo.create ()

(** At most [inline_size_threshold] nodes. *)
let is_small =
  Fn_memo.get memo_small (fun fd -> node_count fd.Tir.fn_body <= inline_size_threshold)

(** [Purity.is_pure] of the body. *)
let has_pure_body = Fn_memo.get memo_pure (fun fd -> Purity.is_pure fd.Tir.fn_body)

let run ~changed (m : Tir.tir_module) : Tir.tir_module =
  let fn_env : (string, Tir.fn_def) Hashtbl.t = Hashtbl.create 16 in
  List.iter (fun fd ->
    (* Hot Code Reload: a reloadable (boundary) function must never be inlined,
       or its call sites would be fixed into callers and could not be swapped. *)
    let is_reloadable = never_inline fd.Tir.fn_name in
    (* Expose the checked FP32 map to Native_map_inline even when the wrapper
       has several callers. Its mismatch arm releases the callback after
       Perceus, so the ordinary purity check excludes it. *)
    let exposes_native_map = fd.Tir.fn_name = "Gpu.map2" in
    if is_small fd && not is_reloadable && (exposes_native_map || has_pure_body fd) then
      Hashtbl.add fn_env fd.Tir.fn_name fd
  ) m.Tir.tm_fns;
  let recursive = recursive_candidate_names fn_env in
  SSet.iter (Hashtbl.remove fn_env) recursive;
  let free = Hashtbl.create (Hashtbl.length fn_env) in
  Hashtbl.iter (fun name fd ->
      Hashtbl.replace free name (Fn_memo.get memo_free free_names fd)) fn_env;
  (* [inline_expr] rewrites nothing but calls of a name in [fn_env], so a
     function with no such call is returned as it is. *)
  let one (fd : Tir.fn_def) =
    Reuse_probe.fn_ "rewrite" ~facts:(fun () ->
        Reuse_probe.S (string_of_int (Option.value ~default:0 (Hashtbl.find_opt host_counters fd.Tir.fn_name)))
        :: Reuse_probe.per_name fd (fun n -> match Hashtbl.find_opt fn_env n with
            | Some g -> [ Reuse_probe.F g ] | None -> [])) (fun fd ->
    let calls = Fn_memo.get memo_calls (fun fd -> called_names fd.Tir.fn_body) fd in
    if not (List.exists (Hashtbl.mem fn_env) calls) then fd
    else
      with_host fd @@ fun () ->
      let bound =
        List.fold_left (fun s (v : Tir.var) -> SSet.add v.Tir.v_name s) SSet.empty fd.Tir.fn_params in
      let c = ref false in
      let body = inline_expr ~changed:c ~bound fn_env free fd.Tir.fn_body in
      if !c then (changed := true; { fd with Tir.fn_body = body }) else fd) fd
  in
  { m with Tir.tm_fns = List.map one m.Tir.tm_fns }
