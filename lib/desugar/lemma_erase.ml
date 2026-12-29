(* Lemma erasure (specs/2026-10-29-refinement-reflection-design.md §4.5, I6).

   A `@[lemma]` function is a proof: it never runs.  Every path that turns
   source into something that runs calls this pass after typechecking (the
   refinement checker reads the un-erased program, which it needs for the
   lemma calls).  It depends only on the attribute, never on a proof verdict
   or on z3, so cold and warm builds, with or without a solver, emit the same
   program.

   What it removes:
   - every call of a lemma, replaced by `()` at the call's span (the
     typechecker recorded `Unit` there, which is what lowering reads);
   - every lemma body, replaced by `()`, so a call this pass could not
     resolve still runs nothing;
   - every lemma declaration that nothing refers to any more.

   Name resolution is deliberately conservative (plan ruling 2): this library
   cannot use the refinement checker's resolver, so a call is erased only
   when its name, as spelled (the last segment of a qualified name), is
   bound by nothing but lemma declarations anywhere in the program (stdlib
   included): no other function, `let`, extern, interface method, impl
   method, parameter, pattern or local function of that name, and no builtin
   ([reserved]).  Such a call cannot denote anything but a lemma.  A lemma
   whose name collides with something else keeps its calls (each now runs
   the empty body) and its declaration.  Erasing a call drops its
   arguments, which the refinement checker requires to be terms with no
   effect (`lemma_argument_impure`). *)

open March_ast.Ast

module SS = Set.Make (String)

type env = { erasable : SS.t }

(* SCRATCH: set by the driver under REUSE_PROBE. *)
let probe : (string -> fn_def -> (unit -> fn_def) -> fn_def) ref = ref (fun _ _ f -> f ())
let probe_scan : (string -> fn_def -> (unit -> unit) -> unit) ref = ref (fun _ _ f -> f ())

let is_lemma (fd : fn_def) = List.mem "lemma" fd.fn_attrs

let last_segment (s : string) =
  match String.rindex_opt s '.' with Some i -> String.sub s (i + 1) (String.length s - i - 1) | None -> s

let rec pat_names (acc : SS.t) (p : pattern) : SS.t =
  match p with
  | PatWild _ | PatLit _ -> acc
  | PatVar n -> SS.add n.txt acc
  | PatCon (_, ps) | PatAtom (_, ps, _) | PatTuple (ps, _) | PatOr (ps, _) -> List.fold_left pat_names acc ps
  | PatRecord (fs, _) -> List.fold_left (fun acc (_, p) -> pat_names acc p) acc fs
  | PatAs (p, n, _) -> pat_names (SS.add n.txt acc) p

(* Report to [add] every name the program binds that is not a lemma
   declaration's own: parameters, patterns, `let`s, local and top-level fns,
   methods, externs. *)
