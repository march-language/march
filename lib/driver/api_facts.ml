(* The relations `march facts --api` and `--diagnostics` add, which `forge
   impact` compares between two versions of a package:

     api_fn    F TYPE              a public function and its type, inferred
                                   where it is not written
     api_type  T DEFINITION        a public type
     api_ctor  C T                 C is a constructor of the public type T
     api_in    X T                 the type of X (a function or a type) names T
     code      F HASH              the text of a declaration: a function, a
                                   module-level value, an impl method, an
                                   actor's handler
     use       F KIND NAME LINE    F names NAME; KIND is call, ctor or type
     diag      SEVERITY CODE F FILE LINE MESSAGE
                                   a diagnostic, and the declaration it is in

   Only the files on the command line give [api_*] and [code] rows: they need
   the text as it was parsed, and an imported file is kept desugared.

   Two versions are compared as text, so nothing here may depend on where a
   declaration stands or on names the reader cannot see: a type's variables
   are renamed a, b, .. in order, and [code] leaves out doc strings and
   comments and does not see layout. *)

module Ast = March_ast.Ast
module Fmt = March_format.Format
module T = March_typecheck.Typecheck
module Env = March_typecheck.Typecheck

let qualify prefix name = if prefix = "" then name else prefix ^ "." ^ name

(* ── Types ──────────────────────────────────────────────────────── *)

(* [t] with each unsolved variable replaced by a constructor named a, b, ...
   [names] carries the choice across the types of one signature. *)
let rec settle names (t : T.ty) : T.ty =
  let go = settle names in
  match T.repr t with
  | T.TVar { contents = T.Unbound (id, _) } ->
    let n =
      match List.assoc_opt id !names with
      | Some n -> n
      | None ->
        let i = List.length !names in
        let base = String.make 1 (Char.chr (Char.code 'a' + (i mod 26))) in
        let n = if i < 26 then base else base ^ string_of_int (i / 26) in
        names := (id, n) :: !names;
        n
    in
    T.TCon (n, [])
  | T.TCon (n, args) -> T.TCon (n, List.map go args)
  | T.TArrow (a, b) -> let a = go a in T.TArrow (a, go b)
  | T.TTuple ts -> T.TTuple (List.map go ts)
  | T.TRecord fs -> T.TRecord (List.map (fun (n, t) -> (n, go t)) fs)
  | T.TLin (l, t) -> T.TLin (l, go t)
  | t -> t

(* A written type says more than the inferred one when it holds a refinement
   or a capability bound, which inference strips. *)
let rec says_more (t : Ast.ty) =
  match t with
  | Ast.TyRefine _ | Ast.TyNeeds _ -> true
  | Ast.TyCon (_, ts) | Ast.TyTuple ts -> List.exists says_more ts
  | Ast.TyArrow (a, b) | Ast.TyNatOp (_, a, b) -> says_more a || says_more b
  | Ast.TyRecord fs -> List.exists (fun (_, t) -> says_more t) fs
  | Ast.TyLinear (_, t) | Ast.TyScoped t -> says_more t
  | Ast.TyVar _ | Ast.TyNat _ | Ast.TyChan _ -> false

(* The type names in a signature: what a change to a type can break through
   a function whose own type reads the same. *)
let rec type_names acc (t : T.ty) =
  match T.repr t with
  | T.TCon (n, args) -> List.fold_left type_names (n :: acc) args
  | T.TArrow (a, b) -> type_names (type_names acc a) b
  | T.TTuple ts -> List.fold_left type_names acc ts
  | T.TRecord fs ->
    let acc = match T.recover_record_name fs with Some n -> n :: acc | None -> acc in
    List.fold_left (fun acc (_, t) -> type_names acc t) acc fs
  | T.TLin (_, t) -> type_names acc t
  | _ -> acc

let rec written_names acc (t : Ast.ty) =
  match t with
  | Ast.TyCon (n, args) -> List.fold_left written_names (n.Ast.txt :: acc) args
  | Ast.TyTuple ts -> List.fold_left written_names acc ts
  | Ast.TyArrow (a, b) | Ast.TyNatOp (_, a, b) -> written_names (written_names acc a) b
  | Ast.TyRecord fs -> List.fold_left (fun acc (_, t) -> written_names acc t) acc fs
  | Ast.TyLinear (_, t) | Ast.TyScoped t | Ast.TyNeeds (t, _) | Ast.TyRefine (t, _, _) -> written_names acc t
  | Ast.TyVar _ | Ast.TyNat _ | Ast.TyChan _ -> acc

