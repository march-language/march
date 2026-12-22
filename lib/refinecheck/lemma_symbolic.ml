(* Equational proofs over arbitrary immutable values. Inputs are distinct
   indeterminates. A branch on unknown data must be proved in every case.
   Never evaluate a sample, assume a callee postcondition, or turn failure
   to unfold into a fresh axiom. *)
module A = March_ast.Ast
module R = Refine_term

let requested fd = List.mem "symbolic" fd.A.fn_attrs
let valid_shape fd =
  match fd.A.fn_clauses with
  | [{ fc_params = _ :: _; fc_guard = None; fc_body = (A.ETuple ([], _) | A.EBlock ([A.ETuple ([], _)], _)); _ }] -> true
  | _ -> false

exception Unsupported of string
let reject s = raise (Unsupported s)

type value =
  | Ring of int * value list * bool ref
  | Bits of int64
  | Vector of string * value list
  | Write of string * value * value * value
  | ListView of string * value
  | Sized of string * value
  | ArrayValue of string * value list
  | Input of string * A.ty option
  | Prim of string
  | Lit of A.literal
  | Con of string * value list
  | Tuple of value list
  | Record of (string * value) list
  | Field of value * string
  | Update of value * (string * value) list
  | Term of string * value list
  | Closure of string list * A.expr * (string * value) list
  | Named of int
  | Local of string * string list * A.expr * (string * value) list

let bool b = Lit (A.LitBool b)
let int n = Lit (A.LitInt n)
let str s = Lit (A.LitString s)
let name n = n.A.txt
let rec field v n = match v with
  | Update (base, fs) -> (match List.assoc_opt n fs with Some x -> x | None -> field base n)
  | Record fs -> List.assoc n fs
  | _ -> Field (v, n)

exception Split of value
let choose path cond =
  match cond with
  | Lit (A.LitBool b) -> b
  | _ ->
    match List.assoc_opt cond path with Some b -> b | None -> raise (Split cond)

(* Only expand unambiguous closed data declarations. Form each field
   from a separate arbitrary value, including unbounded list fields. *)
let variants : (string, A.variant list) Hashtbl.t = Hashtbl.create 64

let records : (string, A.field list) Hashtbl.t = Hashtbl.create 32

let parameters = Hashtbl.create 64

(* A qualified tag and its short spelling denote the same constructor
   only when the declaration is unique in this program. *)
let unique_tags = Hashtbl.create 64
let constructor n =
  let short = List.hd (List.rev (String.split_on_char '.' n)) in
  if Hashtbl.find_opt unique_tags short = Some n then short else n

let reset_variants root decls =
  Hashtbl.clear unique_tags;
  Hashtbl.clear parameters;
  Hashtbl.clear records;
  Hashtbl.clear variants;
  let add key params def =
    if Hashtbl.mem parameters key then begin
      Hashtbl.remove records key;
      Hashtbl.remove variants key
    end else begin
      Hashtbl.add parameters key (List.map name params);
      match def with
      | A.TDRecord fs -> Hashtbl.add records key fs
      | A.TDVariant vs -> Hashtbl.add variants key vs
      | A.TDAlias _ -> ()
    end in
  let rec register prefix = function
    | A.DMod (m,_,ds,_) -> List.iter (register (prefix ^ m.txt ^ ".")) ds
    | A.DType (_,n,params,def,_) ->
      (match def with
       | A.TDVariant vs ->
         List.iter (fun v ->
           let tag = v.A.var_name.txt in
           Hashtbl.replace unique_tags tag
             (if Hashtbl.mem unique_tags tag then "" else prefix ^ tag)) vs
       | _ -> ());
      add n.txt params def;
      if prefix <> "" then add (prefix ^ n.txt) params def
    | _ -> () in
  List.iter (fun d -> register (match d with A.DType _ -> root | _ -> "") d) decls

let constructors t = Option.value ~default:[] (Hashtbl.find_opt variants t)

let rec instantiate subst = function
  | A.TyVar x as ty -> Option.value ~default:ty (List.assoc_opt x.txt subst)
  | A.TyTuple ts -> A.TyTuple (List.map (instantiate subst) ts)
  | A.TyCon (n,ts) -> A.TyCon (n,List.map (instantiate subst) ts)
  | A.TyArrow (d,c) -> A.TyArrow (instantiate subst d, instantiate subst c)
  | ty -> ty

let rec expand_data ?(nested=false) select depth n ty =
  let v = Input (n,Some ty) in
  let child label ty = expand_data ~nested:true select (depth-1) (n ^ "." ^ label) ty in
  if depth <= 0 then v else match ty with
  | A.TyRecord fs -> Record (List.map (fun (k,ty) -> name k,child (name k) ty) fs)
  | A.TyTuple ts -> Tuple (List.mapi (fun i t -> child (string_of_int i) t) ts)
  | A.TyCon ({txt="Option";_},[t]) ->
    if select (Term ("first_constructor",[v])) then Con ("Some",[child "payload" t])
    else Con ("None",[])
  | A.TyCon (t,args) when Hashtbl.mem parameters t.txt ->
    let subst = List.combine (Hashtbl.find parameters t.txt) args in
    (* Keep recursive occurrences attached to their declaring module
       when multiple modules export a type with the same short name. *)
    let short = List.hd (List.rev (String.split_on_char '.' t.txt)) in
    let prefix = String.sub t.txt 0 (String.length t.txt - String.length short) in
    let rec qualify = function
      | A.TyCon (n,ts) ->
        let local = prefix ^ n.txt in
        let n = if n.txt = short then t else if Hashtbl.mem parameters local
          then {n with txt=local} else n in
        A.TyCon (n,List.map qualify ts)
      | A.TyTuple ts -> A.TyTuple (List.map qualify ts)
      | ty -> ty in
    let part id ty = child id (instantiate subst (qualify ty)) in
    let rec choose = function
      | [] -> v
      | c::rest ->
        let tag = c.A.var_name.txt in
        if rest = [] || select (Term ("variant",[v;str tag])) then
          Con (tag,List.mapi (fun i -> part (tag ^ "." ^ string_of_int i)) c.var_args)
        else choose rest in
    (match Hashtbl.find_opt records t.txt with
     | Some fs ->
       Record (List.map (fun f -> let field = f.A.fld_name.txt in
         field, part field f.fld_ty) fs)
     | _ -> let cs = constructors t.txt in
       if nested && depth = 1 && List.length cs > 4 then v else choose cs)
  | _ -> v

(* Logical equality of data, never function extensionality. *)
let rec data_type floats depth = function
  | A.TyCon ({txt="Float";_},[]) -> floats
  | A.TyCon ({txt = ("Int" | "String" | "Bool" | "Atom"); _}, []) -> true
  | A.TyCon ({txt = ("List" | "Option" | "Result"); _}, ts)
  | A.TyTuple ts -> List.for_all (data_type floats depth) ts
  | A.TyCon (t,[]) when depth > 0 ->
    (match Hashtbl.find_opt records t.txt with
     | Some fs -> List.for_all (fun f -> data_type floats (depth-1) f.A.fld_ty) fs
     | None ->
       let vs = constructors t.txt in
       vs <> [] && List.for_all (fun c -> List.for_all (data_type floats (depth-1)) c.A.var_args) vs)
  | _ -> false

let comparable_ty = data_type false 4

let rec pure_arrow = function
  | A.TyArrow (a,b) -> data_type true 4 a && pure_arrow b
  | t -> data_type true 4 t

let rec data = function
  | Input (_, Some ty) -> comparable_ty ty
  | Term (("any" | "all"),_) -> true
  | Term (("mapped" | "filtered" | "filter_map"),[xs;Input (_,Some (A.TyArrow (_,ret)))]) ->
    data xs && comparable_ty ret
  | Term ("fold", _) -> true
  | Term ("flipped_fold",[_;_;Input (_,Some (A.TyArrow (_,A.TyArrow (acc,_))))]) -> comparable_ty acc
  | Term ("fold_left",[_;_;Input (_,Some (A.TyArrow (acc,_)))]) -> comparable_ty acc
  | Term ("fold_left",_) -> false
  | Term ("callback", Input (_, Some (A.TyArrow (_,ty))) :: args) -> comparable_ty ty && List.for_all data args
  | Term (("nan" | "infinite" | "float_to_string"), [_]) -> true
  | Term (("lane:i32x4" | "lane:u8x16" | "extract64" | "lane_sum"), _) -> true
  | Term (("int_read" | "u8_read" | "i32_read"), _) -> true
  | Term (("size" | "any_sign" | "all_sign" | "first_sign"), _) -> true
  (* Integer leaves do not make a floating result reflexive. For example,
     converting and dividing two symbolic zeroes can still produce NaN. *)
  | Term (("+." | "-." | "*." | "/." | "f32" | "float_reduce" | "parsed_float" | "int_to_float"), _) -> false
  | Term (op, _) when List.exists (fun prefix -> String.starts_with ~prefix op)
      ["math_"; "f32x4:"; "f64x2:"] -> false
  | Lit (A.LitInt _ | A.LitString _ | A.LitBool _ | A.LitAtom _) -> true
  | Record fs -> List.for_all (fun (_,v) -> data v) fs
  | Con (_,vs)
  | Tuple vs | Term (_, vs) -> List.for_all data vs
  | _ -> false

(* Exact preservation of an input, including a callback or a value with
   NaNs. Only original inputs and lossless constructors carry provenance.
   Never equate two abstract observations such as equal-sized arrays. *)
let rec original = function
  | Input (n,_) -> not (String.starts_with ~prefix:"$" n)
  | Lit _ | Bits _ -> true
  | Term (("int_to_float" | "int_to_string" | "math_sqrt"),[v]) -> original v
  | Term ("++",[a;b]) -> original a && original b
  | Field (base,_) -> original base
  | Term (("hash" | "int_and" | "callback"),args) -> List.for_all original args
  | Term ("escaped",[Term ("json_quote_string",[x])]) -> original x
  | Term (("append" | "reverse"),xs)
  | Con (_,xs) | Tuple xs -> List.for_all original xs
  | Record fs -> List.for_all (fun (_,v) -> original v) fs
  | _ -> false

let equal a b =
  if not (data a && data b) then reject "unsupported equality domain";
  match a, b with
  | Lit x, Lit y -> bool (x = y)
  | Con (x, _), Con (y, _) when x <> y -> bool false
  | _ when a = b -> bool true
  | _ -> Term ("==", if compare a b < 0 then [a;b] else [b;a])

let neg = function
  | Lit (A.LitBool b) -> bool (not b)
  | Term ("not", [v]) -> v
  | v -> Term ("not", [v])

let key = function
  | Input (_, Some (A.TyCon ({txt=("Int"|"String");_}, [])))
  | Lit (A.LitInt _ | A.LitString _) -> true
  | _ -> false

(* Finite spines carry symbolic elements. Narrow loads preserve the stored
   representation. Sorting exposes its length but leaves the order opaque. *)
let rec elements = function
  | Con ("Nil", []) -> []
  | Con ("Cons", [h;t]) -> h :: elements t
  | _ -> reject "unknown list spine"

let list_value xs =
  List.fold_right (fun h t -> Con ("Cons", [h;t])) xs (Con ("Nil", []))

