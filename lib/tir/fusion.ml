(** Stream fusion / deforestation pass.

    Detects chains of pure list operations where intermediate lists are
    single-use, and replaces them with fused single-pass functions.

    Pipeline position: after monomorphization, before defunctionalization.
    At this point closures are still TFn (not yet struct-wrapped by defun),
    so purity of function arguments is tractable.

    Patterns fused:
      map(xs, f) |> fold(acc, g)              → $fused_mf_N(xs, f, acc, g)
      filter(xs, p) |> fold(acc, g)           → $fused_ff_N(xs, p, acc, g)
      map(xs, f) |> filter(t, p) |> fold(acc, g) → $fused_mff_N(xs, f, p, acc, g)

    Constraints enforced:
    - Both producer and consumer calls must be pure
    - Intermediate list variable must be used exactly once
    - Effectful operations (IO, tap>, send) are never fused
    - Multi-use intermediates are never fused

    Fusible producer names (base, before mono suffix):
      map, imap, list_map, fmap
      filter, ifilter, list_filter
      take, drop

    Fusible consumer names:
      fold, fold_left, foldl, ifold, fold_right, foldr, reduce *)

module StringSet = Set.Make(String)

(* ── Helpers ───────────────────────────────────────────────────────────── *)

let mk_var name ty = { Tir.v_name = name; Tir.v_ty = ty; Tir.v_lin = Tir.Unr }

(* A fused helper is named after the function it is fused INTO (the
   provenance host, set by [Provenance.with_host] around each rewrite) and
   its ordinal among that host's fused helpers of the same shape (B1):
   [$fused_mf_Main_total_0] ([Tir_names.structural_tag] spells the host's
   ['$'] and ['.'] as ['_']; see [Tir_names.lam_uid] for why no ['.']).
   Reset per module in [run] / [run_struct]. *)
let gensym_ordinals : (string * string, int) Hashtbl.t = Hashtbl.create 16
let reset_gensym () = Hashtbl.reset gensym_ordinals
let gensym prefix =
  let host = match !Provenance.current_host with
    | Some h -> Tir_names.structural_tag h
    | None -> "top" in
  let k = Option.value ~default:0 (Hashtbl.find_opt gensym_ordinals (host, prefix)) in
  Hashtbl.replace gensym_ordinals (host, prefix) (k + 1);
  Printf.sprintf "$fused_%s_%s_%d" prefix host k

(** Atom type — uses TVar "_" as a fallback for unknown. *)
let ty_of_atom : Tir.atom -> Tir.ty = function
  | Tir.AVar v                              -> v.Tir.v_ty
  | Tir.ADefRef _                           -> Tir.TVar "_"
  | Tir.ALit (March_ast.Ast.LitInt _)    -> Tir.TInt
  | Tir.ALit (March_ast.Ast.LitFloat _)  -> Tir.TFloat
  | Tir.ALit (March_ast.Ast.LitBool _)   -> Tir.TBool
  | Tir.ALit (March_ast.Ast.LitString _) -> Tir.TString
  | Tir.ALit (March_ast.Ast.LitAtom _)   -> Tir.TVar "_"

(** True when type is TVar "_" (unknown / placeholder). *)
let is_unknown_ty = function Tir.TVar "_" -> true | _ -> false

(** Strip monomorphization suffix: "map$Int_Int" → "map". *)
let base_name (s : string) : string =
  match String.index_opt s '$' with
  | Some i -> String.sub s 0 i
  | None   -> s

(* ── List type analysis ───────────────────────────────────────────────── *)

(** True if the type definition looks like a singly-linked list:
    has exactly one nil constructor (0 args) and one cons constructor (2 args). *)
let type_def_is_list : Tir.type_def -> bool = function
  | Tir.TDVariant (_, ctors) ->
    let nils  = List.filter (fun (_, args) -> args = []) ctors in
    let conss = List.filter (fun (_, args) -> List.length args = 2) ctors in
    List.length nils = 1 && List.length conss = 1
  | _ -> false

(** True if [ty] names a list-like variant type in [types]. *)
let is_list_type (types : Tir.type_def list) (ty : Tir.ty) : bool =
  match ty with
  | Tir.TCon (name, _) ->
    List.exists (function
      | Tir.TDVariant (n, _) as td -> n = name && type_def_is_list td
      | _ -> false) types
  | _ -> false

(** Find (nil_ctor, cons_ctor) names for a list type named [name]. *)
let find_list_ctors (types : Tir.type_def list) (name : string)
    : (string * string) option =
  List.find_map (function
    | Tir.TDVariant (n, ctors) when n = name && type_def_is_list (Tir.TDVariant (n, ctors)) ->
      let nil_n  = fst (List.find (fun (_, args) -> args = []) ctors) in
      let cons_n = fst (List.find (fun (_, args) -> List.length args = 2) ctors) in
      Some (nil_n, cons_n)
    | _ -> None) types

(** Return the head element type of a list variant (first arg of cons ctor).
    Returns TVar "_" if unknown. *)
let elem_ty_of_list (types : Tir.type_def list) (list_ty : Tir.ty) : Tir.ty =
  match list_ty with
  | Tir.TCon (name, _) ->
    (match List.find_map (function
       | Tir.TDVariant (n, ctors) when n = name ->
         List.find_map (fun (_, args) ->
           match args with hd :: _ -> Some hd | [] -> None) ctors
       | _ -> None) types with
     | Some t -> t
     | None   -> Tir.TVar "_")
  | _ -> Tir.TVar "_"

(* ── Use-count analysis ──────────────────────────────────────────────── *)

let rec use_count (n : string) : Tir.expr -> int = function
  | Tir.EAtom a              -> uca n a
  | Tir.EApp (f, args)       ->
    (if f.Tir.v_name = n then 1 else 0) +
    List.fold_left (fun s a -> s + uca n a) 0 args
  | Tir.ECallPtr (f, args)   ->
    uca n f + List.fold_left (fun s a -> s + uca n a) 0 args
  | Tir.ELet (_, rhs, body)  ->
    (* ANF uses fresh names per binding — no shadowing, simple raw count *)
    use_count n rhs + use_count n body
  | Tir.ELetRec (fns, body)  ->
    List.fold_left (fun s fd -> s + use_count n fd.Tir.fn_body) 0 fns
    + use_count n body
  | Tir.ECase (a, brs, def)  ->
    uca n a +
    List.fold_left (fun s b -> s + use_count n b.Tir.br_body) 0 brs +
    Option.fold ~none:0 ~some:(use_count n) def
  | Tir.ETuple atoms | Tir.EAlloc (_, atoms) | Tir.EStackAlloc (_, atoms) ->
    List.fold_left (fun s a -> s + uca n a) 0 atoms
  | Tir.ERecord fs           ->
    List.fold_left (fun s (_, a) -> s + uca n a) 0 fs
  | Tir.EField (a, _) | Tir.EIncRC a | Tir.EDecRC a
  | Tir.EFree a | Tir.EAtomicIncRC a | Tir.EAtomicDecRC a ->
    uca n a
  | Tir.EUpdate (a, fs)      ->
    uca n a + List.fold_left (fun s (_, a) -> s + uca n a) 0 fs
  | Tir.EReuse (a, _, atoms) ->
    uca n a + List.fold_left (fun s a -> s + uca n a) 0 atoms
  | Tir.EAllocHole (tok, _, atoms, _) ->
    (match tok with Some a -> uca n a | None -> 0)
    + List.fold_left (fun s a -> s + uca n a) 0 atoms
  | Tir.ESetField (o, _, v)  -> uca n o + uca n v
  | Tir.ESeq (e1, e2)        -> use_count n e1 + use_count n e2

and uca (n : string) : Tir.atom -> int = function
  | Tir.AVar v -> if v.Tir.v_name = n then 1 else 0
  | _          -> 0

(* ── Fusible name classification ─────────────────────────────────────── *)

let map_names    = ["map"; "imap"; "list_map"; "fmap"]
let filter_names = ["filter"; "ifilter"; "list_filter"]
let fold_names   = ["fold"; "fold_left"; "foldl"; "ifold";
                    "fold_right"; "foldr"; "reduce"]
let producer_names = map_names @ filter_names @ ["take"; "drop"; "itake"; "idrop"]
let consumer_names = fold_names @ ["length"; "sum"; "count"]