let constraint_text names (c : T.constraint_) =
  let ty t = T.pp_ty (settle names t) in
  match c with
  | T.CNum t -> "Num(" ^ ty t ^ ")"
  | T.CAdd t -> "Add(" ^ ty t ^ ")"
  | T.COrd t -> "Ord(" ^ ty t ^ ")"
  | T.CInterface (i, t) -> i ^ "(" ^ ty t ^ ")"
  | T.CADTBound (a, t) -> a ^ "(" ^ ty t ^ ")"
  | T.CTNatBound t -> "Nat(" ^ ty t ^ ")"
  | T.CField (r, field, t) ->
    let r = ty r in
    r ^ "." ^ field ^ " : " ^ ty t

(* The fields a function needs of a record, by name: the order in which its
   body uses them must not choose the names of their types. *)
let by_field cs =
  let key = function T.CField (_, field, _) -> field | _ -> "" in
  List.stable_sort (fun a b -> String.compare (key a) (key b)) cs

(* `(String, Int) -> Int`, and the type names it holds. *)
let signature (fd : Ast.fn_def) (scheme : T.scheme) : string * string list =
  let constraints, ty = match scheme with T.Mono t -> ([], t) | T.Poly (_, cs, t) -> (cs, t) in
  let names = ref [] in
  let written = match fd.Ast.fn_clauses with c :: _ -> c.Ast.fc_params | [] -> [] in
  let shown annot inferred =
    match annot with
    | Some a when says_more a -> Fmt.fmt_ty a
    | _ -> T.pp_ty (settle names inferred)
  in
  let rec params ps ty =
    match ps, T.repr ty with
    | [], _ -> ([], ty)
    | p :: rest, T.TArrow (a, b) ->
      let one =
        match p with
        | Ast.FPNamed q -> shown q.Ast.param_ty a
        | Ast.FPDefault (q, _) -> shown q.Ast.param_ty a ^ " \\\\ _"
        | Ast.FPPat _ -> shown None a
      in
      let more, ret = params rest b in
      (one :: more, ret)
    | _ -> ([], ty)
  in
  let ps, ret = params written ty in
  let ret = shown fd.Ast.fn_ret_ty ret in
  let bounds = List.sort_uniq String.compare (List.map (constraint_text names) (by_field constraints)) in
  let needs =
    match fd.Ast.fn_needs with
    | None -> ""
    | Some _ -> " " ^ String.trim (Fmt.fmt_fn_needs fd.Ast.fn_needs)
  in
  ( "(" ^ String.concat ", " ps ^ ") -> " ^ ret
    ^ (if bounds = [] then "" else " when " ^ String.concat ", " bounds)
    ^ needs,
    List.sort_uniq String.compare
      (List.fold_left
         (fun acc -> function T.CField (_, _, t) -> type_names acc t | _ -> acc)
         (type_names [] ty) constraints) )

let type_text (params : Ast.name list) (def : Ast.type_def) : string =
  let body =
    match def with
    | Ast.TDAlias (t, _) -> Fmt.fmt_ty t
    | Ast.TDVariant vs ->
      String.concat " | "
        (List.map (fun (v : Ast.variant) ->
             (match v.Ast.var_vis with Ast.Private -> "private " | Ast.Public -> "")
             ^ v.Ast.var_name.Ast.txt
             ^ (match v.Ast.var_args with [] -> "" | ts -> "(" ^ Fmt.fmt_tys ts ^ ")")) vs)
    | Ast.TDRecord fs ->
      "{ "
      ^ String.concat ", "
          (List.map (fun (f : Ast.field) ->
               Fmt.fmt_lin f.Ast.fld_lin ^ f.Ast.fld_name.Ast.txt ^ " : " ^ Fmt.fmt_ty f.Ast.fld_ty) fs)
      ^ " }"
  in
  match params with
  | [] -> body
  | ps -> "(" ^ String.concat ", " (List.map (fun (n : Ast.name) -> n.Ast.txt) ps) ^ ") = " ^ body

let held_types (def : Ast.type_def) =
  List.sort_uniq String.compare
    (List.fold_left written_names []
       (match def with
        | Ast.TDAlias (t, _) -> [ t ]
        | Ast.TDVariant vs -> List.concat_map (fun (v : Ast.variant) -> v.Ast.var_args) vs
        | Ast.TDRecord fs -> List.map (fun (f : Ast.field) -> f.Ast.fld_ty) fs))

(* ── Rows ───────────────────────────────────────────────────────── *)

let hash_of (emit : Fmt.ctx -> unit) =
  let ctx = Fmt.make_ctx [] in
  emit ctx;
  Digest.to_hex (Digest.string (Buffer.contents ctx.Fmt.buf))

let without_doc (fd : Ast.fn_def) = { fd with Ast.fn_doc = None }

(** The [api_*] and [code] rows of [decls], as they were parsed: one [DMod]
    for each file. *)