let narrow kind x =
  match kind, x with
  | "i32", Term (("lane:i32x4" | "i32_read"),_) | "u8", Term (("lane:u8x16" | "u8_read"),_) -> x
  | ("i32" | "u8"), Term (k, [_]) when k = kind -> x
  | ("i32" | "u8"), Lit (A.LitInt n) when n >= 0 && n < 256 -> x
  | ("f32" | "i32" | "u8"), _ -> Term (kind, [x])
  | _ -> x

(* A size summary carries no element identities. Only operations which can
   consume just the length may inspect it. *)
let rec size k = function
  | Con ("Nil",[]) when k = "list" -> int 0
  | Con ("Cons",[_;t]) when k = "list" ->
    (match size k t with Lit (A.LitInt n) -> int (n+1) | n -> Term ("succ",[n]))
  | Term ("mapped",[xs;_]) | Term ("reverse",[xs]) when k = "list" -> size k xs
  | Term ("filtered",_) as x when k = "list" -> Term ("size",[x])
  | Term ("fold",_) as x when k = "list" -> Term ("size",[x])
  | Write (t,base,_,_) when k = t || String.starts_with ~prefix:(k ^ "x") t
    || (k = "float" && t = "f64x2") || (k = "int" && t = "i64x2") -> size k base
  | Term ("byte_array",[s]) when k = "u8" -> Term ("string_byte_length",[s])
  | ListView (t,x) when k = "list" -> size t x
  | Sized (t, n) when k = t -> n
  | Input (_, Some (A.TyCon (t, _))) as v
      when t.txt = (if k = "list" then "List" else if k = "typed" then "TypedArray" else "Native" ^ String.capitalize_ascii k ^ "Arr") ->
    Term ("size",[v])
  | _ -> reject ("unknown length for " ^ k)

let array_op select apply name args =
  let arr k xs = ArrayValue (k, xs) in
  let convert k xs = arr k (List.map (narrow k) xs) in
  let index xs i =
    if i < 0 || i >= List.length xs then reject "array index out of bounds" in
  let operate k op =
    match op, args with
    | ("make" | "create"), [Lit (A.LitInt n); x] when n >= 0 && n <= 256 ->
      arr k (List.init n (fun _ -> narrow k x))
    | "from_list", [(Con _ as l)] -> convert k (elements l)
    | "to_list", [ArrayValue (t, xs)] when t = k -> list_value xs
    | "length", [ArrayValue (t, xs)] when t = k -> int (List.length xs)
    | "get", [ArrayValue (t, xs); Lit (A.LitInt i)] when t = k ->
      index xs i; List.nth xs i
    | "set", [ArrayValue (t, xs); Lit (A.LitInt i); x] when t = k ->
      index xs i; arr k (List.mapi (fun j y -> if j = i then narrow k x else y) xs)
    | "set", [((Input _ | Write _) as a);i;x] when k <> "typed" &&
        select (Term (">=",[i;int 0])) && select (Term ("<",[i;size k a])) ->
      Write (k,a,i,narrow k x)
    | "get", [((Input _ | Write _) as a);i] when k <> "typed" &&
        select (Term (">=",[i;int 0])) && select (Term ("<",[i;size k a])) ->
      let rec read = function
        | Write (t,base,j,x) when t = k -> if select (equal i j) then x else read base
        | Write _ -> reject "scalar read after a vector write"
        | base -> Term (k ^ "_read",[base;i]) in
      read a
    | "filter_mask", [ArrayValue (t, xs); ArrayValue ("typed", mask)] when t = k ->
      arr k (List.filter_map (function
        | x, mask -> if select mask then Some x else None) (List.combine xs mask))
    | "map", [ArrayValue (t, xs); f] when t = k ->
      convert k (List.map (fun x -> apply f [x]) xs)
    | "map2", [ArrayValue (t, xs); ArrayValue (u, ys); f] when t = k && u = k ->
      convert k (List.map2 (fun x y -> apply f [x;y]) xs ys)
    | "fold", [ArrayValue ("typed", xs); z; f] when k = "typed" ->
      List.fold_left (fun acc x -> apply f [acc;x]) z xs
    | "fold", [z; ArrayValue (t, xs); f] when t = k ->
      List.fold_left (fun acc x -> apply f [acc;x]) z xs
    | "sum", [ArrayValue (t, [x])] when t = k && List.mem k ["int";"i32";"u8"] -> x
    | "sum", [ArrayValue (t, [x])] when t = k && List.mem k ["float";"f32"] ->
      Term ("+.",[Bits 0L; x])
    | "sort", [ArrayValue (t, xs)] when t = k && k <> "typed" ->
      arr k (List.mapi (fun i _ -> Term (name, int i :: xs)) xs)
    | "create", [(Term ("size",_) as n);_] when k = "typed" -> Sized (k,n)
    | "from_list", [l] -> Sized (k, size "list" l)
    | "to_list", [(Input _ as v)] -> ListView (k,v)
    | "to_list", [v] -> Sized ("list", size k v)
    | "fold", [z;(Input _ as v); (Input (_,Some (A.TyArrow _)) as f)] when k <> "typed" ->
      Term ("fold_left",[z;ListView (k,v);f])
    | "length", [v] -> size k v
    | "sort", [v] when k <> "typed" -> Sized (k, size k v)
    | "map", [v;Input (_, Some (A.TyArrow _))] -> Sized (k, size k v)
    | "map2", [v;w;Input (_, Some (A.TyArrow _))]
      when select (equal (size k v) (size k w)) -> Sized (k, size k v)
    | "make", [(Input (_,Some (A.TyCon ({txt="Int";_},[]))) as n);_]
      when select (Term (">=",[n;int 0])) -> Sized (k,n)
    | _ -> reject ("unsupported array operation " ^ name) in
  match String.split_on_char '_' name, args with
  | "typed" :: "array" :: op, _ -> operate "typed" (String.concat "_" op)
  | ["native";"int";"arr";"to";"float";"arr"], [ArrayValue ("int", xs)] ->
    arr "float" (List.map (fun x -> Term (name, [x])) xs)
  | ["native";src;"to";dst;"arr"], [ArrayValue (k, xs)] when src = k ->
    if dst = "float" || dst = "int" then arr dst xs else convert dst xs
  | ["native";"int";"arr";"to";"float";"arr"], [a] -> Sized ("float",size "int" a)
  | ["native";src;"to";dst;"arr"], [a] -> Sized (dst,size src a)
  | "native" :: k :: "arr" :: op, _ -> operate k (String.concat "_" op)
  | _ -> reject ("unsupported primitive " ^ name)

(* Every supported lane operation has one result per input lane. Keep
   arithmetic opaque, including overflow and NaN behaviour. Mask consumers
   inspect only the high bit (see Eval_simd). *)
let simd select kind op args =
  let k,n = match kind with
    | "i32x4" -> "i32",4 | "i64x2" -> "int",2 | "u8x16" -> "u8",16
    | "f32x4" -> "f32",4 | "f64x2" -> "float",2
    | _ -> reject "vector type" in
  let vector xs = Vector (kind, xs) in
  let lanes = function
    | Vector (t,xs) when t = kind -> xs
    | (Input (_, Some (A.TyCon (t, []))) as v)
        when t.txt = String.capitalize_ascii kind ->
      List.init n (fun i -> Term ("lane:" ^ kind, [v; int i]))
    | _ -> reject "unknown lanes" in
  let lane x = narrow k x in
  let high x = select (Term ("sign:" ^ kind, [x])) in
  let slot i = if i < 0 || i >= n then reject "invalid lane" in
  let bounds xs i = if i < 0 || i > List.length xs - n then reject "invalid vector access" in
  let at i =
    if not (select (Term (">=",[i;int 0])) && select (Term ("<",[i;int n]))) then
      reject "unproved lane bounds";
    let rec find j =
      if j = n-1 || select (equal i (int j)) then j else find (j+1) in
    find 0 in
  let in_bounds a i =
    select (Term (">=",[i;int 0])) &&
    select (Term ("<=",[i;Term ("-",[size k a;int n])])) in
  let extract = function
    | Term ("lane:i64x2",_) as x -> Term ("extract64",[x])
    | Term (tag,_) as x when k = "int" && String.starts_with ~prefix:"i64x2:" tag ->
      Term ("extract64",[x])
    | Term ("blend",_) as x when k = "int" -> Term ("extract64",[x])
    | x -> x in
  let name = kind ^ ":" ^ op in
  (* Distribute a lane-local operation over a choice on its first input.
     The choice is per lane, never a branch on the vector as a whole. *)
  let point = function
    | Term ("blend", [m;x;y]) :: rest ->
      Term ("blend", [m; Term (name,x::rest); Term (name,y::rest)])
    | xs -> Term (name,xs) in
  match op,args with
  | "splat", [x] -> vector (List.init n (fun _ -> lane x))
  | "make", xs when List.length xs = n -> vector (List.map lane xs)
  | "replace", [v;Lit (A.LitInt i);x] ->
    slot i; vector (List.mapi (fun j y -> if i = j then lane x else y) (lanes v))
  | "extract", [v;Lit (A.LitInt i)] ->
    slot i;
    let x = List.nth (lanes v) i in
    extract x
  | "replace", [v; (Input _ as i);x] ->
    let j = at i in vector (List.mapi (fun index y -> if j=index then lane x else y) (lanes v))
  | "extract", [v; (Input _ as i)] ->
    let x = List.nth (lanes v) (at i) in
    extract x
  | "store", [(Input _ as a);i;v] when in_bounds a i ->
    Write (kind,a,i,v)
  | "load", [Write (t,_,j,v);i] when kind=t && i=j && k <> "int" -> v
  | "load", [(Input _ as a);i] when in_bounds a i ->
    vector (List.init n (fun j ->
      if j = 0 then Term (k ^ "_read",[a;i])
      else Term (name,[a;i;int j])))
  | "load", [ArrayValue (t,xs);Lit (A.LitInt i)] when t = k ->
    bounds xs i; vector (List.init n (fun j -> List.nth xs (i+j)))
  | "store", [ArrayValue (t,xs);Lit (A.LitInt i);v] when t = k ->
    bounds xs i;
    let vs = lanes v in
    if k = "int" && not (List.for_all key vs) then reject "wide integer store";
    ArrayValue (t, List.mapi (fun j x -> if j < i || j >= i+n then x else List.nth vs (j-i)) xs)
  | "select", [m;a;b] ->
    vector (List.map2 (fun mask (x,y) -> Term ("blend",[mask;x;y]))
      (lanes m) (List.combine (lanes a) (lanes b)))
  | ("any" | "all" | "first_set"), [v] ->
    let xs = lanes v in
    let first = List.hd xs in
    if List.for_all ((=) first) xs then
      let bit = high first in
      if op = "first_set" then int (if bit then 0 else -1) else bool bit
    else
      let signs = List.map (fun x -> Term ("sign:" ^ kind,[x])) xs in
      let any signs = neg (equal (Term ("first_sign",signs)) (int (-1))) in
      (match op with
       | "any" -> any signs
       | "all" ->
         neg (any (List.map (fun x -> Term ("sign:" ^ kind,[Term (kind ^ ":not",[x])])) xs))
       | _ -> Term ("first_sign",signs))
  | ("shl" | "shr"), [v;i] when key i ->
    vector (List.map (fun x -> point [x;i]) (lanes v))
  | "sum", [v] when k = "i32" || k = "int" ->
    (* Addition modulo the scalar width commutes with narrowing and
       permutation. Retain every lane and its multiplicity. *)
    Term ("lane_sum",List.sort compare (List.map extract (lanes v)))
  | "sum", [v] when k = "float" || k = "f32" ->
    (* Ordered f64 reduction in both Eval and llvm_emit_simd. *)
    List.fold_left (fun acc x -> Term ("+.",[acc;x])) (Bits 0L) (lanes v)
  | ("hmin" | "hmax"), [v] when k = "float" || k = "f32" ->
    Term (name,lanes v)
  | ("hmin" | "hmax"), [v] when k = "i32" || k = "int" ->
    (* Select before narrowing. Either winner is an original lane. *)
    let xs = lanes v in
    extract (List.fold_left (fun a b ->
      if a = b || select (Term (name ^ ":keep",[a;b])) then a else b)
      (List.hd xs) (List.tl xs))
  | ("eq" | "lt" | "gt" | "and" | "or" | "xor" | "not"
    | "add" | "sub" | "mul" | "div" | "min" | "max" | "sqrt" | "fma"), _ ->
    let vs = List.map lanes args in
    vector (List.init n (fun i -> point (List.map (fun xs -> List.nth xs i) vs)))
  | _ -> reject ("unsupported SIMD operation " ^ op)

