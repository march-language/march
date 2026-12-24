(* A small Datalog engine.  See datalog.mli for the contract.

   Layout of this file: types, printing, the static checks (arity, safety,
   stratification), relation storage with lazy column indexes, join planning,
   semi-naive evaluation per stratum, incremental add and retract, queries and
   provenance, the demand (magic-sets) rewrite, the text parser.

   Determinism: every relation keeps its rows in insertion order, and the
   evaluation order is fixed by the program text, so a run is reproducible.
   Hash tables are used for lookup only, never iterated to produce output.

   The laws this code is meant to obey are stated twice: as lemmas about a
   model in theory.march (proved by z3), and as properties of this engine in
   forge/test/test_datalog.ml (tested). *)

type const = Sym of string | Int of int
type term = Var of string | Const of const
type atom = { pred : string; args : term list }
type cmp = Eq | Ne | Lt | Le | Gt | Ge
type expr = Term of term | Add of expr * expr | Sub of expr * expr | Mul of expr * expr

type literal =
  | Pos of atom
  | Neg of atom
  | Cmp of cmp * term * term
  | Let of string * expr

type rule = { label : string; head : atom; body : literal list }
type lattice = Min | Max
type source = { rules : rule list; lattices : (string * lattice) list }
type fact = string * const list

type error =
  | Arity_mismatch of { pred : string; expected : int; got : int }
  | Unsafe_variable of { rule : string; var : string }
  | Unstratified of { pred : string }
  | Bad_lattice of { pred : string }
  | Not_an_integer of { rule : string }
  | Diverged of { rounds : int }
  | Parse_error of { line : int; msg : string }

exception E of error

(* ── Printing ─────────────────────────────────────────────────────────── *)

let is_bare_symbol s =
  s <> "" && s <> "not" && s <> "lattice"
  && (match s.[0] with 'a' .. 'z' -> true | _ -> false)
  && String.for_all
       (function 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '_' -> true | _ -> false)
       s

let string_of_const = function
  | Int n -> string_of_int n
  | Sym s -> if is_bare_symbol s then s else Printf.sprintf "%S" s

let string_of_term = function
  | Const c -> string_of_const c
  | Var v -> if String.length v > 1 && v.[0] = '_' && v.[1] = '#' then "_" else v

let string_of_atom a =
  Printf.sprintf "%s(%s)" a.pred (String.concat ", " (List.map string_of_term a.args))

let string_of_fact (p, t) =
  Printf.sprintf "%s(%s)" p (String.concat ", " (List.map string_of_const t))

let string_of_cmp = function
  | Eq -> "=" | Ne -> "!=" | Lt -> "<" | Le -> "<=" | Gt -> ">" | Ge -> ">="

let rec string_of_expr = function
  | Term t -> string_of_term t
  | Add (a, b) -> Printf.sprintf "%s + %s" (string_of_expr a) (string_of_expr b)
  | Sub (a, b) -> Printf.sprintf "%s - %s" (string_of_expr a) (paren_sum b)
  | Mul (a, b) -> Printf.sprintf "%s * %s" (paren_sum a) (paren_any b)

and paren_sum e =
  match e with Add _ | Sub _ -> "(" ^ string_of_expr e ^ ")" | _ -> string_of_expr e

and paren_any e =
  match e with Term _ -> string_of_expr e | _ -> "(" ^ string_of_expr e ^ ")"

let string_of_literal = function
  | Pos a -> string_of_atom a
  | Neg a -> "not " ^ string_of_atom a
  | Cmp (op, l, r) ->
    Printf.sprintf "%s %s %s" (string_of_term l) (string_of_cmp op) (string_of_term r)
  | Let (v, e) -> Printf.sprintf "%s := %s" v (string_of_expr e)

let string_of_rule r =
  match r.body with
  | [] -> string_of_atom r.head ^ "."
  | body ->
    Printf.sprintf "[%s] %s :- %s." r.label (string_of_atom r.head)
      (String.concat ", " (List.map string_of_literal body))

let string_of_error = function
  | Arity_mismatch { pred; expected; got } ->
    Printf.sprintf "`%s` is used with %d argument(s) here and %d elsewhere" pred got expected
  | Unsafe_variable { rule; var } ->
    Printf.sprintf "rule `%s`: variable `%s` is not bound by a positive atom in the body" rule
      (string_of_term (Var var))
  | Unstratified { pred } ->
    Printf.sprintf
      "`%s` depends on its own negation, or on a lattice value that is still changing, so the \
       rules have no stratification"
      pred
  | Bad_lattice { pred } ->
    Printf.sprintf "`%s` cannot be a lattice relation: it needs a value column and one declaration" pred
  | Not_an_integer { rule } ->
    Printf.sprintf "rule `%s`: arithmetic on a value that is not an integer" rule
  | Diverged { rounds } ->
    Printf.sprintf "no fixpoint after %d rounds: arithmetic keeps producing new values" rounds
  | Parse_error { line; msg } -> Printf.sprintf "line %d: %s" line msg

(* ── Lattices ─────────────────────────────────────────────────────────── *)

(* A total order on constants: integers by value, symbols by text, every
   integer below every symbol. *)
let const_le a b =
  match (a, b) with
  | Int x, Int y -> x <= y
  | Sym x, Sym y -> String.compare x y <= 0
  | Int _, Sym _ -> true
  | Sym _, Int _ -> false

(* The same order as a comparison.  Every sorted result uses it (rows, facts,
   bindings), so the order does not depend on how OCaml lays out [const]. *)
let compare_const a b =
  match (a, b) with
  | Int x, Int y -> Int.compare x y
  | Sym x, Sym y -> String.compare x y
  | Int _, Sym _ -> -1
  | Sym _, Int _ -> 1

let compare_row (a : const list) b = List.compare compare_const a b

let compare_fact ((p, a) : fact) ((q, b) : fact) =
  let c = String.compare p q in
  if c <> 0 then c else compare_row a b

