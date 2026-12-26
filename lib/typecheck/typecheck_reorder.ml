(** Declaration dependency ordering — the pass that reorders each maximal
    contiguous run of top-level [DFn] declarations so a function is checked
    after the siblings it calls, and the analogous run-level ordering for
    [DMod] declarations.

    [dependency_order_dfn_run], [module_refs_in_decls],
    [unqualified_module_deps], [dependency_order_dmod_run] and [reorder_decls].
    Lifted verbatim out of [Typecheck] on 2026-08-27 (Target B, task B1); the
    band depends on no name defined elsewhere in [Typecheck], in either
    direction — only on the [Ast] and [StringSet] aliases that
    [Typecheck_types] carries.

    [include], not [open], at the call site: only [include] re-exports these
    names as part of [Typecheck]'s own surface, and consumers reach them
    through [let open] and through aliases (Tc., TC., T.) that no grep can
    see. *)

include Typecheck_types

(* Reorder each maximal contiguous run of top-level function declarations so a
   function is checked AFTER the sibling functions it calls (callee-before-caller,
   i.e. dependency order).  This lets a caller observe a callee's fully-inferred,
   generalized type rather than a pass-1 monomorphic placeholder.  Using the
   placeholder leaks an unresolved/over-generalized type variable into the
   caller — and because `generalize` copies the type with fresh refs, a later
   reconciliation can no longer reach it.  The leak miscompiles at runtime: a
   polymorphic list is reference-counted differently than its concrete instance,
   producing a use-after-free.

   Safety: only DFn decls are moved, and only relative to one another within a
   maximal contiguous run, so non-DFn decls (DLet, DType, …) keep their
   positions and any dependency on a module-level value/type is preserved.
   Runs containing duplicate function names (default-argument wrappers, which
   the checker requires to be processed full-arity-first) are left untouched.
   Cycles (mutual recursion) are tolerated by a DFS post-order that keeps SCC
   members grouped and relies on the pass-1 placeholder for the cyclic edges. *)
let dependency_order_dfn_run (run : Ast.decl list) : Ast.decl list =
  let info =
    List.filter_map (function
      | Ast.DFn (d, sp) -> Some (d.Ast.fn_name.txt, (d, sp))
      | _ -> None) run
  in
  let names = List.map fst info in
  let has_dup =
    let seen = ref StringSet.empty and dup = ref false in
    List.iter (fun n ->
        if StringSet.mem n !seen then dup := true else seen := StringSet.add n !seen)
      names;
    !dup
  in
  if has_dup then run
  else begin
    let name_set = List.fold_left (fun s n -> StringSet.add n s) StringSet.empty names in
    let by_name : (string, Ast.fn_def * Ast.span) Hashtbl.t = Hashtbl.create 16 in
    List.iter (fun (n, ds) -> Hashtbl.replace by_name n ds) info;
    (* Map a body reference to a local fn name.  A BARE name matches directly; a
       DOTTED name (`App.id`, produced by desugar's [qualify_module_refs] for an
       intra-nested-module reference) is mapped by its suffix after the last `.` —
       so a nested-module call to a sibling `id` is recognised as a dependency on
       the local `id`, and [dependency_order_dfn_run] orders the helper BEFORE its
       caller.  Without this, a forward reference (`fn attack() do need_str(id(x))`
       defined ABOVE `fn id`) left `App.id`'s prebind pinned to the caller's
       decoupled use, and the qualified-prebind reconciliation (see the DFn branch
       of [check_decl]) ran too late to un-erase the already-checked caller. *)
    let local_of n =
      if StringSet.mem n name_set then Some n
      else match String.rindex_opt n '.' with
        | Some i ->
          let suffix = String.sub n (i + 1) (String.length n - i - 1) in
          if StringSet.mem suffix name_set then Some suffix else None
        | None -> None
    in
    (* The function a `~dl"..."` literal was moved to (`$dl<n>`, written by
       [Desugar.dl_literal_call]) names no relation function, but its check
       reads every `<name>_relation` in scope ([Typecheck.check_dl_literal]),
       and reads it as declared only once that function has been checked: its
       annotation is a qualified type, which the pass-1 prebind declines.  So
       it depends on all of them. *)
    let is_dl_once n =
      let short = match String.rindex_opt n '.' with
        | Some i -> String.sub n (i + 1) (String.length n - i - 1)
        | None -> n in
      String.length short > 3 && String.sub short 0 3 = "$dl" in
    let relation_fns =
      List.filter (fun n ->
          let k = String.length n and suffix = "_relation" in
          let j = String.length suffix in
          k > j && String.sub n (k - j) j = suffix) names in
    let deps_of (d : Ast.fn_def) =
      let read =
        List.concat_map (fun (c : Ast.fn_clause) -> free_vars_expr [] c.Ast.fc_body)
          d.Ast.fn_clauses
        |> List.filter_map local_of
        |> List.filter (fun n -> n <> d.Ast.fn_name.txt)
      in
      if is_dl_once d.Ast.fn_name.txt then relation_fns @ read else read
    in
    let visited : (string, unit) Hashtbl.t = Hashtbl.create 16 in
    let out = ref [] in
    let rec visit name =
      if not (Hashtbl.mem visited name) then begin
        Hashtbl.replace visited name ();
        match Hashtbl.find_opt by_name name with
        | Some (d, sp) -> List.iter visit (deps_of d); out := Ast.DFn (d, sp) :: !out
        | None -> ()
      end
    in
    List.iter (fun n -> visit n) names;
    List.rev !out
  end

