(** The stored result of checking one module group, and the hash of what other
    modules can read of it (specs/features/typecheck-module-store.md).

    This file holds the parts that do not need the checker itself: the
    canonical text a hash is made of, the relocation of type-variable numbers,
    the difference between two environments, and the file format.
    [Typecheck] ("The module store") says what a group's result consists of.

    {b Anything that cannot be stored exactly is not stored} ({!Refused}): the
    group is then checked again on every build, which is always right. *)

module Ast = March_ast.Ast
module J = Typecheck_journal
open Typecheck_types
open Typecheck_env

(** Why a group's result is not stored. *)
exception Refused of string

(** A stored result that does not fit the program it is read into. *)
exception Stale of string

let refuse fmt = Printf.ksprintf (fun s -> raise (Refused s)) fmt
let stale fmt = Printf.ksprintf (fun s -> raise (Stale s)) fmt

let digest (s : string) : string = Digest.to_hex (Digest.string s)

(* ── Canonical text ──────────────────────────────────────────────────── *)

(* [Ast.span]: a file name and four integers.  No other node of the syntax
   tree has this shape. *)
let is_span (o : Obj.t) =
  Obj.is_block o && Obj.tag o = 0 && Obj.size o = 5
  && Obj.is_block (Obj.field o 0) && Obj.tag (Obj.field o 0) = Obj.string_tag
  && Obj.is_int (Obj.field o 1) && Obj.is_int (Obj.field o 2)
  && Obj.is_int (Obj.field o 3) && Obj.is_int (Obj.field o 4)

(** The text of a value made of data alone (syntax, names, lists of them),
    blind to source positions: two values print the same only if they are equal
    up to positions. *)
let rec add_raw b (o : Obj.t) : unit =
  if Obj.is_int o then begin
    Buffer.add_char b 'i'; Buffer.add_string b (string_of_int (Obj.obj o)); Buffer.add_char b ';'
  end
  else if is_span o then Buffer.add_char b '@'
  else
    let tag = Obj.tag o in
    if tag = Obj.string_tag then begin
      let s : string = Obj.obj o in
      Buffer.add_string b (string_of_int (String.length s));
      Buffer.add_char b ':'; Buffer.add_string b s
    end
    else if tag = Obj.double_tag then
      Buffer.add_string b (Printf.sprintf "f%h;" (Obj.obj o : float))
    else if tag >= Obj.no_scan_tag || tag = Obj.closure_tag then
      refuse "a value with no text (tag %d) in its interface" tag
    else begin
      Buffer.add_char b '('; Buffer.add_string b (string_of_int tag); Buffer.add_char b ' ';
      for i = 0 to Obj.size o - 1 do add_raw b (Obj.field o i) done;
      Buffer.add_char b ')'
    end

let raw (v : 'a) : string =
  let b = Buffer.create 64 in
  add_raw b (Obj.repr v);
  Buffer.contents b

(** A type's text, its variables lettered in order of appearance in [names]
    and marked when they accept a linear value. *)
let add_ty ~(lin_ok : int -> bool) (names : (int, int) Hashtbl.t) b (t : ty) : unit =
  let letter id =
    let n = match Hashtbl.find_opt names id with
      | Some n -> n
      | None -> let n = Hashtbl.length names in Hashtbl.replace names id n; n in
    Buffer.add_string b (Printf.sprintf "'%d%s" n (if lin_ok id then "L" else "")) in
  let str s = Buffer.add_string b (string_of_int (String.length s)); Buffer.add_char b ':'; Buffer.add_string b s in
  let rec go t = match t with
    | TVar { contents = Link t } -> go t
    | TVar { contents = Unbound (id, _) } -> letter id
    | TCon (n, args) -> str n; list args
    | TArrow (x, y) -> Buffer.add_string b "->"; list [ x; y ]
    | TTuple ts -> Buffer.add_string b "#"; list ts
    | TRecord fs ->
      Buffer.add_char b '{';
      List.iter (fun (n, t) -> str n; go t; Buffer.add_char b ',') fs;
      Buffer.add_char b '}'
    | TLin (l, t) -> Buffer.add_string b "lin"; add_raw b (Obj.repr l); list [ t ]
    | TNat n -> Buffer.add_string b (Printf.sprintf "nat%d;" n)
    | TNatOp (o, x, y) -> Buffer.add_string b "op"; add_raw b (Obj.repr o); list [ x; y ]
    | TChan _ -> refuse "a session channel in its interface"
    | TError -> Buffer.add_char b '!'
    | TRefine (t, v, e) ->
      Buffer.add_string b "refine"; str v; add_raw b (Obj.repr e); list [ t ]
  and list ts =
    Buffer.add_char b '('; List.iter (fun t -> go t; Buffer.add_char b ',') ts; Buffer.add_char b ')'
  in go t

let constraint_parts = function
  | CNum t -> ("num", [ t ]) | CAdd t -> ("add", [ t ]) | COrd t -> ("ord", [ t ])
  | CInterface (n, t) -> ("iface " ^ n, [ t ])
  | CADTBound (n, t) -> ("adt " ^ n, [ t ])
  | CTNatBound t -> ("nat", [ t ])
  | CField (r, f, t) -> ("field " ^ f, [ r; t ])

(** A scheme's text.  The order of the quantified variables is in it: a stored
    result names another module's variable by its place in that list. *)
let scheme_text ~lin_ok (s : scheme) : string =
  let names = Hashtbl.create 8 and b = Buffer.create 64 in
  let ty = add_ty ~lin_ok names b in
  (match s with
   | Mono t -> Buffer.add_string b "mono "; ty t
   | Poly (ids, cs, t) ->
     ty t;
     List.iter (fun c ->
         let (what, ts) = constraint_parts c in
         Buffer.add_string b " when "; Buffer.add_string b what;
         List.iter (fun t -> Buffer.add_char b ' '; ty t) ts) cs;
     Buffer.add_string b " forall";
     List.iter (fun id -> Buffer.add_char b ' '; ty (TVar (ref (Unbound (id, 0))))) ids);
  Buffer.contents b

(* ── A group's contribution to the environment ───────────────────────── *)

(** The environment fields that checking a module changes for the ones after
    it: the record update at the end of [check_decl]'s [DMod] arm.  A map is
    kept as the keys bound anew ([Some]) or removed ([None]), a list as what
    was added at its front. *)
type env_delta = {
  d_vars : (string * scheme option) list;
  d_types : (string * int option) list;
  d_ctors : (string * ctor_info list option) list;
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

(* The bindings of [b] that [a] does not have, in key order.

   Each environment is made from the one before by adding a few keys, and a
   [Map] shares every subtree an addition did not touch.  So a node of [b] that
   is also in [a], the same block, has nothing new under it.  Finding that out
   takes one search of [a], and only the nodes on the way to a new key are not
   shared: the cost is that of the additions, not of the 20,000 names in scope.

   [Map]'s nodes are read through [Obj]: [Empty] is an immediate and [Node] has
   the fields l, v, d, r, h (stdlib/map.ml).  [shape_ok] checks that on a map
   made for it, and a walk of both maps is used when it does not hold. *)
let shape_ok : bool Lazy.t = lazy (
  let m = Obj.repr (StrMap.add "c" 3 (StrMap.add "a" 1 (StrMap.singleton "b" 2))) in
  let node o = Obj.is_block o && Obj.tag o = 0 && Obj.size o = 5 in
  Obj.is_int (Obj.repr StrMap.empty) && node m
  && node (Obj.field m 0) && node (Obj.field m 3)
  && (Obj.obj (Obj.field (Obj.field m 0) 1) : string) = "a"
  && (Obj.obj (Obj.field m 1) : string) = "b" && (Obj.obj (Obj.field m 2) : int) = 2
  && (Obj.obj (Obj.field (Obj.field m 3) 1) : string) = "c"
  && (Obj.obj (Obj.field m 4) : int) = 2)

let map_added (a : 'v StrMap.t) (b : 'v StrMap.t) : (string * 'v option * 'v) list =
  let rec node_of (t : Obj.t) (k : string) : Obj.t option =
    if Obj.is_int t then None
    else
      let c = String.compare k (Obj.obj (Obj.field t 1)) in
      if c = 0 then Some t else node_of (Obj.field t (if c < 0 then 0 else 3)) k in
  let a = Obj.repr a in
  let rec go acc (t : Obj.t) =
    if Obj.is_int t then acc
    else
      let k : string = Obj.obj (Obj.field t 1) in
      match node_of a k with
      | Some n when n == t -> acc
      | old ->
        let acc = go acc (Obj.field t 3) in
        let v = Obj.field t 2 in
        let acc = match old with
          | Some n when Obj.field n 2 == v -> acc
          | Some n -> (k, Some (Obj.obj (Obj.field n 2)), Obj.obj v) :: acc
          | None -> (k, None, Obj.obj v) :: acc in
        go acc (Obj.field t 0) in
  go [] (Obj.repr b)

(** The keys bound to another value in [b] than in [a] ([Some]), or not in [b]
    at all ([None]), in key order. *)
let map_diff (a : 'v StrMap.t) (b : 'v StrMap.t) : (string * 'v option) list =
  if a == b then []
  else if not (Lazy.force shape_ok) then begin
    let out = ref [] in
    ignore (StrMap.merge (fun k x y ->
        (match x, y with
         | Some x, Some y when x == y -> ()
         | None, None -> ()
         | _ -> out := (k, y) :: !out);
        None) a b);
    List.rev !out
  end
  else
    let bound = List.map (fun (k, _, v) -> (k, Some v)) (map_added a b) in
    let gone =
      List.filter_map (fun (k, other, _) -> if other = None then Some (k, None) else None)
        (List.map (fun (k, o, v) -> (k, Option.map ignore o, v)) (map_added b a)) in
    if gone = [] then bound
    else List.sort (fun (x, _) (y, _) -> String.compare x y) (gone @ bound)

let map_apply m l =
  List.fold_left (fun m (k, v) -> match v with
      | Some v -> StrMap.add k v m | None -> StrMap.remove k m) m l

(** What was added at the front of [a] to give [b]. *)
let list_diff ~(what : string) (a : 'a list) (b : 'a list) : 'a list =
  let rec go acc l =
    if l == a then List.rev acc
    else match l with [] -> refuse "%s was not only added to" what | x :: r -> go (x :: acc) r in
  go [] b

let env_delta (a : env) (b : env) : env_delta =
  (* Every other field must be untouched: a field that [check_decl] starts to
     export, and that is not in this record, turns the store off instead of
     being lost. *)
  let others = Obj.repr { b with
      vars = a.vars; types = a.types; ctors = a.ctors; records = a.records;
      qual_fn_names = a.qual_fn_names; qual_fn_arities = a.qual_fn_arities;
      param_call_arities = a.param_call_arities; local_mods = a.local_mods;
      module_caps = a.module_caps; module_need_scopes = a.module_need_scopes;
      proof_caps = a.proof_caps; cap_dicts = a.cap_dicts;
      always_linear_types = a.always_linear_types; no_panic_modules = a.no_panic_modules }
  and before = Obj.repr a in
  for i = 0 to Obj.size before - 1 do
    if Obj.field before i != Obj.field others i then
      refuse "it changes field %d of the environment" i
  done;
  { d_vars = map_diff a.vars b.vars;
    d_types = map_diff a.types b.types;
    d_ctors = map_diff a.ctors b.ctors;
    d_records = map_diff a.records b.records;
    d_qual_fn_names = map_diff a.qual_fn_names b.qual_fn_names;
    d_qual_fn_arities = map_diff a.qual_fn_arities b.qual_fn_arities;
    d_param_call_arities = map_diff a.param_call_arities b.param_call_arities;
    d_local_mods = map_diff a.local_mods b.local_mods;
    d_module_caps = list_diff ~what:"module_caps" a.module_caps b.module_caps;
    d_module_need_scopes =
      list_diff ~what:"module_need_scopes" a.module_need_scopes b.module_need_scopes;
    d_proof_caps = list_diff ~what:"proof_caps" a.proof_caps b.proof_caps;
    d_cap_dicts = list_diff ~what:"cap_dicts" a.cap_dicts b.cap_dicts;
    d_always_linear =
      list_diff ~what:"always_linear_types" a.always_linear_types b.always_linear_types;
    d_no_panic = list_diff ~what:"no_panic_modules" a.no_panic_modules b.no_panic_modules }

let env_apply (e : env) (d : env_delta) : env =
  { e with
    vars = map_apply e.vars d.d_vars;
    types = map_apply e.types d.d_types;
    ctors = map_apply e.ctors d.d_ctors;
    records = map_apply e.records d.d_records;
    qual_fn_names = map_apply e.qual_fn_names d.d_qual_fn_names;
    qual_fn_arities = map_apply e.qual_fn_arities d.d_qual_fn_arities;
    param_call_arities = map_apply e.param_call_arities d.d_param_call_arities;
    local_mods = map_apply e.local_mods d.d_local_mods;
    module_caps = d.d_module_caps @ e.module_caps;
    module_need_scopes = d.d_module_need_scopes @ e.module_need_scopes;
    proof_caps = d.d_proof_caps @ e.proof_caps;
    cap_dicts = d.d_cap_dicts @ e.cap_dicts;
    always_linear_types = d.d_always_linear @ e.always_linear_types;
    no_panic_modules = d.d_no_panic @ e.no_panic_modules }

(* ── Type-variable numbers ───────────────────────────────────────────────

   A reused module must carry the numbers a full check would give it today:
   the lowered program spells an unsolved variable by its number, so the
   numbers reach function hashes and cache keys.  They depend on what was
   checked before.  So a stored result holds no number of the build that made
   it, except those of the dependency layer, which are the same in every build
   that uses the layer.  Each other number is one of

     Own k          the k-th made while this group was checked
     Prebound k     the k-th made for this group's names in pass 1
     Foreign (f, k) the k-th quantified variable of another module's [f]

   and is coded as a negative integer.  A number that is none of these means
   the result refers to something this file does not know about: {!Refused}.

   The coded numbers sit in blocks (a variable's cell, a list cell of a
   scheme's variables, a journal entry keyed by a number), always in field 0.
   [s_patch] lists those blocks, each once, so reading a result back is one
   pass over that array and not a walk of every type. *)

type coder = {
  code : int -> int;
  mutable patch : Obj.t list;
  mutable steps : int;
}

let max_steps = 20_000_000

let code_field (c : coder) (block : Obj.t) : unit =
  let n : int = Obj.obj (Obj.field block 0) in
  if n >= 0 then begin
    let m = c.code n in
    if m < 0 then begin
      Obj.set_field block 0 (Obj.repr m);
      c.patch <- block :: c.patch
    end
  end

let rec visit_ids c (ids : int list) =
  match ids with
  | [] -> ()
  | _ :: rest -> code_field c (Obj.repr ids); visit_ids c rest

let rec visit_ty c (t : ty) : unit =
  c.steps <- c.steps + 1;
  if c.steps > max_steps then refuse "its types are too large to store";
  match t with
  | TVar r ->
    (match !r with
     | Link t -> visit_ty c t
     | Unbound _ as u -> code_field c (Obj.repr u))
  | TCon (_, l) | TTuple l -> List.iter (visit_ty c) l
  | TArrow (a, b) | TNatOp (_, a, b) -> visit_ty c a; visit_ty c b
  | TRecord l -> List.iter (fun (_, t) -> visit_ty c t) l
  | TLin (_, t) | TRefine (t, _, _) -> visit_ty c t
  | TChan _ -> refuse "it uses session channels"
  | TNat _ | TError -> ()

let visit_constraint c k = List.iter (visit_ty c) (snd (constraint_parts k))

let visit_scheme c = function
  | Mono t -> visit_ty c t
  | Poly (ids, cs, t) -> visit_ids c ids; List.iter (visit_constraint c) cs; visit_ty c t

(* ── The stored result ───────────────────────────────────────────────── *)

(** An import's record without the closure it is made with: nothing calls
    [ie_matches] once the module that has the import is checked. *)
type stored_import = {
  si_span : Ast.span; si_desc : string; si_used : bool; si_names : string list;
}

type stored = {
  s_ids : int;                          (** numbers made while it was checked *)
  s_prebound : int;                     (** and in pass 1, for its members *)
  s_foreign : (string * int) array;     (** [Foreign]: a name and a place *)
  s_patch : Obj.t array;
  s_delta : env_delta;
  s_ops : (string * J.op array) list;   (** by table name *)
  s_record_names : (string * (string * Ast.ty) list) list;  (** oldest first *)
  s_lists : (string * Obj.t list) list; (** what it added to each shared list *)
  s_imports : stored_import list;
  s_diagnostics : March_errors.Errors.diagnostic list;
  s_early : ((string * Ast.span) * scheme) list;
  (** the final type of each function pass 1 made a placeholder for *)
  s_letters : (int * int) option;
  (** it gave display letters to variables: the letter counter before and after *)
}

type header = {
  h_deps : string list;      (** sibling modules its check can read *)
  h_key : string;            (** digest of what they were (see [Typecheck]) *)
  h_interface : string;
  h_global : string;         (** what every later module can read of it; "" for nothing *)
  h_caps : string list;      (** capabilities its members declare *)
}

let magic = "march-typed-module 1\n"

(** A file: the magic line, the digest of the rest, then two values.  The
    digest is there because reading back a damaged [Marshal] value can crash the
    process. *)
let to_file (h : header) (body : string) : string =
  let rest = Marshal.to_string h [] ^ body in
  String.concat "" [ magic; Digest.string rest; rest ]

(** The header, and where the body starts. *)
let of_file (s : string) : (header * int) option =
  let m = String.length magic in
  let start = m + 16 in
  if String.length s < start + Marshal.header_size then None
  else if String.sub s 0 m <> magic then None
  else if Digest.substring s start (String.length s - start) <> String.sub s m 16 then None
  else
    let h : header = Marshal.from_string s start in
    Some (h, start + Marshal.total_size (Bytes.unsafe_of_string s) start)

(** Does [blob] mention one of [files] other than [own]?  A stored position in
    another module's file would be wrong as soon as a line is added there.
    Every position holds its file's name, so it is enough to look for the names
    in the bytes. *)
let foreign_file ~(own : string list) ~(files : (string, unit) Hashtbl.t) (blob : string)
    : string option =
  let names = Hashtbl.fold (fun f () acc -> f :: acc) files [] in
  let lengths = List.sort_uniq (fun a b -> compare b a) (List.map String.length names) in
  let ext = ".march" in
  let n = String.length ext in
  (* What a name ends in, from its last ".march": that itself, or a
     preprocessed file's ".march.html". *)
  let tail f =
    let rec go i =
      if i < 0 then None
      else if i + n <= String.length f && String.sub f i n = ext then
        Some (String.sub f i (String.length f - i))
      else go (i - 1) in
    go (String.length f - n) in
  match List.find_opt (fun f -> tail f = None) names with
  | Some f -> Some f
  | None ->
    let tails = List.sort_uniq compare (List.filter_map tail names) in
    let size = String.length blob in
    let rec at i =
      match String.index_from_opt blob i '.' with
      | None -> None
      | Some i ->
        (* The longest project file name that ends here is the one meant. *)
        let named =
          List.concat_map (fun t ->
              let stop = i + String.length t in
              if stop > size || String.sub blob i (String.length t) <> t then []
              else
                List.filter_map (fun l ->
                    if l > stop then None
                    else let f = String.sub blob (stop - l) l in
                      if Hashtbl.mem files f then Some f else None) lengths) tails
          |> List.sort (fun a b -> compare (String.length b) (String.length a)) in
        (match named with
         | f :: _ when not (List.mem f own) -> Some f
         | _ -> if i + 1 >= size then None else at (i + 1)) in
    if size = 0 then None else at 0
