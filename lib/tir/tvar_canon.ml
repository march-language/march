(** Stable names for the type variables monomorphisation leaves behind
    (dev builds; specs/progress/2026-12-26-emit-skip.md).

    A type the checker never pinned down (the element type of an empty list
    nobody reads, a bare [None]) reaches the TIR as a type variable named
    after the checker's running counter: [TVar "_155432"].  Nothing gives the
    variable a value, and code treats it as an erased pointer.  But the NAME
    is in every signature and type that mentions it, and the counter moves
    with almost any edit: one more literal in one function renamed four
    closure types and dozens of signatures across forgepm.  A unit whose code
    did not change then had another TIR, and its pre-emit key
    ([March_cas.Unit_key]) missed.

    This pass renames every such variable, over the whole module, to a name
    that depends on where the variable first appears (the first function
    that mentions it, else the first type, and its position there) and not
    on the counter.

    It is a renaming and nothing else: one-to-one, applied to every type in
    the module at once, so two types are equal after it exactly when they
    were before.  Only names of the form [_<digits>] are renamed (the
    checker's); a declared parameter ([a], [b]) and lowering's placeholder
    [_] are left alone, and the new names have the same form.

    It runs right after {!Mono}, before any pass builds a table from the
    module's types (the kind table, Perceus, the unwind planner), and only
    under {!Tir_names.fn_local_counters}: a dev build, where names are
    already numbered per function so that an edit does not rename what it
    did not touch.  A release build's TIR is what it was. *)

let is_residual (n : string) : bool =
  let l = String.length n in
  l >= 2 && n.[0] = '_'
  && (let ok = ref true in
      for i = 1 to l - 1 do
        match String.unsafe_get n i with '0' .. '9' -> () | _ -> ok := false
      done;
      !ok)

type state = {
  names : (string, string) Hashtbl.t;      (* old name -> new name *)
  taken : (int, unit) Hashtbl.t;           (* numbers in use *)
  mutable owner : string;                  (* the definition being walked *)
  mutable next : int;                      (* variables first seen in it so far *)
}

let rename (st : state) (n : string) : string =
  match Hashtbl.find_opt st.names n with
  | Some n' -> n'
  | None ->
    (* A number from the owner and the position; the next free one when two
       owners' numbers meet, so the map stays one-to-one. *)
    let k = ref (Hashtbl.hash (st.owner, st.next) land 0x3FFFFFFF) in
    while Hashtbl.mem st.taken !k do incr k done;
    Hashtbl.replace st.taken !k ();
    st.next <- st.next + 1;
    let n' = "_" ^ string_of_int !k in
    Hashtbl.replace st.names n n';
    n'

(* [ty] with its residual variables renamed; [ty] itself when it has none. *)
let rec map_ty (st : state) (ty : Tir.ty) : Tir.ty =
  match ty with
  | Tir.TInt | Tir.TFloat | Tir.TBool | Tir.TString | Tir.TUnit -> ty
  | Tir.TVar n -> if is_residual n then Tir.TVar (rename st n) else ty
  | Tir.TTuple ts ->
    let ts' = map_tys st ts in if ts' == ts then ty else Tir.TTuple ts'
  | Tir.TRecord fs ->
    let changed = ref false in
    let fs' = List.map (fun ((n, t) as f) ->
        let t' = map_ty st t in
        if t' == t then f else (changed := true; (n, t'))) fs in
    if !changed then Tir.TRecord fs' else ty
  | Tir.TCon (n, args) ->
    let args' = map_tys st args in if args' == args then ty else Tir.TCon (n, args')
  | Tir.TFn (ps, r) ->
    let ps' = map_tys st ps in
    let r' = map_ty st r in
    if ps' == ps && r' == r then ty else Tir.TFn (ps', r')
  | Tir.TPtr t -> let t' = map_ty st t in if t' == t then ty else Tir.TPtr t'

and map_tys (st : state) (ts : Tir.ty list) : Tir.ty list =
  let changed = ref false in
  let ts' = List.map (fun t ->
      let t' = map_ty st t in
      if t' != t then changed := true;
      t') ts in
  if !changed then ts' else ts

let map_var st (v : Tir.var) : Tir.var =
  let t = map_ty st v.Tir.v_ty in
  if t == v.Tir.v_ty then v else { v with Tir.v_ty = t }

let map_atom st (a : Tir.atom) : Tir.atom =
  match a with
  | Tir.AVar v -> let v' = map_var st v in if v' == v then a else Tir.AVar v'
  | Tir.ADefRef _ | Tir.ALit _ -> a

(* Every constructor is named: a new one must say where its types are. *)
let rec map_expr st (e : Tir.expr) : Tir.expr =
  let atoms = List.map (map_atom st) in
  match e with
  | Tir.EAtom a -> Tir.EAtom (map_atom st a)
  | Tir.EApp (f, args) -> Tir.EApp (map_var st f, atoms args)
  | Tir.ECallPtr (f, args) -> Tir.ECallPtr (map_atom st f, atoms args)
  | Tir.ELet (v, a, b) ->
    let v = map_var st v in
    let a = map_expr st a in
    Tir.ELet (v, a, map_expr st b)
  | Tir.ELetRec (fns, body) ->
    let fns = List.map (map_fn st) fns in
    Tir.ELetRec (fns, map_expr st body)
  | Tir.ECase (a, brs, def) ->
    let a = map_atom st a in
    let brs = List.map (fun (br : Tir.branch) ->
        let vars = List.map (map_var st) br.Tir.br_vars in
        { br with Tir.br_vars = vars; br_body = map_expr st br.Tir.br_body }) brs in
    Tir.ECase (a, brs, Option.map (map_expr st) def)
  | Tir.ETuple xs -> Tir.ETuple (atoms xs)
  | Tir.ERecord fs -> Tir.ERecord (List.map (fun (n, a) -> (n, map_atom st a)) fs)
  | Tir.EField (a, n) -> Tir.EField (map_atom st a, n)
  | Tir.EUpdate (a, fs) ->
    let a = map_atom st a in
    Tir.EUpdate (a, List.map (fun (n, x) -> (n, map_atom st x)) fs)
  | Tir.EAlloc (ty, args) -> let ty = map_ty st ty in Tir.EAlloc (ty, atoms args)
  | Tir.EStackAlloc (ty, args) -> let ty = map_ty st ty in Tir.EStackAlloc (ty, atoms args)
  | Tir.EFree a -> Tir.EFree (map_atom st a)
  | Tir.EIncRC a -> Tir.EIncRC (map_atom st a)
  | Tir.EDecRC a -> Tir.EDecRC (map_atom st a)
  | Tir.EAtomicIncRC a -> Tir.EAtomicIncRC (map_atom st a)
  | Tir.EAtomicDecRC a -> Tir.EAtomicDecRC (map_atom st a)
  | Tir.EReuse (a, ty, args) ->
    let a = map_atom st a in
    let ty = map_ty st ty in
    Tir.EReuse (a, ty, atoms args)
  | Tir.ESeq (a, b) -> let a = map_expr st a in Tir.ESeq (a, map_expr st b)
  | Tir.EAllocHole (tok, ty, args, hole) ->
    let tok = Option.map (map_atom st) tok in
    let ty = map_ty st ty in
    Tir.EAllocHole (tok, ty, atoms args, hole)
  | Tir.ESetField (o, i, v) -> let o = map_atom st o in Tir.ESetField (o, i, map_atom st v)

and map_fn st (fn : Tir.fn_def) : Tir.fn_def =
  let params = List.map (map_var st) fn.Tir.fn_params in
  let ret = map_ty st fn.Tir.fn_ret_ty in
  { fn with Tir.fn_params = params; fn_ret_ty = ret; fn_body = map_expr st fn.Tir.fn_body }

let map_type_def st (td : Tir.type_def) : Tir.type_def =
  match td with
  | Tir.TDVariant (n, ctors) ->
    Tir.TDVariant (n, List.map (fun (c, tys) -> (c, map_tys st tys)) ctors)
  | Tir.TDRecord (n, fs) -> Tir.TDRecord (n, List.map (fun (f, t) -> (f, map_ty st t)) fs)
  | Tir.TDClosure (n, tys) -> Tir.TDClosure (n, map_tys st tys)

let type_def_name = function
  | Tir.TDVariant (n, _) | Tir.TDRecord (n, _) | Tir.TDClosure (n, _) -> n

(** Rename the residual type variables of [m].  The number of variables
    renamed is returned for the tests. *)
let run_counting (m : Tir.tir_module) : Tir.tir_module * int =
  let st = { names = Hashtbl.create 256; taken = Hashtbl.create 256; owner = ""; next = 0 } in
  let enter owner = st.owner <- owner; st.next <- 0 in
  (* Functions first, then types, then externs: a variable is named after
     the first FUNCTION that mentions it when there is one.  A closure's type
     is listed among the types in the order lambdas were lifted, which moves
     when a lambda is added elsewhere; the function that builds the closure
     does not. *)
  let fns = List.map (fun (fn : Tir.fn_def) -> enter ("fn " ^ fn.Tir.fn_name); map_fn st fn)
      m.Tir.tm_fns in
  let types = List.map (fun td -> enter ("type " ^ type_def_name td); map_type_def st td)
      m.Tir.tm_types in
  let externs = List.map (fun (ed : Tir.extern_decl) ->
      enter ("extern " ^ ed.Tir.ed_march_name);
      let params = map_tys st ed.Tir.ed_params in
      { ed with Tir.ed_params = params; ed_ret = map_ty st ed.Tir.ed_ret })
      m.Tir.tm_externs in
  ({ m with Tir.tm_fns = fns; tm_types = types; tm_externs = externs }, Hashtbl.length st.names)

let run (m : Tir.tir_module) : Tir.tir_module = fst (run_counting m)