(* ── Dependency-ordered checking of sibling modules ──────────────────────────
   specs/plans/audits/2026-12-21-typecheck-order-audit.md (E2) and
   specs/progress/2026-12-22-typecheck-dependency-order-default.md (A9).

   Sibling modules are checked one strongly connected group at a time, groups
   in dependency order, over the COMPLETE reference graph (built at the end of
   [dependency_order_dmod_run]).  Pass 1 pre-binds every unannotated public fn
   to a level-0 placeholder, so a caller checked before the definition cannot
   generalise over it; at each group's boundary every placeholder of the group
   is unified with one instance of the scheme its definition was given (the
   group is a monomorphic binding group, as in Hindley-Milner), the group's
   exported schemes are closed, and stale qualified placeholder keys are
   dropped ([Typecheck.close_dep_group]).

   MARCH_TC_ORDER_TRACE=FILE  append one tab-separated line per event to FILE
                         (prebinds, the order chosen, groups of more than one
                         module, placeholders linked before their definition,
                         reconciliations, schemes closed, stale keys dropped,
                         and every public fn's final scheme).  A diagnostic
                         aid; it changes nothing that is checked. *)
let order_trace_file () =
  match Sys.getenv_opt "MARCH_TC_ORDER_TRACE" with
  | Some "" | None -> None
  | Some f -> Some f

(* The unit being checked (the entry module's name), so trace lines of the
   stdlib's own check and of the user program can be told apart. *)
let order_trace_unit = ref ""

let order_trace (fields : string list) =
  match order_trace_file () with
  | None -> ()
  | Some f ->
    (try
       let oc = open_out_gen [ Open_append; Open_creat; Open_wronly ] 0o644 f in
       output_string oc (String.concat "\t" (!order_trace_unit :: fields));
       output_char oc '\n';
       close_out oc
     with Sys_error _ -> ())

(* A pass-1 placeholder: the single [Mono (TVar _)] an unannotated public fn
   is pre-bound to under its qualified name. *)
type order_placeholder = {
  ph_qname : string;
  ph_owner : string;            (* the module prefix it was pre-bound under *)
  ph_var   : ty;
  ph_span  : Ast.span;
  mutable ph_fixed_by : string option;
}

(* Every placeholder of the unit, newest first. *)
let order_placeholders : order_placeholder list ref = ref []
(* Placeholders by the bare fn name (last segment of the qualified name), to
   find a stale key's placeholder without scanning them all. *)
let order_ph_by_short : (string, order_placeholder list) Hashtbl.t = Hashtbl.create 64
(* Placeholders not yet seen linked; only kept while tracing. *)
let order_active : order_placeholder list ref = ref []
(* Every pre-bound public fn's qualified name, annotated ones included; only
   filled while tracing. *)
let order_prebound : string list ref = ref []

let reset_order_audit ~unit_name =
  order_trace_unit := unit_name;
  order_placeholders := [];
  Hashtbl.reset order_ph_by_short;
  order_active := [];
  order_prebound := []

let short_of_qname q =
  match String.rindex_opt q '.' with
  | Some i -> String.sub q (i + 1) (String.length q - i - 1)
  | None -> q

let register_order_placeholder ~qname ~owner ~span (tv : ty) =
  let p = { ph_qname = qname; ph_owner = owner; ph_var = tv; ph_span = span;
            ph_fixed_by = None } in
  order_placeholders := p :: !order_placeholders;
  let short = short_of_qname qname in
  Hashtbl.replace order_ph_by_short short
    (p :: Option.value ~default:[] (Hashtbl.find_opt order_ph_by_short short));
  if order_trace_file () <> None then begin
    order_active := p :: !order_active;
    order_prebound := qname :: !order_prebound;
    order_trace [ "prebind"; qname; owner; "placeholder" ]
  end

(* Called after each declaration is checked: every placeholder that became
   [Link]ed since the previous call was fixed by a use site in the declaration
   just checked ([by]).  A use that only links ANOTHER variable to the
   placeholder (passing `M.f` around without calling it) leaves it [Unbound]
   and is not seen. *)
let scan_order_placeholders ~by =
  if !order_active <> [] then
    order_active := List.filter (fun p ->
        match p.ph_var with
        | TVar { contents = Link _ } ->
          p.ph_fixed_by <- Some by;
          order_trace [ "fixed"; p.ph_qname; p.ph_owner; by ];
          false
        | _ -> true) !order_active

(* The groups the last [reorder_decls] call chose, read by
   [Typecheck.check_decls_with_callarity] straight after the call:
   (module name, group id, is the group's last module in checking order,
   the group's members). *)
let last_dep_groups : (string * int * bool * string list) list ref = ref []

(* Collect the set of module-name prefixes referenced (qualified) anywhere in a
   list of declarations: qualified function/value uses ("Mod.f"), qualified
   constructors ("Mod.Ctor") and qualified type names ("Mod.T").  Used to order
   sibling modules so a module is checked AFTER the modules it depends on.

   With [~within] (the sibling-module names), each reference records only the
   LONGEST of its prefixes that is in [within] — the module that owns the name —
   rather than every prefix.  Without it, every dotted prefix is returned. *)
let module_refs_in_decls ?within ?(deep = false) (decls : Ast.decl list) : StringSet.t =
  let acc = ref StringSet.empty in
  (* [deep] (the audit's complete graph only): `alias Long.Mod, as: M` makes
     `M.f` a reference to `Long.Mod.f`. *)
  let aliases = ref [] in
  let add0 (s : string) =
    (* Consider EVERY dotted prefix, not just the first segment: a sibling
       module can itself have a dotted name (`mod Depot.Schema`), so a
       reference "Depot.Schema.define" depends on "Depot.Schema", not only
       on "Depot" (often an empty namespace container).  First-segment-only
       extraction left dotted siblings unordered relative to their callers,
       and every caller then unified against one shared pass-1 Mono
       placeholder — the first call site pinned the parameter types for all
       the others.

       But keep only the longest prefix that names a sibling.  Recording all
       of them made "App.Config.port" depend on a root module literally named
       `App` as well as on `App.Config`.  A root module typically reaches
       every other module, so that false edge sent the ordering DFS from
       `App.Repo` through `App` to `App.Repo`'s own callers, which were then
       emitted (and checked) before `App.Repo` — the same placeholder pinning
       as above (forgepm's `forge test` build, after `Config` became
       `Forgepm.Config`). *)
    let rec go i found =
      match String.index_from_opt s i '.' with
      | Some j when j > 0 ->
        let p = String.sub s 0 j in
        (match within with
         | None -> acc := StringSet.add p !acc; go (j + 1) found
         | Some names ->
           go (j + 1) (if StringSet.mem p names then Some p else found))
      | _ -> found
    in
    match go 0 None with
    | Some p -> acc := StringSet.add p !acc
    | None -> ()
  in
  let add (s : string) =
    add0 s;
    List.iter (fun (short, full) ->
        let n = String.length short in
        if String.length s > n && String.sub s 0 n = short && s.[n] = '.' then
          add0 (full ^ String.sub s n (String.length s - n)))
      !aliases
  in
  let rec ty (t : Ast.ty) =
    match t with
    | Ast.TyCon (n, args) -> add n.Ast.txt; List.iter ty args
    | Ast.TyVar _ | Ast.TyNat _ -> ()
    | Ast.TyArrow (a, b) -> ty a; ty b
    | Ast.TyTuple ts -> List.iter ty ts
    | Ast.TyRecord flds -> List.iter (fun (_, t) -> ty t) flds
    | Ast.TyLinear (_, t) | Ast.TyScoped t | Ast.TyNeeds (t, _) -> ty t
    | Ast.TyNatOp (_, a, b) -> ty a; ty b
    | Ast.TyChan (a, b) -> add a.Ast.txt; add b.Ast.txt
    | Ast.TyRefine (base, _, _) -> ty base
  in
  let oty = function Some t -> ty t | None -> () in
  let param (p : Ast.param) = oty p.Ast.param_ty in
  let rec ex (e : Ast.expr) =
    match e with
    | Ast.EVar n -> add n.Ast.txt
    | Ast.ELit _ | Ast.EHole _ | Ast.EResultRef _ | Ast.EDbg (None, _) -> ()
    | Ast.EDbg (Some i, _) -> ex i
    | Ast.EApp (f, args, _) -> ex f; List.iter ex args
    | Ast.ECon (n, args, _) -> add n.Ast.txt; List.iter ex args
    | Ast.ELam (ps, b, _) -> List.iter param ps; ex b
    | Ast.EBlock (es, _) -> List.iter ex es
    | Ast.ELet (b, _) -> ex b.Ast.bind_expr
    | Ast.EMatch (s, brs, _) ->
      ex s;
      List.iter (fun (br : Ast.branch) ->
          (match br.Ast.branch_guard with Some g -> ex g | None -> ());
          ex br.Ast.branch_body) brs
    | Ast.ETuple (es, _) -> List.iter ex es
    | Ast.ERecord (fs, _) -> List.iter (fun (_, e) -> ex e) fs
    | Ast.ERecordUpdate (b, fs, _) -> ex b; List.iter (fun (_, e) -> ex e) fs
    | Ast.EField (e, _, _) -> ex e
    | Ast.EIf (c, t, f, _) -> ex c; ex t; ex f
    | Ast.ERestrict (es, b, _) -> List.iter ex es; ex b
    | Ast.EMock (es, h, b, _) -> List.iter ex (es @ [ h ]); ex b
    | Ast.ECond (arms, _) -> List.iter (fun (c, b) -> ex c; ex b) arms
    | Ast.EAnnot (e, t, _) -> ex e; ty t
    | Ast.EAtom (_, args, _) -> List.iter ex args
    | Ast.ESend (a, b, _) -> ex a; ex b
    | Ast.ESpawn (e, _) -> ex e
    | Ast.ELetFn (_, ps, rt, b, _) -> List.iter param ps; oty rt; ex b
    | Ast.ELetQ (_, r, c, _) | Ast.ELetStar (_, r, c, _) -> ex r; ex c
    | Ast.EPipe (l, r, _) -> ex l; ex r
    | Ast.EAssert (e, _) -> ex e
    | Ast.ESigil (_, c, _) -> ex c
    | Ast.ERefineMsg (c, _, _) -> ex c
    | Ast.EProof (p, _) -> List.iter ex (Ast.proof_children p)
  in
  let fn_param (fp : Ast.fn_param) =
    match fp with
    | Ast.FPNamed p -> oty p.Ast.param_ty
    | Ast.FPDefault (p, _) -> oty p.Ast.param_ty
    | Ast.FPPat _ -> ()
  in
  let fn_def (def : Ast.fn_def) =
    oty def.Ast.fn_ret_ty;
    List.iter (fun (c : Ast.fn_clause) ->
        List.iter fn_param c.Ast.fc_params;
        (match c.Ast.fc_guard with Some g -> ex g | None -> ());
        ex c.Ast.fc_body) def.Ast.fn_clauses
  in
  let rec collect_aliases ds =
    List.iter (function
        | Ast.DAlias (a, _) ->
          aliases :=
            (a.Ast.alias_name.Ast.txt,
             String.concat "." (List.map (fun (n : Ast.name) -> n.Ast.txt) a.Ast.alias_path))
            :: !aliases
        | Ast.DMod (_, _, inner, _) -> collect_aliases inner
        | _ -> ()) ds
  in
  if deep then collect_aliases decls;
  let rec decl (d : Ast.decl) =
    match d with
    | Ast.DFn (def, _) -> fn_def def
    | Ast.DLet (_, b, _) -> ex b.Ast.bind_expr
    | Ast.DType (_, _, _, td, _)
    | Ast.DAlwaysLinearType (_, _, _, _, td, _) ->
      (match td with
       | Ast.TDAlias (t, _) -> ty t
       | Ast.TDRecord flds -> List.iter (fun (f : Ast.field) -> ty f.Ast.fld_ty) flds
       | Ast.TDVariant vs ->
         List.iter (fun (v : Ast.variant) -> List.iter ty v.Ast.var_args) vs)
    (* The forms below hold code too, and today's ordering never reads them
       (a finding of the audit); only the complete graph does. *)
    | Ast.DActor (_, _, a, _) when deep ->
      ex a.Ast.actor_init;
      List.iter (fun (h : Ast.actor_handler) -> ex h.Ast.ah_body)
        (Ast.actor_body_handlers a)
    | Ast.DImpl (idef, _) when deep ->
      List.iter (fun (_, fd) -> fn_def fd) idef.Ast.impl_methods
    | Ast.DInterface (idef, _) when deep ->
      List.iter (fun (m : Ast.method_decl) ->
          match m.Ast.md_default with Some e -> ex e | None -> ())
        idef.Ast.iface_methods
    | Ast.DApp (a, _) when deep ->
      ex a.Ast.app_body;
      Option.iter ex a.Ast.app_on_start;
      Option.iter ex a.Ast.app_on_stop
    | Ast.DTest (t, _) when deep -> ex t.Ast.test_body
    | Ast.DDescribe (_, inner, _) when deep -> List.iter decl inner
    | (Ast.DSetup (e, _) | Ast.DSetupAll (e, _)) when deep -> ex e
    | Ast.DMod (_, _, inner, _) when deep -> List.iter decl inner
    | _ -> ()
  in
  List.iter decl decls;
  !acc

(* Collect the sibling modules a module depends on through UNQUALIFIED type and
   constructor references (`List(Block)`, `Heading(..)`, `match .. Heading(x) ->`).
   [module_refs_in_decls] only sees qualified `Mod.x` references, so a module that
   uses another module's variant type or constructors by their bare name records
   no dependency and may be ordered — and therefore checked — before the defining
   module.  At that point the bare names are not yet exported into the outer
   scope, so the reference fails ("I cannot find `Block`").  Each bare type/ctor
   name is resolved to its owning sibling through the supplied owner maps.  Unlike
   pre-binding the bare names eagerly, fixing the ORDER keeps each constructor's
   resolved type identical to the single-entry (forge test) build, so it cannot
   perturb the constructor tags assigned during lowering. *)
let unqualified_module_deps
    ~(type_owner : (string, string) Hashtbl.t)
    ~(ctor_owner : (string, string) Hashtbl.t)
    (decls : Ast.decl list) : StringSet.t =
  let acc = ref StringSet.empty in
  let bare n = not (String.contains n '.') in
  let add tbl n =
    if bare n then
      match Hashtbl.find_opt tbl n with
      | Some m -> acc := StringSet.add m !acc
      | None -> ()
  in
  let rec ty (t : Ast.ty) =
    match t with
    | Ast.TyCon (n, args) -> add type_owner n.Ast.txt; List.iter ty args
    | Ast.TyArrow (a, b) -> ty a; ty b
    | Ast.TyTuple ts -> List.iter ty ts
    | Ast.TyRecord flds -> List.iter (fun (_, t) -> ty t) flds
    | Ast.TyLinear (_, t) | Ast.TyScoped t | Ast.TyNeeds (t, _) -> ty t
    | Ast.TyNatOp (_, a, b) -> ty a; ty b
    | Ast.TyVar _ | Ast.TyNat _ | Ast.TyChan _ -> ()
    | Ast.TyRefine (base, _, _) -> ty base
  in
  let oty = function Some t -> ty t | None -> () in
  let rec pat (p : Ast.pattern) =
    match p with
    | Ast.PatCon (n, ps) -> add ctor_owner n.Ast.txt; List.iter pat ps
    | Ast.PatAtom (_, ps, _) -> List.iter pat ps
    | Ast.PatTuple (ps, _) -> List.iter pat ps
    | Ast.PatRecord (fs, _) -> List.iter (fun (_, p) -> pat p) fs
    | Ast.PatAs (p, _, _) -> pat p
    | Ast.PatOr (ps, _) -> List.iter pat ps
    | Ast.PatWild _ | Ast.PatVar _ | Ast.PatLit _ -> ()
  in
  let param (p : Ast.param) = oty p.Ast.param_ty in
  let fn_param (fp : Ast.fn_param) =
    match fp with
    | Ast.FPNamed p -> param p
    | Ast.FPDefault (p, _) -> param p
    | Ast.FPPat pp -> pat pp
  in
  let rec ex (e : Ast.expr) =
    match e with
    | Ast.ECon (n, args, _) -> add ctor_owner n.Ast.txt; List.iter ex args
    | Ast.EVar _ | Ast.ELit _ | Ast.EHole _ | Ast.EResultRef _
    | Ast.EDbg (None, _) -> ()
    | Ast.EDbg (Some i, _) -> ex i
    | Ast.EApp (f, args, _) -> ex f; List.iter ex args
    | Ast.ELam (ps, b, _) -> List.iter param ps; ex b
    | Ast.EBlock (es, _) -> List.iter ex es
    | Ast.ELet (b, _) -> pat b.Ast.bind_pat; ex b.Ast.bind_expr
    | Ast.EMatch (s, brs, _) ->
      ex s;
      List.iter (fun (br : Ast.branch) ->
          pat br.Ast.branch_pat;
          (match br.Ast.branch_guard with Some g -> ex g | None -> ());
          ex br.Ast.branch_body) brs
    | Ast.ETuple (es, _) -> List.iter ex es
    | Ast.ERecord (fs, _) -> List.iter (fun (_, e) -> ex e) fs
    | Ast.ERecordUpdate (b, fs, _) -> ex b; List.iter (fun (_, e) -> ex e) fs
    | Ast.EField (e, _, _) -> ex e
    | Ast.EIf (c, t, f, _) -> ex c; ex t; ex f
    | Ast.ERestrict (es, b, _) -> List.iter ex es; ex b
    | Ast.EMock (es, h, b, _) -> List.iter ex (es @ [ h ]); ex b
    | Ast.ECond (arms, _) -> List.iter (fun (c, b) -> ex c; ex b) arms
    | Ast.EAnnot (e, t, _) -> ex e; ty t
    | Ast.EAtom (_, args, _) -> List.iter ex args
    | Ast.ESend (a, b, _) -> ex a; ex b
    | Ast.ESpawn (e, _) -> ex e
    | Ast.ELetFn (_, ps, rt, b, _) -> List.iter param ps; oty rt; ex b
    | Ast.ELetQ (_, r, c, _) | Ast.ELetStar (_, r, c, _) -> ex r; ex c
    | Ast.EPipe (l, r, _) -> ex l; ex r
    | Ast.EAssert (e, _) -> ex e
    | Ast.ESigil (_, c, _) -> ex c
    | Ast.ERefineMsg (c, _, _) -> ex c
    | Ast.EProof (p, _) -> List.iter ex (Ast.proof_children p)
  in
  let decl (d : Ast.decl) =
    match d with
    | Ast.DFn (def, _) ->
      oty def.Ast.fn_ret_ty;
      List.iter (fun (c : Ast.fn_clause) ->
          List.iter fn_param c.Ast.fc_params;
          (match c.Ast.fc_guard with Some g -> ex g | None -> ());
          ex c.Ast.fc_body) def.Ast.fn_clauses
    | Ast.DLet (_, b, _) -> pat b.Ast.bind_pat; ex b.Ast.bind_expr
    | Ast.DType (_, _, _, td, _)
    | Ast.DAlwaysLinearType (_, _, _, _, td, _) ->
      (match td with
       | Ast.TDAlias (t, _) -> ty t
       | Ast.TDRecord flds -> List.iter (fun (f : Ast.field) -> ty f.Ast.fld_ty) flds
       | Ast.TDVariant vs ->
         List.iter (fun (v : Ast.variant) -> List.iter ty v.Ast.var_args) vs)
    | _ -> ()
  in
  List.iter decl decls;
  !acc

(* Reorder a maximal run of sibling module declarations so a module is checked
   AFTER the sibling modules it references.  Same rationale as the function-level
   ordering: a caller module that is checked before a callee module sees the
   callee's qualified names as pass-1 placeholders, leaking an unresolved type
   variable that later miscompiles into a use-after-free.  Auto-discovered
   project modules are otherwise ordered by a namespace-depth heuristic that does
   not reflect actual dependencies, so flat (single-segment) module sets end up
   alphabetical. *)
let dependency_order_dmod_run (run : Ast.decl list) : Ast.decl list =
  let info =
    List.filter_map (function
      | Ast.DMod (n, _, decls, _) as dm -> Some (n.Ast.txt, (decls, dm))
      | _ -> None) run
  in
  let names = List.map fst info in
  let has_dup =
    let seen = ref StringSet.empty and dup = ref false in
    List.iter (fun n ->
        if StringSet.mem n !seen then dup := true else seen := StringSet.add n !seen)
      names;
    !dup
  in
  if has_dup then begin
    if Sys.getenv_opt "MARCH_DEBUG_ORDER" <> None then
      Printf.eprintf "[order] has_dup=true, skipping reorder of %d-mod run: %s\n%!"
        (List.length names) (String.concat "," names);
    run
  end
  else begin
    let name_set = List.fold_left (fun s n -> StringSet.add n s) StringSet.empty names in
    let by_name : (string, Ast.decl list * Ast.decl) Hashtbl.t = Hashtbl.create 16 in
    List.iter (fun (n, ds) -> Hashtbl.replace by_name n ds) info;
    (* Map each public type / constructor name to the sibling module that defines
       it, so a module referencing them UNQUALIFIED records a dependency on the
       definer (see [unqualified_module_deps]). *)
    let type_owner : (string, string) Hashtbl.t = Hashtbl.create 64 in
    let ctor_owner : (string, string) Hashtbl.t = Hashtbl.create 64 in
    List.iter (fun (modname, (decls, _)) ->
        List.iter (function
          | Ast.DType (Ast.Public, tname, _, td, _)
          | Ast.DAlwaysLinearType (_, Ast.Public, tname, _, td, _) ->
            if not (Hashtbl.mem type_owner tname.Ast.txt) then
              Hashtbl.replace type_owner tname.Ast.txt modname;
            (match td with
             | Ast.TDVariant vs ->
               List.iter (fun (v : Ast.variant) ->
                   if v.Ast.var_vis = Ast.Public
                      && not (Hashtbl.mem ctor_owner v.Ast.var_name.Ast.txt) then
                     Hashtbl.replace ctor_owner v.Ast.var_name.Ast.txt modname) vs
             | _ -> ())
          | _ -> ()) decls
      ) info;
    (* [hard_deps] (unqualified bare ctor/type refs) are a correctness
       requirement: a bare name is only visible in [env] once the defining
       sibling's DMod has actually been processed by [check_decl] (its ctors
       are exported at that point — see the [new_ctors]/[qual_ctors] merge in
       the [DMod] case of [check_decl]).  There is no pass-1 placeholder for
       bare ctor names the way there is for qualified "Mod.fn" names, so
       violating a hard dependency is a hard failure ("I cannot find
       `Ctor`"), not just an imprecise type.
       [module_refs_in_decls] (qualified "Mod.fn"/"Mod.Ctor" refs) is only a
       precision nicety: those names ARE pre-bound as pass-1 placeholders
       regardless of order (see [prebind_mod_members]), so ordering by them
       just avoids callers unifying against a still-generalizing Mono
       placeholder — never required for resolution to succeed.
       Sibling modules commonly form real reference cycles through qualified
       calls (e.g. a facade module delegating to an internal one, which in
       turn bare-pattern-matches a type owned by the facade's module). A
       single DFS over the union of both kinds of edges lets a soft
       (qualified) cycle silently reorder a hard (bare) dependency the wrong
       way — whichever edge the traversal happens to reach the ancestor
       through "wins", independent of which one is actually load-bearing.
       So: compute the preferred order via the existing combined-edge DFS
       (unchanged — this is what every existing case, including cycle-free
       ones, already relies on for precision), then verify it against the
       hard edges ALONE.  If it already satisfies every hard edge (the
       common case: no hard/soft cycle exists) return it unchanged.  Only
       when a hard edge is actually violated do we recompute a corrected
       order via Kahn's algorithm restricted to hard edges, using the
       preferred order purely as a tie-break — this guarantees every hard
       dependency is satisfied while still respecting the soft-edge
       preference everywhere it doesn't conflict. *)
    let hard_deps_of decls = unqualified_module_deps ~type_owner ~ctor_owner decls in
    (* `import Sibling` / `use Sibling` edges.  The importer depends on the
       sibling whether or not it then writes a qualified `Sibling.f`; with no
       edge, a BARE import of a sibling declared later left the importer
       checked first, before the sibling's members and capabilities were
       known, so capability Check 4 had nothing to look up and silently never
       fired (specs/progress/2026-09-28-check4-importee-declared-later.md).

       An import edge is added only when it lies on no cycle of the graph
       made of every edge (reference, bare-type/ctor, and ALL import edges).
       Mutually importing modules therefore keep exactly the order they had
       before this edge existed, and a module that imports an EARLIER sibling
       is already visited after it, so the only order that changes is an
       acyclic import of a later sibling. *)
    let base_deps : (string, StringSet.t) Hashtbl.t = Hashtbl.create 16 in
    List.iter (fun (modname, (decls, _)) ->
        Hashtbl.replace base_deps modname
          (StringSet.remove modname
             (StringSet.inter name_set
                (StringSet.union (module_refs_in_decls ~within:name_set decls)
                   (hard_deps_of decls)))))
      info;
    let import_deps : (string, StringSet.t) Hashtbl.t = Hashtbl.create 16 in
    List.iter (fun (modname, (decls, _)) ->
        let targets = List.fold_left (fun acc d -> match d with
            | Ast.DUse (ud, _) ->
              let target =
                String.concat "." (List.map (fun (n : Ast.name) -> n.Ast.txt) ud.Ast.use_path) in
              if StringSet.mem target name_set && target <> modname
              then StringSet.add target acc else acc
            | _ -> acc) StringSet.empty decls in
        Hashtbl.replace import_deps modname targets)
      info;
    let succ tbl n = Option.value ~default:StringSet.empty (Hashtbl.find_opt tbl n) in
    let reaches src dst =
      let seen = Hashtbl.create 16 in
      let rec go n =
        n = dst
        || (not (Hashtbl.mem seen n)
            && (Hashtbl.replace seen n ();
                StringSet.exists go
                  (StringSet.union (succ base_deps n) (succ import_deps n))))
      in
      go src
    in
    List.iter (fun (modname, _) ->
        let acyclic =
          StringSet.filter (fun t -> not (reaches t modname)) (succ import_deps modname) in
        Hashtbl.replace base_deps modname (StringSet.union (succ base_deps modname) acyclic))
      info;
    let visited : (string, unit) Hashtbl.t = Hashtbl.create 16 in
    let out = ref [] in
    let dbg = Sys.getenv_opt "MARCH_DEBUG_ORDER" <> None in
    let rec visit name =
      if not (Hashtbl.mem visited name) then begin
        Hashtbl.replace visited name ();
        match Hashtbl.find_opt by_name name with
        | Some (decls, dm) ->
          ignore decls;
          let deps =
            Option.value ~default:StringSet.empty (Hashtbl.find_opt base_deps name)
          in
          if dbg then
            Printf.eprintf "[order] visit %s deps=[%s]\n%!" name
              (String.concat "," (StringSet.elements deps));
          StringSet.iter visit deps;
          out := dm :: !out
        | None -> ()
      end
    in
    List.iter (fun n -> visit n) names;
    let preferred = List.rev !out in
    (* Hard-dependency graph, restricted to sibling names, self-edges removed. *)
    let hard_graph : (string, StringSet.t) Hashtbl.t = Hashtbl.create 16 in
    List.iter (fun (modname, (decls, _)) ->
        let deps = StringSet.remove modname (StringSet.inter name_set (hard_deps_of decls)) in
        Hashtbl.replace hard_graph modname deps)
      info;
    let pos : (string, int) Hashtbl.t = Hashtbl.create 16 in
    List.iteri (fun i d -> match d with
        | Ast.DMod (n, _, _, _) -> Hashtbl.replace pos n.Ast.txt i
        | _ -> ())
      preferred;
    let satisfies_hard_deps order =
      let p = Hashtbl.create 16 in
      List.iteri (fun i n -> Hashtbl.replace p n i) order;
      List.for_all (fun n ->
          let deps = Option.value ~default:StringSet.empty (Hashtbl.find_opt hard_graph n) in
          StringSet.for_all (fun d ->
              match Hashtbl.find_opt p d, Hashtbl.find_opt p n with
              | Some pd, Some pn -> pd < pn
              | _ -> true)
            deps)
        names
    in
    let preferred_names =
      List.filter_map (function Ast.DMod (n, _, _, _) -> Some n.Ast.txt | _ -> None) preferred
    in
    let final =
      if satisfies_hard_deps preferred_names then preferred
      else begin
        if dbg then
          Printf.eprintf
            "[order] hard-dependency violation in combined order — falling back to \
             hard-edge Kahn's-algorithm order for: %s\n%!"
            (String.concat "," preferred_names);
        (* Kahn's algorithm over [hard_graph], breaking ties by [pos]
           (the combined-edge DFS's preferred order) so behavior stays as
           close to the previous output as the hard constraints allow. *)
        let in_degree : (string, int) Hashtbl.t = Hashtbl.create 16 in
        let enables : (string, string list) Hashtbl.t = Hashtbl.create 16 in
        List.iter (fun n ->
            let deps = Option.value ~default:StringSet.empty (Hashtbl.find_opt hard_graph n) in
            Hashtbl.replace in_degree n (StringSet.cardinal deps);
            StringSet.iter (fun d ->
                Hashtbl.replace enables d (n :: Option.value ~default:[] (Hashtbl.find_opt enables d)))
              deps)
          names;
        let ready = ref (List.filter (fun n -> Hashtbl.find in_degree n = 0) names) in
        let by_pos a b =
          compare (Option.value ~default:max_int (Hashtbl.find_opt pos a))
                  (Option.value ~default:max_int (Hashtbl.find_opt pos b))
        in
        let corrected = ref [] in
        let remaining = ref (List.length names) in
        while !remaining > 0 do
          match List.sort by_pos !ready with
          | [] ->
            (* Genuine hard cycle: no way to satisfy every constraint.
               Emit whatever is left in preferred order (best effort,
               matches the previous behavior for irreducible cycles). *)
            List.iter (fun n ->
                if not (List.mem n !corrected) then corrected := n :: !corrected)
              preferred_names;
            remaining := 0
          | n :: _ ->
            ready := List.filter (fun x -> x <> n) !ready;
            corrected := n :: !corrected;
            decr remaining;
            List.iter (fun dependent ->
                let d = Hashtbl.find in_degree dependent - 1 in
                Hashtbl.replace in_degree dependent d;
                if d = 0 then ready := dependent :: !ready)
              (Option.value ~default:[] (Hashtbl.find_opt enables n))
        done;
        (* [corrected] was built by prepending as each node finished, so its
           head is the LAST node processed — reverse to restore the actual
           topological (processing) order before mapping back to decls. *)
        List.map (fun n -> snd (Hashtbl.find by_name n)) (List.rev !corrected)
      end
    in
    if dbg then
      Printf.eprintf "[order] final order (%d mods): %s\n%!"
        (List.length final)
        (String.concat ","
           (List.filter_map (function Ast.DMod (n, _, _, _) -> Some n.Ast.txt | _ -> None) final));
    (* [final] (the reference DFS, corrected by Kahn over the bare-name edges
       when it violates one) is not the checking order: it is the tie-break
       below, and the order of the modules inside one group, where it puts a
       module that bare-names another's type or constructor after it whenever
       the group allows that.

       The checking order: the complete graph (the edges above, EVERY import
       edge, cyclic ones included, and the qualified references of every
       declaration form and of nested modules, with aliases expanded), its
       strongly connected groups, groups in dependency order.  The edges the
       DFS reads miss references inside impls, actor handlers, nested
       modules, tests and through aliases, and the Kahn fallback put a cycle
       of bare-name users after the modules that call them; either left a
       caller checked against a callee's pass-1 placeholder (E2 audit, root
       causes 1 and 3). *)
    begin
      let full : (string, StringSet.t) Hashtbl.t = Hashtbl.create 16 in
      List.iter (fun (modname, (decls, _)) ->
          let deep = module_refs_in_decls ~within:name_set ~deep:true decls in
          let imports_deep =
            let rec go acc ds = List.fold_left (fun acc d -> match d with
                | Ast.DUse (ud, _) ->
                  let segs = List.map (fun (n : Ast.name) -> n.Ast.txt) ud.Ast.use_path in
                  (* the longest prefix of the path that is a sibling *)
                  let rec longest best pre = function
                    | [] -> best
                    | x :: rest ->
                      let p = if pre = "" then x else pre ^ "." ^ x in
                      longest (if StringSet.mem p name_set then Some p else best) p rest
                  in
                  (match longest None "" segs with
                   | Some t -> StringSet.add t acc | None -> acc)
                | Ast.DMod (_, _, inner, _) -> go acc inner
                | _ -> acc) acc ds in
            go StringSet.empty decls in
          Hashtbl.replace full modname
            (StringSet.remove modname
               (StringSet.inter name_set
                  (StringSet.union (StringSet.union deep imports_deep)
                     (StringSet.union (succ base_deps modname) (succ import_deps modname))))))
        info;
      let final_names =
        List.filter_map (function Ast.DMod (n, _, _, _) -> Some n.Ast.txt | _ -> None) final in
      let fpos : (string, int) Hashtbl.t = Hashtbl.create 16 in
      List.iteri (fun i n -> Hashtbl.replace fpos n i) final_names;
      (* Tarjan *)
      let index = Hashtbl.create 16 and low = Hashtbl.create 16 in
      let on_stack = Hashtbl.create 16 and stack = ref [] and next = ref 0 in
      let comp_of : (string, int) Hashtbl.t = Hashtbl.create 16 in
      let comps = ref [] and ncomp = ref 0 in
      let rec strong v =
        Hashtbl.replace index v !next; Hashtbl.replace low v !next; incr next;
        stack := v :: !stack; Hashtbl.replace on_stack v ();
        StringSet.iter (fun w ->
            if not (Hashtbl.mem index w) then begin
              strong w;
              Hashtbl.replace low v (min (Hashtbl.find low v) (Hashtbl.find low w))
            end else if Hashtbl.mem on_stack w then
              Hashtbl.replace low v (min (Hashtbl.find low v) (Hashtbl.find index w)))
          (succ full v);
        if Hashtbl.find low v = Hashtbl.find index v then begin
          let id = !ncomp in incr ncomp;
          let rec pop acc = match !stack with
            | w :: rest ->
              stack := rest; Hashtbl.remove on_stack w; Hashtbl.replace comp_of w id;
              if w = v then w :: acc else pop (w :: acc)
            | [] -> acc in
          let members =
            List.sort (fun a b -> compare (Hashtbl.find fpos a) (Hashtbl.find fpos b)) (pop []) in
          comps := (id, members) :: !comps
        end
      in
      List.iter (fun n -> if not (Hashtbl.mem index n) then strong n) final_names;
      let comps = !comps in
      (* Kahn over the condensation; among ready groups, the one whose first
         module comes earliest in today's order, so the new order stays as
         close to today's as the graph allows. *)
      let comp_deps id members =
        List.fold_left (fun acc m ->
            StringSet.fold (fun d acc ->
                let c = Hashtbl.find comp_of d in
                if c <> id && not (List.mem c acc) then c :: acc else acc)
              (succ full m) acc) [] members in
      let indeg = Hashtbl.create 16 and users = Hashtbl.create 16 in
      List.iter (fun (id, members) ->
          let ds = comp_deps id members in
          Hashtbl.replace indeg id (List.length ds);
          List.iter (fun d ->
              Hashtbl.replace users d (id :: Option.value ~default:[] (Hashtbl.find_opt users d)))
            ds) comps;
      let key (_, members) = Hashtbl.find fpos (List.hd members) in
      let ready = ref (List.filter (fun (id, _) -> Hashtbl.find indeg id = 0) comps) in
      let ordered = ref [] in
      while !ready <> [] do
        let sorted = List.sort (fun a b -> compare (key a) (key b)) !ready in
        let ((id, _) as c) = List.hd sorted in
        ready := List.tl sorted;
        ordered := c :: !ordered;
        List.iter (fun u ->
            let d = Hashtbl.find indeg u - 1 in
            Hashtbl.replace indeg u d;
            if d = 0 then ready := List.find (fun (i, _) -> i = u) comps :: !ready)
          (Option.value ~default:[] (Hashtbl.find_opt users id))
      done;
      let ordered = List.rev !ordered in
      let dep_names = List.concat_map snd ordered in
      List.iter (fun (id, members) ->
          if List.length members > 1 then
            order_trace [ "group"; string_of_int id; String.concat "," members ])
        ordered;
      if final_names <> dep_names then begin
        order_trace [ "order-dfs"; String.concat "," final_names ];
        order_trace [ "order-dep"; String.concat "," dep_names ]
      end;
      if dbg then
        Printf.eprintf "[order] dependency order (%d mods): %s\n%!"
          (List.length dep_names) (String.concat "," dep_names);
      let base = List.length !last_dep_groups in
      List.iter (fun (id, members) ->
          let last = List.nth members (List.length members - 1) in
          List.iter (fun m ->
              last_dep_groups := (m, base + id, m = last, members) :: !last_dep_groups)
            members)
        ordered;
      List.map (fun n -> snd (Hashtbl.find by_name n)) dep_names
    end
  end

(* Reorder both function runs (by call dependency) and module runs (by module
   dependency) within [decls], leaving every other declaration in place.

   A type declaration does not end a function run: types are registered
   before any function is checked (a function may use a type declared below
   it), so a [DType] between two functions orders nothing.  Ending the run
   there checked a caller above the type against the pass-1 placeholder of a
   callee below it, and the caller was generalized over that placeholder: in
   stdlib/presence.march, [entry_count] (above [type PresenceState]) calling
   [list_len_pr] (below it) got the type [PresenceEntry -> b], so
   [let s : String = Presence.entry_count(e)] type-checked and the REPL
   printed its Int result as a tagged word.  The run's type declarations are
   moved to its front, in their own order, and its functions follow in
   dependency order. *)
let reorder_decls (decls : Ast.decl list) : Ast.decl list =
  let is_dfn = function Ast.DFn _ -> true | _ -> false in
  let is_dtype = function
    | Ast.DType _ | Ast.DAlwaysLinearType _ -> true
    | _ -> false in
  let is_dmod = function Ast.DMod _ -> true | _ -> false in
  let take pred ds =
    let rec go acc = function
      | x :: xs when pred x -> go (x :: acc) xs
      | rest -> (List.rev acc, rest)
    in
    go [] ds
  in
  let rec go = function
    | [] -> []
    | d :: _ as ds when is_dfn d ->
      let run, rest = take (fun d -> is_dfn d || is_dtype d) ds in
      (* Trailing types belong to whatever follows, not to this run. *)
      let rec drop_trailing_types = function
        | [] -> ([], [])
        | x :: xs ->
          let (kept, trail) = drop_trailing_types xs in
          if kept = [] && is_dtype x then ([], x :: trail) else (x :: kept, trail)
      in
      let run, trail = drop_trailing_types run in
      let types = List.filter is_dtype run in
      let fns = List.filter is_dfn run in
      types @ dependency_order_dfn_run fns @ go (trail @ rest)
    | d :: _ as ds when is_dmod d ->
      let run, rest = take is_dmod ds in
      dependency_order_dmod_run run @ go rest
    | d :: rest -> d :: go rest
  in
  last_dep_groups := [];
  go decls