let concat a b =
  if a = str "" then b else if b = str "" then a else Term ("++", [a;b])

let string_op select op args =
  let some x = Con ("Some",[x]) in
  match op,args with
  | "string_byte_at", [Lit (A.LitString s);Lit (A.LitInt i)] ->
    int (if i < 0 || i >= String.length s then -1 else Char.code s.[i])
  | "string_byte_at", [Term ("++",[Lit (A.LitString s);_]);Lit (A.LitInt i)]
    when i >= 0 && i < String.length s -> int (Char.code s.[i])
  | "string_starts_with", [Term ("++",[Lit (A.LitString p);_]);Lit (A.LitString q)]
    when String.length p >= String.length q -> bool (String.starts_with ~prefix:q p)
  | "string_starts_with", [Term ("++",[Lit (A.LitString p);_]);Lit (A.LitString q)]
    when not (String.starts_with ~prefix:p q) -> bool false
  | "string_split", [Lit (A.LitString s);Lit (A.LitString sep)] when String.length sep = 1 ->
    list_value (List.map str (String.split_on_char sep.[0] s))
  | "string_split", [s;sep] -> Term ("pieces",[s;sep])
  | "string_join", [Term ("pieces",[s;t]);sep] when t = sep -> s
  | "string_join", [(Input (name,(Some (A.TyCon ({txt="List";_},[ty])) as typ)) as xs);sep] ->
    (* One unfolding only. A nonempty tail keeps its own arbitrary length. *)
    if select (Term ("empty",[xs])) then str ""
    else
      let head = Input (name ^ ".head",Some ty) in
      let tail = Input (name ^ ".tail",typ) in
      if select (Term ("empty",[tail])) then head
      else concat (concat head sep) (Term ("joined",[tail;sep]))
  | "string_concat_n", xs -> List.fold_left concat (str "") xs
  | "string_slice", [(Term ("json_quote_string",_) as q);Lit (A.LitInt 1); Term ("inner_len",[q2])] when q = q2 ->
    Term ("escaped",[q])
  | "string_from_chars", [l] -> List.fold_left concat (str "") (elements l)
  | "string_join", [l;sep] ->
    (match elements l with [] -> str "" | x::xs ->
      List.fold_left (fun acc y -> concat (concat acc sep) y) x xs)
  | "string_slice", [Lit (A.LitString s);Lit (A.LitInt 0); Lit (A.LitInt n)] when n >= 0 ->
    str (String.sub s 0 (min n (String.length s)))
  | "string_slice", [Term ("++",[Lit (A.LitString prefix);s]);Lit (A.LitInt n);Term ("suffix_length",[t])]
    when n = String.length prefix && s = t -> s
  | "string_slice", [s;Lit (A.LitInt 0);Term ("string_byte_length",[t])] when s = t -> s
  | "string_slice", [_;_;Lit (A.LitInt 0)] -> str ""
  | ("string_contains" | "string_starts_with" | "string_ends_with"), [s;sub]
    when s = sub || sub = str "" -> bool true
  | ("string_contains" | "string_starts_with"), [Term ("++",[a;_]);b] when a = b -> bool true
  | ("string_contains" | "string_ends_with"), [Term ("++",[_;a]);b] when a = b -> bool true
  | ("string_replace" | "string_replace_all"), [s;a;b] when a = b || a = str "" -> s
  | "string_index_of", [s;t] when s = t -> some (int 0)
  | "string_index_of_from", [s;t;Lit (A.LitInt 0)] when s = t -> some (int 0)
  | "string_last_index_of", [s;t] when s = t -> some (int 0)
  | "string_split_first", [Term ("++",[Lit (A.LitString prefix);s]);Lit (A.LitString sep)]
    when String.length sep = 1 && String.index_opt prefix sep.[0] = Some (String.length prefix - 1) ->
    some (Tuple [str (String.sub prefix 0 (String.length prefix - 1));s])
  | "string_repeat", [s;Lit (A.LitInt 1)] -> s
  | ("string_pad_left" | "string_pad_right"), [s;Lit (A.LitInt 0);Lit (A.LitString fill)]
    when String.length fill = 1 -> s
  | ("string_trim" | "string_trim_start" | "string_trim_end"
    | "string_to_uppercase" | "string_to_lowercase"), [x] ->
    (match x with Term (k,_) when k = op -> x | _ -> Term (op,args))
  | "char_to_int", [Term ("char_from_int",[n])] -> narrow "u8" n
  | "char_to_int", [Term ("++",[Lit (A.LitString s);_])] when s <> "" -> int (Char.code s.[0])
  | ("char_is_digit" | "char_is_whitespace" | "char_is_alphanumeric"),
      [Term ("++",[Lit (A.LitString s);_])] when s <> "" ->
    let c = s.[0] in
    let digit = c >= '0' && c <= '9' in
    bool (match op with
      | "char_is_digit" -> digit
      | "char_is_whitespace" -> String.contains " \t\n\r\012\011" c
      | _ -> digit || (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z'))
  | ("char_to_int" | "char_from_int" | "char_is_digit" | "char_is_whitespace"
    | "char_is_alphanumeric"), [_] -> Term (op,args)
  | "string_to_int", [Term ("int_to_string",[x])] -> some x
  | ("string_to_int" | "string_to_float"), [x] ->
    if select (Term ("accept:" ^ op,[x])) then
      some (Term ((if op = "string_to_int" then "parsed_int" else "parsed_float"),[x]))
    else Con ("None",[])
  | "int_to_string", [_] -> Term (op,args)
  | "string_reverse", [Term ("reverse_bytes",[s])] -> s
  | "string_reverse", [s] -> Term ("reverse_bytes",[s])
  | "string_grapheme_count", [Term ("reverse_bytes",[s])]
  | "string_grapheme_count", [s] -> Term ("leading_bytes",[s])
  | "string_slice", [Term ("slice",[s;i;n]); Lit (A.LitInt 0);m] when n = m ->
    Term ("slice",[s;i;n])
  | "string_slice", [_;_;_] -> Term ("slice",args)
  | "string_pad_left", [s;w;fill] -> Term ("++",[Term ("left_fill",[s;w;fill]);s])
  | "string_pad_right", [s;w;fill] -> Term ("++",[s;Term ("right_fill",[s;w;fill])])
  | "string_contains", [s;t] -> Term ("present",[s;t])
  | ("string_index_of" | "string_last_index_of"), [s;t] ->
    if select (Term ("present",[s;t])) then some (Term (op,args)) else Con ("None",[])
  | "string_index_of_from", [s;t;start] ->
    if select (Term ("present",[s;t])) && select (Term ("in_suffix",[s;t;start]))
    then some (Term (op,args)) else Con ("None",[])
  | "string_split_first", [s;t] ->
    if not (select (equal t (str ""))) && select (Term ("present",[s;t])) then
      some (Tuple [Term ("before",[s;t]);Term ("after",[s;t])])
    else Con ("None",[])
  | ("string_replace" | "string_replace_all"), [s;t;replacement] ->
    if select (equal t (str "")) || not (select (Term ("present",[s;t]))) then s
    else if op = "string_replace" then
      concat (concat (Term ("before",[s;t])) replacement) (Term ("after",[s;t]))
    else Term (op,args)
  | ("string_starts_with" | "string_ends_with"), [s;t] ->
    if select (Term ("present",[s;t])) then Term (op,args) else bool false
  | _ -> reject ("unsupported string operation " ^ op)

(* Keep signed zeros distinct in symbolic terms. Numeric equality below
   is IEEE equality. In particular NaN cannot discharge reflexivity. *)
let fp x = Bits (Int64.bits_of_float x)
let real = Int64.float_of_bits
let rec is_nan = function
  | Bits x -> bool (Float.is_nan (real x))
  | Term (("int_to_float" | "float_floor" | "float_ceil"), _) -> bool false
  | Term (("f32" | "math_cbrt" | "math_exp" | "math_exp2" | "math_atan"
          | "math_sinh" | "math_cosh" | "math_tanh"), [x]) -> is_nan x
  | Term (("math_sin" | "math_cos" | "math_tan"), [x]) -> Term ("nonfinite",[x])
  | Term ("math_atan2", [a;b]) -> Term ("either_nan", [a;b])
  | Term (("+." | "-."), [Bits z;x]) when real z = 0. -> is_nan x
  | Term (("/." | "*."), [x;Bits z]) when real z = 1. -> is_nan x
  | x -> Term ("nan",[x])

let float_op select op args =
  let less x y = match x,y with
    | Bits a,Bits b -> real a < real b
    | _ -> select (Term ("<",[x;y])) in
  let greater x y = match x,y with
    | Bits a,Bits b -> real a > real b
    | _ -> select (Term (">",[x;y])) in
  let nan x =
    match is_nan x with
    | Term ("nonfinite",[x]) -> bool (select (is_nan x) || select (Term ("infinite",[x])))
    | Term ("either_nan",[x;y]) -> bool (select (is_nan x) || select (is_nan y))
    | v -> v in
  match op,args with
  | "float_is_nan",[Term (("math_log" | "math_log2" | "math_log10" | "math_sqrt"),[x])] ->
    bool (select (nan x) || less x (fp 0.))
  | "float_is_nan",[Term (("math_asin" | "math_acos"),[x])] ->
    bool (select (nan x) || less x (fp (-1.)) || greater x (fp 1.))
  | "float_is_nan",[Term (("f32x4:hmin" | "f32x4:hmax" | "f64x2:hmin" | "f64x2:hmax"),xs)] ->
    bool (List.for_all (fun x -> select (nan x)) xs)
  | "float_is_nan",[x] -> nan x
  | "float_to_string",[v] when original v -> Term (op,args)
  | "float_is_infinite",[Term ("int_to_float",[_])] -> bool false
  | ("float_round" | "float_floor" | "float_ceil" | "float_truncate"),[Input _ as x]
    when select (Term (">",[x;fp (-9007199254740992.)])) &&
         select (Term ("<",[x;fp 9007199254740992.])) -> Term (op,args)
  | "float_is_infinite",[Bits x] -> bool (Float.is_infinite (real x))
  | "float_is_infinite",[x] -> Term ("infinite",[x])
  | "int_to_float",[Lit (A.LitInt i)] when i >= -10000 && i <= 10000 -> fp (float_of_int i)
  | "int_to_float",[_] -> Term (op,args)
  | "math_sqrt",[Bits x] when real x = 0. -> fp (real x)
  | "float_floor",[Bits x] when Float.abs (real x) < 10000. -> int (int_of_float (floor (real x)))
  | ("+." | "-." | "*." | "/."),[Bits a; Bits b] ->
    let x,y = real a,real b in
    let z = match op with "+." -> x+.y | "-." -> x-.y | "*." -> x*.y | _ -> x/.y in
    if not (Float.is_finite z) then reject "nonfinite arithmetic";
    fp z
  | ("<" | ">" | "<=" | ">=" | "==" | "!="),[Bits a; Bits b] ->
    let x,y = real a,real b in
    bool (match op with "<" -> x < y | ">" -> x > y | "<=" -> x <= y | ">=" -> x >= y | "==" -> x = y | _ -> x <> y)
  | ("+." | "-." | "*." | "/." | "math_atan2"),[_;_] -> Term (op,args)
  | ("math_asin" | "math_acos" | "math_log" | "math_log2" | "math_log10" | "math_sqrt"),[_] -> Term (op,args)
  | ("math_cbrt" | "math_exp" | "math_exp2" | "math_atan" | "math_sinh" | "math_cosh" |
     "math_tanh" | "math_sin" | "math_cos" | "math_tan"),[_] -> Term (op,args)
  | _ -> reject ("unsupported floating operation " ^ op)

(* Only a freshly allocated local ring can be evaluated. Every use
   consumes its version, even a read, so an alias cannot see stale data. *)
let ring_op op args =
  let ring n xs = Ring (n,xs,ref false) in
  let option = function None -> Con ("None",[]) | Some x -> Con ("Some",[x]) in
  match op,args with
  | "make", [Lit (A.LitInt n)] when n > 0 && n <= 256 -> ring n []
  | _, Ring (n,xs,used)::rest ->
    if !used then reject "reused buffer";
    used := true;
    let read v = Tuple [v;ring n xs] in
    (match op,rest with
     | "push",[x] -> ring n ((if List.length xs = n then List.tl xs else xs) @ [x])
     | "pop",[] ->
       (match xs with
        | [] -> read (option None)
        | x::tail -> Tuple [option (Some x);ring n tail])
     | "peek_oldest",[] -> read (option (List.nth_opt xs 0))
     | "peek_newest",[] -> read (option (List.nth_opt (List.rev xs) 0))
     | "get",[Lit (A.LitInt i)] when i >= 0 -> read (option (List.nth_opt xs i))
     | "size",[] -> read (int (List.length xs))
     | "cap",[] -> read (int n)
     | "clear",[] -> ring n []
     | "snapshot",[] -> read (list_value xs)
     | "to_list",[] -> list_value xs
     | _ -> reject "unsupported buffer operation")
  | _ -> reject "expected a fresh local buffer"

let prim select apply op args =
  match op, args with
  (* Use congruence only. Different keys are never presumed to have
     distinct hashes, even before the HAMT truncates the result. *)
  | "bytes_to_u8_arr", [Con ("Bytes",[Term ("u8_string",[a])])] -> a
  | "bytes_to_u8_arr", [Con ("Bytes",[s])] -> Term ("byte_array",[s])
  | "u8_arr_to_bytes", [Term ("byte_array",[s])] -> Con ("Bytes",[s])
  | "u8_arr_to_bytes", [Input _ as a] -> Con ("Bytes",[Term ("u8_string",[a])])
  | "string_byte_length", [Term ("u8_string",[a])] -> size "u8" a
  | "string_byte_at", [s;(Input _ as i)] when
      select (Term (">=",[i;int 0])) && select (Term ("<",[i;Term ("string_byte_length",[s])])) ->
    Term ("byte_at",[s;i])
  | "<", [Term ("byte_at",_);Lit (A.LitInt 0)] -> bool false
  | "<=", [Term ("byte_at",_);Lit (A.LitInt 255)] -> bool true
  | ">=", [Term ("byte_at",_);Lit (A.LitInt 0)] -> bool true
  | "list_sort_by_int_key", [xs; f] ->
    (match List.map (fun x -> apply f [x]) (elements xs) with
     | k :: ks when data k && List.for_all ((=) k) ks -> xs
     | _ -> reject "unknown key order")
  | "hash", [v] when key v -> Term (op, args)
  | "int_shr", [Lit (A.LitInt x);Lit (A.LitInt n)] when x >= 0 && n >= 0 && n <= 30 -> int (x lsr n)
  | "%", [Lit (A.LitInt x);Lit (A.LitInt n)] when x >= 0 && n > 0 -> int (x mod n)
  | "%", [_;Lit (A.LitInt 1)] -> int 0
  | "int_shr", [x;Lit (A.LitInt n)] when n >= 0 && n <= 30 && data x -> Term (op,args)
  | "int_and", [a;Lit (A.LitInt 255)] -> narrow "u8" a
  | "-", [Term ("size",_);Lit (A.LitInt n)] when n >= 0 -> Term (op,args)
  | "int_max_value", [] -> Term ("max_int",[])
  | "-", [Term ("max_int",[]); Lit (A.LitInt n)] when n >= 0 && n < 1000 -> Term ("upper",[int n])
  | ">", [Lit (A.LitInt n); Term ("upper",_)] when n < 1000 -> bool false
  | "int_mod_euclid", [_;Lit (A.LitInt 1)] -> int 0
  | "int_mod_euclid", [a;b] when data a && data b && not (select (equal b (int 0))) ->
    Term (op,args)
  | "int_and", [a;b] when data a && data b -> Term (op, args)
  | ("<" | ">" | "<=" | ">="), [a;b] when (key a || (match a with Term ("string_byte_length",[_]) -> true | _ -> false)) && a = b -> bool (op = "<=" || op = ">=")
  | "*", [Lit (A.LitInt a); Lit (A.LitInt b)] when a >= 0 && b >= 0 && (b = 0 || a <= max_int / b) -> int (a*b)
  | ("/" | "int_div"), [Lit (A.LitInt a); Lit (A.LitInt b)] when a >= 0 && b > 0 -> int (a/b)
  | "string_byte_length", [Lit (A.LitString s)] -> int (String.length s)
  | ("==" | "!=" | "<" | ">" | "<=" | ">="), [Bits _; Bits _] -> float_op select op args
  | ("==" | "!="), [(Input (_,Some (A.TyCon ({txt="Float";_},[]))) as x);y] when x = y ->
    let test = is_nan x in
    if op = "==" then neg test else test
  | ("<" | ">" | "<=" | ">="), [(Input (_,Some (A.TyCon ({txt="Float";_},[]))) as x); Bits _] ->
    if select (is_nan x) then bool false else Term (op,args)
  | "==", [(Term (("parsed_float" | "float_reduce" | "/." | "+." | "*." | "-."),_) as x);y] when x = y ->
    neg (float_op select "float_is_nan" [x])
  | "==", [a;b] -> equal a b
  | "!=", [a;b] -> neg (equal a b)
  | ("!" | "not"), [a] -> neg a
  | "negate", [Bits x] -> fp (-. real x)
  | "negate", [Lit (A.LitInt i)] when i <> min_int -> int (-i)
  | "+", [Lit (A.LitInt a); Lit (A.LitInt b)] when a >= 0 && b >= 0 && a <= max_int - b -> int (a+b)
  | "-", [Lit (A.LitInt a); Lit (A.LitInt b)] when a >= 0 && b >= 0 -> int (a-b)
  | ("<" | ">" | "<=" | ">="), [Lit (A.LitInt a); Lit (A.LitInt b)] ->
    bool (match op with "<" -> a < b | ">" -> a > b | "<=" -> a <= b | _ -> a >= b)
  | "string_byte_length", [Term ("reverse_bytes",[s])] -> Term (op,[s])
  | "string_byte_length", [_] -> Term (op, args)
  | ("<" | ">" | "<=" | ">="), _ when List.for_all data args -> Term (op, args)
  | "is_nil", [Con ("Nil",[])] -> bool true
  | "is_nil", [Con ("Cons",[_;_])] -> bool false
  | "string_is_empty", [a] -> equal a (str "")
  | "++", _ when not (List.for_all data args) -> reject "unsupported concatenation"
  | ("++" | "string_concat"), [a;b] -> concat a b
  | "+", [Lit (A.LitInt 0);(Term ("string_byte_length",_) as x)] -> x
  | ("+" | "-"), [Term ("char_to_int",_);Lit (A.LitInt n)] when n >= 0 && n < 256 -> Term (op,args)
  | "+", [Term ("-",[Term ("char_to_int",_);_]); Lit (A.LitInt 10)] -> Term (op,args)
  | "*", [a;Lit (A.LitInt 1)] when key a -> a
  | "*", [Lit (A.LitInt 1);a] when key a -> a
  | "stdlib_sha256", [_] -> Term (op,args)
  | "byte_to_char", [Lit (A.LitInt n)] when n >= 0 && n < 256 -> str (String.make 1 (Char.chr n))
  | "string_concat3", [x;y;z] -> concat (concat x y) z

  | "to_string", [Input (_,Some (A.TyCon ({txt="Atom";_},[])))] -> Term (op,args)
  | "to_string", [x] when key x -> Term (op,args)
  | "json_quote_string", [_] -> Term (op,args)
  | "-", [Term ("string_byte_length",[Term ("++",[Lit (A.LitString prefix);x])]);Lit (A.LitInt n)]
    when n = String.length prefix -> Term ("suffix_length",[x])
  | "-", [Term ("string_byte_length",[(Term ("json_quote_string",_) as q)]); Lit (A.LitInt 2)] -> Term ("inner_len",[q])
  | "+", [Term ("size",_);Term ("size",_)] -> Term ("size_sum",args)
  | ("+" | "-"), [a;Lit (A.LitInt 0)] when key a -> a
  | "+", [Lit (A.LitInt 0);a] when key a -> a
  | "-", [a;b] when key a && a = b -> int 0
  | _ ->
    match String.split_on_char '_' op with
    | "ring" :: "buf" :: parts -> ring_op (String.concat "_" parts) args
    | "simd" :: kind :: parts -> simd select kind (String.concat "_" parts) args
    | ("math" | "float") :: _ | ["int"; "to"; "float"] | [("+." | "-." | "*." | "/.")] -> float_op select op args
    | ("string" | "char" | "int") :: _ -> string_op select op args
    | _ -> array_op select apply op args

let rec bind select pat x =
  let rec many ps xs = match ps,xs with
    | [],[] -> Some []
    | p::ps,x::xs ->
      (match bind select p x with
       | None -> None
       | Some bs -> Option.map (List.append bs) (many ps xs))
    | _ -> None in
  match pat, x with
  | A.PatWild _, _ -> Some []
  | A.PatAtom (tag,[],_), (Input _ | Lit (A.LitAtom _)) ->
    if select (equal x (Lit (A.LitAtom tag))) then Some [] else None
  | A.PatVar v, _ -> Some [name v, x]
  | A.PatTuple (ps, _), Tuple xs -> many ps xs
  | A.PatCon _, Term ("reverse",[(Input (_,Some (A.TyCon ({txt="List";_},[_]))) as src)]) ->
    if select (Term ("empty",[src])) then bind select pat (Con ("Nil",[]))
    else bind select pat (Con ("Cons",[Term ("last",[src]);Term ("reversed_rest",[src])]))
  | A.PatCon _, Input (n,(Some (A.TyCon ({txt="List";_},[ty])) as typ)) ->
    let spine = if select (Term ("empty",[x])) then Con ("Nil",[]) else
      Con ("Cons",[expand_data select 1 (n ^ ".head") ty;Input (n ^ ".tail",typ)]) in
    bind select pat spine
  | A.PatCon (n, ps), Con (c, xs) ->
    let short n = List.hd (List.rev (String.split_on_char '.' n)) in
    if short (name n) = short c then many ps xs
    else None
  | A.PatLit ((A.LitInt _ | A.LitBool _ | A.LitString _) as p, _), Lit v -> if p = v then Some [] else None
  | A.PatLit ((A.LitInt _ | A.LitBool _ | A.LitString _) as p, _), Input _ ->
    if select (equal x (Lit p)) then Some [] else None
  | A.PatRecord (fs, _), _ -> many (List.map snd fs) (List.map (fun (n, _) -> field x (name n)) fs)
  | _,Input (_,Some (A.TyCon (n,_))) -> reject ("unknown pattern shape for " ^ n.txt)
  | _ -> reject "unknown pattern shape"

let results = Hashtbl.create 64
let sites = Hashtbl.create 256
let graph = ref None
let plain_functions = Hashtbl.create 128
let reset (g : R.graph) (m : A.module_) =
  let root = m.mod_name.txt ^ "." and decls = m.mod_decls in
  Hashtbl.clear plain_functions;
  let rec register prefix = function
    | A.DMod (m,_,ds,_) -> List.iter (register (prefix ^ m.txt ^ ".")) ds
    | A.DFn (fd,_) ->
      (match fd.fn_clauses with
       | [{fc_guard=(None | Some (A.ECon (_,_,_)));fc_params=ps;_}]
         when List.for_all (function A.FPNamed _ | A.FPPat (A.PatVar _) -> true | _ -> false) ps ->
         Hashtbl.replace plain_functions fd.fn_name.span prefix
       | _ -> ())
    | _ -> () in
  List.iter (fun d -> register (match d with A.DFn _ -> root | _ -> "") d) decls;
  reset_variants root decls;
  graph := Some g;
  Hashtbl.clear results;
  Hashtbl.clear sites;
  List.iter (fun (s : R.site) -> Hashtbl.replace sites s.s_span s.s_target) g.sites;
  List.iter (fun (sp, target) -> Hashtbl.replace sites sp target) g.pred_sites

(* Recognize the entire counter recurrence, including its initial value,
   before using the closed form. Nil contributes zero. Each Cons visits
   exactly the tail and increments the counter once. *)
let rec unbox = function A.EBlock ([e], _) -> unbox e | e -> e

(* Match closed callbacks modulo parameter renaming. Every call in the
   body must resolve to the same operation. The callback is passed to
   the dependency, not executed or assumed to have any particular result. *)
let request_argument target = function
  | Named _ as f -> f
  | Closure (ps,body,env) ->
    let rec lambda bound ps body =
      if List.exists (fun p -> List.mem p bound) ps ||
         List.length ps <> List.length (List.sort_uniq String.compare ps)
      then reject "ambiguous callback parameters";
      Term ("lambda",[int (List.length ps);shape (bound @ ps) body])
    and shape bound e =
      let sub = shape bound in
      match unbox e with
      | A.EVar n when List.mem n.txt bound ->
        Term ("parameter",[int (Option.get (List.find_index ((=) n.txt) bound))])
      | A.EVar n when List.mem_assoc n.txt env && original (List.assoc n.txt env) ->
        Term ("capture",[List.assoc n.txt env])
      | A.EIf (c,x,y,_) -> Term ("if",[sub c;sub x;sub y])
      | A.EApp (A.EVar n,args,_) when List.mem n.txt bound || List.mem_assoc n.txt env ->
        Term ("invoke",sub (A.EVar n)::List.map sub args)
      | A.ETuple (es,_) -> Tuple (List.map sub es)
      | A.ELit ((A.LitInt _ | A.LitBool _ | A.LitString _) as l,_) -> Lit l
      | A.ECon (tag,es,_) -> Con (tag.txt,List.map sub es)
      | A.ELam (args,b,_) -> lambda bound (List.map (fun p -> p.A.param_name.txt) args) b
      | A.EApp (A.EField (A.ECon (m,[],_),f,_),args,sp) ->
        shape bound (A.EApp (A.EVar {f with txt=m.txt ^ "." ^ f.txt},args,sp))
      | A.EApp (A.EVar n,args,sp) when not (List.mem n.txt bound || List.mem_assoc n.txt env) ->
        (match target n.txt sp with
         | Named _ as f -> Term ("call",f::List.map sub args)
         | Prim ("+"|"-"|">="|"=="|">"|"<") as f -> Term ("call",f::List.map sub args)
         | _ -> reject "unresolved callback operation")
      | A.EApp (f,_,_) -> reject ("unresolved callback head " ^ A.show_expr f)
      | _ -> reject ("expected a closed callback: " ^ A.show_expr (unbox e)) in
    lambda [] ps body
  | v when original v -> v
  | _ -> reject "inexact request argument"

(* Recognise exact list equations from both branches. No equations are
   inferred from a function name or its advertised return refinement. *)
type traversal = Append | Snoc | Reverse | Map | Filter | Any | All | FilterMap

let traversal self ps body =
  match ps, unbox body with
  | [list;arg], A.EMatch (A.EVar x,
      [{branch_pat=A.PatCon (nil,[]); branch_guard=None; branch_body=z};
       {branch_pat=A.PatCon (cons,[A.PatVar h;A.PatVar t]); branch_guard=None; branch_body=step}], _)
    when nil.txt = "Nil" && cons.txt = "Cons" && x.txt = list &&
         List.length (List.sort_uniq String.compare [list;arg;h.txt;t.txt]) = 4 ->
    let var n = function A.EVar v -> n = v.txt | _ -> false in
    let empty = function A.ECon (tag,[],_) -> tag.txt = "Nil" | _ -> false in
    let prepend head tail = function
      | A.ECon (tag,[a;b],_) -> tag.txt = "Cons" && head a && tail b
      | _ -> false in
    let recurse next = function
      | A.EApp (A.EVar f,[a;b],sp) ->
        var t.txt a && next b && not (List.mem f.txt [list;arg;h.txt;t.txt]) && self f.txt sp
      | _ -> false in
    let callback = function
      | A.EApp (A.EVar f,[a],_) -> f.txt = arg && var h.txt a
      | _ -> false in
    let base = unbox z and step = unbox step in
    let recur = recurse (var arg) in
    if var arg base && recurse (prepend (var h.txt) (var arg)) step then Some Reverse
    else if var arg base && prepend (var h.txt) recur step then Some Append
    else if prepend (var arg) empty base && prepend (var h.txt) recur step then Some Snoc
    else if empty base && prepend callback recur step then Some Map
    else (match step with
      | A.EIf (c,a,b,_) when callback c ->
        let literal b = function A.ELit (A.LitBool x,_) -> b = x | _ -> false in
        if literal false base && literal true (unbox a) && recur (unbox b) then Some Any
        else if literal true base && literal false (unbox b) && recur (unbox a) then Some All
        else if empty base && prepend (var h.txt) recur (unbox a) && recur (unbox b) then Some Filter
        else None
      | A.EMatch (c,[{branch_pat=A.PatCon (some,[A.PatVar y]);branch_guard=None;branch_body=a};
                     {branch_pat=A.PatCon (none,[]);branch_guard=None;branch_body=b}],_)
        when callback c && some.txt="Some" && none.txt="None" && empty base &&
             not (List.mem y.txt [list;arg;t.txt;h.txt]) && recur (unbox b) &&
             prepend (var y.txt) recur (unbox a) -> Some FilterMap
      | _ -> None)
  | _ -> None

let rec quantify select all pred = function
  | Term ("append",[a;b]) ->
    if select (quantify select all pred a) = all then quantify select all pred b else bool (not all)
  | Term ("reverse",[xs]) -> quantify select all pred xs
  | xs -> Term ((if all then "all" else "any"),[xs;pred])

let append xs = function
  | Con ("Nil",[]) -> xs
  | ys -> Term ("append",[xs;ys])

let reverse = function
  | Term ("reverse",[xs]) -> xs
  | xs -> Term ("reverse",[xs])

let counts_tail self ps body =
  match ps, unbox body with
  | [lst;acc], A.EMatch (A.EVar x,
      [{branch_pat=A.PatCon (nil,[]); branch_guard=None; branch_body=z};
       {branch_pat=A.PatCon (cons,[A.PatWild _; A.PatVar t]); branch_guard=None; branch_body=step}], _)
    when nil.txt = "Nil" && cons.txt = "Cons" && x.txt = lst && t.txt <> acc && lst <> acc ->
    (match unbox z, unbox step with
     | A.EVar a, A.EApp (A.EVar f, [A.EVar tail;
         A.EApp (A.EVar add, [A.EVar b; A.ELit (A.LitInt 1,_)],_)], sp) ->
       a.txt = acc && b.txt = acc && tail.txt = t.txt && add.txt = "+" &&
       not (List.mem f.txt [lst;acc;t.txt]) && self f.txt sp
     | _ -> false)
  | _ -> false

(* A structural fold may be left abstract on the induction tail only
   after checking both arms. Its only calls are a pure callback on the
   head and the same function on the immediate tail, with that callback.
   No function name or claimed postcondition is used to certify a fold. *)
let structural_fold self ps body =
  match ps, unbox body with
  | [lst;f], A.EMatch (A.EVar x,
      [{branch_pat=A.PatCon (nil,[]); branch_guard=None; branch_body=z};
       {branch_pat=A.PatCon (cons,[A.PatVar h; A.PatVar t]); branch_guard=None; branch_body=step}], _)
    when nil.txt = "Nil" && cons.txt = "Cons" && x.txt = lst
         && List.length (List.sort_uniq String.compare [lst;f;h.txt;t.txt]) = 4 ->
    let rec safe vars expr =
      match unbox expr with
      | A.EVar v -> List.mem v.txt vars
      | A.ELit ((A.LitInt _ | A.LitBool _),_) -> true
      | A.ECon (c,es,_) when List.mem c.txt ["Some";"None";"Nil";"Cons"] ->
        List.for_all (safe vars) es
      | A.EIf (c,a,b,_) -> safe vars c && safe vars a && safe vars b
      | A.EApp (A.EVar op,[A.EVar v],_) ->
        op.txt = f && v.txt = h.txt && List.mem h.txt vars
      | A.EApp (A.EVar op,[A.EVar a; A.EVar b],sp) ->
        List.mem t.txt vars && a.txt = t.txt && b.txt = f &&
        not (List.mem op.txt (f::vars)) && self op.txt sp
      | _ -> false in
    safe [lst] z && safe [lst; h.txt; t.txt] step
  | _ -> false

(* Certify a left fold by its base and accumulator transition. A local
   worker may capture the callback or carry it unchanged in the last slot.
   Curried application must still put the accumulator first. *)
let left_fold self ps body =
  match ps, unbox body with
  | lst::acc::extra, A.EMatch (A.EVar x,
      [{branch_pat=A.PatCon (nil,[]); branch_guard=None; branch_body=z};
       {branch_pat=A.PatCon (cons,[A.PatVar h; A.PatVar t]); branch_guard=None; branch_body=step}], _)
    when nil.txt = "Nil" && cons.txt = "Cons" && x.txt = lst &&
         List.length (List.sort_uniq String.compare (h.txt::t.txt::ps)) = 2 + List.length ps ->
    let step,curried = match step with
      | A.EBlock ([A.ELet ({bind_pat=A.PatVar g; bind_expr=A.EApp (A.EVar f,[A.EVar a],_);_},_);e],_)
        when a.txt = acc && not (List.mem g.txt (h.txt::t.txt::ps)) -> e,Some (g.txt,f.txt)
      | e -> unbox e,None in
    (match unbox z, step with
     | A.EVar base, A.EApp (A.EVar recur,A.EVar tail::A.EApp (A.EVar call,args,_)::more,sp)
       when base.txt = acc && tail.txt = t.txt && self recur.txt sp &&
            not (List.mem recur.txt (h.txt::t.txt::ps)) ->
       let callback = match curried,args with
         | None,[A.EVar a; A.EVar b] when a.txt = acc && b.txt = h.txt -> Some call.txt
         | Some (g,f),[A.EVar b] when b.txt = h.txt && call.txt = g && recur.txt <> g -> Some f
         | _ -> None in
       (match callback,extra,more with
        | Some f,[],[] when not (List.mem f [recur.txt;lst;acc;t.txt;h.txt]) -> Some f
        | Some f,[arg],[A.EVar b] when f = arg && b.txt = arg -> Some f
        | _ -> None)
     | _ -> None)
  | _ -> None

let summarize_left xs z = function
  | Input (_,Some (A.TyArrow _)) as f -> Term ("fold_left",[z;xs;f])
  | Closure ([a;b],body,env) when a <> b ->
    (match unbox body with
     | A.EApp (A.EVar name,[A.EVar x;A.EVar y],_) when not (List.mem name.txt [a;b])
       && (x.txt,y.txt) = (a,b) && (match List.assoc_opt name.txt env with
         | Some (Input (_,Some (A.TyArrow _))) -> true | _ -> false) ->
       Term ("fold_left",[z;xs;List.assoc name.txt env])
     | A.EApp (A.EVar name,[A.EVar x;A.EVar y],_) when not (List.mem name.txt [a;b])
       && (x.txt,y.txt) = (b,a) && (match List.assoc_opt name.txt env with
         | Some (Input (_,Some (A.TyArrow _))) -> true | _ -> false) ->
       Term ("flipped_fold",[z;xs;List.assoc name.txt env])
     | _ ->
    (* These reducers are total and closed. Keep the original traversal
       order and seed. No associativity or commutativity for floats. *)
    let kind = match unbox body with
      | A.EApp (A.EVar op,[A.EVar x;A.EVar y],_)
        when op.txt = "+." && x.txt = a && y.txt = b -> op.txt
      | A.EIf (A.EApp (A.EVar op,[A.EVar x;A.EVar y],_),yes,no,_)
        when List.mem op.txt ["<";">"] && x.txt = b && y.txt = a ->
        (match unbox yes,unbox no with
         | A.EVar l,A.EVar r when l.txt = b && r.txt = a -> op.txt
         | _ -> reject "unknown selector")
      | _ -> reject "unsupported reducer" in
    Term ("float_reduce",[str kind;xs;z]))
  | _ -> reject "expected a pure fold parameter"

(* An unbounded first-match search either fails or returns a matching
   element. Establish this by induction: the successful branch returns its
   tested head, and the recursive branch has the identical predicate. *)
let first_match self ps body =
  structural_fold self ps body &&
  match ps,unbox body with
  | [_;f],A.EMatch (_, [empty;step],_) ->
    (match unbox empty.branch_body,step.branch_pat,unbox step.branch_body with
     | A.ECon (none,[],_), A.PatCon (_,[A.PatVar h;A.PatVar t]),
       A.EIf (A.EApp (A.EVar pred,[A.EVar arg],_), A.ECon (some,[A.EVar hit],_),
              A.EApp (A.EVar recurse,[A.EVar tail;A.EVar next],sp),_) ->
       none.txt="None" && some.txt="Some" && pred.txt=f && arg.txt=h.txt &&
       hit.txt=h.txt && self recurse.txt sp && tail.txt=t.txt && next.txt=f
     | _ -> false)
  | _ -> false

(* denial_propagates(call, kind, target, ...) is a trace proposition, never
   a runtime call. For each listed check, grant the preceding checks and
   deny this one with an arbitrary CapError. The only permitted prefix is
   a chain of let? _ = Authority.check(literal, input-or-literal). On Err
   the Result bind returns that very error without entering its continuation.
   Nothing is asserted about the all-granted branch. *)
let prove_denial (g : R.graph) params call checks =
  let resolve sp =
    if Hashtbl.mem g.ambiguous sp then reject "ambiguous policy call";
    match Hashtbl.find_opt sites sp with
    | Some (R.S_unit i) -> g.units.(i)
    | _ -> reject "policy requires a resolved function" in
  (* Target construction may use just these total, pure string operations.
     Resolve both sides so a shadowed builtin cannot hide an effect. *)
  let rec atom env = function
    | A.ELit (A.LitString s,_) -> `Literal s
    | A.EVar n when List.mem_assoc n.txt env -> List.assoc n.txt env
    | A.EApp (A.EVar op,args,sp)
      when ((op.txt = "++" && List.length args = 2) ||
            (op.txt = "string_concat3" && List.length args = 3) ||
            (op.txt = "int_to_string" && List.length args = 1)) &&
           not (Hashtbl.mem g.ambiguous sp) && Hashtbl.find_opt sites sp = Some R.S_builtin ->
      let terms = List.map (atom env) args in
      if op.txt = "int_to_string" then `Decimal terms else
        `Concat (List.concat_map (function `Concat xs -> xs | v -> [v]) terms)
    | _ -> reject "unsupported permission target" in
  let inputs = List.map (fun n -> n,`Parameter n) params in
  (* A tail call or a Result bind can forward an error unchanged. Follow
     only argument expressions that cannot perform actions, and never use
     the continuation of a helper after a successful return as evidence. *)
  let rec enter seen env args sp checks =
    let u = resolve sp in
    if List.mem u.u_id seen then reject "recursive policy prefix";
    match u.u_clauses with
    | [c] when u.u_kind = R.Top && Hashtbl.mem plain_functions u.u_span &&
               List.length c.o_params = List.length args ->
      let argument = function
        | A.EAtom (n,[],_) -> `Atom n
        | A.ELit ((A.LitInt _ | A.LitBool _) as l,_) -> `Constant l
        | e -> atom env e in
      let bindings = List.combine (List.map Option.get c.o_params) (List.map argument args) in
      prefix (u.u_id::seen) bindings c.o_body checks
    | _ -> reject ("expected an unguarded function definition for " ^ u.u_name)
  and prefix seen env body = function
    | [] -> ()
    | (A.ELit (A.LitString kind,_)::target::rest as checks) ->
      (match unbox body with
       | A.ELetQ (A.PatWild _,A.EApp (A.EVar _, [k;t],sp),cont,_)
         when (resolve sp).u_name = "Authority.check" ->
         if atom env k <> `Literal kind || atom env t <> atom inputs target
         then reject "wrong permission or target";
         prefix seen env cont rest
       | A.ELetQ (_,A.EApp (A.EVar _,args,sp),_,_)
       | A.EApp (A.EVar _,args,sp) -> enter seen env args sp checks
       | _ -> reject "expected an immediate propagating Authority.check")
    | _ -> reject "expected permission and target pairs" in
  match call with
  | A.EApp (A.EVar _,args,sp) when checks <> [] ->
    let actuals = List.map (function
      | A.EVar x when List.mem x.txt params -> x.txt
      | _ -> reject "expected independent policy inputs") args in
    if List.length (List.sort_uniq String.compare actuals) <> List.length args
    then reject "repeated policy input";
    enter [] inputs args sp checks
  | _ -> reject "expected a policy subject and at least one permission"