let compare_binding (a : (string * const) list) b =
  List.compare (fun (v, c) (w, d) -> let k = String.compare v w in if k <> 0 then k else compare_const c d) a b

let join lat a b =
  match lat with
  | Min -> if const_le a b then a else b
  | Max -> if const_le a b then b else a

(* ── Static checks ────────────────────────────────────────────────────── *)

let is_wild v = v <> "" && v.[0] = '_'
let term_vars = function Var v -> [ v ] | Const _ -> []
let atom_vars a = List.concat_map term_vars a.args

let rec expr_vars = function
  | Term t -> term_vars t
  | Add (a, b) | Sub (a, b) | Mul (a, b) -> expr_vars a @ expr_vars b

let subset xs ys = List.for_all (fun x -> List.mem x ys) xs

(* Variables bound by the positive atoms, then by every `:=` whose right-hand
   side is bound, to a fixpoint. *)
let bound_vars r =
  let start = List.concat_map (function Pos a -> atom_vars a | _ -> []) r.body in
  let rec grow bound =
    let more =
      List.filter_map
        (function
          | Let (v, e) when (not (List.mem v bound)) && subset (expr_vars e) bound -> Some v
          | _ -> None)
        r.body
    in
    if more = [] then bound else grow (more @ bound)
  in
  grow start

let check_arity arities a =
  let got = List.length a.args in
  match Hashtbl.find_opt arities a.pred with
  | None -> Hashtbl.add arities a.pred got
  | Some expected ->
    if expected <> got then raise (E (Arity_mismatch { pred = a.pred; expected; got }))

let check_safe r =
  let bound = bound_vars r in
  let need v = if not (List.mem v bound) then raise (E (Unsafe_variable { rule = r.label; var = v })) in
  List.iter
    (function
      | Pos _ -> ()
      | Neg a -> List.iter (fun v -> if not (is_wild v) then need v) (atom_vars a)
      | Cmp (_, l, r) -> List.iter need (term_vars l @ term_vars r)
      | Let (_, e) -> List.iter need (expr_vars e))
    r.body;
  List.iter need (atom_vars r.head)

(* Does [r] read the lattice atom [a] in a way that stays correct while a's
   value is still improving?  Only when the head is a lattice relation of the
   same kind and the value flows to the head's value column through `+`, `-`
   a fixed amount, or `*` by a non-negative literal: those keep the order.  A
   comparison, a join on the value, or the value as a key would turn an
   intermediate value into a conclusion that is never taken back. *)
let monotone_use lattices r a =
  match (List.assoc_opt a.pred lattices, List.assoc_opt r.head.pred lattices) with
  | Some k, Some k' when k = k' -> (
    match (List.rev a.args, List.rev r.head.args) with
    | Var v :: akeys, _ :: hkeys ->
      let rec taint ts =
        let more =
          List.filter_map
            (function
              | Let (t, e) when (not (List.mem t ts)) && List.exists (fun x -> List.mem x ts) (expr_vars e) ->
                Some t
              | _ -> None)
            r.body
        in
        if more = [] then ts else taint (more @ ts)
      in
      let tainted = taint [ v ] in
      let hit vars = List.exists (fun x -> List.mem x tainted) vars in
      let positives = List.concat_map (function Pos b when b != a -> atom_vars b | _ -> []) r.body in
      let rec mono = function
        | Term _ -> true
        | Add (x, y) -> mono x && mono y
        | Sub (x, y) -> mono x && not (hit (expr_vars y))
        | Mul (Term (Const (Int n)), e) when n >= 0 -> mono e
        | Mul (e, Term (Const (Int n))) when n >= 0 -> mono e
        | Mul (x, y) -> not (hit (expr_vars x) || hit (expr_vars y))
      in
      (not (hit (List.concat_map term_vars akeys)))
      && (not (hit (List.concat_map term_vars hkeys)))
      && (not (hit positives))
      && List.for_all
           (function
             | Pos _ -> true
             | Neg b -> not (hit (atom_vars b))
             | Cmp (_, l, r) -> not (hit (term_vars l @ term_vars r))
             | Let (t, e) ->
               (not (hit (expr_vars e))) || (mono e && not (List.mem t positives) && t <> v))
           r.body
    | _ -> false)
  | _ -> false

(* Stratum numbers by relaxation: a head sits at least as high as each
   positive dependency and strictly above each negative one.  A lattice atom
   read in a way that is not monotone counts as negative.  A number above the
   predicate count means a cycle through a strict edge. *)
let stratify lattices arities rules =
  let s = Hashtbl.create 16 in
  let get p = Option.value ~default:0 (Hashtbl.find_opt s p) in
  let limit = Hashtbl.length arities in
  let changed = ref true in
  while !changed do
    changed := false;
    List.iter
      (fun r ->
        let h = r.head.pred in
        let raise_to n =
          if n > get h then begin
            if n > limit then raise (E (Unstratified { pred = h }));
            Hashtbl.replace s h n;
            changed := true
          end
        in
        List.iter
          (function
            | Pos a ->
              let strict = List.mem_assoc a.pred lattices && not (monotone_use lattices r a) in
              raise_to (get a.pred + if strict then 1 else 0)
            | Neg a -> raise_to (get a.pred + 1)
            | Cmp _ | Let _ -> ())
          r.body)
      rules
  done;
  let levels = List.sort_uniq compare (List.map (fun r -> get r.head.pred) rules) in
  List.map (fun l -> List.filter (fun r -> get r.head.pred = l) rules) levels

let ground_args a = List.map (function Const c -> c | Var _ -> assert false) a.args

(* ── Relations ────────────────────────────────────────────────────────── *)

module Row = Hashtbl.Make (struct
  type t = const array
  let equal (a : t) b = a = b
  let hash (r : t) = Hashtbl.hash_param 64 64 r
end)

module Key = Hashtbl.Make (struct
  type t = const list
  let equal (a : t) b = a = b
  let hash (k : t) = Hashtbl.hash_param 64 64 k
end)

