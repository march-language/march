(** Run-time check of a module's own path-scoped [needs] (ocap design §4,
    specs/progress/2026-11-12-path-scope-not-checked-at-wrappers.md).

    A module's [needs] limits the module's own operations, the ones it
    performs through the stdlib included.  The compiler proves the literal
    paths ([Typecheck_caps] [literal_path_uses]); a computed one is checked
    here, where it is used, without a frame: in a module whose own [needs]
    scopes the capability (and grants no unscoped declaration covering it),
    each call of a path entry point ([March_caps.Path_ops.entries]:
    [File.read(p)], [File.copy(a, b)], ...) whose path argument is not a
    string literal becomes

    {v
      do
        let $mp0 = <arg 0>          -- every argument, in order
        ...
        match Authority.check_module("<Mod>", "<its needs>", "<kind>", $mp<i>) do
        Err($me) -> Err($me)
        Ok(_) -> File.read($mp0, ...)
        end
      end
    v}

    one [check_module] per computed path argument.  Every path entry point
    returns [Result(_, CapError)], so the refusal is the operation's own
    [Err], with [ByModNeeds("<Mod>")] as its limit.  The arguments are
    bound first so each is evaluated once, in order, as before.

    Not rewritten: the module whose [needs] line IS the launch request,
    already in force (the module declaring the entry [main] when [main] has
    no [needs] clause, or the entry file's top module when there is no
    [main]), and a module with no scoped path
    declaration (the common case, which this leaves physically unchanged).
    The call sites are the ones the literal check reads, by the same
    spelling: [File.read] / [Mod.fn] as written. *)

open March_ast.Ast

let path_kinds = [ "IO.FileRead"; "IO.FileWrite" ]

(* Whether the module's own declarations covering [kind] are all scoped
   (and there is one): then a computed path of that kind is judged. *)
let scoped_for (declared : (string * string option) list) (kind : string) : bool =
  let relevant =
    List.filter (fun (d, _) -> March_caps.Cap_lattice.cap_subsumes d kind) declared
  in
  relevant <> [] && List.for_all (fun (_, sc) -> sc <> None) relevant

let callee (f : expr) : (string * (int * string) list) option =
  let look q = Option.map snd (List.assoc_opt q March_caps.Path_ops.entries) |> Option.map (fun ps -> (q, ps)) in
  match f with
  | EVar fn -> look fn.txt
  | EField (EVar m, fn, _) | EField (ECon (m, [], _), fn, _) -> look (m.txt ^ "." ^ fn.txt)
  | _ -> None

let is_literal = function ELit (LitString _, _) -> true | _ -> false