let iter_binders (add : string -> unit) (decls : decl list) : unit =
  let rec pat (p : pattern) =
    match p with
    | PatWild _ | PatLit _ -> ()
    | PatVar n -> add n.txt
    | PatCon (_, ps) | PatAtom (_, ps, _) | PatTuple (ps, _) | PatOr (ps, _) -> List.iter pat ps
    | PatRecord (fs, _) -> List.iter (fun (_, p) -> pat p) fs
    | PatAs (p, n, _) -> add n.txt; pat p
  in
  let params (ps : param list) = List.iter (fun (p : param) -> add p.param_name.txt) ps in
  let rec go (e : expr) =
    match e with
    | ELit _ | EVar _ | EHole _ | EResultRef _ | EDbg (None, _) -> ()
    | EApp (f, args, _) -> go f; List.iter go args
    | ECon (_, args, _) | ETuple (args, _) | EAtom (_, args, _) | EBlock (args, _) -> List.iter go args
    | ELam (ps, body, _) -> params ps; go body
    | ELet (b, _) -> pat b.bind_pat; go b.bind_expr
    | ELetFn (n, ps, _, body, _) -> add n.txt; params ps; go body
    | ELetQ (p, a, b, _) | ELetStar (p, a, b, _) -> pat p; go a; go b
    | EMatch (s, brs, _) ->
      go s;
      List.iter
        (fun (br : branch) -> pat br.branch_pat; Option.iter go br.branch_guard; go br.branch_body)
        brs
    | ERecord (fs, _) -> List.iter (fun (_, x) -> go x) fs
    | ERecordUpdate (b, fs, _) -> go b; List.iter (fun (_, x) -> go x) fs
    | EField (x, _, _) | EAnnot (x, _, _) | ESpawn (x, _) | EAssert (x, _) | ESigil (_, x, _) | EDbg (Some x, _) -> go x
    | EIf (c, t, f, _) -> go c; go t; go f
    | ERestrict (es, b, _) -> List.iter go es; go b
    | EMock (es, h, b, _) -> List.iter go es; go h; go b
    | ECond (arms, _) -> List.iter (fun (c, b) -> go c; go b) arms
    | EPipe (a, b, _) | ESend (a, b, _) -> go a; go b
    | ERefineMsg (x, _, _) -> go x
    | EProof (p, _) -> List.iter go (proof_children p)
  in
  let fn (fd : fn_def) =
    List.iter
      (fun (c : fn_clause) ->
        List.iter
          (function
            | FPPat p -> pat p
            | FPNamed p -> add p.param_name.txt
            | FPDefault (p, d) -> add p.param_name.txt; go d)
          c.fc_params;
        Option.iter go c.fc_guard;
        go c.fc_body)
      fd.fn_clauses
  in
  let rec decl (d : decl) =
    match d with
    | DFn (fd, _) -> if not (is_lemma fd) then add fd.fn_name.txt; fn fd
    | DLet (_, b, _) -> pat b.bind_pat; go b.bind_expr
    | DMod (_, _, inner, _) | DDescribe (_, inner, _) -> List.iter decl inner
    | DImpl (idef, _) -> List.iter (fun ((n : name), fd) -> add n.txt; fn fd) idef.impl_methods
    | DInterface (idef, _) ->
      List.iter (fun (m : method_decl) -> add m.md_name.txt; Option.iter go m.md_default) idef.iface_methods
    | DExtern (ext, _) -> List.iter (fun (f : extern_fn) -> add f.ef_name.txt) ext.ext_fns
    | DActor (_, _, a, _) ->
      params a.actor_init_params;
      go a.actor_init;
      let handler (h : actor_handler) = params h.ah_params; go h.ah_body in
      List.iter handler a.actor_handlers;
      Option.iter handler a.actor_on_stop
    | DTest (t, _) -> go t.test_body
    | DSetup (e, _) | DSetupAll (e, _) -> go e
    | DApp (a, _) -> go a.app_body; Option.iter go a.app_on_start; Option.iter go a.app_on_stop
    | _ -> ()
  in
  List.iter decl decls

(* The names of the program's lemmas: at the top level, in modules and
   in describe blocks. *)
let rec lemma_names (acc : SS.t) (decls : decl list) : SS.t =
  List.fold_left
    (fun acc d ->
      match d with
      | DFn (fd, _) when is_lemma fd -> SS.add fd.fn_name.txt acc
      | DMod (_, _, inner, _) | DDescribe (_, inner, _) -> lemma_names acc inner
      | _ -> acc)
    acc decls

(* A lemma name a builtin also spells, bare or as the last segment of a
   qualified builtin (`Supervisor.which_children`; soundness review F2):
   erasure matches a call by its last segment, so such a name is never
   erased. *)
let reserved_by (builtins : string list) : string -> bool =
  let tbl = Hashtbl.create 512 in
  List.iter (fun k -> Hashtbl.replace tbl (last_segment k) ()) builtins;
  Hashtbl.mem tbl

let env_of_decls ?(reserved : string -> bool = fun _ -> false) (decls : decl list) : env =
  let lemmas = lemma_names SS.empty decls in
  (* Only a lemma's name matters here, and a program binds a hundred times as
     many others: strike the taken ones off a small table. *)
  let free : (string, unit) Hashtbl.t = Hashtbl.create 256 in
  SS.iter (fun n -> if not (reserved n) then Hashtbl.replace free n ()) lemmas;
  if Hashtbl.length free > 0 then iter_binders (Hashtbl.remove free) decls;
  { erasable = SS.filter (Hashtbl.mem free) lemmas }

