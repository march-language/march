(** SCRATCH, NOT FOR MERGING.  Experiment S1 of
    specs/plans/2026-12-29-resident-compiler-plan.md: a hash of what other
    modules can read of a module's typecheck result, that result cut out of
    the check's state, and a check that reuses stored results.

    Switches (named S1_*, not MARCH_*: a MARCH_* variable is in the
    dependency layer's key):
      S1_SAVE=DIR     after pass 2, write each module group's result
      S1_LOAD=DIR     reuse the results in DIR where source and used
                      interfaces are unchanged
      S1_MODE=files|blob   one file per group, or one file for all
      S1_HASHES=FILE  write one line per module: name, hashes, components
      S1_SHARE=1      report type variables that two groups' results share
      S1_TIMES=1      print phase times
      S1_PERTURB=...  see [Typecheck] *)
module Ast = March_ast.Ast
module T = Typecheck_types
module E = Typecheck_env
module SM = Map.Make (String)

let opt v = match Sys.getenv_opt v with Some "" | None -> None | s -> s
let save_dir = opt "S1_SAVE"
let load_dir = opt "S1_LOAD"
let blob_mode = opt "S1_MODE" = Some "blob"
let on = save_dir <> None || load_dir <> None || opt "S1_HASHES" <> None

let times : (string * float) list ref = ref []
let last = ref 0.0
let t_start () = last := Unix.gettimeofday ()
let lap name =
  let t = Unix.gettimeofday () in
  let d = t -. !last in
  last := t;
  times := (if List.mem_assoc name !times
            then List.map (fun (n, v) -> if n = name then (n, v +. d) else (n, v)) !times
            else (name, d) :: !times)
let report_times () =
  if opt "S1_TIMES" <> None then
    List.iter (fun (n, d) -> Printf.eprintf "[s1-time] %s %.1f\n" n (d *. 1000.)) (List.rev !times)

(* ── Canonical text ──────────────────────────────────────────────────── *)

let is_span (o : Obj.t) =
  Obj.is_block o && Obj.tag o = 0 && Obj.size o = 5
  && Obj.is_block (Obj.field o 0) && Obj.tag (Obj.field o 0) = Obj.string_tag
  && Obj.is_int (Obj.field o 1) && Obj.is_int (Obj.field o 2)
  && Obj.is_int (Obj.field o 3) && Obj.is_int (Obj.field o 4)

(* Any closure-free value with no type variable in it (AST, names). *)
let rec raw ~spans b (o : Obj.t) =
  if Obj.is_int o then (Buffer.add_char b 'i'; Buffer.add_string b (string_of_int (Obj.obj o)))
  else if (not spans) && is_span o then Buffer.add_char b '@'
  else
    let tag = Obj.tag o in
    if tag = Obj.string_tag then begin
      let s : string = Obj.obj o in
      Buffer.add_string b (string_of_int (String.length s));
      Buffer.add_char b ':'; Buffer.add_string b s
    end
    else if tag = Obj.double_tag then Buffer.add_string b (string_of_float (Obj.obj o))
    else if tag >= Obj.no_scan_tag || tag = Obj.closure_tag then Buffer.add_string b "<opaque>"
    else begin
      Buffer.add_char b '('; Buffer.add_string b (string_of_int tag);
      for i = 0 to Obj.size o - 1 do raw ~spans b (Obj.field o i) done;
      Buffer.add_char b ')'
    end

let raw_str ~spans v = let b = Buffer.create 64 in raw ~spans b (Obj.repr v); Buffer.contents b

(* A type, its variables lettered by first occurrence. *)
let ty_text ~spans ~lin_ok (names : (int, int) Hashtbl.t) b (t : T.ty) =
  let rec go t = match t with
    | T.TVar { contents = T.Link t } -> go t
    | T.TVar { contents = T.Unbound (id, _) } ->
      let n = match Hashtbl.find_opt names id with
        | Some n -> n
        | None -> let n = Hashtbl.length names in Hashtbl.replace names id n; n in
      Buffer.add_string b (Printf.sprintf "'%d%s" n (if lin_ok id then "L" else ""))
    | T.TCon (n, args) -> Buffer.add_string b n; list args
    | T.TArrow (x, y) -> Buffer.add_string b "->"; list [ x; y ]
    | T.TTuple ts -> Buffer.add_string b "#"; list ts
    | T.TRecord fs ->
      Buffer.add_char b '{';
      List.iter (fun (n, t) -> Buffer.add_string b n; Buffer.add_char b ':'; go t; Buffer.add_char b ',') fs;
      Buffer.add_char b '}'
    | T.TLin (l, t) -> raw ~spans b (Obj.repr l); list [ t ]
    | T.TNat n -> Buffer.add_string b (string_of_int n)
    | T.TNatOp (o, x, y) -> raw ~spans b (Obj.repr o); list [ x; y ]
    | T.TChan s -> Buffer.add_string b "chan"; sess !s
    | T.TError -> Buffer.add_string b "!"
    | T.TRefine (t, v, e) ->
      Buffer.add_string b "refine "; Buffer.add_string b v; raw ~spans b (Obj.repr e); list [ t ]
  and list ts =
    Buffer.add_char b '('; List.iter (fun t -> go t; Buffer.add_char b ',') ts; Buffer.add_char b ')'
  and sess s = match s with
    | T.SSend (t, s) -> Buffer.add_string b "!"; go t; sess s
    | T.SRecv (t, s) -> Buffer.add_string b "?"; go t; sess s
    | T.SChoose l | T.SOffer l | T.SOfferPending l ->
      Buffer.add_string b (match s with T.SChoose _ -> "+" | T.SOffer _ -> "&" | _ -> "&?");
      List.iter (fun (n, s) -> Buffer.add_string b n; sess s) l
    | s -> Buffer.add_string b (match s with T.SEnd -> "end" | _ -> "<s>")
  in go t

let constraint_text ~spans ~lin_ok names (c : T.constraint_) =
  let b = Buffer.create 32 in
  let go p t = Buffer.add_string b p; ty_text ~spans ~lin_ok names b t in
  (match c with
   | T.CNum t -> go "num " t | T.CAdd t -> go "add " t | T.COrd t -> go "ord " t
   | T.CInterface (n, t) -> go ("iface " ^ n ^ " ") t
   | T.CADTBound (n, t) -> go ("adt " ^ n ^ " ") t
   | T.CTNatBound t -> go "nat " t);
  Buffer.contents b

let scheme_text ~spans ~lin_ok (s : T.scheme) =
  let names = Hashtbl.create 8 and b = Buffer.create 64 in
  (match s with
   | T.Mono t -> Buffer.add_string b "mono "; ty_text ~spans ~lin_ok names b t
   | T.Poly (_ids, cs, t) ->
     ty_text ~spans ~lin_ok names b t;
     (* The order constraints were collected in is the body's, not the
        caller's business. *)
     List.iter (fun c -> Buffer.add_string b " when "; Buffer.add_string b c)
       (List.sort_uniq compare (List.map (constraint_text ~spans ~lin_ok names) cs)));
  Buffer.contents b

(* ── A module's contribution to the environment ──────────────────────── *)

(* Every [env] field that checking a module can change for a later one: the
   record update at the end of [check_decl]'s [DMod] arm, and [bind_vars]. *)
type env_delta = {
  d_vars : (string * T.scheme option) list;     (* None: the key was removed *)
  d_types : (string * int option) list;
  d_ctors : (string * E.ctor_info list option) list;
  d_records : (string * (string list * (string * Ast.ty) list) option) list;
  d_qual_fn_names : (string * unit option) list;
  d_qual_fn_arities : (string * (int * Ast.span) option) list;
  d_param_call_arities : (string * (Ast.span * (string * int option) list) option) list;
  d_local_mods : (string * string list option) list;
  d_module_caps : (string * string list) list;
  d_module_need_scopes : (string * (string * string option) list) list;
  d_proof_caps : (string * string) list;
  d_cap_dicts : (string * string) list;
  d_always_linear : string list;
  d_no_panic : string list;
}

(* Keys bound differently in [b] than in [a].  Walks both in key order. *)
let map_diff (a : 'v E.StrMap.t) (b : 'v E.StrMap.t) : (string * 'v option) list =
  if a == b then []
  else
    let rec go acc sa sb = match Seq.uncons sa, Seq.uncons sb with
      | None, None -> List.rev acc
      | None, Some ((k, v), sb) -> go ((k, Some v) :: acc) Seq.empty sb
      | Some ((k, _), sa), None -> go ((k, None) :: acc) sa Seq.empty
      | Some ((ka, va), sa'), Some ((kb, vb), sb') ->
        let c = String.compare ka kb in
        if c = 0 then go (if va == vb then acc else (kb, Some vb) :: acc) sa' sb'
        else if c < 0 then go ((ka, None) :: acc) sa' (Seq.cons (kb, vb) sb')
        else go ((kb, Some vb) :: acc) (Seq.cons (ka, va) sa') sb' in
    go [] (E.StrMap.to_seq a) (E.StrMap.to_seq b)

let map_apply m l =
  List.fold_left (fun m (k, v) -> match v with
      | Some v -> E.StrMap.add k v m | None -> E.StrMap.remove k m) m l

(* What was consed onto [a] to give [b]; the whole of [b] when it is not an
   extension of [a]. *)
let list_diff (a : 'a list) (b : 'a list) : 'a list =
  let rec go acc l = if l == a then Some (List.rev acc)
    else match l with [] -> None | x :: r -> go (x :: acc) r in
  match go [] b with Some l -> l | None -> b

let env_delta (a : E.env) (b : E.env) : env_delta = {
  d_vars = map_diff a.E.vars b.E.vars;
  d_types = map_diff a.E.types b.E.types;
  d_ctors = map_diff a.E.ctors b.E.ctors;
  d_records = map_diff a.E.records b.E.records;
  d_qual_fn_names =
    List.filter (fun (k, _) -> not (E.StrMap.mem k a.E.qual_fn_names))
      (map_diff a.E.qual_fn_names b.E.qual_fn_names);
  d_qual_fn_arities = map_diff a.E.qual_fn_arities b.E.qual_fn_arities;
  d_param_call_arities = map_diff a.E.param_call_arities b.E.param_call_arities;
  d_local_mods = map_diff a.E.local_mods b.E.local_mods;
  d_module_caps = list_diff a.E.module_caps b.E.module_caps;
  d_module_need_scopes = list_diff a.E.module_need_scopes b.E.module_need_scopes;
  d_proof_caps = list_diff a.E.proof_caps b.E.proof_caps;
  d_cap_dicts = list_diff a.E.cap_dicts b.E.cap_dicts;
  d_always_linear = list_diff a.E.always_linear_types b.E.always_linear_types;
  d_no_panic = list_diff a.E.no_panic_modules b.E.no_panic_modules }

let env_apply (e : E.env) (d : env_delta) : E.env =
  { e with
    E.vars = map_apply e.E.vars d.d_vars;
    types = map_apply e.E.types d.d_types;
    ctors = map_apply e.E.ctors d.d_ctors;
    records = map_apply e.E.records d.d_records;
    qual_fn_names = map_apply e.E.qual_fn_names d.d_qual_fn_names;
    qual_fn_arities = map_apply e.E.qual_fn_arities d.d_qual_fn_arities;
    param_call_arities = map_apply e.E.param_call_arities d.d_param_call_arities;
    local_mods = map_apply e.E.local_mods d.d_local_mods;
    module_caps = d.d_module_caps @ e.E.module_caps;
    module_need_scopes = d.d_module_need_scopes @ e.E.module_need_scopes;
    proof_caps = d.d_proof_caps @ e.E.proof_caps;
    cap_dicts = d.d_cap_dicts @ e.E.cap_dicts;
    always_linear_types = d.d_always_linear @ e.E.always_linear_types;
    no_panic_modules = d.d_no_panic @ e.E.no_panic_modules }

(* ── The side tables ─────────────────────────────────────────────────── *)

(* A table is cut by the file of its span keys, or by comparing it with what
   it held before the module. *)
type cut = By_file | By_snapshot
type table = { t_name : string; t_cut : cut; t_h : (Obj.t, Obj.t) Hashtbl.t }
type cell = { c_name : string; c_get : unit -> Obj.t list; c_set : Obj.t list -> unit }

let tbl name cut (h : ('a, 'b) Hashtbl.t) = { t_name = name; t_cut = cut; t_h = Obj.magic h }
let cell name (r : 'a list ref) =
  let r : Obj.t list ref = Obj.magic r in
  { c_name = name; c_get = (fun () -> !r); c_set = (fun l -> r := l) }

type result = {
  r_members : string list;
  r_src : (string * string) list;             (* module, digest of its source *)
  r_deps : (string * string) list;            (* used module, its hash then *)
  r_world : string;                           (* the flat type namespace then *)
  r_hash : (string * string) list;            (* each member's interface hash *)
  mutable r_delta : env_delta;
  mutable r_tables : (string * (Obj.t * Obj.t) list) list;
  r_cells : (string * Obj.t list) list;
}

let snapshot (ts : table list) =
  List.filter_map (fun t -> if t.t_cut = By_snapshot then Some (t, Hashtbl.copy t.t_h) else None) ts

let added_since snaps =
  List.filter_map (fun (t, old) ->
      let l = Hashtbl.fold (fun k v acc ->
          if List.exists (fun v' -> v' == v) (Hashtbl.find_all old k) then acc
          else (k, v) :: acc) t.t_h [] in
      if l = [] then None else Some (t.t_name, l)) snaps

let span_file (k : Obj.t) = (Obj.obj k : Ast.span).Ast.file

let write path s = Out_channel.with_open_bin path (fun oc -> Out_channel.output_string oc s)
let read path = In_channel.with_open_bin path In_channel.input_all
let digest s = Digest.to_hex (Digest.string s)

(* The ids of the type variables, still unbound, reachable from a value: a
   [TVar] cell is found by its shape [ref (Unbound (id, level))], checked
   against the ids handed out. *)
let unbound_ids (visit : int -> unit) (tys : T.ty Seq.t) =
  let rec go t = match t with
    | T.TVar { contents = T.Link t } -> go t
    | T.TVar { contents = T.Unbound (id, _) } -> visit id
    | T.TCon (_, l) | T.TTuple l -> List.iter go l
    | T.TArrow (a, b) | T.TNatOp (_, a, b) -> go a; go b
    | T.TRecord l -> List.iter (fun (_, t) -> go t) l
    | T.TLin (_, t) | T.TRefine (t, _, _) -> go t
    | T.TNat _ | T.TChan _ | T.TError -> () in
  Seq.iter go tys