(* [rows] and the indexes may hold rows that are no longer members (a
   retracted fact, a lattice value that was improved).  A scan skips them, and
   [rel_remove] compacts when they outnumber the live rows. *)
type rel = {
  lat : lattice option;
  members : unit Row.t;
  mutable rows : const array Dynarray.t;  (* insertion order *)
  indexes : (int list, const array Dynarray.t Key.t) Hashtbl.t;  (* by bound columns *)
  current : const array Key.t;  (* lattice only: key columns -> the member row *)
  mutable dead : int;
}

let rel_create lat =
  { lat;
    members = Row.create 64;
    rows = Dynarray.create ();
    indexes = Hashtbl.create 4;
    current = Key.create 16;
    dead = 0 }

let key_of cols row = List.map (fun i -> row.(i)) cols
let lattice_key row = Array.to_list (Array.sub row 0 (Array.length row - 1))

let index_add tbl cols row =
  let k = key_of cols row in
  match Key.find_opt tbl k with
  | Some bucket -> Dynarray.add_last bucket row
  | None ->
    let bucket = Dynarray.create () in
    Dynarray.add_last bucket row;
    Key.add tbl k bucket

let rel_size r = Row.length r.members

let rel_remove r row =
  if Row.mem r.members row then begin
    Row.remove r.members row;
    if r.lat <> None then Key.remove r.current (lattice_key row);
    r.dead <- r.dead + 1;
    if r.dead > 16 && r.dead > 2 * rel_size r then begin
      let live = Dynarray.create () in
      let seen = Row.create 64 in
      Dynarray.iter
        (fun row ->
          if Row.mem r.members row && not (Row.mem seen row) then begin
            Row.add seen row ();
            Dynarray.add_last live row
          end)
        r.rows;
      r.rows <- live;
      Hashtbl.reset r.indexes;
      r.dead <- 0
    end
  end

let rel_insert r row =
  Row.add r.members row ();
  Dynarray.add_last r.rows row;
  Hashtbl.iter (fun cols tbl -> index_add tbl cols row) r.indexes

(* Add a row; true when the relation changed.  A lattice relation keeps one
   row per key: the join of every value offered for it. *)
let rel_add r row =
  match r.lat with
  | None -> if Row.mem r.members row then false else (rel_insert r row; true)
  | Some lat -> (
    let n = Array.length row in
    let k = lattice_key row in
    match Key.find_opt r.current k with
    | None ->
      rel_insert r row;
      Key.replace r.current k row;
      true
    | Some old ->
      let v = join lat old.(n - 1) row.(n - 1) in
      if v = old.(n - 1) then false
      else begin
        rel_remove r old;
        rel_insert r row;
        Key.replace r.current k row;
        true
      end)

(* Member rows whose columns [cols] equal [key].  The index for a column set
   is built on first use and kept up to date by [rel_add]. *)
let rel_scan r cols key f =
  let f row = if Row.mem r.members row then f row in
  if cols = [] then Dynarray.iter f r.rows
  else begin
    let tbl =
      match Hashtbl.find_opt r.indexes cols with
      | Some t -> t
      | None ->
        let t = Key.create 64 in
        Dynarray.iter (index_add t cols) r.rows;
        Hashtbl.add r.indexes cols t;
        t
    in
    match Key.find_opt tbl key with Some b -> Dynarray.iter f b | None -> ()
  end

type rels = (string, rel) Hashtbl.t

(* A scratch set of relations (a delta): plain sets, created on demand. *)
let scratch (rels : rels) pred =
  match Hashtbl.find_opt rels pred with
  | Some r -> r
  | None ->
    let r = rel_create None in
    Hashtbl.add rels pred r;
    r

let is_empty (rels : rels) = Hashtbl.fold (fun _ r acc -> acc && rel_size r = 0) rels true
let has (rels : rels) p = match Hashtbl.find_opt rels p with Some r -> rel_size r > 0 | None -> false

(* ── Join plans ───────────────────────────────────────────────────────── *)

type src = Full | Delta

type step =
  | Scan of src * atom * int list * term list  (* bound columns and their terms *)
  | Absent of atom * int list * term list
  | Test of cmp * term * term
  | Assign of string * expr

(* Columns of [a] whose value is known once [bound] variables are set. *)
let bound_cols bound a =
  let cols, terms, _ =
    List.fold_left
      (fun (cols, terms, i) t ->
        match t with
        | Const _ -> (i :: cols, t :: terms, i + 1)
        | Var v when List.mem v bound -> (i :: cols, t :: terms, i + 1)
        | Var _ -> (cols, terms, i + 1))
      ([], [], 0) a.args
  in
  (List.rev cols, List.rev terms)

(* Order the body for one evaluation.  [delta] names the positive atom (by
   its index among the positive atoms) that reads the delta relation; it goes
   first because the delta is small.  The rest are picked greedily by number
   of bound columns, ties to the written order.  A negation, a comparison or
   a `:=` runs as soon as its variables are bound.  [bound] are variables
   already set by the caller. *)
let plan ?delta ?(bound = []) r =
  let positives =
    List.filter_map (function Pos a -> Some a | _ -> None) r.body |> List.mapi (fun i a -> (i, a))
  in
  let filters = List.filter (function Pos _ -> false | _ -> true) r.body in
  let ready bound = function
    | Neg a -> List.for_all (fun v -> is_wild v || List.mem v bound) (atom_vars a)
    | Cmp (_, l, r) -> subset (term_vars l @ term_vars r) bound
    | Let (_, e) -> subset (expr_vars e) bound
    | Pos _ -> false
  in
  let rec flush bound filters acc =
    match List.find_opt (ready bound) filters with
    | None -> (bound, filters, acc)
    | Some f ->
      let filters = List.filter (fun g -> g != f) filters in
      (match f with
       | Neg a ->
         let cols, terms = bound_cols bound a in
         flush bound filters (Absent (a, cols, terms) :: acc)
       | Cmp (op, l, r) -> flush bound filters (Test (op, l, r) :: acc)
       | Let (v, e) -> flush (v :: bound) filters (Assign (v, e) :: acc)
       | Pos _ -> assert false)
  in
  let rec go bound todo filters acc =
    let bound, filters, acc = flush bound filters acc in
    match todo with
    | [] ->
      assert (filters = []);
      List.rev acc
    | _ ->
      let score (_, a) = List.length (fst (bound_cols bound a)) in
      let i, a =
        match delta with
        | Some d when List.mem_assoc d todo -> (d, List.assoc d todo)
        | _ ->
          List.fold_left (fun best x -> if score x > score best then x else best) (List.hd todo) (List.tl todo)
      in
      let cols, terms = bound_cols bound a in
      let src = if delta = Some i then Delta else Full in
      go (atom_vars a @ bound) (List.remove_assoc i todo) filters (Scan (src, a, cols, terms) :: acc)
  in
  go bound positives filters []