let is_map    n = List.mem (base_name n) map_names
let is_filter n = List.mem (base_name n) filter_names
let is_fold   n = List.mem (base_name n) fold_names
let is_producer n = List.mem (base_name n) producer_names
let is_consumer n = List.mem (base_name n) consumer_names

(** Peel leading ELet bindings from [e] to find a terminal EApp.
    [wrap] accumulates the rebuild function for the peeled ELets.
    Returns [Some (wrap, fn_var, args)] when [e] ends in an EApp,
    [None] otherwise. *)
let rec extract_terminal_app
    (wrap : Tir.expr -> Tir.expr)
    : Tir.expr -> ((Tir.expr -> Tir.expr) * Tir.var * Tir.atom list) option
    = function
  | Tir.ELet (v, rhs, body) ->
    extract_terminal_app (fun inner -> wrap (Tir.ELet (v, rhs, inner))) body
  | Tir.EApp (fn_var, args) -> Some (wrap, fn_var, args)
  | _ -> None

(* ── Argument role detection ─────────────────────────────────────────── *)

(** Find the argument whose type is a list type. *)
let find_list_arg (types : Tir.type_def list) (args : Tir.atom list)
    : Tir.atom option =
  List.find_opt (fun a -> is_list_type types (ty_of_atom a)) args

(** Find arguments with a TFn type (closure / higher-order fn). *)
let find_fn_args (args : Tir.atom list) : Tir.atom list =
  List.filter (fun a -> match ty_of_atom a with Tir.TFn _ -> true | _ -> false) args

(** Find arguments that are neither a list nor a TFn (i.e. scalars / accumulators). *)
let find_scalar_args (types : Tir.type_def list) (args : Tir.atom list)
    : Tir.atom list =
  List.filter (fun a ->
    let ty = ty_of_atom a in
    not (is_list_type types ty) &&
    not (match ty with Tir.TFn _ -> true | _ -> false)) args

(* ── Fused function generators ──────────────────────────────────────── *)