let erasable_call (env : env) (f : expr) =
  match f with EVar n -> SS.mem (last_segment n.txt) env.erasable | _ -> false

let unit_at (sp : span) = ETuple ([], sp)

let rec erase_expr (env : env) (e : expr) : expr =
  let ex = erase_expr env in
  match e with
  | EApp (f, _, sp) when erasable_call env f -> unit_at sp
  | EApp (f, args, sp) -> EApp (ex f, List.map ex args, sp)
  | ELam (ps, body, sp) -> ELam (ps, ex body, sp)
  | EBlock (es, sp) -> EBlock (List.map ex es, sp)
  | ELet (b, sp) -> ELet ({ b with bind_expr = ex b.bind_expr }, sp)
  | ELetFn (n, ps, ret, body, sp) -> ELetFn (n, ps, ret, ex body, sp)
  | ELetQ (p, a, b, sp) -> ELetQ (p, ex a, ex b, sp)
  | ELetStar (p, a, b, sp) -> ELetStar (p, ex a, ex b, sp)
  | EMatch (s, brs, sp) ->
    EMatch
      ( ex s,
        List.map (fun br -> { br with branch_body = ex br.branch_body; branch_guard = Option.map ex br.branch_guard }) brs,
        sp )
  | ECon (n, args, sp) -> ECon (n, List.map ex args, sp)
  | ETuple (es, sp) -> ETuple (List.map ex es, sp)
  | ERecord (fs, sp) -> ERecord (List.map (fun (n, x) -> (n, ex x)) fs, sp)
  | ERecordUpdate (b, fs, sp) -> ERecordUpdate (ex b, List.map (fun (n, x) -> (n, ex x)) fs, sp)
  | EField (x, n, sp) -> EField (ex x, n, sp)
  | EIf (c, t, f, sp) -> EIf (ex c, ex t, ex f, sp)
  | ERestrict (es, b, sp) -> ERestrict (List.map ex es, ex b, sp)
  | EMock (es, h, b, sp) -> EMock (List.map ex es, ex h, ex b, sp)
  | ECond (arms, sp) -> ECond (List.map (fun (c, b) -> (ex c, ex b)) arms, sp)
  | EPipe (l, r, sp) -> EPipe (ex l, ex r, sp)
  | EAnnot (x, t, sp) -> EAnnot (ex x, t, sp)
  | EDbg (Some x, sp) -> EDbg (Some (ex x), sp)
  | ESend (c, m, sp) -> ESend (ex c, ex m, sp)
  | ESpawn (x, sp) -> ESpawn (ex x, sp)
  | EAssert (x, sp) -> EAssert (ex x, sp)
  | EAtom (a, args, sp) -> EAtom (a, List.map ex args, sp)
  | ESigil (s, x, sp) -> ESigil (s, ex x, sp)
  | ERefineMsg (x, msg, sp) -> ERefineMsg (ex x, msg, sp)
  (* Proof hints are ghost: gone before anything runs.  A `with fuel` body is
     ordinary code and stays, as a block. *)
  | EProof (PWithFuel (_, _, body), sp) -> EBlock (List.map ex body, sp)
  | EProof (_, sp) -> unit_at sp
  | ELit _ | EVar _ | EHole _ | EResultRef _ | EDbg (None, _) -> e

let erase_fn env (fd : fn_def) : fn_def =
  !probe "lemma" fd @@ fun () ->
  if is_lemma fd then
    { fd with
      fn_clauses =
        List.map (fun (c : fn_clause) -> { c with fc_guard = None; fc_body = unit_at c.fc_span }) fd.fn_clauses }
  else
    { fd with
      fn_clauses =
        List.map
          (fun (c : fn_clause) ->
            { c with
              fc_body = erase_expr env c.fc_body;
              fc_guard = Option.map (erase_expr env) c.fc_guard;
              fc_params =
                List.map (function FPDefault (p, d) -> FPDefault (p, erase_expr env d) | fp -> fp) c.fc_params })
          fd.fn_clauses }