(* Under an attached dictionary, check the entire trace up to and
   including the tail dispatch. The method itself is the boundary. *)
let prove_dispatch (g : R.graph) params subject cap method_name expected =
  let definition sp =
    if Hashtbl.mem g.ambiguous sp then reject "ambiguous dispatch";
    match Hashtbl.find_opt sites sp with
    | Some (R.S_unit i) ->
      let u = g.units.(i) in
      (match u.u_clauses with
       | [c] when u.u_kind = R.Top && Hashtbl.mem plain_functions u.u_span ->
         List.map Option.get c.o_params, unbox c.o_body
       | _ -> reject "expected a single unguarded function")
    | _ -> reject "unresolved dispatch" in
  let variable = function A.EVar v -> v.txt | _ -> reject "expected an input" in
  let arg env = function
    | A.ETuple ([],_) -> None
    | A.EVar v when List.mem_assoc v.txt env -> Some (List.assoc v.txt env)
    | _ -> reject "unsupported dispatch argument" in
  match subject with
  | A.EApp (A.EVar _,args,sp) ->
    let ps,body = definition sp and names = List.map variable args in
    let distinct xs = List.length (List.sort_uniq String.compare xs) = List.length xs in
    if not (distinct names && distinct ps && List.for_all (fun n -> List.mem n params) names)
    then reject "expected independent dispatch inputs";
    let env = List.combine ps names in
    let dispatch d result =
      match unbox result with
      | A.EApp (A.EField (A.EVar receiver,m,_),actual,_)
        when d = receiver.txt && m.txt = method_name && not (List.mem d ps) &&
             List.map (arg env) actual = List.map (arg (List.map (fun n -> n,n) params)) expected -> ()
      | _ -> reject "wrong dispatch method, arguments or action sequence" in
    (* cap_dict is a reserved form resolved by the typechecker. Only
       the Some branch is reachable under the attachment premise. *)
    let attached = function
      | A.EMatch (A.EApp (A.EVar {txt="cap_dict";_},[A.EVar v],_),
          {branch_pat=A.PatCon ({txt="Some";_},[A.PatVar x]);branch_guard=None;branch_body=r}::_,_) ->
        v.txt,x.txt,r
      | _ -> reject "expected the attached capability dictionary" in
    (match body with
     | A.EBlock ([A.ELet ({bind_pat=A.PatVar d;bind_expr=A.EApp (A.EVar _,[a],site);_},_);result],_)
       when arg env a = Some cap ->
       let formals,helper = definition site in
       let c,x,r = attached helper in
       if formals <> [c] || variable (unbox r) <> x then reject "wrong dictionary";
       dispatch d.txt result
     | _ ->
       let c,d,result = attached body in
       if List.assoc_opt c env <> Some cap then reject "wrong capability";
       dispatch d result)
  | _ -> reject "expected a dispatch subject"