(* ── Programs ─────────────────────────────────────────────────────────── *)

type compiled = {
  cr : rule;
  full : step list;
  variants : (string * step list) list;  (* one per positive atom: its relation, the plan *)
  from_head : step list;  (* the body with the head's variables already bound *)
}

type program = {
  strata : compiled list list;  (* rules with a body, lowest stratum first *)
  arities : (string, int) Hashtbl.t;
  lats : (string * lattice) list;
  own_facts : fact list;
  monotone : bool;  (* no negation and no lattice: add and retract run incrementally *)
}

let compile_rule r =
  let positives = List.filter_map (function Pos a -> Some a.pred | _ -> None) r.body in
  { cr = r;
    full = plan r;
    variants = List.mapi (fun i p -> (p, plan ~delta:i r)) positives;
    from_head = plan ~bound:(atom_vars r.head) r }

let compile src =
  try
    let arities = Hashtbl.create 16 in
    List.iter
      (fun r ->
        check_arity arities r.head;
        List.iter (function Pos a | Neg a -> check_arity arities a | Cmp _ | Let _ -> ()) r.body;
        check_safe r)
      src.rules;
    List.iter
      (fun (p, _) ->
        let once = List.length (List.filter (fun (q, _) -> q = p) src.lattices) = 1 in
        if (not once) || Hashtbl.find_opt arities p = Some 0 then raise (E (Bad_lattice { pred = p })))
      src.lattices;
    let facts, rules = List.partition (fun r -> r.body = []) src.rules in
    let strata = stratify src.lattices arities rules in
    Ok
      { strata = List.map (List.map compile_rule) strata;
        arities;
        lats = src.lattices;
        own_facts = List.map (fun r -> (r.head.pred, ground_args r.head)) facts;
        monotone =
          src.lattices = []
          && List.for_all (fun r -> List.for_all (function Neg _ -> false | _ -> true) r.body) rules }
  with E e -> Error e

(* ── Evaluation ───────────────────────────────────────────────────────── *)

type provenance = Off | First | All
type derivation = { rule : string; premises : fact list; absent : atom list }

module Fact = Hashtbl.Make (struct
  type t = fact
  let equal (a : t) b = a = b
  let hash (f : t) = Hashtbl.hash_param 64 64 f
end)

type state = {
  rels : rels;
  base : unit Fact.t;
  base_order : fact Dynarray.t;  (* every fact ever given, in order; filter by [base] *)
  derivs : derivation list ref Fact.t;  (* newest first *)
}

type db = { prog : program; prov : provenance; max_rounds : int; mutable st : state }
type change = { added : fact list; removed : fact list }

let rel_of db pred =
  match Hashtbl.find_opt db.st.rels pred with
  | Some r -> r
  | None ->
    let r = rel_create (List.assoc_opt pred db.prog.lats) in
    Hashtbl.add db.st.rels pred r;
    r

let value env = function Const c -> c | Var v -> List.assoc v env

let match_row env args row =
  let rec go env i = function
    | [] -> Some env
    | Const c :: tl -> if row.(i) = c then go env (i + 1) tl else None
    | Var v :: tl -> (
      match List.assoc_opt v env with
      | Some c -> if row.(i) = c then go env (i + 1) tl else None
      | None -> go ((v, row.(i)) :: env) (i + 1) tl)
  in
  if Array.length row <> List.length args then None else go env 0 args

let test op l r =
  match (op, l, r) with
  | Eq, _, _ -> l = r
  | Ne, _, _ -> l <> r
  | _, Int a, Int b -> (
    match op with Lt -> a < b | Le -> a <= b | Gt -> a > b | Ge -> a >= b | Eq | Ne -> false)
  | _, Sym a, Sym b -> (
    let c = String.compare a b in
    match op with Lt -> c < 0 | Le -> c <= 0 | Gt -> c > 0 | Ge -> c >= 0 | Eq | Ne -> false)
  | _ -> false  (* an ordering between a symbol and an integer never holds *)

let rec eval_expr label env = function
  | Term t -> value env t
  | Add (a, b) -> arith label env ( + ) a b
  | Sub (a, b) -> arith label env ( - ) a b
  | Mul (a, b) -> arith label env ( * ) a b

and arith label env op a b =
  match (eval_expr label env a, eval_expr label env b) with
  | Int x, Int y -> Int (op x y)
  | _ -> raise (E (Not_an_integer { rule = label }))

(* Run one plan; call [k] with each satisfying environment. *)
let rec exec db delta label steps env k =
  match steps with
  | [] -> k env
  | Test (op, l, r) :: tl -> if test op (value env l) (value env r) then exec db delta label tl env k
  | Assign (v, e) :: tl -> (
    let c = eval_expr label env e in
    match List.assoc_opt v env with
    | Some c' -> if c = c' then exec db delta label tl env k
    | None -> exec db delta label tl ((v, c) :: env) k)
  | Absent (a, cols, terms) :: tl ->
    let found = ref false in
    rel_scan (rel_of db a.pred) cols (List.map (value env) terms) (fun row ->
        if (not !found) && match_row env a.args row <> None then found := true);
    if not !found then exec db delta label tl env k
  | Scan (src, a, cols, terms) :: tl ->
    let r = match src with Full -> rel_of db a.pred | Delta -> scratch delta a.pred in
    rel_scan r cols (List.map (value env) terms) (fun row ->
        match match_row env a.args row with
        | Some env -> exec db delta label tl env k
        | None -> ())

let instantiate env a =
  { a with
    args =
      List.map
        (function
          | Var v as t -> (match List.assoc_opt v env with Some c -> Const c | None -> t)
          | t -> t)
        a.args }

let derivation_of r env =
  { rule = r.label;
    premises =
      List.filter_map (function Pos a -> Some (a.pred, List.map (value env) a.args) | _ -> None) r.body;
    absent = List.filter_map (function Neg a -> Some (instantiate env a) | _ -> None) r.body }

(* What one plan derives, in order.  The result is a list, not a callback, so
   that no relation grows while it is being scanned. *)
let derive ?(env = []) db ~delta ~prov r steps =
  let out = ref [] in
  exec db delta r.label steps env (fun env ->
      let row = Array.of_list (List.map (value env) r.head.args) in
      out := (row, if prov = Off then None else Some (derivation_of r env)) :: !out);
  List.rev !out

let record db f d ~fresh =
  match (db.prov, d) with
  | Off, _ | _, None -> ()
  | First, Some d -> if fresh then Fact.replace db.st.derivs f (ref [ d ])
  | All, Some d -> (
    match Fact.find_opt db.st.derivs f with
    | Some l -> if not (List.mem d !l) then l := d :: !l
    | None -> Fact.add db.st.derivs f (ref [ d ]))

(* Add what a plan derived to the database, and the new rows to [next]. *)
let commit db ~next pred results =
  List.iter
    (fun (row, d) ->
      let fresh = rel_add (rel_of db pred) row in
      if fresh then ignore (rel_add (scratch next pred) row);
      record db (pred, Array.to_list row) d ~fresh)
    results

let fire db ~delta ~next c steps =
  commit db ~next c.cr.head.pred (derive db ~delta ~prov:db.prov c.cr steps)

let tick db rounds =
  incr rounds;
  if !rounds > db.max_rounds then raise (E (Diverged { rounds = db.max_rounds }))

(* Semi-naive evaluation of one stratum.  One full pass seeds the delta.
   After that a rule is re-run once per positive atom that reads a relation
   defined in this stratum, with that atom restricted to the last round's new
   rows.  Every rule instance has a newest premise, so it is found in the
   round after that premise appears. *)
let eval_stratum db rules =
  let heads = List.map (fun c -> c.cr.head.pred) rules in
  let rounds = ref 0 in
  let delta = ref (Hashtbl.create 8) in
  List.iter (fun c -> fire db ~delta:!delta ~next:!delta c c.full) rules;
  while not (is_empty !delta) do
    tick db rounds;
    let next = Hashtbl.create 8 in
    List.iter
      (fun c ->
        List.iter (fun (p, steps) -> if List.mem p heads then fire db ~delta:!delta ~next c steps) c.variants)
      rules;
    delta := next
  done

(* Continue the fixpoint after [seed] rows were added to the database.  Any
   positive atom may now read new rows, so every variant is a candidate.  All
   rows added on the way are collected in [seed].  Only for programs without
   negation or lattices, where adding facts never takes a conclusion back. *)
let resume db (seed : rels) =
  let rounds = ref 0 in
  List.iter
    (fun rules ->
      let delta = ref seed in
      let go = ref true in
      while !go do
        tick db rounds;
        let next = Hashtbl.create 8 in
        List.iter
          (fun c ->
            List.iter (fun (p, steps) -> if has !delta p then fire db ~delta:!delta ~next c steps) c.variants)
          rules;
        Hashtbl.iter (fun p r -> Dynarray.iter (fun row -> ignore (rel_add (scratch seed p) row)) r.rows) next;
        delta := next;
        go := not (is_empty next)
      done)
    db.prog.strata

let check_fact prog (p, t) =
  let got = List.length t in
  match Hashtbl.find_opt prog.arities p with
  | Some expected when expected <> got -> raise (E (Arity_mismatch { pred = p; expected; got }))
  | _ -> ()

let fresh_state () =
  { rels = Hashtbl.create 16;
    base = Fact.create 64;
    base_order = Dynarray.create ();
    derivs = Fact.create 64 }

let give db ((p, t) as f) =
  if not (Fact.mem db.st.base f) then begin
    Fact.replace db.st.base f ();
    Dynarray.add_last db.st.base_order f
  end;
  rel_add (rel_of db p) (Array.of_list t)

(* Evaluate from nothing over the current base facts. *)
let rebuild db =
  let old = db.st in
  db.st <- fresh_state ();
  Dynarray.iter (fun f -> if Fact.mem old.base f then ignore (give db f)) old.base_order;
  List.iter (eval_stratum db) db.prog.strata

let run ?(provenance = First) ?(max_rounds = 1_000_000) prog facts =
  try
    let db = { prog; prov = provenance; max_rounds; st = fresh_state () } in
    List.iter (check_fact prog) facts;
    List.iter (fun f -> ignore (give db f)) (prog.own_facts @ facts);
    List.iter (eval_stratum db) prog.strata;
    Ok db
  with E e -> Error e

(* ── Queries ──────────────────────────────────────────────────────────── *)

let rel_rows r =
  let out = ref [] in
  rel_scan r [] [] (fun row -> out := Array.to_list row :: !out);
  List.sort_uniq compare_row !out

let facts db pred =
  match Hashtbl.find_opt db.st.rels pred with None -> [] | Some r -> rel_rows r

let mem db (p, t) =
  match Hashtbl.find_opt db.st.rels p with
  | None -> false
  | Some r -> Row.mem r.members (Array.of_list t)

let query db a =
  match Hashtbl.find_opt db.st.rels a.pred with
  | None -> []
  | Some r ->
    let cols, terms = bound_cols [] a in
    let out = ref [] in
    rel_scan r cols (List.map (value []) terms) (fun row ->
        match match_row [] a.args row with
        | Some env -> out := List.sort compare (List.filter (fun (v, _) -> not (is_wild v)) env) :: !out
        | None -> ());
    List.sort_uniq compare_binding !out

let all_facts st =
  Hashtbl.fold (fun p r acc -> List.map (fun t -> (p, t)) (rel_rows r) @ acc) st.rels []
  |> List.sort compare_fact

(* ── Incremental add and retract ──────────────────────────────────────── *)

let sorted_rows (rels : rels) =
  Hashtbl.fold (fun p r acc -> List.map (fun t -> (p, t)) (rel_rows r) @ acc) rels []
  |> List.sort compare_fact

(* The slow path: evaluate again from nothing and report the difference. *)
let rebuild_and_diff db =
  let before = all_facts db.st in
  let old = db.st in
  (try rebuild db
   with e ->
     db.st <- old;
     raise e);
  let after = all_facts db.st in
  let minus xs ys =
    let t = Fact.create 64 in
    List.iter (fun f -> Fact.replace t f ()) ys;
    List.filter (fun f -> not (Fact.mem t f)) xs
  in
  { added = minus after before; removed = minus before after }

let add db fs =
  try
    List.iter (check_fact db.prog) fs;
    if not db.prog.monotone then begin
      List.iter
        (fun f ->
          if not (Fact.mem db.st.base f) then begin
            Fact.replace db.st.base f ();
            Dynarray.add_last db.st.base_order f
          end)
        fs;
      Ok (rebuild_and_diff db)
    end
    else begin
      let seed = Hashtbl.create 8 in
      List.iter (fun ((p, t) as f) -> if give db f then ignore (rel_add (scratch seed p) (Array.of_list t))) fs;
      resume db seed;
      Ok { added = sorted_rows seed; removed = [] }
    end
  with E e -> Error e

(* Delete and re-derive.  First mark every fact that has some derivation
   through a retracted fact (too many: a marked fact may have another
   derivation).  Remove the marked facts.  Then put back each one that is
   still given, or that some rule derives from what is left, and continue the
   fixpoint from those. *)
let retract db fs =
  try
    let fs = List.filter (fun f -> Fact.mem db.st.base f) fs in
    List.iter (fun f -> Fact.remove db.st.base f) fs;
    if not db.prog.monotone then Ok (rebuild_and_diff db)
    else begin
      let rules = List.concat db.prog.strata in
      let marked = Fact.create 64 in
      let order = ref [] in
      let mark ((p, t) as f) into =
        if mem db f && not (Fact.mem marked f) then begin
          Fact.add marked f ();
          order := f :: !order;
          ignore (rel_add (scratch into p) (Array.of_list t))
        end
      in
      let delta = ref (Hashtbl.create 8) in
      List.iter (fun f -> mark f !delta) fs;
      while not (is_empty !delta) do
        let next = Hashtbl.create 8 in
        List.iter
          (fun c ->
            List.iter
              (fun (p, steps) ->
                if has !delta p then
                  List.iter
                    (fun (row, _) -> mark (c.cr.head.pred, Array.to_list row) next)
                    (derive db ~delta:!delta ~prov:Off c.cr steps))
              c.variants)
          rules;
        delta := next
      done;
      let marked_in_order = List.rev !order in
      List.iter
        (fun ((p, t) as f) ->
          rel_remove (rel_of db p) (Array.of_list t);
          Fact.remove db.st.derivs f)
        marked_in_order;
      let seed = Hashtbl.create 8 in
      let none = Hashtbl.create 1 in
      List.iter
        (fun ((p, t) as f) ->
          let row = Array.of_list t in
          let proofs =
            List.concat_map
              (fun c ->
                if c.cr.head.pred <> p then []
                else
                  match match_row [] c.cr.head.args row with
                  | None -> []
                  | Some env -> derive ~env db ~delta:none ~prov:db.prov c.cr c.from_head)
              rules
          in
          if Fact.mem db.st.base f || proofs <> [] then begin
            ignore (rel_add (rel_of db p) row);
            ignore (rel_add (scratch seed p) row);
            List.iteri (fun i (_, d) -> record db f d ~fresh:(i = 0)) proofs
          end)
        marked_in_order;
      resume db seed;
      Ok { added = []; removed = List.sort compare_fact (List.filter (fun f -> not (mem db f)) marked_in_order) }
    end
  with E e -> Error e

(* ── Provenance ───────────────────────────────────────────────────────── *)

let derivations db f =
  match Fact.find_opt db.st.derivs f with Some l -> List.rev !l | None -> []

type proof = { fact : fact; why : why }
and why = Given | By of { rule : string; premises : proof list; absent : atom list }

(* A fact's first derivation only uses facts that were added before it, so
   following first derivations always ends at base facts.  A premise may be a
   lattice value that was improved later; it still has its own derivation. *)
let explain db f =
  let rec go f =
    if Fact.mem db.st.base f then Some { fact = f; why = Given }
    else
      match derivations db f with
      | [] -> None
      | d :: _ ->
        Some { fact = f; why = By { rule = d.rule; premises = List.filter_map go d.premises; absent = d.absent } }
  in
  if mem db f then go f else None

let string_of_proof p =
  let b = Buffer.create 256 in
  let rec go indent p =
    Buffer.add_string b indent;
    Buffer.add_string b (string_of_fact p.fact);
    match p.why with
    | Given -> Buffer.add_string b "\n"
    | By { rule; premises; absent } ->
      Buffer.add_string b (Printf.sprintf "  [%s]\n" rule);
      List.iter (go (indent ^ "  ")) premises;
      List.iter (fun a -> Buffer.add_string b (Printf.sprintf "%s  not %s\n" indent (string_of_atom a))) absent
  in
  go "" p;
  Buffer.contents b

(* ── Demand: derive only what one query needs ─────────────────────────── *)

(* The magic-sets rewrite.  For a query with some arguments bound, each
   relation it reaches gets a copy per binding pattern ("bf": first argument
   bound, second free), named [p@bf], and a demand relation [m@p@bf] that
   holds the bound arguments anyone asked for.  Each copied rule first checks
   the demand relation, and each call in a body adds to the callee's demand.
   Bindings pass left to right through the positive atoms as written.

   A relation that is negated somewhere, or is a lattice, or feeds one of
   those, is left alone and evaluated in full: demand for a negated relation
   would have to be complete before the negation is read, which the rewrite
   cannot promise. *)
let adorned p a = p ^ "@" ^ a
let demand_name p a = "m@" ^ p ^ "@" ^ a
let is_demand_pred p = String.length p > 2 && String.sub p 0 2 = "m@"

let base_pred p =
  let p = if is_demand_pred p then String.sub p 2 (String.length p - 2) else p in
  match String.index_opt p '@' with Some i -> String.sub p 0 i | None -> p

let demand src q =
  let facts, rules = List.partition (fun r -> r.body = []) src.rules in
  let is_idb p = List.exists (fun r -> r.head.pred = p) rules in
  let deps p =
    List.concat_map
      (fun r ->
        if r.head.pred <> p then []
        else List.filter_map (function Pos a | Neg a -> Some a.pred | _ -> None) r.body)
      rules
  in
  let rec close seen = function
    | [] -> seen
    | p :: tl -> if List.mem p seen then close seen tl else close (p :: seen) (deps p @ tl)
  in
  let in_full =
    close []
      (List.map fst src.lattices
      @ List.concat_map (fun r -> List.filter_map (function Neg a -> Some a.pred | _ -> None) r.body) rules)
  in
  let rewritable p = is_idb p && not (List.mem p in_full) in
  if not (rewritable q.pred) then (src, q)
  else begin
    let pattern bound a =
      String.concat ""
        (List.map (function Const _ -> "b" | Var v -> if List.mem v bound then "b" else "f") a.args)
    in
    let bound_args adn a = List.filteri (fun i _ -> adn.[i] = 'b') a.args in
    let out = ref [] in
    let emit r = out := r :: !out in
    let done_ = Hashtbl.create 16 in
    let rec visit p adn =
      if not (Hashtbl.mem done_ (p, adn)) then begin
        Hashtbl.add done_ (p, adn) ();
        let n = String.length adn in
        let xs = List.init n (fun i -> Var (Printf.sprintf "A%d" i)) in
        let all = { pred = p; args = xs } in
        (* Facts given under the plain name are read through the demand. *)
        emit
          { label = "given";
            head = { all with pred = adorned p adn };
            body = [ Pos { pred = demand_name p adn; args = bound_args adn all }; Pos all ] };
        List.iter
          (fun r ->
            if r.head.pred = p then begin
              let asked = { pred = demand_name p adn; args = bound_args adn r.head } in
              let body, _, _ =
                List.fold_left
                  (fun (body, before, bound) lit ->
                    match lit with
                    | Pos b when rewritable b.pred ->
                      let adn' = pattern bound b in
                      emit
                        { label = "demand";
                          head = { pred = demand_name b.pred adn'; args = bound_args adn' b };
                          body = List.rev_map (fun a -> Pos a) before };
                      visit b.pred adn';
                      let b' = { b with pred = adorned b.pred adn' } in
                      (Pos b' :: body, b' :: before, atom_vars b @ bound)
                    | Pos b -> (lit :: body, b :: before, atom_vars b @ bound)
                    | _ -> (lit :: body, before, bound))
                  ([ Pos asked ], [ asked ], atom_vars asked)
                  r.body
              in
              emit { r with head = { r.head with pred = adorned p adn }; body = List.rev body }
            end)
          rules
      end
    in
    let adn = pattern [] q in
    visit q.pred adn;
    let seed = { label = "fact"; head = { pred = demand_name q.pred adn; args = bound_args adn q }; body = [] } in
    let kept = List.filter (fun r -> List.mem r.head.pred in_full) rules in
    ({ src with rules = (seed :: facts) @ kept @ List.rev !out }, { q with pred = adorned q.pred adn })
  end

