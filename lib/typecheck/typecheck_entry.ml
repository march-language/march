(** References from a library module to the program's entry module.

    The entry module is the file a program is built from.  The driver loads
    every other module beside it and unwraps the entry's own declarations into
    the program's top level, so no module can name them: `App.bump` in a
    library has nothing to refer to when the program runs.  A library that
    refers to the entry is refused here, at the reference, so that checking,
    running and compiling give one answer.

    This is a walk of the desugared program, not part of inference: what a
    name refers to is decided by the scopes around it.  A name is the entry's
    only when nothing nearer declares it, which is the library module itself,
    the modules around it, its imports and aliases, another loaded module, the
    standard library and the builtins.

    What counts as an entry module ([entries]):
    - the module being checked, when it is a program: it has a `main`, an
      `app` or tests, or it is being built ([building]);
    - in `march check A B ...`, which wraps its files as siblings, each listed
      file with a `main` ([listed_files]), for the modules that it reaches.
    A file with none of these is a library too, and may be in an import cycle
    with other libraries.  So is a test file ([test_file]).

    What counts as a module of that entry's program ([program_references]):
    the ones it uses, directly or through others.  The driver may load more: a
    file beside the entry that has an `impl` or tests is loaded unused, and it
    may be another program or a test that imports this entry's file. *)

module Ast = March_ast.Ast
module Err = March_errors.Errors
module SSet = Set.Make (String)

(** The files named on `march check`'s command line. *)
let listed_files : string list ref = ref []

(** This process builds the module it checks, so the module is an entry even
    without a `main` (a wasm island, a library compiled on its own). *)
let building : bool ref = ref false

type kind = Value | Constructor | Type | Module

type use =
  | Name of kind      (** the name, where it is used *)
  | Import            (** `import App`, `import App.{f}`, `import App.Inner` *)
  | Alias             (** `alias App as A` *)

type reference = {
  r_entry : string;     (** the entry module *)
  r_library : string;   (** the module the reference is in *)
  r_name : string;      (** as written *)
  r_use : use;
  r_span : Ast.span;
}

(** What a list of declarations declares, by namespace. *)
type names = { values : SSet.t; ctors : SSet.t; types : SSet.t; modules : SSet.t }

let no_names = { values = SSet.empty; ctors = SSet.empty; types = SSet.empty; modules = SSet.empty }

let union a b =
  { values = SSet.union a.values b.values; ctors = SSet.union a.ctors b.ctors;
    types = SSet.union a.types b.types; modules = SSet.union a.modules b.modules }

let has names kind n =
  SSet.mem n (match kind with
      | Value -> names.values | Constructor -> names.ctors
      | Type -> names.types | Module -> names.modules)

let declared (decls : Ast.decl list) : names =
  List.fold_left (fun acc (d : Ast.decl) ->
      let value (n : Ast.name) acc = { acc with values = SSet.add n.Ast.txt acc.values }
      and ctor (n : Ast.name) acc = { acc with ctors = SSet.add n.Ast.txt acc.ctors }
      and ty (n : Ast.name) acc = { acc with types = SSet.add n.Ast.txt acc.types } in
      match d with
      | Ast.DFn (fd, _) -> value fd.Ast.fn_name acc
      | Ast.DLet (_, b, _) ->
        List.fold_left (fun acc x -> { acc with values = SSet.add x acc.values }) acc
          (Typecheck_types.free_vars_pattern b.Ast.bind_pat)
      | Ast.DType (_, n, _, td, _) | Ast.DAlwaysLinearType (_, _, n, _, td, _) ->
        let acc = ty n acc in
        (match td with
         | Ast.TDVariant vs -> List.fold_left (fun acc (v : Ast.variant) -> ctor v.Ast.var_name acc) acc vs
         | Ast.TDRecord _ | Ast.TDAlias _ -> acc)
      | Ast.DActor (_, n, a, _) ->
        List.fold_left (fun acc (h : Ast.actor_handler) -> ctor h.Ast.ah_msg acc)
          (ty n (ctor n acc)) a.Ast.actor_handlers
      | Ast.DInterface (i, _) ->
        List.fold_left (fun acc (m : Ast.method_decl) -> value m.Ast.md_name acc)
          (ty i.Ast.iface_name acc) i.Ast.iface_methods
      | Ast.DProtocol (n, _, _) | Ast.DProofCap (n, _, _) -> ty n acc
      | Ast.DExtern (e, _) ->
        List.fold_left (fun acc (f : Ast.extern_fn) -> value f.Ast.ef_name acc) acc e.Ast.ext_fns
      | Ast.DMod (n, _, _, _) -> { acc with modules = SSet.add n.Ast.txt acc.modules }
      | _ -> acc) no_names decls

let is_program (decls : Ast.decl list) : bool =
  List.exists (function
      | Ast.DFn (fd, _) -> List.mem fd.Ast.fn_name.Ast.txt [ "main"; "__app_init__" ]
      | Ast.DApp _ | Ast.DTest _ | Ast.DDescribe _ -> true
      | _ -> false) decls

let has_main (decls : Ast.decl list) : bool =
  List.exists (function
      | Ast.DFn (fd, _) -> List.mem fd.Ast.fn_name.Ast.txt [ "main"; "__app_init__" ]
      | Ast.DApp _ -> true
      | _ -> false) decls

let has_tests (decls : Ast.decl list) : bool =
  List.exists (function Ast.DTest _ | Ast.DDescribe _ -> true | _ -> false) decls

(** Named as `march test` and `forge test` look for test files. *)
let test_file_name f =
  let base = Filename.basename f in
  Filename.check_suffix base ".march"
  && (String.starts_with ~prefix:"test_" base || Filename.check_suffix base "_test.march")

(** A test file is not an entry: a test run puts it under an empty main module
    ([March_driver.Test_program]). *)
let test_file f decls = test_file_name f && has_tests decls && not (has_main decls)

let path_text (path : Ast.name list) = String.concat "." (List.map (fun (n : Ast.name) -> n.Ast.txt) path)

(** [p] is module [m] or something in it. *)
let under m p = p = m || String.starts_with ~prefix:(m ^ ".") p

let head p = match String.index_opt p '.' with Some i -> String.sub p 0 i | None -> p

(** An entry module, and what else a library's names may mean. *)
type program = {
  p_entry : string;
  p_names : names;                       (** what the entry declares *)
  p_tests : bool;                        (** this check is of tests: a library's own tests run too *)
  p_modules : (string * Ast.decl list) list;  (** every other loaded module *)
  p_known : kind -> string -> bool;      (** a builtin or a standard library name *)
}

(** Innermost first in effect: a library module's own names, those of the
    modules around it, and what its imports and aliases bring in. *)
type scope = {
  s_names : names;
  s_imports : string list;     (** modules imported whole *)
  s_blind : bool;              (** an import of the entry was refused: a bare name may be its *)
}

(** [only d]: look inside the declaration [d].  The scopes are those of the
    whole module either way. *)
let references_in ~iter_scoped ?only (p : program) ((library, decls) : string * Ast.decl list) : reference list =
  let found = ref [] in
  let add ?(use = fun k -> Name k) kind (n : Ast.name) =
    found := { r_entry = p.p_entry; r_library = library; r_name = n.Ast.txt; r_use = use kind; r_span = n.Ast.span }
             :: !found in
  let loaded path = under library path || List.exists (fun (m, _) -> under m path) p.p_modules in
  (* The entry's by its module name, or by the name of a module nested in it. *)
  let entry_path scope path =
    let h = head path in
    not (has scope.s_names Module h) && not (loaded path)
    && (under p.p_entry path
        || (has p.p_names Module h && not (p.p_known Module h))) in
  let from_import scope kind n =
    List.exists (fun m ->
        match List.assoc_opt m p.p_modules with
        | Some ds -> has (declared ds) kind n
        | None -> p.p_known kind (m ^ "." ^ n)) scope.s_imports in
  let bare scope kind n =
    has p.p_names kind n && not scope.s_blind && not (has scope.s_names kind n)
    && not (p.p_known kind n) && not (from_import scope kind n) in
  let name scope kind (n : Ast.name) =
    match String.rindex_opt n.Ast.txt '.' with
    | None -> if bare scope kind n.Ast.txt then add kind n
    | Some _ ->
      if entry_path scope n.Ast.txt then add kind n
      else if kind = Constructor then
        (* `Colour.Red`: the constructor by its type. *)
        let h = head n.Ast.txt in
        if not (has scope.s_names Module h) && not (loaded n.Ast.txt) && not (p.p_known Module h)
           && bare scope Type h then add kind n in
  let rec ty scope locals (t : Ast.ty) =
    let go = ty scope locals in
    match t with
    | Ast.TyCon (n, args) -> name scope Type n; List.iter go args
    | Ast.TyVar _ | Ast.TyNat _ -> ()
    | Ast.TyArrow (a, b) | Ast.TyNatOp (_, a, b) -> go a; go b
    | Ast.TyTuple ts -> List.iter go ts
    | Ast.TyRecord fs -> List.iter (fun (_, t) -> go t) fs
    | Ast.TyLinear (_, t) | Ast.TyScoped t | Ast.TyNeeds (t, _) -> go t
    | Ast.TyChan (_, proto) -> name scope Type proto
    | Ast.TyRefine (t, v, e) ->
      go t;
      let binder = match v with Some v -> v.Ast.txt | None -> "_" in
      expr scope (binder :: locals) e
  and pattern scope (pt : Ast.pattern) =
    match pt with
    | Ast.PatCon (n, ps) -> name scope Constructor n; List.iter (pattern scope) ps
    | Ast.PatAtom (_, ps, _) | Ast.PatTuple (ps, _) | Ast.PatOr (ps, _) -> List.iter (pattern scope) ps
    | Ast.PatRecord (fs, _) -> List.iter (fun (_, q) -> pattern scope q) fs
    | Ast.PatAs (q, _, _) -> pattern scope q
    | Ast.PatWild _ | Ast.PatVar _ | Ast.PatLit _ -> ()
  and expr scope locals (e : Ast.expr) =
    let param locals (q : Ast.param) = Option.iter (ty scope locals) q.Ast.param_ty in
    iter_scoped (fun (is_local : string -> bool) (e : Ast.expr) ->
        match e with
        | Ast.EVar n ->
          if String.contains n.Ast.txt '.' || not (is_local n.Ast.txt) then name scope Value n
        | Ast.ECon (n, _, _) -> name scope Constructor n
        | Ast.ELam (ps, _, _) -> List.iter (param locals) ps
        | Ast.ELet (b, _) ->
          pattern scope b.Ast.bind_pat;
          Option.iter (ty scope locals) b.Ast.bind_ty
        | Ast.EMatch (_, bs, _) -> List.iter (fun (b : Ast.branch) -> pattern scope b.Ast.branch_pat) bs
        | Ast.EAnnot (_, t, _) -> ty scope locals t
        | Ast.ELetFn (_, ps, ret, _, _) -> List.iter (param locals) ps; Option.iter (ty scope locals) ret
        | Ast.ELetQ (q, _, _, _) | Ast.ELetStar (q, _, _, _) -> pattern scope q
        | _ -> ()) locals e in
  let bound constraints scope =
    List.iter (fun ((i : Ast.name), tys) -> name scope Type i; List.iter (ty scope []) tys) constraints in
  let caps scope paths =
    List.iter (fun (path : Ast.name list) ->
        match path with
        | [] -> ()
        | first :: _ -> name scope Type { first with Ast.txt = path_text path }) paths in
  let fn scope (fd : Ast.fn_def) =
    List.iter (fun (c : Ast.fn_clause) ->
        let locals = List.concat_map (function
            | Ast.FPPat q -> Typecheck_types.free_vars_pattern q
            | Ast.FPNamed q | Ast.FPDefault (q, _) -> [ q.Ast.param_name.Ast.txt ]) c.Ast.fc_params in
        List.iter (function
            | Ast.FPPat q -> pattern scope q
            | Ast.FPNamed q -> Option.iter (ty scope locals) q.Ast.param_ty
            | Ast.FPDefault (q, e) -> Option.iter (ty scope locals) q.Ast.param_ty; expr scope locals e)
          c.Ast.fc_params;
        Option.iter (ty scope locals) fd.Ast.fn_ret_ty;
        Option.iter (expr scope locals) c.Ast.fc_guard;
        expr scope locals c.Ast.fc_body) fd.Ast.fn_clauses;
    List.iter (fun (_, t) -> ty scope [] t) fd.Ast.fn_bounds;
    Option.iter (fun (ps, _) -> caps scope (List.map fst ps)) fd.Ast.fn_needs in
  let variant_def scope locals = function
    | Ast.TDAlias (t, _) -> ty scope locals t
    | Ast.TDVariant vs -> List.iter (fun (v : Ast.variant) -> List.iter (ty scope locals) v.Ast.var_args) vs
    | Ast.TDRecord fs -> List.iter (fun (f : Ast.field) -> ty scope locals f.Ast.fld_ty) fs in
  let rec protocol scope (s : Ast.protocol_step) =
    match s with
    | Ast.ProtoMsg (_, _, t, _) -> ty scope [] t
    | Ast.ProtoLoop (ss, _) -> List.iter (protocol scope) ss
    | Ast.ProtoChoice (_, bs) -> List.iter (fun (_, ss) -> List.iter (protocol scope) ss) bs
    | Ast.ProtoCrashOr (s, ss, _) -> protocol scope s; List.iter (protocol scope) ss
    | Ast.ProtoStop _ | Ast.ProtoMayCrash _ | Ast.ProtoRoleNeeds _ -> () in
  let actor scope (a : Ast.actor_def) =
    let fields = List.map (fun (f : Ast.field) -> f.Ast.fld_name.Ast.txt) a.Ast.actor_state in
    let params ps = List.map (fun (q : Ast.param) -> q.Ast.param_name.Ast.txt) ps in
    let init = "self" :: params a.Ast.actor_init_params in
    List.iter (fun (f : Ast.field) -> ty scope [] f.Ast.fld_ty) a.Ast.actor_state;
    List.iter (fun (q : Ast.param) -> Option.iter (ty scope []) q.Ast.param_ty) a.Ast.actor_init_params;
    expr scope init a.Ast.actor_init;
    List.iter (fun (h : Ast.actor_handler) ->
        let locals = "state" :: "self" :: params h.Ast.ah_params in
        List.iter (fun (q : Ast.param) -> Option.iter (ty scope locals) q.Ast.param_ty) h.Ast.ah_params;
        Option.iter (expr scope ("old" :: fields @ locals)) h.Ast.ah_ensures;
        expr scope locals h.Ast.ah_body) (Ast.actor_body_handlers a);
    Option.iter (expr scope ("state" :: fields)) a.Ast.actor_invariant;
    Option.iter (fun ((n : Ast.name), e) -> expr scope [ n.Ast.txt ] e) a.Ast.actor_migrate;
    Option.iter (fun (c : Ast.supervise_config) ->
        List.iter (fun (f : Ast.supervise_field) ->
            ty scope [] f.Ast.sf_ty; List.iter (expr scope init) f.Ast.sf_init_args) c.Ast.sc_fields)
      a.Ast.actor_supervise in
  let rec module_ outer (decls : Ast.decl list) =
    let scope =
      List.fold_left (fun scope (d : Ast.decl) ->
          match d with
          | Ast.DUse (u, _) ->
            let path = path_text u.Ast.use_path in
            if entry_path scope path then { scope with s_blind = only = None }
            else
              (match u.Ast.use_sel with
               | Ast.UseAll | Ast.UseSingle | Ast.UseExcept _ ->
                 { scope with s_imports = path :: scope.s_imports }
               | Ast.UseNames ns ->
                 let s = SSet.of_list (List.map (fun (n : Ast.name) -> n.Ast.txt) ns) in
                 { scope with s_names = union scope.s_names { values = s; ctors = s; types = s; modules = s } })
          | Ast.DAlias (a, _) ->
            { scope with s_names =
                union scope.s_names { no_names with modules = SSet.singleton a.Ast.alias_name.Ast.txt } }
          | _ -> scope)
        { outer with s_names = union outer.s_names (declared decls) } decls in
    (* An alias is not in scope of its own path: `alias App.Inner as App`. *)
    let unaliased = { scope with s_names = union outer.s_names (declared decls) } in
    let import use path =
      match path with
      | (first : Ast.name) :: _ ->
        let last : Ast.name = List.nth path (List.length path - 1) in
        let span = { first.Ast.span with Ast.end_line = last.Ast.span.Ast.end_line;
                                         end_col = last.Ast.span.Ast.end_col } in
        let txt = path_text path in
        if entry_path unaliased txt then
          add ~use:(fun _ -> use) Module { Ast.txt; span }
      | [] -> () in
    let wanted d = match only, d with
      | None, _ | _, Ast.DMod _ -> true
      | Some f, d -> f d in
    List.iter (fun (d : Ast.decl) ->
        if wanted d then
        match d with
        | Ast.DUse (u, _) -> import Import u.Ast.use_path
        | Ast.DAlias (a, _) -> import Alias a.Ast.alias_path
        | Ast.DFn (fd, _) -> fn scope fd
        | Ast.DLet (_, b, _) ->
          pattern scope b.Ast.bind_pat;
          Option.iter (ty scope []) b.Ast.bind_ty;
          expr scope [] b.Ast.bind_expr
        | Ast.DType (_, _, ps, td, _) | Ast.DAlwaysLinearType (_, _, _, ps, td, _) ->
          variant_def scope (List.map (fun (n : Ast.name) -> n.Ast.txt) ps) td
        | Ast.DActor (_, _, a, _) -> actor scope a
        | Ast.DProtocol (_, pd, _) -> List.iter (protocol scope) pd.Ast.proto_steps
        | Ast.DMod (_, _, inner, _) -> module_ scope inner
        | Ast.DSig (_, sd, _) -> List.iter (fun (_, t) -> ty scope [] t) sd.Ast.sig_fns
        | Ast.DInterface (i, _) ->
          bound i.Ast.iface_superclasses scope;
          List.iter (fun (m : Ast.method_decl) ->
              ty scope [] m.Ast.md_ty; Option.iter (expr scope []) m.Ast.md_default) i.Ast.iface_methods
        | Ast.DImpl (i, _) ->
          name scope Type i.Ast.impl_iface;
          ty scope [] i.Ast.impl_ty;
          bound i.Ast.impl_constraints scope;
          List.iter (fun (_, t) -> ty scope [] t) i.Ast.impl_assoc_types;
          List.iter (fun (_, fd) -> fn scope fd) i.Ast.impl_methods
        | Ast.DExtern (e, _) ->
          List.iter (fun (f : Ast.extern_fn) ->
              List.iter (fun (_, t) -> ty scope [] t) f.Ast.ef_params; ty scope [] f.Ast.ef_ret_ty) e.Ast.ext_fns
        | Ast.DNeeds (ps, _) -> caps scope (List.map fst ps)
        (* A library's tests run only where the program is a test run. *)
        | Ast.DTest (t, _) -> if p.p_tests then expr scope [] t.Ast.test_body
        | Ast.DDescribe (_, ds, _) -> if p.p_tests then module_ scope ds
        | Ast.DSetup (e, _) | Ast.DSetupAll (e, _) -> if p.p_tests then expr scope [] e
        | Ast.DProofCap _ | Ast.DOpts _ | Ast.DTransitions _ | Ast.DApp _ | Ast.DDeriving _
        | Ast.DSatisfy _ -> ()) decls in
  module_ { s_names = no_names; s_imports = []; s_blind = false } decls;
  List.rev !found

let is_library_file f = Typecheck_layer.real_file f && not (Typecheck_builtins.file_is_stdlib f)
                        && not (String.starts_with ~prefix:"<" f)

let rec all_decls (ds : Ast.decl list) : Ast.decl list =
  List.concat_map (function Ast.DMod (_, _, inner, _) as d -> d :: all_decls inner | d -> [ d ]) ds

(** The declarations of a module that run when the program starts although
    nothing uses the module: its `let`s and the functions they call. *)
let run_at_start ~iter_scoped (decls : Ast.decl list) : Ast.decl -> bool =
  let every = all_decls decls in
  let called = Hashtbl.create 8 in
  let rec visit e =
    iter_scoped (fun is_local (e : Ast.expr) ->
        match e with
        | Ast.EVar n when not (is_local n.Ast.txt) ->
          let short = match String.rindex_opt n.Ast.txt '.' with
            | Some i -> String.sub n.Ast.txt (i + 1) (String.length n.Ast.txt - i - 1)
            | None -> n.Ast.txt in
          if not (Hashtbl.mem called short) then begin
            Hashtbl.replace called short ();
            List.iter (function
                | Ast.DFn (fd, _) when fd.Ast.fn_name.Ast.txt = short ->
                  List.iter (fun (c : Ast.fn_clause) -> visit c.Ast.fc_body) fd.Ast.fn_clauses
                | _ -> ()) every
          end
        | _ -> ()) [] e in
  List.iter (function Ast.DLet (_, b, _) -> visit b.Ast.bind_expr | _ -> ()) every;
  function
  | Ast.DLet _ -> true
  | Ast.DFn (fd, _) -> Hashtbl.mem called fd.Ast.fn_name.Ast.txt
  | _ -> false

(** The references to the entry in the program built from it: [decls] are the
    entry's. *)
let program_references ~iter_scoped ~(refs : within:string list -> Ast.decl list -> string -> bool)
    (p : program) (decls : Ast.decl list) : reference list =
  (* `App.Config.port` is a use of the module `App.Config`, when there is one,
     and not of a module `App` beside it. *)
  let refs = refs ~within:(p.p_entry :: List.map fst p.p_modules) in
  (* An `impl` of the entry's interface, or for its type, applies without
     anything naming its module. *)
  let extends_entry m =
    let rec names acc (t : Ast.ty) = match t with
      | Ast.TyCon (n, args) -> List.fold_left names (n.Ast.span :: acc) args
      | Ast.TyTuple ts -> List.fold_left names acc ts
      | Ast.TyLinear (_, t) -> names acc t
      | _ -> acc in
    let headers = List.concat_map (function
        | Ast.DImpl (i, _) -> i.Ast.impl_iface.Ast.span :: names [] i.Ast.impl_ty
        | _ -> []) (all_decls (snd m)) in
    headers <> []
    && List.exists (fun r -> List.mem r.r_span headers)
      (references_in ~iter_scoped ~only:(function Ast.DImpl _ -> true | _ -> false) p m) in
  let used = Hashtbl.create 16 in
  let rec use ds =
    let mentions = refs ds in
    List.iter (fun ((n, inner) as m) -> if mentions n then add m inner) p.p_modules
  and add (n, _) inner =
    if not (Hashtbl.mem used n) then begin Hashtbl.replace used n (); use inner end in
  use decls;
  List.iter (fun ((n, inner) as m) ->
      if not (Hashtbl.mem used n) && extends_entry m then add m inner) p.p_modules;
  List.concat_map (fun ((n, inner) as m) ->
      if Hashtbl.mem used n then references_in ~iter_scoped p m
      else references_in ~iter_scoped ~only:(run_at_start ~iter_scoped inner) p m) p.p_modules

(** The refused references of a check, in source order per module.
    [iter_scoped f locals e] calls [f is_local e'] on every sub-expression of
    [e]; [refs ~within ds n]: [ds] mentions a name whose longest dotted prefix in
    [within] is [n]; [seeded kind n] says
    whether the builtins and the standard library declare [n]. *)
let find ~(iter_scoped : ((string -> bool) -> Ast.expr -> unit) -> string list -> Ast.expr -> unit)
    ~(refs : within:string list -> Ast.decl list -> string -> bool) ~(seeded : kind -> string -> bool)
    (m : Ast.module_) : reference list =
  let file = Typecheck_layer.decl_file in
  let entry_file = m.Ast.mod_name.Ast.span.Ast.file in
  let library = function
    | Ast.DMod (n, _, ds, _) as d when is_library_file (file d) -> Some (n.Ast.txt, file d, ds)
    | _ -> None in
  let search = program_references ~iter_scoped ~refs in
  if Typecheck_layer.real_file entry_file then begin
    let own, other = List.partition (fun d -> file d = entry_file) m.Ast.mod_decls in
    let modules = List.map (fun (n, _, ds) -> (n, ds)) (List.filter_map library other) in
    if modules = [] || not (!building || is_program own) || test_file entry_file own then []
    else
      (* With the standard library in the program, not in a seed. *)
      let prelude = lazy (declared (List.filter (fun d -> library d = None) other)) in
      search { p_entry = m.Ast.mod_name.Ast.txt; p_names = declared own; p_tests = has_tests own;
               p_modules = modules;
               p_known = (fun k n -> has (Lazy.force prelude) k n || seeded k n) } own
  end else if !listed_files = [] then []
  else
    let modules = List.filter_map library m.Ast.mod_decls in
    List.concat_map (fun (entry, f, ds) ->
        if not (List.mem f !listed_files && has_main ds) then []
        else
          let others = List.filter_map (fun (n, _, ds) -> if n = entry then None else Some (n, ds)) modules in
          search { p_entry = entry; p_names = declared ds; p_tests = false; p_modules = others; p_known = seeded } ds)
      modules

let diagnostic (r : reference) : Err.diagnostic =
  let last = match String.rindex_opt r.r_name '.' with
    | Some i -> String.sub r.r_name (i + 1) (String.length r.r_name - i - 1)
    | None -> r.r_name in
  let headline = match r.r_use with
    | (Import | Alias) when r.r_name = r.r_entry ->
      Printf.sprintf "`%s` is the program's entry module. A module that the program loads cannot %s it."
        r.r_entry (if r.r_use = Import then "import" else "alias")
    | _ ->
      Printf.sprintf "`%s` refers to the program's entry module%s. A module that the program loads cannot do that."
        r.r_name (if under r.r_entry r.r_name then "" else Printf.sprintf ", `%s`" r.r_entry) in
  let move what = Printf.sprintf "hint: Move %s into a module of its own, in its own file, that both `%s` and `%s` import"
      what r.r_entry r.r_library in
  let fix = match r.r_use with
    | Name Value -> Printf.sprintf "%s, or pass it to `%s` as an argument." (move ("`" ^ last ^ "`")) r.r_library
    | Name Module | Name Constructor | Name Type -> move ("`" ^ last ^ "`") ^ "."
    | Import | Alias -> move (Printf.sprintf "what `%s` needs from `%s`" r.r_library r.r_name) ^ "." in
  Err.make ~code:Err.Code.entry_module_reference ~span:r.r_span headline
    ~notes:[ Printf.sprintf "The program starts in `%s`, which loads `%s`. References go one way: from the entry module to the modules it loads."
               r.r_entry r.r_library;
             fix ]

(** Report [refs].  A library that refers to the entry has names nobody can
    give it, so the other errors in its file may only be consequences: they
    are left for the check after this is fixed.  A warning goes when it is at
    the same place, or says that a refused import is unused. *)
let report (errors : Err.ctx) (refs : reference list) : unit =
  if refs <> [] then begin
    let consequence (d : Err.diagnostic) (r : reference) =
      let a = d.Err.span and b = r.r_span in
      a.Ast.file = b.Ast.file
      && (d.Err.severity = Err.Error
          || compare (a.Ast.start_line, a.Ast.start_col) (b.Ast.end_line, b.Ast.end_col) < 0
             && compare (b.Ast.start_line, b.Ast.start_col) (a.Ast.end_line, a.Ast.end_col) < 0) in
    errors.Err.diagnostics <-
      List.filter (fun d -> not (List.exists (consequence d) refs)) errors.Err.diagnostics;
    List.iter (fun r -> Err.report errors (diagnostic r)) refs
  end