let check (fd : A.fn_def) p =
  let g = Option.get !graph in
  let proof_sites = Hashtbl.create 4 in
  let rec mark e =
    (match e with
     | A.EApp (A.EVar {txt="same_value";_},_,sp) -> Hashtbl.replace proof_sites sp ()
     | _ -> ());
    List.iter mark (Refine_encode.children e) in
  mark p;
  let fuel = ref 20000 in
  let params ps = List.map (fun p -> name p.A.param_name) ps in
  let bind_args names vs env =
    if List.length names <> List.length vs then reject "arity mismatch";
    List.combine names vs @ env in
  let target n sp =
    if Hashtbl.mem g.ambiguous sp then reject ("ambiguous call " ^ n);
    match Hashtbl.find_opt sites sp with
    | Some (R.S_unit i) -> Named i
    | Some (R.S_impls _) when List.mem n ["=="; "!="; ">"; "<"; ">="; "<="; "++"; "+"; "-"; "*"; "/"; "%"; "hash"; "+."; "-."; "*."; "/."] -> Prim n
    | Some (R.S_impls []) when n = "to_string" -> Prim n
    | Some R.S_builtin -> Prim n
    | _ -> reject ("unresolved call " ^ n) in
  let request_argument = request_argument target in
  let rec prove path =
    (* Each new application has an arbitrary result. Repeated applications
       share that result by congruence, with no injectivity assumption. *)
    let applications = Hashtbl.create 8 in
    let application_id op xs =
      match Hashtbl.find_opt applications (op,xs) with
      | Some id -> id
      | None ->
        let id = "$result" ^ string_of_int (Hashtbl.length applications) in
        Hashtbl.add applications (op,xs) id;
        id in
    (* One external response per path. Never reuse it for another call. *)
    let boundary = ref None and pending = ref [] in
    let in_summary = ref false in
    let summarize f =
      if !boundary <> None || !in_summary then reject "nested or intercepted predicate summary";
      in_summary := true;
      let value = f () in
      in_summary := false;
      value in
    let ih = ref None in
    let rec known x =
      match !ih with
      | Some (a,b) when x = b -> a
      | _ ->
      match List.assoc_opt x path with
      | Some b -> bool b
      | None ->
        match x with
        | Term ("not", [c]) -> neg (known c)
        | Term ("succ", [v]) -> Term ("succ", [known v])
        | Input (_, Some (A.TyCon ({txt="String";_},[]))) when List.assoc_opt (equal x (str "")) path = Some true -> str ""
        | _ -> x in
    let rec select x =
      match known x with
      | Term ("not", [c]) -> not (select c)
      | c -> choose path c in
    let rec eval env e =
      decr fuel;
      if !fuel < 0 then reject "symbolic proof budget exceeded";
      let v = eval env in
      match e with
      | A.EAtom (n, [], _) -> Lit (A.LitAtom n)
      | A.ELit (A.LitFloat f, _) -> fp f
      | A.ELit (l, _) -> Lit l
      | A.EVar n ->
        (match List.assoc_opt (name n) env with Some x -> x | None -> target (name n) n.span)
      | A.ECon (c, xs, _) -> Con (constructor (name c), List.map v xs)
      | A.ETuple (xs, _) -> Tuple (List.map v xs)
      | A.ERecord (fs, _) -> Record (List.map (fun (n, e) -> name n, v e) fs)
      | A.EField (base, n, _) -> field (v base) (name n)
      | A.ERecordUpdate (base, fs, _) ->
        let base = v base in
        Update (base, List.map (fun (n,e) -> name n, v e) fs)
      | A.EAnnot (x, _, _) -> v x
      | A.EIf (c, a, b, _) -> v (if select (v c) then a else b)
      | A.EBlock (es, _) -> block env es
      | A.ELam (ps, body, _) -> Closure (params ps, body, env)
      | A.EMatch (s, bs, _) ->
        let x = v s in
        let rec branch = function
          | [] -> reject "no matching case"
          | b :: bs ->
            match bind select b.A.branch_pat x with
            | Some bindings when Option.fold ~none:true ~some:(fun e -> select (eval (bindings @ env) e)) b.branch_guard ->
              eval (bindings @ env) b.branch_body
            | _ -> branch bs in
        branch bs
      | A.ESend (A.EApp (A.EVar n,[id],site),msg,_)
        when not (List.mem_assoc n.txt env) && target n.txt site = Prim "pid_of_int" ->
        let dest = v id in
        apply (Prim "$enqueue") [dest; v msg]
      | A.ESend (pid,msg,_) ->
        let dest = v pid in
        apply (Prim "$send") [dest; v msg]
      | A.EApp (A.EVar {txt="same_value";_},[a;b],sp) when Hashtbl.mem proof_sites sp ->
        let x = v a and y = v b in
        if original x && x = y then bool true else reject "value preservation not established"
      | A.EApp (A.EVar {txt = "&&"; _}, [a;b], _) -> if select (v a) then v b else bool false
      | A.EApp (A.EVar {txt = "||"; _}, [a;b], _) -> if select (v a) then bool true else v b
      | A.EApp (f, xs, sp) ->
        let op = match f with
          | A.EVar n when not (List.mem_assoc n.txt env) -> target n.txt sp
          | _ -> v f in
        (match op with
         | Con (c,_) -> reject ("constructor in callback position: " ^ c)
         | _ -> apply op (List.map v xs))
      | _ -> reject "unsupported expression"
    and block env = function
      | [e] -> eval env e
      | A.ELet (b, _) :: more ->
        (match bind select b.bind_pat (eval env b.bind_expr) with
         | Some bindings -> block (bindings @ env) more
         | None -> reject "failed binding")
      | A.ELetFn (n, ps, _, body, _) :: more ->
        block ((n.txt, Local (n.txt, params ps, body, env)) :: env) more
      | [] -> Tuple []
      | (A.EApp (A.EVar n, _, sp) as stmt) :: more when not (List.mem_assoc n.txt env) ->
        (match target n.txt sp with
         | Named i when List.mem "lemma" g.units.(i).u_attrs -> block env more
         | _ when !boundary <> None -> ignore (eval env stmt); block env more
         | _ -> reject "non-proof statement")
      | _ -> reject "unsupported statement"
    and apply op xs =
      match !boundary with
      | Some ops when List.mem op ops ->
        (match !pending with
         | (callee,args,reply)::tail when callee = op ->
           if args <> List.map request_argument xs then reject "wrong boundary arguments";
           pending := tail;
           reply
         | _ -> reject "repeated or out-of-order boundary call")
      | _ -> execute op xs
    and execute op xs =
      match op with
      | Prim n when !in_summary && String.starts_with ~prefix:"ring_buf_" n ->
        reject "mutable state in a traversal summary"
      | Prim n -> known (prim select apply n (List.map known xs))
      | Named i ->
        let u = g.units.(i) in
        (* An assumed postcondition is never read. We can still compute
           through its concrete implementation, including the callback. *)
        if u.u_kind <> R.Top || List.exists (fun a -> List.mem a u.u_attrs)
            ["opaque";"lemma";"trusted";"diverges"] then reject ("unavailable " ^ u.u_name);
        (match u.u_clauses with
         | [c] ->
           let ps = List.map Option.get c.o_params in
           (match xs with
            | [Input (_,Some (A.TyCon ({txt="List";_},[ty])));(Closure _ as pred)]
              when first_match (fun n sp -> target n sp = Named i) ps c.o_body ->
              let id = application_id op xs in
              let candidate = expand_data select 2 id ty in
              if select (summarize (fun () -> apply pred [candidate])) && select (Term ("found",[str id])) then
                Con ("Some",[candidate]) else Con ("None",[])
            | [(Input (_,Some (A.TyCon ({txt="List";_},[_]))) as l);Closure ([x],body,_)]
              when (match unbox body with A.EVar v -> v.txt = x | _ -> false) &&
                   traversal (fun n sp -> target n sp = Named i) ps c.o_body = Some Any ->
              known (Term ("any",[l;str "identity"]))
            | [((Input (_,Some (A.TyCon ({txt="List";_},[_]))) | Term ("pieces",_)) as l);
               (Closure _ as pred)]
              when traversal (fun n sp -> target n sp = Named i) ps c.o_body = Some Filter ->
              (* Validate the entire predicate on an arbitrary element.
                 Keep the source and predicate, never a sample list. *)
              let id = application_id op xs in
              let candidate = match l with
                | Input (_,Some (A.TyCon (_,[ty]))) -> expand_data select 2 id ty
                | _ -> Term ("piece",[str id]) in
              ignore (summarize (fun () -> apply pred [candidate]));
              Term ("selection",[l;pred])
            | [Term ("selection",[source;pred]);(Closure _ as test)]
              when traversal (fun n sp -> target n sp = Named i) ps c.o_body = Some All ->
              (* A counterexample must pass the filter and fail the test.
                 Even then the input might not contain it. *)
              let id = application_id op xs in
              let witness = match source with
                | Input (_,Some (A.TyCon (_,[ty]))) -> expand_data select 2 id ty
                | _ -> Term ("piece",[str id]) in
              summarize (fun () ->
                bool (not (select (apply pred [witness])) || select (apply test [witness]) ||
                      not (select (Term ("present",[str id])))))
            | [((Input (_,Some (A.TyCon ({txt="List";_},_))) | Term (("reverse" | "append"),_)) as l);arg]
              when traversal (fun n sp -> target n sp = Named i) ps c.o_body <> None ->
              (match traversal (fun n sp -> target n sp = Named i) ps c.o_body,arg with
               | Some Reverse,_ -> append (reverse l) arg
               | Some Append,_ -> append l arg
               | Some Snoc,_ -> append l (list_value [arg])
               | Some (Any | All as mode),Input (_,Some (A.TyArrow _)) ->
                 known (quantify select (mode = All) arg l)
               | Some FilterMap,Input (_,Some (A.TyArrow _)) ->
                 Term ("filter_map",[l;arg])
               | Some (Map | Filter as mode),Input (_,Some (A.TyArrow _)) ->
                 known (Term ((if mode = Map then "mapped" else "filtered"),[l;arg]))
               | _ -> eval (bind_args ps xs []) c.o_body)
            | [((Input _ | ListView _ | Term (("reverse" | "append"),_)) as l);z;f]
              when left_fold (fun n sp -> target n sp = Named i) ps c.o_body <> None ->
              summarize_left l z f
            | [(Input (n,Some (A.TyCon ({txt="List";_},[ty]))) as l);
               (Input (_, Some (A.TyArrow (d,t))) as cb)]
              when String.ends_with ~suffix:".tail" n && comparable_ty ty &&
                   comparable_ty d && comparable_ty t &&
                   structural_fold (fun n sp -> target n sp = Named i) ps c.o_body ->
              known (Term ("fold",[Named i;l;cb]))
            | [((Input _ | ListView _ | Sized _ | Con _ | Term (("fold" | "reverse" | "mapped" | "filtered"),_)) as l); Lit (A.LitInt 0)]
              when counts_tail (fun n sp -> target n sp = Named i) ps c.o_body ->
              size "list" l
            | _ -> eval (bind_args ps xs []) c.o_body)
         | _ -> reject "multiple clauses")
      | Closure (ps, body, env) -> eval (bind_args ps xs env) body
      | Input (_,Some (A.TyArrow _ as ty)) when List.for_all data xs ->
        let rec result ty args = match ty,args with
          | A.TyArrow (_,r), _::rest -> result r rest
          | A.TyArrow (A.TyTuple [],r), [] -> r
          | _,[] -> ty
          | _ -> reject "invalid callback arguments" in
        let ret = result ty xs in
        (match ret with
         | A.TyCon ({txt="Option";_},[_]) ->
           expand_data select 1 (application_id op xs) ret
         | A.TyTuple _ | A.TyCon _ when not (comparable_ty ret) ->
           expand_data select 3 (application_id op xs) ret
         | _ -> Term ("callback",op::xs))
      | Local (n, ps, body, _) when
          (match xs with [Input (_,Some (A.TyCon ({txt="List";_},[_])));_] -> true | _ -> false)
          && traversal (fun f _ -> f = n) ps body = Some Reverse ->
        (match xs with
         | [l;acc] -> append (reverse l) acc
         | _ -> reject "reverse arity")
      | Local (n, ps, body, _) when
          (match xs with [(Input _ | Sized _); Lit (A.LitInt 0)] -> true | _ -> false)
          && counts_tail (fun f _ -> f = n && not (List.mem f ps)) ps body ->
        size "list" (List.hd xs)
      | Local (n, ps, body, env) ->
        let inner = bind_args ps xs ((n,op)::env) in
        (match xs, left_fold (fun f _ -> f = n) ps body with
         | ((Input _ | ListView _) as l)::z::_, Some f -> summarize_left l z (List.assoc f inner)
         | _ -> eval inner body)
      | _ -> reject "unknown callback"
    in
    let env = List.map (function
      | A.FPNamed p ->
        (* Effectful callbacks may be passed through unchanged, but cannot
           be applied or used as pure traversal functions. *)
        let ty = match p.param_ty with
          | Some (A.TyCon (t,args)) ->
            let prefix = Option.value ~default:"" (Hashtbl.find_opt plain_functions fd.fn_name.span) in
            let local = prefix ^ t.txt in
            if Hashtbl.mem parameters local then Some (A.TyCon ({t with txt=local},args))
            else p.param_ty
          | Some (A.TyArrow _ as ty) when not (pure_arrow ty) -> None
          | t -> t in
        let n = name p.param_name in n, Input (n, ty)
      | _ -> reject "unnamed parameter") (List.hd fd.fn_clauses).fc_params in
    let names = List.map fst env in
    if List.mem "_" names || List.length (List.sort_uniq String.compare names) <> List.length names
    then reject "expected distinct named parameters";
    try
      let expand (n,v) =
        let part ty = match p with
          | A.EApp (A.EVar {txt="on_result";_},[_;_;A.EVar r;_],_) when r.txt = n ->
            expand_data select 1 (n ^ ".payload") ty
          | _ -> Input (n ^ ".payload", Some ty) in
        let tag () = select (Term ("first_constructor",[v])) in
        n, match v with
        | Input (_,Some (A.TyTuple ts)) ->
          Tuple (List.mapi (fun i ty -> Input (n ^ "." ^ string_of_int i,Some ty)) ts)
        | Input (_,Some (A.TyCon ({txt="Option";_},[t]))) ->
          if tag () then Con ("Some",[part t]) else Con ("None",[])
        | Input (_,Some (A.TyCon ({txt="Result";_},[a;b]))) ->
          if tag () then Con ("Ok",[part a]) else Con ("Err",[part b])
        | Input (_,Some ty) -> expand_data select 2 n ty
        | _ -> v in
      let env = List.map expand env in
      (* A response law is conditional on an exact sequence of calls.
         Check every path for independent replies. Arguments must retain
         their full values, never summaries. *)
      let response subject calls expected =
        (* Work backwards so a request can use earlier replies, but
           neither its own reply nor any future one. The outer call
           has access only to the original input parameters. *)
        let premise (request,reply) (available,steps) =
          let take n =
            match List.assoc_opt n available with
            | Some v -> List.remove_assoc n available,v
            | None -> reject "expected distinct response parameters" in
          let before,value = match reply with
            | A.EVar n -> take n.txt
            | A.ECon ({txt=("Err"|"Ok") as tag;_},[A.EVar n],_) ->
              let before,v = take n.txt in before,Con (tag,[v])
            | A.EApp (A.EVar {txt="negate";_},[A.ELit (A.LitInt 1,_)],_)
            | A.ELit (A.LitInt _,_) -> available,eval available reply
            | _ -> reject "expected an independent response" in
          before,(before,request,reply,value)::steps in
        let input_env,requests = List.fold_right premise calls (env,[]) in
        let direct = function
          | A.ESend (A.EApp (A.EVar n,[id],site),msg,_)
            when not (List.mem_assoc n.txt env) && target n.txt site = Prim "pid_of_int" ->
            Prim "$enqueue",[id;msg]
          | A.ESend (pid,msg,_) -> Prim "$send",[pid;msg]
          | A.EApp (A.EVar n,args,sp) when not (List.mem_assoc n.txt env) ->
            (match target n.txt sp with
             | Named i as op when Hashtbl.mem plain_functions g.units.(i).u_span ->
               op,args
             | Prim ("http_serialize_request" | "handle_new" | "http_conn_is_tls" | "http_server_reload_tls"
                    | "handle_enter" | "handle_aux" | "handle_close" | "logger_module_level"
                    | "logger_set_level" | "logger_set_module_level"
                    | "vault_set" | "vault_set_ttl" | "vault_update" | "vault_reap"
                    | "vault_drop" | "vault_push_capped" | "vault_put_new" | "vault_incr"
                    | "vault_get") as op -> op,args
             | _ -> reject "expected a defined response-law function")
          | _ -> reject "expected a direct call" in
        let outer,args,extra = match subject with
          | A.EApp ((A.EApp _ as factory),args,_) ->
            let outer,params = direct factory in outer,params,Some args
          | _ -> let outer,args = direct subject in outer,args,None in
        let inputs args = List.map (function
          | A.EVar n when List.mem_assoc n.txt input_env -> List.assoc n.txt input_env
          | _ -> reject "expected independent inputs") args in
        let step (input_env,request,reply,value) =
          let inner,params = match request with
            | A.EMatch (A.EVar n,[{branch_pat;branch_guard=None;branch_body}],_) ->
              (* Unpack a caller-supplied folder without calling it. Only
                 the exact callback carried by that input may be intercepted. *)
              let bindings = Option.get (bind select branch_pat (List.assoc n.txt input_env)) in
              (match unbox branch_body with
               | A.EApp (A.EVar f,args,_) ->
                 (match List.assoc_opt f.txt bindings with
                  | Some (Input _ as callback) when original callback &&
                      not (List.exists (fun (x,_) -> List.mem_assoc x env) bindings) ->
                    callback,args
                  | _ -> reject "expected an input callback")
               | _ -> reject "expected a callback application")
            | _ -> direct request in
          (match outer,inner,value with
           | Named _,Prim "handle_enter",Lit (A.LitInt (-1))
           | Named _,Prim "handle_aux",Lit (A.LitInt 1) -> ()
           | Named _,_,_ when (match reply with A.EVar _ | A.ECon _ -> true | _ -> false) -> ()
           | _ -> reject "unsupported response premise");
          if outer = inner then reject "self-referential response law";
          let arguments = List.map (fun e -> request_argument (eval input_env e)) params in
          inner,arguments,value in
        let steps = List.map step requests in
        boundary := Some (List.map (fun (op,_,_) -> op) steps);
        pending := steps;
        let result = apply outer (inputs args) in
        let result = match extra with
          | None -> result
          | Some args -> apply result (inputs args) in
        if !pending <> [] then reject "missing boundary call";
        boundary := None;
        let wanted = eval env expected in
        if not ((original result && result = wanted) || select (equal result wanted)) then
          reject "incorrect response handling" in
      match p with
      | A.EApp (A.EVar {txt="on_result";_},[subject;request;reply;expected],_) ->
        response subject [request,reply] expected
      | A.EApp (A.EVar {txt="on_results";_},[subject;a;x;b;y;expected],_) ->
        response subject [a,x;b,y] expected
      | _ ->
      let goal env = if not (select (eval env p)) then
        reject "the equation does not hold on every path" in
      match List.filter (function _, Input (_,Some (A.TyCon ({txt="List";_},[_]))) -> true | _ -> false) env with
      | [n, (Input (_, (Some (A.TyCon (_, [ty])) as typ)) as xs)]
        when List.exists (function _, Input (_,Some (A.TyArrow (_, (A.TyCon _)))) -> true | _ -> false) env ->
        let tail = Input (n ^ ".tail",typ) in
        let at v = (n,v)::List.remove_assoc n env in
        if select (Term ("empty",[xs])) then goal (at (Con ("Nil",[])))
        else begin
          (* A direct equality on the tail can be reused under constructors.
             Case equations that inspect the list need no hypothesis. *)
          (match p with
           | A.EApp (A.EVar {txt="==";_},_,_) ->
             (match eval (at tail) p with
              | Term ("==",[a;b]) when (match a,b with
                  | Term (("fold" | "mapped" | "filtered"),_),Term (("fold" | "mapped" | "filtered"),_)
                  | Term ("size",_),Term ("size",_) -> true | _ -> false) ->
                ih := Some (a,b)
              | _ -> ())
           | _ -> ());
          goal (at (Con ("Cons",[Input (n ^ ".head",Some ty);tail])))
        end
      | _ -> goal env
    with Split c -> prove ((c,true)::path); prove ((c,false)::path)
  in
  match p with
  | A.EApp (A.EVar {txt="dispatches_attached";_},
      call::A.EVar cap::A.ELit (A.LitString method_name,_)::args,_) ->
    let params = List.map (function A.FPNamed p -> p.param_name.txt
      | _ -> reject "expected named dispatch inputs") (List.hd fd.fn_clauses).fc_params in
    prove_dispatch g params call cap.txt method_name args
  | A.EApp (A.EVar {txt="denial_propagates";_},call::checks,_) ->
    let params = List.map (function A.FPNamed p -> p.param_name.txt
      | _ -> reject "expected named policy parameters") (List.hd fd.fn_clauses).fc_params in
    prove_denial g params call checks
  | _ -> prove []

let prove fd p =
  let sp = fd.A.fn_name.A.span in
  match Hashtbl.find_opt results sp with
  | Some r -> r
  | None ->
    let r = try check fd p; Ok () with
      | Unsupported why -> Error why
      | Invalid_argument _ | Not_found | Stack_overflow -> Error "unsupported symbolic term" in
    Hashtbl.add results sp r;
    r