let rec erase_decls env (decls : decl list) : decl list =
  let ex = erase_expr env in
  let handler (h : actor_handler) = { h with ah_body = ex h.ah_body } in
  List.map
    (fun d ->
      match d with
      | DFn (fd, sp) -> DFn (erase_fn env fd, sp)
      | DLet (v, b, sp) -> DLet (v, { b with bind_expr = ex b.bind_expr }, sp)
      | DMod (n, v, inner, sp) -> DMod (n, v, erase_decls env inner, sp)
      | DDescribe (s, inner, sp) -> DDescribe (s, erase_decls env inner, sp)
      | DImpl (idef, sp) -> DImpl ({ idef with impl_methods = List.map (fun (n, f) -> (n, erase_fn env f)) idef.impl_methods }, sp)
      | DInterface (idef, sp) ->
        DInterface
          ({ idef with iface_methods = List.map (fun m -> { m with md_default = Option.map ex m.md_default }) idef.iface_methods },
           sp)
      | DActor (v, n, a, sp) ->
        DActor
          ( v, n,
            { a with
              actor_init = ex a.actor_init;
              actor_handlers = List.map handler a.actor_handlers;
              actor_on_stop = Option.map handler a.actor_on_stop;
              actor_invariant = Option.map ex a.actor_invariant },
            sp )
      | DTest (t, sp) -> DTest ({ t with test_body = ex t.test_body }, sp)
      | DSetup (e, sp) -> DSetup (ex e, sp)
      | DSetupAll (e, sp) -> DSetupAll (ex e, sp)
      | DApp (a, sp) ->
        DApp
          ({ a with app_body = ex a.app_body; app_on_start = Option.map ex a.app_on_start; app_on_stop = Option.map ex a.app_on_stop },
           sp)
      | _ -> d)
    decls

(* Report to [add] every name an expression of [decls] mentions, as its last segment
   (the spelling [mentions] compares).  One walk, so a caller asking about
   many names pays for the program once: [drop_unreferenced] used to walk
   the whole program per lemma, ~0.35 s of every compile with the stdlib's
   128 lemmas (specs/2026-11-24-stdlib-compile-floor-design.md, Part 1). *)
let iter_mentioned (add : string -> unit) (decls : decl list) : unit =
  let rec ex (e : expr) =
    match e with
    | EVar v -> add (last_segment v.txt)
    | _ -> List.iter ex (children e)
  and children (e : expr) : expr list =
    match e with
    | ELit _ | EVar _ | EHole _ | EResultRef _ | EDbg (None, _) -> []
    | EApp (f, args, _) -> f :: args
    | ECon (_, args, _) | ETuple (args, _) | EAtom (_, args, _) | EBlock (args, _) -> args
    | ELam (_, b, _) | ELetFn (_, _, _, b, _) -> [ b ]
    | ELet (b, _) -> [ b.bind_expr ]
    | ELetQ (_, a, b, _) | ELetStar (_, a, b, _) | EPipe (a, b, _) | ESend (a, b, _) -> [ a; b ]
    | EMatch (s, brs, _) ->
      s :: List.concat_map (fun br -> br.branch_body :: Option.to_list br.branch_guard) brs
    | ERecord (fs, _) -> List.map snd fs
    | ERecordUpdate (b, fs, _) -> b :: List.map snd fs
    | EField (x, _, _) | EAnnot (x, _, _) | ESpawn (x, _) | EAssert (x, _) | ESigil (_, x, _) | EDbg (Some x, _) -> [ x ]
    | EIf (c, t, f, _) -> [ c; t; f ]
    | ERestrict (es, b, _) -> es @ [ b ]
    | EMock (es, h, b, _) -> (es @ [ h ]) @ [ b ]
    | ECond (arms, _) -> List.concat_map (fun (c, b) -> [ c; b ]) arms
    | ERefineMsg (x, _, _) -> [ x ]
    | EProof (p, _) -> proof_children p
  in
  let fn (fd : fn_def) = !probe_scan "mentioned" fd @@ fun () ->
    List.iter
      (fun (c : fn_clause) ->
        ex c.fc_body;
        Option.iter ex c.fc_guard;
        List.iter (function FPDefault (_, d) -> ex d | _ -> ()) c.fc_params)
      fd.fn_clauses
  in
  let rec go decls = List.iter
    (function
      | DFn (fd, _) -> fn fd
      | DLet (_, b, _) -> ex b.bind_expr
      | DMod (_, _, inner, _) | DDescribe (_, inner, _) -> go inner
      | DImpl (idef, _) -> List.iter (fun (_, f) -> fn f) idef.impl_methods
      | DInterface (idef, _) -> List.iter (fun m -> Option.iter ex m.md_default) idef.iface_methods
      | DActor (_, _, a, _) ->
        ex a.actor_init;
        List.iter (fun (h : actor_handler) -> ex h.ah_body; Option.iter ex h.ah_ensures) a.actor_handlers;
        Option.iter (fun (h : actor_handler) -> ex h.ah_body) a.actor_on_stop;
        Option.iter ex a.actor_invariant
      | DTest (t, _) -> ex t.test_body
      | DSetup (e, _) | DSetupAll (e, _) -> ex e
      | DApp (a, _) ->
        ex a.app_body;
        Option.iter ex a.app_on_start;
        Option.iter ex a.app_on_stop
      | _ -> ())
    decls
  in
  go decls