(** Generate a map+fold fused function.
    Equivalent to: fold_left(combine, acc, map(transform, xs))

    fn $fused_mf_N(xs, transform, acc, combine) :=
      match xs
      | nil_ctor       → acc
      | cons_ctor(h,t) →
          let fh   = transform(h)
          let acc' = combine(acc, fh)
          $fused_mf_N(t, transform, acc', combine) *)
let gen_map_fold
    ~nil_ctor ~cons_ctor
    ~list_ty ~elem_ty ~mapped_ty ~acc_ty
    : Tir.fn_def =
  let fn_name = gensym "mf" in
  let xs   = mk_var "xs"   list_ty in
  let xf   = mk_var "f"    (Tir.TFn ([elem_ty],             mapped_ty)) in
  let acc  = mk_var "acc"  acc_ty in
  let xg   = mk_var "g"    (Tir.TFn ([acc_ty; mapped_ty],   acc_ty)) in
  let h    = mk_var "h"    elem_ty in
  let t    = mk_var "t"    list_ty in
  let fh   = mk_var "fh"   mapped_ty in
  let acc' = mk_var "acc'" acc_ty in
  let self = mk_var fn_name
    (Tir.TFn ([list_ty; xf.Tir.v_ty; acc_ty; xg.Tir.v_ty], acc_ty)) in
  let body =
    Tir.ECase (Tir.AVar xs, [
      { Tir.br_tag = nil_ctor;  br_vars = [];
        br_body = Tir.EAtom (Tir.AVar acc) };
      { Tir.br_tag = cons_ctor; br_vars = [h; t];
        br_body =
          Tir.ELet (fh,   Tir.EApp (xf, [Tir.AVar h]),
          Tir.ELet (acc', Tir.EApp (xg, [Tir.AVar acc; Tir.AVar fh]),
          Tir.EApp (self, [Tir.AVar t; Tir.AVar xf;
                           Tir.AVar acc'; Tir.AVar xg]))) };
    ], None)
  in
  { Tir.fn_name; fn_params = [xs; xf; acc; xg]; fn_ret_ty = acc_ty; fn_body = body;
    fn_kind = Tir.FnFused }

(** Generate a filter+fold fused function.
    Equivalent to: fold_left(combine, acc, filter(pred, xs))

    fn $fused_ff_N(xs, pred, acc, combine) :=
      match xs
      | nil_ctor       → acc
      | cons_ctor(h,t) →
          match pred(h)
          | True  → $fused_ff_N(t, pred, combine(acc, h), combine)
          | False → $fused_ff_N(t, pred, acc, combine) *)
let gen_filter_fold
    ~nil_ctor ~cons_ctor
    ~list_ty ~elem_ty ~acc_ty
    : Tir.fn_def =
  let fn_name = gensym "ff" in
  let xs   = mk_var "xs"   list_ty in
  let xp   = mk_var "p"    (Tir.TFn ([elem_ty],           Tir.TBool)) in
  let acc  = mk_var "acc"  acc_ty in
  let xg   = mk_var "g"    (Tir.TFn ([acc_ty; elem_ty],   acc_ty)) in
  let h    = mk_var "h"    elem_ty in
  let t    = mk_var "t"    list_ty in
  let ph   = mk_var "ph"   Tir.TBool in
  let acc' = mk_var "acc'" acc_ty in
  let self = mk_var fn_name
    (Tir.TFn ([list_ty; xp.Tir.v_ty; acc_ty; xg.Tir.v_ty], acc_ty)) in
  let body =
    Tir.ECase (Tir.AVar xs, [
      { Tir.br_tag = nil_ctor;  br_vars = [];
        br_body = Tir.EAtom (Tir.AVar acc) };
      { Tir.br_tag = cons_ctor; br_vars = [h; t];
        br_body =
          Tir.ELet (ph, Tir.EApp (xp, [Tir.AVar h]),
          Tir.ECase (Tir.AVar ph, [
            { Tir.br_tag = Tir_names.synthetic_true_tag;  br_vars = [];
              br_body =
                Tir.ELet (acc', Tir.EApp (xg, [Tir.AVar acc; Tir.AVar h]),
                Tir.EApp (self, [Tir.AVar t; Tir.AVar xp;
                                 Tir.AVar acc'; Tir.AVar xg])) };
            { Tir.br_tag = Tir_names.synthetic_false_tag; br_vars = [];
              br_body =
                Tir.EApp (self, [Tir.AVar t; Tir.AVar xp;
                                 Tir.AVar acc; Tir.AVar xg]) };
          ], None)) };
    ], None)
  in
  { Tir.fn_name; fn_params = [xs; xp; acc; xg]; fn_ret_ty = acc_ty; fn_body = body;
    fn_kind = Tir.FnFused }

(** Generate a map+filter+fold fused function.
    Equivalent to: fold_left(combine, acc, filter(pred, map(transform, xs)))

    fn $fused_mff_N(xs, transform, pred, acc, combine) :=
      match xs
      | nil_ctor       → acc
      | cons_ctor(h,t) →
          let fh = transform(h)
          match pred(fh)
          | True  → $fused_mff_N(t, transform, pred, combine(acc, fh), combine)
          | False → $fused_mff_N(t, transform, pred, acc, combine) *)
let gen_map_filter_fold
    ~nil_ctor ~cons_ctor
    ~list_ty ~elem_ty ~mapped_ty ~acc_ty
    : Tir.fn_def =
  let fn_name = gensym "mff" in
  let xs   = mk_var "xs"   list_ty in
  let xf   = mk_var "f"    (Tir.TFn ([elem_ty],             mapped_ty)) in
  let xp   = mk_var "p"    (Tir.TFn ([mapped_ty],           Tir.TBool)) in
  let acc  = mk_var "acc"  acc_ty in
  let xg   = mk_var "g"    (Tir.TFn ([acc_ty; mapped_ty],   acc_ty)) in
  let h    = mk_var "h"    elem_ty in
  let t    = mk_var "t"    list_ty in
  let fh   = mk_var "fh"   mapped_ty in
  let ph   = mk_var "ph"   Tir.TBool in
  let acc' = mk_var "acc'" acc_ty in
  let self = mk_var fn_name
    (Tir.TFn ([list_ty; xf.Tir.v_ty; xp.Tir.v_ty; acc_ty; xg.Tir.v_ty], acc_ty)) in
  let body =
    Tir.ECase (Tir.AVar xs, [
      { Tir.br_tag = nil_ctor;  br_vars = [];
        br_body = Tir.EAtom (Tir.AVar acc) };
      { Tir.br_tag = cons_ctor; br_vars = [h; t];
        br_body =
          Tir.ELet (fh, Tir.EApp (xf, [Tir.AVar h]),
          Tir.ELet (ph, Tir.EApp (xp, [Tir.AVar fh]),
          Tir.ECase (Tir.AVar ph, [
            { Tir.br_tag = Tir_names.synthetic_true_tag;  br_vars = [];
              br_body =
                Tir.ELet (acc', Tir.EApp (xg, [Tir.AVar acc; Tir.AVar fh]),
                Tir.EApp (self, [Tir.AVar t; Tir.AVar xf; Tir.AVar xp;
                                 Tir.AVar acc'; Tir.AVar xg])) };
            { Tir.br_tag = Tir_names.synthetic_false_tag; br_vars = [];
              br_body =
                Tir.EApp (self, [Tir.AVar t; Tir.AVar xf; Tir.AVar xp;
                                 Tir.AVar acc; Tir.AVar xg]) };
          ], None))) };
    ], None)
  in
  { Tir.fn_name;
    fn_params  = [xs; xf; xp; acc; xg];
    fn_ret_ty  = acc_ty;
    fn_body    = body;
    fn_kind    = Tir.FnFused }

(* ── Fusion attempt helpers ──────────────────────────────────────────── *)

(** For a producer call [EApp(fn_var, prod_args)] that produces [prod_var]
    (a list), and a consumer call [EApp(cons_fn, cons_args)] that consumes
    [prod_var], attempt to fuse them.

    Returns [(fused_call_expr, new_fn_def)] on success, None otherwise. *)
let try_fuse_2step
    (types    : Tir.type_def list)
    (prod_fn  : string)
    (prod_args: Tir.atom list)
    (prod_ty  : Tir.ty)        (* type of intermediate list *)
    (tmp_name : string)        (* name of the intermediate variable *)
    (cons_fn  : string)
    (cons_args: Tir.atom list)
    (cons_ty  : Tir.ty)        (* result type after consumer *)
    : (Tir.expr * Tir.fn_def) option =
  (* Guard: both must be known fusible and pure *)
  if not (is_producer prod_fn && is_consumer cons_fn) then None
  else if not (Purity.is_pure (Tir.EApp (mk_var prod_fn (Tir.TVar "_"), prod_args))) then None
  else if not (Purity.is_pure (Tir.EApp (mk_var cons_fn (Tir.TVar "_"), cons_args))) then None
  else
  (* Find list ctor names *)
  let ty_name = match prod_ty with Tir.TCon (n, _) -> Some n | _ -> None in
  match Option.bind ty_name (find_list_ctors types) with
  | None -> None
  | Some (nil_ctor, cons_ctor) ->
  let elem_ty = elem_ty_of_list types prod_ty in
  (* Strip the intermediate list arg from the consumer args to get the
     "other" args: accumulator(s) and combine function(s). *)
  let cons_other = List.filter (fun a ->
    match a with
    | Tir.AVar v when v.Tir.v_name = tmp_name -> false
    | _ -> true) cons_args in
  (* The list input to the producer (other than function args). *)
  let list_input = find_list_arg types prod_args in
  match list_input with
  | None -> None
  | Some xs_atom ->
  (* Case 1: map ∘ fold *)
  if is_map prod_fn && is_fold cons_fn then begin
    let fn_args_prod   = find_fn_args prod_args in
    let scalar_args    = find_scalar_args types cons_other in
    let fn_args_cons   = find_fn_args cons_other in
    match fn_args_prod, scalar_args, fn_args_cons with
    | [transform], [acc_atom], [combine] ->
      let mapped_ty = (match ty_of_atom transform with
        | Tir.TFn (_, r) -> r | _ -> Tir.TVar "_") in
      let acc_ty    = if is_unknown_ty cons_ty then ty_of_atom acc_atom else cons_ty in
      if is_unknown_ty elem_ty || is_unknown_ty mapped_ty || is_unknown_ty acc_ty
      then None
      else begin
        let fd = gen_map_fold ~nil_ctor ~cons_ctor
            ~list_ty:prod_ty ~elem_ty ~mapped_ty ~acc_ty in
        Provenance.record fd.Tir.fn_name
          ~derived:(Provenance.Fusion_of (prod_fn, cons_fn)) ~pass:"fusion" ();
        let call_var = mk_var fd.Tir.fn_name
            (Tir.TFn ([prod_ty; ty_of_atom transform;
                       acc_ty; ty_of_atom combine], acc_ty)) in
        let fused = Tir.EApp (call_var,
            [xs_atom; transform; acc_atom; combine]) in
        Some (fused, fd)
      end
    | _ -> None
  end
  (* Case 2: filter ∘ fold *)
  else if is_filter prod_fn && is_fold cons_fn then begin
    let fn_args_prod = find_fn_args prod_args in
    let scalar_args  = find_scalar_args types cons_other in
    let fn_args_cons = find_fn_args cons_other in
    match fn_args_prod, scalar_args, fn_args_cons with
    | [pred], [acc_atom], [combine] ->
      let acc_ty = if is_unknown_ty cons_ty then ty_of_atom acc_atom else cons_ty in
      if is_unknown_ty elem_ty || is_unknown_ty acc_ty
      then None
      else begin
        let fd = gen_filter_fold ~nil_ctor ~cons_ctor
            ~list_ty:prod_ty ~elem_ty ~acc_ty in
        Provenance.record fd.Tir.fn_name
          ~derived:(Provenance.Fusion_of (prod_fn, cons_fn)) ~pass:"fusion" ();
        let call_var = mk_var fd.Tir.fn_name
            (Tir.TFn ([prod_ty; ty_of_atom pred;
                       acc_ty; ty_of_atom combine], acc_ty)) in
        let fused = Tir.EApp (call_var,
            [xs_atom; pred; acc_atom; combine]) in
        Some (fused, fd)
      end
    | _ -> None
  end
  else None

(** Attempt a 3-step map→filter→fold fusion.
    Pattern:
      let t1 = map(xs, f)      [t1 single-use]
      let t2 = filter(t1, p)   [t2 single-use]
      let r  = fold(t2, acc, g)
    →  let r = $fused_mff_N(xs, f, p, acc, g) *)
let try_fuse_3step
    (types   : Tir.type_def list)
    (map_fn  : string)
    (map_args: Tir.atom list)
    (map_ty  : Tir.ty)
    (t1_name : string)        (* intermediate after map *)
    (flt_fn  : string)
    (flt_args: Tir.atom list)
    (t2_name : string)        (* intermediate after filter *)
    (fold_fn : string)
    (fold_args: Tir.atom list)
    (result_ty: Tir.ty)
    : (Tir.expr * Tir.fn_def) option =
  if not (is_map map_fn && is_filter flt_fn && is_fold fold_fn) then None
  else if not (Purity.is_pure (Tir.EApp (mk_var map_fn (Tir.TVar "_"), map_args))) then None
  else if not (Purity.is_pure (Tir.EApp (mk_var flt_fn (Tir.TVar "_"), flt_args))) then None
  else if not (Purity.is_pure (Tir.EApp (mk_var fold_fn (Tir.TVar "_"), fold_args))) then None
  else
  let ty_name = match map_ty with Tir.TCon (n, _) -> Some n | _ -> None in
  match Option.bind ty_name (find_list_ctors types) with
  | None -> None
  | Some (nil_ctor, cons_ctor) ->
  let elem_ty = elem_ty_of_list types map_ty in
  (* Original list input and transform fn from the map call *)
  let list_input    = find_list_arg types map_args in
  let fn_args_map   = find_fn_args map_args in
  (* Predicate from the filter call *)
  let fn_args_flt   = find_fn_args flt_args in
  (* acc and combine from the fold call, excluding the filter result *)
  let fold_other    = List.filter (fun a ->
    match a with
    | Tir.AVar v when v.Tir.v_name = t2_name -> false
    | _ -> true) fold_args in
  let scalar_fold   = find_scalar_args types fold_other in
  let fn_args_fold  = find_fn_args fold_other in
  (* Also check that t1 only appears in the filter call (single-use in the
     remaining body is guaranteed by the caller, but double-check here) *)
  ignore t1_name;
  match list_input, fn_args_map, fn_args_flt, scalar_fold, fn_args_fold with
  | Some xs_atom, [transform], [pred], [acc_atom], [combine] ->
    let mapped_ty = (match ty_of_atom transform with
      | Tir.TFn (_, r) -> r | _ -> Tir.TVar "_") in
    let acc_ty = if is_unknown_ty result_ty then ty_of_atom acc_atom else result_ty in
    if is_unknown_ty elem_ty || is_unknown_ty mapped_ty || is_unknown_ty acc_ty
    then None
    else begin
      let fd = gen_map_filter_fold ~nil_ctor ~cons_ctor
          ~list_ty:map_ty ~elem_ty ~mapped_ty ~acc_ty in
      Provenance.record fd.Tir.fn_name
        ~derived:(Provenance.Fusion_of (map_fn, fold_fn)) ~pass:"fusion" ();
      let call_var = mk_var fd.Tir.fn_name
          (Tir.TFn ([map_ty; ty_of_atom transform; ty_of_atom pred;
                     acc_ty; ty_of_atom combine], acc_ty)) in
      let fused = Tir.EApp (call_var,
          [xs_atom; transform; pred; acc_atom; combine]) in
      Some (fused, fd)
    end
  | _ -> None

(* ── Expression rewriter ─────────────────────────────────────────────── *)

let rec fuse_expr
    (types       : Tir.type_def list)
    (new_fns_acc : Tir.fn_def list ref)
    ~(changed    : bool ref)
    (e           : Tir.expr)
    : Tir.expr =
  match e with
  (* ── Flatten nested ELet RHSes for list-typed bindings ────────────── *)
  (* Lambda arguments are pre-bound in ANF, producing:                   *)
  (*   ELet(ys, ELet(lam, ra, EApp(imap,[xs,lam])), body)                *)
  (* Float the inner binding outward so the producer EApp becomes the    *)
  (* direct RHS, enabling the producer pattern to match.                 *)
  | Tir.ELet (v, Tir.ELet (a, ra, inner), body)
    when is_list_type types v.Tir.v_ty ->
    fuse_expr types new_fns_acc ~changed
      (Tir.ELet (a, ra, Tir.ELet (v, inner, body)))

  (* ── 2-step or 3-step chain starting with a map ─────────────────── *)
  | Tir.ELet (t1, Tir.EApp (map_fn, map_args), body1)
    when is_map map_fn.Tir.v_name
      && is_list_type types t1.Tir.v_ty
      && Purity.is_pure (Tir.EApp (map_fn, map_args))
      && use_count t1.Tir.v_name body1 = 1 ->
    (* Skip past any intervening non-list bindings (e.g. lambdas) in body1
       to find the filter step for a 3-step chain.
       The filter binding RHS may have nested ELets (lambda pre-binding);
       use extract_terminal_app to find the filter EApp inside. *)
    let rec find_filter wrap2 = function
      | Tir.ELet (t2, rhs2, body2) when is_list_type types t2.Tir.v_ty ->
        (match extract_terminal_app (fun x -> x) rhs2 with
         | Some (rhs2_prefix, flt_fn, flt_args)
           when is_filter flt_fn.Tir.v_name
             && List.exists (fun a -> uca t1.Tir.v_name a = 1) flt_args
             && Purity.is_pure (Tir.EApp (flt_fn, flt_args))
             && use_count t2.Tir.v_name body2 = 1 ->
           (* Found the filter step — now look for fold *)
           let rec find_fold wrap3 = function
             | Tir.ELet (result, Tir.EApp (fold_fn, fold_args), rest)
               when is_fold fold_fn.Tir.v_name
                 && List.exists (fun a -> uca t2.Tir.v_name a = 1) fold_args ->
               (match try_fuse_3step types
                        map_fn.Tir.v_name map_args t1.Tir.v_ty
                        t1.Tir.v_name
                        flt_fn.Tir.v_name flt_args
                        t2.Tir.v_name
                        fold_fn.Tir.v_name fold_args result.Tir.v_ty with
                | Some (fused, fd) ->
                  changed := true;
                  new_fns_acc := fd :: !new_fns_acc;
                  let inner = fuse_expr types new_fns_acc ~changed
                      (Tir.ELet (result, fused, rest)) in
                  Some (wrap2 (rhs2_prefix (wrap3 inner)))
                | None -> None)
             (* Terminal fold — fold is the last expression in the body *)
             | Tir.EApp (fold_fn, fold_args)
               when is_fold fold_fn.Tir.v_name
                 && List.exists (fun a -> uca t2.Tir.v_name a = 1) fold_args ->
               (match try_fuse_3step types
                        map_fn.Tir.v_name map_args t1.Tir.v_ty
                        t1.Tir.v_name
                        flt_fn.Tir.v_name flt_args
                        t2.Tir.v_name
                        fold_fn.Tir.v_name fold_args (Tir.TVar "_") with
                | Some (fused, fd) ->
                  changed := true;
                  new_fns_acc := fd :: !new_fns_acc;
                  Some (wrap2 (rhs2_prefix
                    (wrap3 (fuse_expr types new_fns_acc ~changed fused))))
                | None -> None)
             | Tir.ELet (v, rhs, body')
               when not (is_list_type types v.Tir.v_ty) ->
               find_fold (fun i -> wrap3 (Tir.ELet (v, rhs, i))) body'
             | _ -> None
           in
           find_fold (fun x -> x) body2
         | _ -> None)
      | Tir.ELet (v, rhs, body')
        when not (is_list_type types v.Tir.v_ty) ->
        find_filter (fun i -> wrap2 (Tir.ELet (v, rhs, i))) body'
      | _ -> None
    in
    (match find_filter (fun x -> x) body1 with
     | Some result_expr -> result_expr
     | None ->
       (* No 3-step; try 2-step *)
       try_fuse_2step_let types new_fns_acc ~changed
         t1 map_fn.Tir.v_name map_args body1)

  (* ── 2-step: producer → consumer ─────────────────────────────────── *)
  | Tir.ELet (tmp, Tir.EApp (prod_fn, prod_args), body)
    when is_producer prod_fn.Tir.v_name
      && is_list_type types tmp.Tir.v_ty
      && Purity.is_pure (Tir.EApp (prod_fn, prod_args))
      && use_count tmp.Tir.v_name body = 1 ->
    try_fuse_2step_let types new_fns_acc ~changed
      tmp prod_fn.Tir.v_name prod_args body

  (* ── Recursive descent ────────────────────────────────────────────── *)
  | Tir.ELet (v, rhs, body) ->
    Tir.ELet (v,
      fuse_expr types new_fns_acc ~changed rhs,
      fuse_expr types new_fns_acc ~changed body)
  | Tir.ELetRec (fns, body) ->
    Tir.ELetRec (
      List.map (fun fd ->
        { fd with Tir.fn_body =
            fuse_expr types new_fns_acc ~changed fd.Tir.fn_body }) fns,
      fuse_expr types new_fns_acc ~changed body)
  | Tir.ECase (a, brs, def) ->
    Tir.ECase (a,
      List.map (fun b ->
        { b with Tir.br_body =
            fuse_expr types new_fns_acc ~changed b.Tir.br_body }) brs,
      Option.map (fuse_expr types new_fns_acc ~changed) def)
  | Tir.ESeq (e1, e2) ->
    Tir.ESeq (fuse_expr types new_fns_acc ~changed e1,
              fuse_expr types new_fns_acc ~changed e2)
  | other -> other

(** Search through a body expression for the single consumer use of [tmp],
    skipping over intervening pure non-list ELet bindings (e.g. lambda
    captures, scalar temporaries).

    [wrap] re-applies accumulated skipped bindings around the final result.

    Returns [Some new_body] when fusion succeeds, [None] otherwise. *)
and search_consumer
    (types       : Tir.type_def list)
    (new_fns_acc : Tir.fn_def list ref)
    ~(changed    : bool ref)
    (tmp         : Tir.var)
    (prod_fn     : string)
    (prod_args   : Tir.atom list)
    (wrap        : Tir.expr -> Tir.expr)
    (body        : Tir.expr)
    : Tir.expr option =
  match body with
  (* ── Consumer in a let binding: let r = fold(...) in rest ─────── *)
  | Tir.ELet (result, Tir.EApp (cons_fn, cons_args), rest)
    when is_consumer cons_fn.Tir.v_name
      && List.exists (fun a -> uca tmp.Tir.v_name a = 1) cons_args ->
    (match try_fuse_2step types
             prod_fn prod_args tmp.Tir.v_ty tmp.Tir.v_name
             cons_fn.Tir.v_name cons_args result.Tir.v_ty with
     | Some (fused, fd) ->
       changed := true;
       new_fns_acc := fd :: !new_fns_acc;
       let inner = fuse_expr types new_fns_acc ~changed
           (Tir.ELet (result, fused, rest)) in
       Some (wrap inner)
     | None -> None)
  (* ── Terminal consumer: fold(...) as the final expression ─────── *)
  | Tir.EApp (cons_fn, cons_args)
    when is_consumer cons_fn.Tir.v_name
      && List.exists (fun a -> uca tmp.Tir.v_name a = 1) cons_args ->
    (* Result type is unknown at this site; try_fuse_2step infers from args *)
    (match try_fuse_2step types
             prod_fn prod_args tmp.Tir.v_ty tmp.Tir.v_name
             cons_fn.Tir.v_name cons_args (Tir.TVar "_") with
     | Some (fused, fd) ->
       changed := true;
       new_fns_acc := fd :: !new_fns_acc;
       Some (wrap (fuse_expr types new_fns_acc ~changed fused))
     | None -> None)
  (* ── Skip intervening pure non-list bindings (e.g. lambdas) ──── *)
  | Tir.ELet (v, rhs, body')
    when not (is_list_type types v.Tir.v_ty) ->
    let wrap' inner = wrap (Tir.ELet (v, rhs, inner)) in
    search_consumer types new_fns_acc ~changed tmp prod_fn prod_args wrap' body'
  (* ── No matching consumer found ──────────────────────────────── *)
  | _ -> None

(** Handle the 2-step producer→consumer ELet pattern. *)
and try_fuse_2step_let
    (types       : Tir.type_def list)
    (new_fns_acc : Tir.fn_def list ref)
    ~(changed    : bool ref)
    (tmp         : Tir.var)
    (prod_fn     : string)
    (prod_args   : Tir.atom list)
    (body        : Tir.expr)
    : Tir.expr =
  match search_consumer types new_fns_acc ~changed tmp prod_fn prod_args
          (fun x -> x) body with
  | Some new_body -> new_body
  | None ->
    Tir.ELet (tmp, Tir.EApp (mk_var prod_fn tmp.Tir.v_ty, prod_args),
      fuse_expr types new_fns_acc ~changed body)

(* ── Module-level pass ───────────────────────────────────────────────── *)

let run ~(changed : bool ref) (m : Tir.tir_module) : Tir.tir_module =
  reset_gensym ();
  let new_fns_acc = ref [] in
  Reuse_probe.set_types m.Tir.tm_types;
  let fns' = List.map (fun fd ->
    Reuse_probe.fn_ "fn" ~facts:(fun () -> Reuse_probe.types fd) (fun fd ->
    Provenance.with_host fd.Tir.fn_name (fun () ->
    { fd with Tir.fn_body =
        fuse_expr m.Tir.tm_types new_fns_acc ~changed fd.Tir.fn_body })) fd
  ) m.Tir.tm_fns in
  { m with Tir.tm_fns = List.rev !new_fns_acc @ fns' }

(* ── Struct update chain fusion ──────────────────────────────────────────── *)

(** Merge two field-update lists.  When both lists update the same field, the
    second list (later in the pipeline) wins — its value overwrites the first. *)
let merge_fields
    (fields1 : (string * Tir.atom) list)
    (fields2 : (string * Tir.atom) list)
    : (string * Tir.atom) list =
  let keys2 = List.map fst fields2 in
  let filtered1 = List.filter (fun (k, _) -> not (List.mem k keys2)) fields1 in
  filtered1 @ fields2

(** Fuse a chain of record-update bindings where each intermediate struct is
    used exactly once.

    Pattern matched (2-step):
      ELet(v2, EUpdate(AVar v1, fields1),
        ELet(v3, EUpdate(AVar v2, fields2), rest))
      when v2 is used exactly once in the body
      →
      ELet(v3, EUpdate(AVar v1, merge_fields fields1 fields2), rest)

    The rewriter recurses so that longer chains (v1→v2→v3→v4) are collapsed
    incrementally across multiple passes of the fixed-point loop. *)
let rec fuse_struct_expr ~changed : Tir.expr -> Tir.expr = function

  (* ── 2-step chain: let v2 = {v1 | f1}; let v3 = {v2 | f2}; rest ──── *)
  | Tir.ELet (v2, Tir.EUpdate (Tir.AVar v1, fields1),
      (Tir.ELet (v3, Tir.EUpdate (Tir.AVar v2', fields2), rest) as body2))
    when v2.Tir.v_name = v2'.Tir.v_name
      && use_count v2.Tir.v_name body2 = 1 ->
    changed := true;
    (* Merge fields and recurse so further chains are collapsed *)
    fuse_struct_expr ~changed
      (Tir.ELet (v3, Tir.EUpdate (Tir.AVar v1, merge_fields fields1 fields2), rest))

  (* ── Recurse into all other forms ──────────────────────────────────── *)
  | Tir.ELet (v, rhs, body) ->
    Tir.ELet (v, fuse_struct_expr ~changed rhs, fuse_struct_expr ~changed body)
  | Tir.ELetRec (fns, body) ->
    Tir.ELetRec (
      List.map (fun fd ->
        { fd with Tir.fn_body = fuse_struct_expr ~changed fd.Tir.fn_body }) fns,
      fuse_struct_expr ~changed body)
  | Tir.ECase (a, branches, default) ->
    Tir.ECase (a,
      List.map (fun b ->
        { b with Tir.br_body = fuse_struct_expr ~changed b.Tir.br_body }) branches,
      Option.map (fuse_struct_expr ~changed) default)
  | Tir.ESeq (e1, e2) ->
    Tir.ESeq (fuse_struct_expr ~changed e1, fuse_struct_expr ~changed e2)
  | other -> other

(** Module-level struct-update fusion pass.
    Pipeline position: Opt coordinator (after Defun/Perceus/Escape).
    Runs in the fixed-point loop alongside Inline/CProp/Fold/Simplify/DCE. *)
let settled_struct : unit Fn_memo.t = Fn_memo.create ()

let run_struct ~(changed : bool ref) (m : Tir.tir_module) : Tir.tir_module =
  reset_gensym ();
  Fn_memo.map_fns settled_struct ~changed (fun ~changed fd ->
    { fd with Tir.fn_body = fuse_struct_expr ~changed fd.Tir.fn_body }) m

(* ══ NativeArray map / map2 / fold chain fusion (phases B and C) ═════════════

   specs/plans/2026-09-28-nativearray-fusion-plan.md, "Design: fusion by body
   substitution".  Separate from the list patterns above, and stricter: every
   callback must be a lambda LITERAL bound in the same let chain as the call,
   and its BODY must be pure ([Purity.is_pure_ext] against the module's
   transitively-impure functions), not just the producer/consumer names.

     map(map(a, f), g)       → map(a, fn x -> let t = f_body[x] in g_body[t])
     map2(map(a, f), b, g)   → map2(a, b, fn (x, y) -> let t = f_body[x] in g_body[t, y])
     map2(a, map(b, f), g)   → map2(a, b, fn (x, y) -> let t = f_body[y] in g_body[x, t])
     map(map2(a, b, f), g)   → map2(a, b, fn (x, y) -> let t = f_body[x, y] in g_body[t])
     fold(map(a, f), z, g)   → fold(a, z, fn (s, x) -> let t = f_body[x] in g_body[s, t])

   The fold link (phase C) only ever removes the mapped intermediate: the fold
   keeps its own strict, in-order callback, which [Native_map_inline] then
   turns into the inline fold loop when the accumulator is a scalar.
   [sum(map(..))] is not handled here: it is fused after Perceus by
   [Native_map_inline]'s sum-map peephole, onto a loop that reassociates the
   sum exactly as the runtime's [native_*_arr_sum] does.

   Applied to a fixed point per chain, so longer chains collapse; a composed
   callback stands for at most [na_max_depth] original links.  The composed
   callback is a fresh single-use [ELetRec([fd], EAtom fv)] lambda bound
   right before the call, which is exactly the shape [Native_map_inline]
   turns into an inline loop after Defun/Opt.

   Runs right after the list patterns ([Contract_pipeline.run], opt only,
   native/wasm only, [MARCH_NO_NATIVEARR_FUSION=1] turns it off).  At that
   point NativeArray calls are still the stdlib wrappers ([NativeArray.map_int]
   …), which are recognised by name AND by their body being exactly the
   builtin call, so a user function that merely shares the name never
   matches.

   How a chain is analysed: the enclosing expression is flattened into a
   straight list of let / sequence items (nested let RHSs are floated out
   when no binder they introduce is mentioned by the continuation), so the
   producer binding, both callback bindings and the consumer all sit in one
   scope sequence.  The flattened form is only kept when something fused;
   otherwise the original expression is returned untouched, so a program
   without an eligible chain gets byte-identical TIR.

   Eligibility (all required; anything else is left alone):
   - the intermediate array is used exactly once, as an input of the consumer;
   - producer and consumer are wrappers of the same width, and the composed
     call has arity 1 or 2 (map2∘map2 would need a map3).  u8/i32 compose
     with the intermediate store's wrap made explicit ([na_narrow]); f32 is
     never fused, since nothing can round a scalar to binary32;
   - both callbacks are FnLambda literals in the chain, non-recursive, of the
     wrapper's arity, with pure bodies.  [Purity] counts `/` and `%` as
     impure (they trap on zero), so a dividing callback is left alone;
   - every item between the producer and the consumer is pure (closure
     creation counts as pure), so fusion never moves the producer's work —
     or its panics — across an observable effect;
   - nothing bound between a callback's (or the producer's) binding and the
     consumer reuses a name that callback body (or the producer's inputs)
     mentions, so substituted free variables keep their meaning;
   - the composed depth stays within [na_max_depth]. *)

module NaSet = Inline.SSet

let na_ctr = ref 0
(* ["lam"] names a FUNCTION (a composed callback, lifted by Defun).  With
   [Tir_names.fn_local_counters] the count restarts in every host, so the
   name carries its host, as lowering's [$lam3_Host] and [gensym]'s
   [$fused_mf_Host_0] do: nothing keyed by a function's name (the provenance
   table) then sees two hosts' first callback as one.  The other kinds are
   locals of the host. *)
let na_fresh prefix =
  incr na_ctr;
  if prefix = "lam" && !Tir_names.fn_local_counters then
    let host = match !Provenance.current_host with
      | Some h -> Tir_names.structural_tag h
      | None -> "top" in
    Printf.sprintf "$nafuse_lam%d_%s" !na_ctr host
  else Printf.sprintf "$nafuse_%s%d" prefix !na_ctr

(** Most original map links one composed callback may stand for. *)
let na_max_depth = 8

type na_kind = NaMap | NaFold

type na_wrapper = {
  w_width : string;
  w_arity : int;     (* callback arity *)
  w_kind  : na_kind;
}

let na_widths = [ "int"; "float"; "f32"; "i32"; "u8" ]

(** Wrapper fn name → width/arity/kind, for every module fn named
    [NativeArray.map_<w>]/[NativeArray.map2_<w>] (modulo a mono suffix) whose
    body is exactly [native_<w>_arr_map(2)(params…)], and every
    [NativeArray.fold_<w>(arr, acc, f)] whose body is exactly
    [native_<w>_arr_fold(acc, arr, f)] (the builtin swaps the first two). *)
let na_wrapper_table (m : Tir.tir_module) : (string, na_wrapper) Hashtbl.t =
  let t = Hashtbl.create 16 in
  List.iter (fun (fd : Tir.fn_def) ->
      let base = base_name fd.Tir.fn_name in
      List.iter (fun w ->
          List.iter (fun (arity, op) ->
              if base = Printf.sprintf "NativeArray.%s_%s" op w then
                let builtin = Printf.sprintf "native_%s_arr_%s" w op in
                match fd.Tir.fn_body with
                | Tir.EApp (b, args)
                  when b.Tir.v_name = builtin
                    && List.length fd.Tir.fn_params = arity + 1
                    && List.length args = arity + 1
                    && List.for_all2 (fun (p : Tir.var) a ->
                        match a with
                        | Tir.AVar v -> v.Tir.v_name = p.Tir.v_name
                        | _ -> false) fd.Tir.fn_params args ->
                  Hashtbl.replace t fd.Tir.fn_name
                    { w_width = w; w_arity = arity; w_kind = NaMap }
                | _ -> ())
            [ (1, "map"); (2, "map2") ];
          if base = Printf.sprintf "NativeArray.fold_%s" w then
            match fd.Tir.fn_params, fd.Tir.fn_body with
            | [ arr; acc; f ],
              Tir.EApp (b, [ Tir.AVar a0; Tir.AVar a1; Tir.AVar a2 ])
              when b.Tir.v_name = Printf.sprintf "native_%s_arr_fold" w
                && a0.Tir.v_name = acc.Tir.v_name
                && a1.Tir.v_name = arr.Tir.v_name
                && a2.Tir.v_name = f.Tir.v_name ->
              Hashtbl.replace t fd.Tir.fn_name { w_width = w; w_arity = 2; w_kind = NaFold }
            | _ -> ())
        na_widths)
    m.Tir.tm_fns;
  t

type na_item =
  | NBind of Tir.var * Tir.expr
  | NSeq of Tir.expr

let na_unflatten (items : na_item list) (term : Tir.expr) : Tir.expr =
  List.fold_right (fun it acc ->
      match it with
      | NBind (v, rhs) -> Tir.ELet (v, rhs, acc)
      | NSeq e -> Tir.ESeq (e, acc))
    items term

(** Flatten a let/seq spine into items + a terminal expression, floating a
    let RHS's own leading items out in front of the binding when none of the
    names they bind occurs in the continuation (or is the binding itself). *)
let rec na_flatten (e : Tir.expr) : na_item list * Tir.expr =
  match e with
  | Tir.ELet (v, rhs, body) ->
    let (bbs, bterm) = na_flatten body in
    let (rbs, rterm) = na_flatten rhs in
    if rbs = [] then (NBind (v, rhs) :: bbs, bterm)
    else begin
      let names = Inline.add_expr_names NaSet.empty body in
      let floatable = List.for_all (function
          | NBind (x, _) ->
            x.Tir.v_name <> v.Tir.v_name && not (NaSet.mem x.Tir.v_name names)
          | NSeq _ -> true) rbs in
      if floatable then (rbs @ (NBind (v, rterm) :: bbs), bterm)
      else (NBind (v, rhs) :: bbs, bterm)
    end
  | Tir.ESeq (e1, e2) ->
    let (bs, t) = na_flatten e2 in
    (NSeq e1 :: bs, t)
  | other -> ([], other)

(** A lambda literal binding: [let v = letrec [fd] in fd]. *)
let na_lambda_of_rhs : Tir.expr -> Tir.fn_def option = function
  | Tir.ELetRec ([ fd ], Tir.EAtom (Tir.AVar lv))
    when lv.Tir.v_name = fd.Tir.fn_name && fd.Tir.fn_kind = Tir.FnLambda ->
    Some fd
  | _ -> None

let na_last_and_init (l : 'a list) : ('a list * 'a) option =
  match List.rev l with
  | last :: rinit -> Some (List.rev rinit, last)
  | [] -> None

let na_take n l = List.filteri (fun i _ -> i < n) l
let na_drop n l = List.filteri (fun i _ -> i >= n) l

type na_ctx = {
  wrappers : (string, na_wrapper) Hashtbl.t;
  impure   : StringSet.t Lazy.t;
  depth    : (string, int) Hashtbl.t;   (* composed lambda name → links *)
}

let na_depth ctx (fd : Tir.fn_def) =
  match Hashtbl.find_opt ctx.depth fd.Tir.fn_name with Some d -> d | None -> 1

let na_dummy = Tir.EAtom (Tir.ALit (March_ast.Ast.LitBool false))

(** The intermediate array of a narrow integer width stores the producer's
    result wrapped (u8: mod 256, zero-extended; i32: mod 2^32, sign-extended)
    and the consumer reads that wrapped value back, so the composed body has
    to apply the same wrap between the two bodies — exactly
    [Eval_simd.u8_wrap]/[i32_wrap] and the runtime's C casts.  f32 would need
    a scalar binary32 rounding, which March has no builtin for, so f32 chains
    are never fused (see [na_fusible_width]). *)
let na_narrow (width : string) (body : Tir.expr) : Tir.expr =
  let int_op name a b =
    Tir.EApp (mk_var name (Tir.TFn ([ Tir.TInt; Tir.TInt ], Tir.TInt)), [ a; b ]) in
  let lit n = Tir.ALit (March_ast.Ast.LitInt n) in
  let fresh () = mk_var (na_fresh "w") Tir.TInt in
  match width with
  | "u8" ->
    let r = fresh () in
    Tir.ELet (r, body, int_op "int_and" (Tir.AVar r) (lit 0xff))
  | "i32" ->
    let r = fresh () and lo = fresh () and fl = fresh () in
    Tir.ELet (r, body,
      Tir.ELet (lo, int_op "int_and" (Tir.AVar r) (lit 0xffffffff),
        Tir.ELet (fl, int_op "int_xor" (Tir.AVar lo) (lit 0x80000000),
          int_op "-" (Tir.AVar fl) (lit 0x80000000))))
  | _ -> body

let na_fusible_width w = w <> "f32"

(** Try ONE fusion in the chain [items]/[term].  Returns the rewritten chain,
    or [None] when no consumer in it is eligible. *)
let na_try_one (ctx : na_ctx) (items : na_item array) (term : Tir.expr)
    : (na_item list * Tir.expr) option =
  let n = Array.length items in
  let binder i = match items.(i) with NBind (x, _) -> Some x.Tir.v_name | NSeq _ -> None in
  (* last index < [before] binding [name] *)
  let find_binding name before =
    let rec go i = if i < 0 then None
      else if binder i = Some name then Some i else go (i - 1) in
    go (before - 1)
  in
  let binders_between lo hi =      (* binder names at indices lo < i < hi *)
    let s = ref NaSet.empty in
    for i = lo + 1 to hi - 1 do
      match binder i with Some x -> s := NaSet.add x !s | None -> ()
    done; !s
  in
  let rest_after i =
    na_unflatten (Array.to_list (Array.sub items (i + 1) (n - i - 1))) term in
  let item_pure i = match items.(i) with
    | NBind (_, rhs) when na_lambda_of_rhs rhs <> None -> true
    | NBind (_, rhs) | NSeq rhs -> Purity.is_pure_ext (Lazy.force ctx.impure) rhs
  in
  let all_pure_between lo hi =
    let ok = ref true in
    for k = lo + 1 to hi - 1 do if !ok && not (item_pure k) then ok := false done;
    !ok
  in
  let lambda_at name before arity =
    match find_binding name before with
    | Some i ->
      (match items.(i) with
       | NBind (_, rhs) ->
         (match na_lambda_of_rhs rhs with
          | Some fd
            when List.length fd.Tir.fn_params = arity
              && use_count fd.Tir.fn_name fd.Tir.fn_body = 0
              && Purity.is_pure_ext (Lazy.force ctx.impure) fd.Tir.fn_body ->
            Some (i, fd)
          | _ -> None)
       | NSeq _ -> None)
    | None -> None
  in
  let consumer_at j =
    let e = if j = n then term
      else match items.(j) with NBind (_, rhs) -> rhs | NSeq _ -> na_dummy in
    match e with
    | Tir.EApp (g, gargs) ->
      (match Hashtbl.find_opt ctx.wrappers g.Tir.v_name with
       | Some wg when List.length gargs = wg.w_arity + 1 -> Some (g, wg, gargs)
       | _ -> None)
    | _ -> None
  in
  let names_of fd = Inline.add_expr_names NaSet.empty (Tir.ELetRec ([ fd ], na_dummy)) in
  let disjoint a b = NaSet.is_empty (NaSet.inter a b) in
  (* Splice the composed callback [cfd] (bound to a fresh [h]) and the new
     [call] into the chain in place of the consumer at [j]; the producer at
     [it] disappears, and a callback binding nothing references any more is
     dropped. *)
  let splice ~j ~it ~fv ~gv ~fdf ~fdg (cfd : Tir.fn_def) (call_of : Tir.atom -> Tir.expr) =
    let cb_ty = Tir.TFn (List.map (fun (v : Tir.var) -> v.Tir.v_ty) cfd.Tir.fn_params,
                         cfd.Tir.fn_ret_ty) in
    Provenance.record cfd.Tir.fn_name
      ~derived:(Provenance.Fusion_of (fdf.Tir.fn_name, fdg.Tir.fn_name))
      ~pass:"fusion_nativearr" ();
    Hashtbl.replace ctx.depth cfd.Tir.fn_name (na_depth ctx fdf + na_depth ctx fdg);
    let h = mk_var (na_fresh "cb") cb_ty in
    let cb_item =
      NBind (h, Tir.ELetRec ([ cfd ], Tir.EAtom (Tir.AVar (mk_var cfd.Tir.fn_name cb_ty)))) in
    let call = call_of (Tir.AVar h) in
    let acc = ref [] in
    for k = 0 to n - 1 do
      if k = it then ()
      else if k = j then begin
        acc := cb_item :: !acc;
        (match items.(k) with
         | NBind (v, _) -> acc := NBind (v, call) :: !acc
         | NSeq _ -> assert false)
      end
      else acc := items.(k) :: !acc
    done;
    let new_term = if j = n then call else term in
    let new_items = List.rev (if j = n then cb_item :: !acc else !acc) in
    let rec prune kept = function
      | [] -> List.rev kept
      | (NBind (v, rhs) as item) :: rest ->
        let dead =
          (v.Tir.v_name = fv.Tir.v_name || v.Tir.v_name = gv.Tir.v_name)
          && na_lambda_of_rhs rhs <> None
          && use_count v.Tir.v_name (na_unflatten rest new_term) = 0 in
        prune (if dead then kept else item :: kept) rest
      | item :: rest -> prune (item :: kept) rest
    in
    (prune [] new_items, new_term)
  in
  let mk_lambda params ret_ty body =
    { Tir.fn_name = na_fresh "lam"; fn_params = params;
      fn_ret_ty = ret_ty; fn_body = body; fn_kind = Tir.FnLambda } in
  (* map/map2 consumer: input [p] of the consumer is the producer's result,
     and the consumer's callback parameter [p] is its element. *)
  let rewrite ~j ~p ~it ~g ~wg ~gin ~gv ~f ~wf ~fin ~fv ~fdf ~fdg =
    let m = wf.w_arity in
    let new_inputs = na_take p gin @ fin @ na_drop (p + 1) gin in
    let (fps, fbody) = Inline.alpha_rename fdf.Tir.fn_params fdf.Tir.fn_body in
    let (gps, gbody) = Inline.alpha_rename fdg.Tir.fn_params fdg.Tir.fn_body in
    let tys vs = List.map (fun (v : Tir.var) -> v.Tir.v_ty) vs in
    let param_tys =
      tys (na_take p fdg.Tir.fn_params) @ tys fdf.Tir.fn_params
      @ tys (na_drop (p + 1) fdg.Tir.fn_params) in
    let params = List.map (fun ty -> mk_var (na_fresh "x") ty) param_tys in
    let atoms = List.map (fun v -> Tir.AVar v) params in
    let f_args = na_take m (na_drop p atoms) in
    let g_other_params = na_take p gps @ na_drop (p + 1) gps in
    let g_other_args = na_take p atoms @ na_drop (p + m) atoms in
    let body =
      Inline.subst_args fps f_args
        (Tir.ELet (List.nth gps p, na_narrow wf.w_width fbody,
                   Inline.subst_args g_other_params g_other_args gbody)) in
    let cfd = mk_lambda params fdg.Tir.fn_ret_ty body in
    (* map∘map2 becomes a map2: call the producer's wrapper (same width). *)
    let call_var = if wg.w_arity - 1 + m = wg.w_arity then g else f in
    splice ~j ~it ~fv ~gv ~fdf ~fdg cfd (fun h -> Tir.EApp (call_var, new_inputs @ [ h ]))
  in
  (* fold consumer [fold(t, z, g)] with [t = map(a, f)]: the ARRAY input (0)
     is the producer's result and the callback's ELEMENT is its parameter 1;
     parameter 0 (the accumulator) passes through. *)
  let rewrite_fold ~j ~it ~g ~gin ~gv ~wf ~fin ~fv ~fdf ~fdg =
    let (fps, fbody) = Inline.alpha_rename fdf.Tir.fn_params fdf.Tir.fn_body in
    let (gps, gbody) = Inline.alpha_rename fdg.Tir.fn_params fdg.Tir.fn_body in
    match gps, fdg.Tir.fn_params, fdf.Tir.fn_params with
    | [ gs; ge ], [ s0; _ ], [ x0 ] ->
      let s = mk_var (na_fresh "x") s0.Tir.v_ty in
      let x = mk_var (na_fresh "x") x0.Tir.v_ty in
      let body =
        Inline.subst_args fps [ Tir.AVar x ]
          (Tir.ELet (ge, na_narrow wf.w_width fbody,
                     Inline.subst_args [ gs ] [ Tir.AVar s ] gbody)) in
      let cfd = mk_lambda [ s; x ] fdg.Tir.fn_ret_ty body in
      let new_inputs = fin @ na_drop 1 gin in
      splice ~j ~it ~fv ~gv ~fdf ~fdg cfd (fun h -> Tir.EApp (g, new_inputs @ [ h ]))
    | _ -> assert false   (* arities checked by [lambda_at] *)
  in
  let try_at j (g, wg, gargs) p =
    match na_last_and_init gargs with
    | Some (gin, Tir.AVar gv) ->
      (match List.nth gin p with
       | Tir.AVar t ->
         (match find_binding t.Tir.v_name j with
          | Some it ->
            (match items.(it) with
             | NBind (_, Tir.EApp (f, fargs)) ->
               (match Hashtbl.find_opt ctx.wrappers f.Tir.v_name, na_last_and_init fargs with
                | Some wf, Some (fin, Tir.AVar fv)
                  when wf.w_kind = NaMap
                    && (wg.w_kind = NaMap || (p = 0 && wf.w_arity = 1))
                    && wf.w_width = wg.w_width
                    && na_fusible_width wf.w_width
                    && List.length fargs = wf.w_arity + 1
                    && wg.w_arity - 1 + wf.w_arity <= 2
                    && use_count t.Tir.v_name (rest_after it) = 1
                    && all_pure_between it j ->
                  (match lambda_at fv.Tir.v_name it wf.w_arity,
                         lambda_at gv.Tir.v_name j wg.w_arity with
                   | Some (i_f, fdf), Some (i_g, fdg)
                     when na_depth ctx fdf + na_depth ctx fdg <= na_max_depth
                       && disjoint (binders_between i_f j) (names_of fdf)
                       && disjoint (binders_between i_g j) (names_of fdg)
                       && disjoint (binders_between it j)
                         (List.fold_left Inline.add_atom_name NaSet.empty fin) ->
                     (match wg.w_kind with
                      | NaMap -> Some (rewrite ~j ~p ~it ~g ~wg ~gin ~gv ~f ~wf ~fin ~fv ~fdf ~fdg)
                      | NaFold -> Some (rewrite_fold ~j ~it ~g ~gin ~gv ~wf ~fin ~fv ~fdf ~fdg))
                   | _ -> None)
                | _ -> None)
             | _ -> None)
          | None -> None)
       | _ -> None)
    | _ -> None
  in
  let rec scan j =
    if j > n then None
    else
      match consumer_at j with
      | None -> scan (j + 1)
      | Some ((_, wg, _) as c) ->
        let rec over_p p =
          if p >= wg.w_arity then None
          else match try_at j c p with
            | Some r -> Some r
            | None -> over_p (p + 1)
        in
        (match over_p 0 with Some r -> Some r | None -> scan (j + 1))
  in
  scan 0

(** Fuse every eligible link of the chain rooted at [e]; [e] is returned
    unchanged (physically) when nothing fused. *)
let rec na_fuse_chain (ctx : na_ctx) (e : Tir.expr) : Tir.expr =
  let (items, term) = na_flatten e in
  let rec loop items term fused budget =
    if budget = 0 then (items, term, fused)
    else match na_try_one ctx (Array.of_list items) term with
      | Some (items', term') -> loop items' term' true (budget - 1)
      | None -> (items, term, fused)
  in
  let (items', term', fused) = loop items term false 256 in
  if fused then na_renest items' term' else e

(** Rebuild a flattened chain, moving every lambda binding whose only use is
    the very next item back INTO that item's RHS ([let v = let h = lam in
    map(a, h)]) — the lowering's own shape.  [Native_map_inline] only sees a
    closure through the alias let that inlining the wrapper leaves behind
    when the closure is bound in the same RHS as the call, so a lambda left
    floated in front of the binding would silently lose the inline loop. *)
and na_renest (items : na_item list) (term : Tir.expr) : Tir.expr =
  let rec go = function
    | [] -> ([], term)
    | NBind (h, lam) :: rest when na_lambda_of_rhs lam <> None ->
      let (rest', term') = go rest in
      let total = use_count h.Tir.v_name (na_unflatten rest' term') in
      (match rest' with
       | NBind (v, rhs) :: tl when total = 1 && use_count h.Tir.v_name rhs = 1 ->
         (NBind (v, Tir.ELet (h, lam, rhs)) :: tl, term')
       | [] when total = 1 -> ([], Tir.ELet (h, lam, term'))
       | _ -> (NBind (h, lam) :: rest', term'))
    | it :: rest ->
      let (rest', term') = go rest in
      (it :: rest', term')
  in
  let (items', term') = go items in
  na_unflatten items' term'

(** Rewrite chains bottom-up: nested chains (lambda bodies, case arms, the
    head of a sequence) first, then the chain [e] itself. *)
let rec na_rw (ctx : na_ctx) (e : Tir.expr) : Tir.expr =
  na_fuse_chain ctx (na_descend ctx e)

and na_descend ctx (e : Tir.expr) : Tir.expr =
  match e with
  | Tir.ELet (v, rhs, body) -> Tir.ELet (v, na_descend ctx rhs, na_descend ctx body)
  | Tir.ESeq (e1, e2) -> Tir.ESeq (na_rw ctx e1, na_descend ctx e2)
  | Tir.ELetRec (fns, body) ->
    Tir.ELetRec (List.map (fun fd -> { fd with Tir.fn_body = na_rw ctx fd.Tir.fn_body }) fns,
                 na_rw ctx body)
  | Tir.ECase (a, brs, def) ->
    Tir.ECase (a,
               List.map (fun b -> { b with Tir.br_body = na_rw ctx b.Tir.br_body }) brs,
               Option.map (na_rw ctx) def)
  | other -> other

(** Calls to a wrapper in [e] (prefilter: a chain needs at least two). *)
let rec na_wrapper_calls wrappers (e : Tir.expr) : int =
  let go = na_wrapper_calls wrappers in
  match e with
  | Tir.EApp (f, _) -> if Hashtbl.mem wrappers f.Tir.v_name then 1 else 0
  | Tir.ELet (_, a, b) | Tir.ESeq (a, b) -> go a + go b
  | Tir.ELetRec (fns, body) ->
    List.fold_left (fun s fd -> s + go fd.Tir.fn_body) (go body) fns
  | Tir.ECase (_, brs, def) ->
    List.fold_left (fun s b -> s + go b.Tir.br_body)
      (Option.fold ~none:0 ~some:go def) brs
  | _ -> 0

(** Module-level NativeArray map/map2 fusion.  Resets its own fresh-name
    counter, so the output depends only on the input module; with
    [Tir_names.fn_local_counters] the counter also restarts in every function
    it rewrites, and a composed callback's name carries its host
    ([na_fresh]). *)
let run_nativearr (m : Tir.tir_module) : Tir.tir_module =
  na_ctr := 0;
  let wrappers = na_wrapper_table m in
  if Hashtbl.length wrappers = 0 then m
  else begin
    let ctx = { wrappers; impure = lazy (Purity.impure_fns_of_module m);
                depth = Hashtbl.create 8 } in
    { m with Tir.tm_fns = List.map (fun (fd : Tir.fn_def) ->
          if Hashtbl.mem wrappers fd.Tir.fn_name
          || na_wrapper_calls wrappers fd.Tir.fn_body < 2 then fd
          else Tir_names.fn_counter_scope na_ctr @@ fun () ->
            Provenance.with_host fd.Tir.fn_name (fun () ->
              { fd with Tir.fn_body = na_rw ctx fd.Tir.fn_body }))
          m.Tir.tm_fns }
  end