let rewrite_decls ~(mod_name : string) (decls : decl list) : decl list =
  let entries = March_ast.Cap_request.needs_of decls in
  let declared =
    List.map (fun (p, sc) -> (String.concat "." (List.map (fun (n : name) -> n.txt) p), sc)) entries
  in
  if not (List.exists (scoped_for declared) path_kinds) then decls
  else begin
    let text, _ = March_ast.Cap_request.request_of_entries entries in
    let k = ref 0 in
    let fresh (sp : span) = incr k; { sp with end_col = sp.end_col + 2000 + !k } in
    let str s sp = ELit (LitString s, fresh sp) in
    let guard (f : expr) (args : expr list) (sp : span) (ps : (int * string) list) : expr =
      let judged =
        List.filter (fun (i, kind) ->
            scoped_for declared kind
            && (match List.nth_opt args i with Some a -> not (is_literal a) | None -> false))
          ps
      in
      if judged = [] then EApp (f, args, sp)
      else begin
        let n = !k in
        let vars = List.mapi (fun i _ -> Printf.sprintf "$mp%d_%d" n i) args in
        let var v = EVar { txt = v; span = fresh sp } in
        let lets =
          List.map2 (fun v a ->
              ELet ({ bind_pat = PatVar { txt = v; span = fresh sp }; bind_ty = None;
                      bind_lin = Unrestricted; bind_expr = a }, fresh sp))
            vars args
        in
        let call = EApp (f, List.map var vars, sp) in
        let body =
          List.fold_right (fun (i, kind) inner ->
              let e = Printf.sprintf "$me%d_%d" n i in
              let check =
                EApp (EVar { txt = "Authority.check_module"; span = fresh sp },
                      [ str mod_name sp; str text sp; str kind sp; var (List.nth vars i) ], fresh sp)
              in
              EMatch (check,
                      [ { branch_pat = PatCon ({ txt = "Err"; span = fresh sp }, [ PatVar { txt = e; span = fresh sp } ]);
                          branch_guard = None;
                          branch_body = ECon ({ txt = "Err"; span = fresh sp }, [ var e ], fresh sp) };
                        { branch_pat = PatCon ({ txt = "Ok"; span = fresh sp }, [ PatWild (fresh sp) ]);
                          branch_guard = None;
                          branch_body = inner } ],
                      fresh sp))
            judged call
        in
        EBlock (lets @ [ body ], fresh sp)
      end
    in
    let rec go (e : expr) : expr =
      match e with
      | EApp (f, args, sp) ->
        let f' = go f and args' = List.map go args in
        (match callee f with
         | Some (_, ps) -> guard f' args' sp ps
         | None -> EApp (f', args', sp))
      | ECon (n, args, sp) -> ECon (n, List.map go args, sp)
      | ELam (ps, body, sp) -> ELam (ps, go body, sp)
      | EBlock (es, sp) -> EBlock (List.map go es, sp)
      | ELet (b, sp) -> ELet ({ b with bind_expr = go b.bind_expr }, sp)
      | EMatch (s, brs, sp) ->
        EMatch (go s, List.map (fun br ->
            { br with branch_guard = Option.map go br.branch_guard; branch_body = go br.branch_body }) brs, sp)
      | ETuple (es, sp) -> ETuple (List.map go es, sp)
      | ERecord (fs, sp) -> ERecord (List.map (fun (n, e) -> (n, go e)) fs, sp)
      | ERecordUpdate (e, fs, sp) -> ERecordUpdate (go e, List.map (fun (n, e) -> (n, go e)) fs, sp)
      | EField (e, n, sp) -> EField (go e, n, sp)
      | EIf (c, t, f, sp) -> EIf (go c, go t, go f, sp)
      | ERestrict (es, b, sp) -> ERestrict (List.map go es, go b, sp)
      | EMock (es, h, b, sp) -> EMock (List.map go es, go h, go b, sp)
      | ECond (arms, sp) -> ECond (List.map (fun (c, b) -> (go c, go b)) arms, sp)
      | EPipe (a, b, sp) -> EPipe (go a, go b, sp)
      | EAnnot (e, t, sp) -> EAnnot (go e, t, sp)
      | EAtom (s, args, sp) -> EAtom (s, List.map go args, sp)
      | ESend (a, b, sp) -> ESend (go a, go b, sp)
      | ESpawn (e, sp) -> ESpawn (go e, sp)
      | ELetFn (n, ps, rt, body, sp) -> ELetFn (n, ps, rt, go body, sp)
      | ELetQ (p, a, b, sp) -> ELetQ (p, go a, go b, sp)
      | ELetStar (p, a, b, sp) -> ELetStar (p, go a, go b, sp)
      | EAssert (e, sp) -> EAssert (go e, sp)
      | e -> e
    in
    let fn_def (fd : fn_def) =
      { fd with fn_clauses = List.map (fun c -> { c with fc_body = go c.fc_body;
                                                          fc_guard = Option.map go c.fc_guard }) fd.fn_clauses }
    in
    let rec decl = function
        | DFn (fd, sp) -> DFn (fn_def fd, sp)
        | DTest (t, sp) -> DTest ({ t with test_body = go t.test_body }, sp)
        | DDescribe (n, inner, sp) -> DDescribe (n, List.map decl inner, sp)
        | DSetup (e, sp) -> DSetup (go e, sp)
        | DSetupAll (e, sp) -> DSetupAll (go e, sp)
        | DApp (a, sp) ->
          DApp ({ a with app_body = go a.app_body; app_on_start = Option.map go a.app_on_start;
                         app_on_stop = Option.map go a.app_on_stop }, sp)
        | DInterface (idef, sp) ->
          DInterface ({ idef with iface_methods =
                                    List.map (fun (m : method_decl) -> { m with md_default = Option.map go m.md_default })
                                      idef.iface_methods }, sp)
        | DLet (v, b, sp) -> DLet (v, { b with bind_expr = go b.bind_expr }, sp)
        | DImpl (idef, sp) ->
          DImpl ({ idef with impl_methods = List.map (fun (n, fd) -> (n, fn_def fd)) idef.impl_methods }, sp)
        | DActor (v, n, a, sp) ->
          let h (h : actor_handler) = { h with ah_body = go h.ah_body } in
          DActor (v, n, { a with actor_init = go a.actor_init;
                                 actor_handlers = List.map h a.actor_handlers;
                                 actor_on_stop = Option.map h a.actor_on_stop }, sp)
        | d -> d
    in
    List.map decl decls
  end

(** [rewrite_decls] for every module of [m] that is not the entry module
    whose [needs] line is the launch request: nested modules at any depth,
    each judged by its own declarations, and [m]'s own top level unless
    [is_entry] and it declares the entry [main] without a [needs] clause.
    [m] itself (physically) when no module has a scoped path declaration. *)
let rewrite_module ~(is_entry : bool) (m : module_) : module_ =
  let launch_module =
    if not is_entry then None
    else
      match March_ast.Cap_request.entry_main m with
      | Some (qname, def, _) when def.fn_needs = None ->
        Some (match String.rindex_opt qname '.' with
            | Some i -> String.sub qname 0 i
            | None -> "")
      | Some _ -> None
      (* no `main` (a test file, a library typechecked on its own): the
         request is the top module's `needs` line *)
      | None -> Some ""
  in
  let rec walk (path : string) (decls : decl list) : decl list =
    let decls =
      List.map (function
          | DMod (n, v, inner, sp) ->
            DMod (n, v, walk (if path = "" then n.txt else path ^ "." ^ n.txt) inner, sp)
          | d -> d)
        decls
    in
    if Some path = launch_module then decls
    else
      (* as a frame names its fn's module: a nested module of the entry
         file by its path below the top ([Inner]), a library's in full *)
      let shown =
        if path = "" then m.mod_name.txt
        else if is_entry then path
        else m.mod_name.txt ^ "." ^ path in
      rewrite_decls ~mod_name:shown decls
  in
  let decls = walk "" m.mod_decls in
  if List.for_all2 ( == ) decls m.mod_decls then m else { m with mod_decls = decls }