let mentioned_names (decls : decl list) : SS.t =
  let acc = ref SS.empty in
  iter_mentioned (fun n -> acc := SS.add n !acc) decls;
  !acc

(* Does any expression of [decls] still name [n] (as spelled, last segment)? *)
let mentions (n : string) (decls : decl list) : bool =
  let found = ref false in
  iter_mentioned (fun m -> if String.equal m n then found := true) decls;
  !found

let drop_unreferenced (whole : decl list) (decls : decl list) : decl list =
  (* The lemmas nothing names any more. *)
  let unnamed : (string, unit) Hashtbl.t = Hashtbl.create 256 in
  SS.iter (fun n -> Hashtbl.replace unnamed n ()) (lemma_names SS.empty decls);
  if Hashtbl.length unnamed > 0 then iter_mentioned (Hashtbl.remove unnamed) whole;
  let rec drop decls =
    List.filter_map
      (fun d ->
        match d with
        | DFn (fd, _) when is_lemma fd && Hashtbl.mem unnamed fd.fn_name.txt -> None
        (* An impl method's copy for an interface law ([Interface_laws]): only
           its lemmas used it. *)
        | DFn (fd, _) when String.starts_with ~prefix:Interface_laws.copy_prefix fd.fn_name.txt -> None
        (* A hot-reload simulation step ([Desugar_simulation]): logic only, read
           by its lemmas alone, never run. *)
        | DFn (fd, _) when List.mem "hcr_logic" fd.fn_attrs -> None
        | DMod (n, v, inner, sp) -> Some (DMod (n, v, drop inner, sp))
        | DDescribe (s, inner, sp) -> Some (DDescribe (s, drop inner, sp))
        | d -> Some d)
      decls
  in
  drop decls

let erase_module_with (env : env) (decls : decl list) : decl list =
  let erased = erase_decls env decls in
  drop_unreferenced erased erased

let erase_module ?(reserved : string -> bool = fun _ -> false) (decls : decl list) : decl list =
  (* Scoped proofs also occur in modules with no lemma declarations. *)
  erase_module_with (env_of_decls ~reserved decls) decls

(* One declaration at a time (the REPLs): a lemma keeps its declaration, for
   later inputs that call it, but its body becomes `()`, so no call ever runs
   a proof. *)
let blank_lemma_decl (d : decl) : decl =
  match erase_decls { erasable = SS.empty } [d] with
  | [d] -> d
  | _ -> d

(* Every lemma body in [decls] becomes `()`, nested modules included; calls
   and declarations stay (the REPLs, where a later input may call a lemma). *)
let blank_lemmas (decls : decl list) : decl list = erase_decls { erasable = SS.empty } decls