let declared (env : Env.env) (decls : Ast.decl list) : string list list =
  let out = ref [] in
  let add r = out := r :: !out in
  let fn_code q fd = add [ "code"; q; hash_of (fun ctx -> Fmt.emit_fn ctx (without_doc fd)) ] in
  (* A type is named in a signature with or without its module, and which one
     is meant is settled here for the types of these files. *)
  let types = Hashtbl.create 32 in
  let rec index prefix = function
    | Ast.DMod (n, _, inner, _) -> List.iter (index (qualify prefix n.Ast.txt)) inner
    | Ast.DType (_, n, _, _, _) -> Hashtbl.add types n.Ast.txt (qualify prefix n.Ast.txt)
    | _ -> ()
  in
  List.iter (index "") decls;
  let last s = match String.rindex_opt s '.' with
    | Some i -> String.sub s (i + 1) (String.length s - i - 1) | None -> s in
  let names_type prefix n =
    let all = Hashtbl.find_all types (last n) in
    if String.contains n '.' && List.mem n all then [ n ]
    else if List.mem (qualify prefix n) all then [ qualify prefix n ]
    else all
  in
  let holds x prefix ns =
    List.iter (fun t -> add [ "api_in"; x; t ]) (List.sort_uniq String.compare (List.concat_map (names_type prefix) ns))
  in
  let rec walk ~public prefix (d : Ast.decl) =
    match d with
    | Ast.DMod (n, vis, inner, _) ->
      List.iter (walk ~public:(public && vis = Ast.Public) (qualify prefix n.Ast.txt)) inner
    | Ast.DFn (fd, _) ->
      let q = qualify prefix fd.Ast.fn_name.Ast.txt in
      fn_code q fd;
      if public && fd.Ast.fn_vis = Ast.Public then
        (match Env.StrMap.find_opt q env.Env.vars with
         | Some scheme ->
           let text, ns = signature fd scheme in
           add [ "api_fn"; q; text ];
           holds q prefix ns
         | None -> ())
    | Ast.DType (vis, n, params, def, _) ->
      let q = qualify prefix n.Ast.txt in
      if public && vis = Ast.Public then begin
        add [ "api_type"; q; type_text params def ];
        (match def with
         | Ast.TDVariant vs ->
           List.iter (fun (v : Ast.variant) -> add [ "api_ctor"; qualify prefix v.Ast.var_name.Ast.txt; q ]) vs
         | _ -> ());
        holds q prefix (held_types def)
      end
    | Ast.DLet (_, b, _) ->
      (match b.Ast.bind_pat with
       | Ast.PatVar n ->
         add [ "code"; qualify prefix n.Ast.txt; hash_of (fun ctx -> Fmt.emit_decl ctx d) ]
       | _ -> ())
    | Ast.DImpl (idef, _) ->
      let ty = March_typecheck.Typecheck_caps.impl_ty_key idef.Ast.impl_ty in
      List.iter (fun ((m : Ast.name), fd) ->
          fn_code (qualify prefix (idef.Ast.impl_iface.Ast.txt ^ "$" ^ ty ^ "." ^ m.Ast.txt)) fd)
        idef.Ast.impl_methods
    | Ast.DActor (_, name, actor, _) ->
      (* The actor's own key stands for its state and `init`; one text for
         the whole actor is coarser and misses nothing. *)
      let h = hash_of (fun ctx -> Fmt.emit_decl ctx d) in
      add [ "code"; qualify prefix name.Ast.txt; h ];
      List.iter (fun (a : Ast.actor_handler) ->
          add [ "code"; qualify prefix (name.Ast.txt ^ "_" ^ a.Ast.ah_msg.Ast.txt); h ])
        (Ast.actor_body_handlers actor)
    | _ -> ()
  in
  List.iter (walk ~public:true "") decls;
  !out

(** The [use] rows: every function, constructor and type that a function of
    [files] names. *)
let uses (env : Env.env) ~(files : string list) : string list list =
  List.filter_map (fun (r : Env.ref_record) ->
      if r.Env.caller = "" || not (List.mem r.Env.ref_file files) then None
      else
        let kind = match r.Env.ref_kind with `Call -> "call" | `Ctor -> "ctor" | `TypeRef -> "type" in
        Some [ "use"; r.Env.caller; kind; r.Env.callee; string_of_int r.Env.ref_line ])
    !(env.Env.refs)
  |> List.sort_uniq compare

let diagnostic ~(owner : Ast.span -> string) (d : March_errors.Errors.diagnostic) : string list =
  let sev = match d.severity with
    | March_errors.Errors.Error -> "error" | March_errors.Errors.Warning -> "warning" | _ -> "hint" in
  let first = match String.split_on_char '\n' d.message with l :: _ -> l | [] -> "" in
  [ "diag"; sev; d.code; owner d.span; d.span.Ast.file;
    string_of_int d.span.Ast.start_line; first ]