(* ── Text syntax ──────────────────────────────────────────────────────── *)

type token =
  | T_ident of string
  | T_var of string
  | T_str of string
  | T_int of int
  | T_op of cmp
  | T_lparen | T_rparen | T_lbrack | T_rbrack | T_comma | T_dot | T_if
  | T_assign | T_plus | T_minus | T_star | T_eof

let tokenize src =
  let n = String.length src in
  let line = ref 1 in
  let fail msg = raise (E (Parse_error { line = !line; msg })) in
  let toks = ref [] in
  let push t = toks := (t, !line) :: !toks in
  let is_word = function 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '_' -> true | _ -> false in
  let is_digit = function '0' .. '9' -> true | _ -> false in
  let span i p =
    let j = ref i in
    while !j < n && p src.[!j] do incr j done;
    !j
  in
  (* After a term, `-` is subtraction; anywhere else `-3` is a literal. *)
  let after_term () =
    match !toks with
    | ((T_ident _ | T_var _ | T_str _ | T_int _ | T_rparen), _) :: _ -> true
    | _ -> false
  in
  let rec go i =
    if i >= n then push T_eof
    else
      match src.[i] with
      | '\n' -> incr line; go (i + 1)
      | ' ' | '\t' | '\r' -> go (i + 1)
      | '%' -> go (span i (fun c -> c <> '\n'))
      | '(' -> push T_lparen; go (i + 1)
      | ')' -> push T_rparen; go (i + 1)
      | '[' -> push T_lbrack; go (i + 1)
      | ']' -> push T_rbrack; go (i + 1)
      | ',' -> push T_comma; go (i + 1)
      | '.' -> push T_dot; go (i + 1)
      | '+' -> push T_plus; go (i + 1)
      | '*' -> push T_star; go (i + 1)
      | ':' when i + 1 < n && src.[i + 1] = '-' -> push T_if; go (i + 2)
      | ':' when i + 1 < n && src.[i + 1] = '=' -> push T_assign; go (i + 2)
      | '!' when i + 1 < n && src.[i + 1] = '=' -> push (T_op Ne); go (i + 2)
      | '<' when i + 1 < n && src.[i + 1] = '=' -> push (T_op Le); go (i + 2)
      | '>' when i + 1 < n && src.[i + 1] = '=' -> push (T_op Ge); go (i + 2)
      | '<' -> push (T_op Lt); go (i + 1)
      | '>' -> push (T_op Gt); go (i + 1)
      | '=' -> push (T_op Eq); go (i + 1)
      | '"' ->
        let b = Buffer.create 16 in
        let rec str j =
          if j >= n then fail "unterminated string"
          else
            match src.[j] with
            | '"' -> j + 1
            | '\\' when j + 1 < n -> Buffer.add_char b src.[j + 1]; str (j + 2)
            | '\n' -> fail "unterminated string"
            | c -> Buffer.add_char b c; str (j + 1)
        in
        let j = str (i + 1) in
        push (T_str (Buffer.contents b));
        go j
      | '-' when i + 1 < n && is_digit src.[i + 1] && not (after_term ()) ->
        let j = span (i + 1) is_digit in
        push (T_int (int_of_string (String.sub src i (j - i))));
        go j
      | '-' -> push T_minus; go (i + 1)
      | '0' .. '9' ->
        let j = span i is_digit in
        push (T_int (int_of_string (String.sub src i (j - i))));
        go j
      | 'a' .. 'z' ->
        let j = span i is_word in
        push (T_ident (String.sub src i (j - i)));
        go j
      | 'A' .. 'Z' | '_' ->
        let j = span i is_word in
        push (T_var (String.sub src i (j - i)));
        go j
      | c -> fail (Printf.sprintf "unexpected character `%c`" c)
  in
  go 0;
  List.rev !toks

let parse text =
  try
    let toks = ref (tokenize text) in
    let wild = ref 0 in
    let counts = Hashtbl.create 16 in
    let lattices = ref [] in
    let peek () = fst (List.hd !toks) in
    let peek2 () = match !toks with _ :: (t, _) :: _ -> t | _ -> T_eof in
    let line () = snd (List.hd !toks) in
    let fail msg = raise (E (Parse_error { line = line (); msg })) in
    let advance () = match !toks with _ :: (_ :: _ as tl) -> toks := tl | _ -> () in
    let expect t what = if peek () = t then advance () else fail ("expected " ^ what) in
    let term () =
      let t =
        match peek () with
        | T_var "_" -> incr wild; Var (Printf.sprintf "_#%d" !wild)
        | T_var v -> Var v
        | T_ident s | T_str s -> Const (Sym s)
        | T_int n -> Const (Int n)
        | _ -> fail "expected a term"
      in
      advance ();
      t
    in
    let rec sum () =
      let rec more l =
        match peek () with
        | T_plus -> advance (); more (Add (l, product ()))
        | T_minus -> advance (); more (Sub (l, product ()))
        | _ -> l
      in
      more (product ())
    and product () =
      let rec more l = if peek () = T_star then (advance (); more (Mul (l, operand ()))) else l in
      more (operand ())
    and operand () =
      if peek () = T_lparen then begin
        advance ();
        let e = sum () in
        expect T_rparen "`)`";
        e
      end
      else Term (term ())
    in
    let atom () =
      let pred = match peek () with T_ident p -> advance (); p | _ -> fail "expected a relation name" in
      expect T_lparen "`(`";
      let rec args acc =
        if peek () = T_rparen then List.rev acc
        else
          let acc = term () :: acc in
          if peek () = T_comma then (advance (); args acc) else List.rev acc
      in
      let args = args [] in
      expect T_rparen "`)`";
      { pred; args }
    in
    let literal () =
      match (peek (), peek2 ()) with
      | T_ident "not", T_ident _ -> advance (); Neg (atom ())
      | T_ident _, T_lparen -> Pos (atom ())
      | T_var v, T_assign when v <> "_" -> advance (); advance (); Let (v, sum ())
      | _ -> (
        let l = term () in
        match peek () with
        | T_op op -> advance (); Cmp (op, l, term ())
        | _ -> fail "expected a comparison operator")
    in
    let rule () =
      let label =
        if peek () = T_lbrack then begin
          advance ();
          let l = match peek () with T_ident s | T_var s | T_str s -> s | _ -> fail "expected a rule label" in
          advance ();
          expect T_rbrack "`]`";
          Some l
        end
        else None
      in
      let head = atom () in
      let body =
        if peek () = T_if then begin
          advance ();
          let rec lits acc =
            let acc = literal () :: acc in
            if peek () = T_comma then (advance (); lits acc) else List.rev acc
          in
          lits []
        end
        else []
      in
      expect T_dot "`.`";
      let label =
        match (label, body) with
        | Some l, _ -> l
        | None, [] -> "fact"
        | None, _ ->
          let k = 1 + Option.value ~default:0 (Hashtbl.find_opt counts head.pred) in
          Hashtbl.replace counts head.pred k;
          Printf.sprintf "%s#%d" head.pred k
      in
      { label; head; body }
    in
    let rec items acc =
      match (peek (), peek2 ()) with
      | T_eof, _ -> List.rev acc
      | T_ident "lattice", T_ident p ->
        advance ();
        advance ();
        let l =
          match peek () with
          | T_ident "min" -> Min
          | T_ident "max" -> Max
          | _ -> fail "expected `min` or `max`"
        in
        advance ();
        expect T_dot "`.`";
        lattices := (p, l) :: !lattices;
        items acc
      | _ -> items (rule () :: acc)
    in
    let rules = items [] in
    Ok { rules; lattices = List.rev !lattices }
  with E e -> Error e

let of_string text = Result.bind (parse text) compile
