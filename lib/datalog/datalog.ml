(* A small Datalog engine.  See datalog.mli for the contract.

   Layout of this file: types, printing, the static checks (arity, safety,
   stratification), relation storage with lazy column indexes, join planning,
   semi-naive evaluation per stratum, queries and provenance, the text parser.

   Determinism: every relation keeps its rows in insertion order, and the
   evaluation order is fixed by the program text, so a run is reproducible.
   Hash tables are used for lookup only, never iterated to produce output. *)

type const = Sym of string | Int of int
type term = Var of string | Const of const
type atom = { pred : string; args : term list }
type cmp = Eq | Ne | Lt | Le | Gt | Ge
type literal = Pos of atom | Neg of atom | Cmp of cmp * term * term
type rule = { label : string; head : atom; body : literal list }
type fact = string * const list

type error =
  | Arity_mismatch of { pred : string; expected : int; got : int }
  | Unsafe_variable of { rule : string; var : string }
  | Unstratified of { pred : string }
  | Parse_error of { line : int; msg : string }

exception E of error

(* ── Printing ─────────────────────────────────────────────────────────── *)

let is_bare_symbol s =
  s <> "" && s <> "not"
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

let string_of_literal = function
  | Pos a -> string_of_atom a
  | Neg a -> "not " ^ string_of_atom a
  | Cmp (op, l, r) ->
    Printf.sprintf "%s %s %s" (string_of_term l) (string_of_cmp op) (string_of_term r)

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
    Printf.sprintf
      "rule `%s`: variable `%s` is not bound by a positive atom in the body" rule
      (string_of_term (Var var))
  | Unstratified { pred } ->
    Printf.sprintf "`%s` depends on its own negation, so the rules have no stratification" pred
  | Parse_error { line; msg } -> Printf.sprintf "line %d: %s" line msg

(* ── Static checks ────────────────────────────────────────────────────── *)

let is_wild v = v <> "" && v.[0] = '_'
let atom_vars a = List.filter_map (function Var v -> Some v | Const _ -> None) a.args
let term_vars = function Var v -> [ v ] | Const _ -> []

type program = {
  strata : rule list list;  (* rules with a body, lowest stratum first *)
  arities : (string, int) Hashtbl.t;
  own_facts : fact list;
}

let check_arity arities a =
  let got = List.length a.args in
  match Hashtbl.find_opt arities a.pred with
  | None -> Hashtbl.add arities a.pred got
  | Some expected ->
    if expected <> got then raise (E (Arity_mismatch { pred = a.pred; expected; got }))

let check_safe r =
  let bound =
    List.concat_map (function Pos a -> atom_vars a | Neg _ | Cmp _ -> []) r.body
  in
  let need v = if not (List.mem v bound) then raise (E (Unsafe_variable { rule = r.label; var = v })) in
  List.iter need (atom_vars r.head);
  List.iter
    (function
      | Pos _ -> ()
      | Neg a -> List.iter (fun v -> if not (is_wild v) then need v) (atom_vars a)
      | Cmp (_, l, r) -> List.iter need (term_vars l @ term_vars r))
    r.body

(* Stratum numbers by relaxation: a head sits at least as high as each
   positive dependency and strictly above each negative one.  A number above
   the predicate count means a negative cycle. *)
let stratify arities rules =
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
            | Pos a -> raise_to (get a.pred)
            | Neg a -> raise_to (get a.pred + 1)
            | Cmp _ -> ())
          r.body)
      rules
  done;
  let levels = List.sort_uniq compare (List.map (fun r -> get r.head.pred) rules) in
  List.map (fun l -> List.filter (fun r -> get r.head.pred = l) rules) levels

let ground_args a =
  List.map (function Const c -> c | Var _ -> assert false) a.args

let compile rules =
  try
    let arities = Hashtbl.create 16 in
    List.iter
      (fun r ->
        check_arity arities r.head;
        List.iter (function Pos a | Neg a -> check_arity arities a | Cmp _ -> ()) r.body;
        check_safe r)
      rules;
    let facts, rules = List.partition (fun r -> r.body = []) rules in
    Ok
      { strata = stratify arities rules;
        arities;
        own_facts = List.map (fun r -> (r.head.pred, ground_args r.head)) facts }
  with E e -> Error e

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

type rel = {
  members : unit Row.t;
  rows : const array Dynarray.t;  (* insertion order *)
  indexes : (int list, const array Dynarray.t Key.t) Hashtbl.t;  (* by bound columns *)
}

let rel_create () =
  { members = Row.create 64; rows = Dynarray.create (); indexes = Hashtbl.create 4 }

let key_of cols row = List.map (fun i -> row.(i)) cols

let index_add tbl cols row =
  let k = key_of cols row in
  match Key.find_opt tbl k with
  | Some bucket -> Dynarray.add_last bucket row
  | None ->
    let bucket = Dynarray.create () in
    Dynarray.add_last bucket row;
    Key.add tbl k bucket

let rel_add r row =
  if Row.mem r.members row then false
  else begin
    Row.add r.members row ();
    Dynarray.add_last r.rows row;
    Hashtbl.iter (fun cols tbl -> index_add tbl cols row) r.indexes;
    true
  end

(* Rows whose columns [cols] equal [key].  The index for a column set is
   built on first use and kept up to date by [rel_add]. *)
let rel_scan r cols key f =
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

let rel_of (rels : rels) pred =
  match Hashtbl.find_opt rels pred with
  | Some r -> r
  | None ->
    let r = rel_create () in
    Hashtbl.add rels pred r;
    r

(* ── Join plans ───────────────────────────────────────────────────────── *)

type src = Full | Delta

type step =
  | Scan of src * atom * int list * term list  (* bound columns and their terms *)
  | Absent of atom * int list * term list
  | Test of cmp * term * term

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
   of bound columns, ties to the written order.  A negation or a comparison
   runs as soon as its variables are bound. *)
let plan ?delta r =
  let positives =
    List.filter_map (function Pos a -> Some a | Neg _ | Cmp _ -> None) r.body
    |> List.mapi (fun i a -> (i, a))
  in
  let filters = List.filter (function Pos _ -> false | Neg _ | Cmp _ -> true) r.body in
  let ready bound = function
    | Neg a -> List.for_all (fun v -> is_wild v || List.mem v bound) (atom_vars a)
    | Cmp (_, l, r) -> List.for_all (fun v -> List.mem v bound) (term_vars l @ term_vars r)
    | Pos _ -> false
  in
  let flush bound filters =
    let now, later = List.partition (ready bound) filters in
    let steps =
      List.map
        (function
          | Neg a ->
            let cols, terms = bound_cols bound a in
            Absent (a, cols, terms)
          | Cmp (op, l, r) -> Test (op, l, r)
          | Pos _ -> assert false)
        now
    in
    (steps, later)
  in
  let rec go bound todo filters acc =
    let fsteps, filters = flush bound filters in
    let acc = List.rev_append fsteps acc in
    match todo with
    | [] ->
      assert (filters = []);
      List.rev acc
    | _ ->
      let score (_, a) = List.length (fst (bound_cols bound a)) in
      let pick =
        match delta with
        | Some d when List.mem_assoc d todo -> (d, List.assoc d todo)
        | _ ->
          List.fold_left
            (fun best x -> if score x > score best then x else best)
            (List.hd todo) (List.tl todo)
      in
      let i, a = pick in
      let cols, terms = bound_cols bound a in
      let src = if delta = Some i then Delta else Full in
      go (atom_vars a @ bound) (List.remove_assoc i todo) filters (Scan (src, a, cols, terms) :: acc)
  in
  go [] positives filters []

(* ── Evaluation ───────────────────────────────────────────────────────── *)

type provenance = Off | First | All
type derivation = { rule : string; premises : fact list; absent : atom list }

module Fact = Hashtbl.Make (struct
  type t = fact
  let equal (a : t) b = a = b
  let hash (f : t) = Hashtbl.hash_param 64 64 f
end)

module Seen = Hashtbl.Make (struct
  type t = fact * derivation
  let equal (a : t) b = a = b
  let hash (x : t) = Hashtbl.hash_param 256 256 x
end)

type db = {
  rels : rels;
  prov : provenance;
  base : unit Fact.t;
  derivs : derivation list ref Fact.t;  (* newest first *)
  seen : unit Seen.t;  (* dedup for [All] *)
}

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
  go env 0 args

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

(* Run one plan; call [k] with each satisfying environment. *)
let rec exec full delta steps env k =
  match steps with
  | [] -> k env
  | Test (op, l, r) :: tl -> if test op (value env l) (value env r) then exec full delta tl env k
  | Absent (a, cols, terms) :: tl ->
    let found = ref false in
    rel_scan (rel_of full a.pred) cols (List.map (value env) terms) (fun row ->
        if (not !found) && match_row env a.args row <> None then found := true);
    if not !found then exec full delta tl env k
  | Scan (src, a, cols, terms) :: tl ->
    let rels = match src with Full -> full | Delta -> delta in
    rel_scan (rel_of rels a.pred) cols (List.map (value env) terms) (fun row ->
        match match_row env a.args row with
        | Some env -> exec full delta tl env k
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
      List.filter_map
        (function Pos a -> Some (a.pred, List.map (value env) a.args) | Neg _ | Cmp _ -> None)
        r.body;
    absent =
      List.filter_map (function Neg a -> Some (instantiate env a) | Pos _ | Cmp _ -> None) r.body }

(* Evaluate one plan and add what it derives to [db] and to [next].  Results
   are buffered so that no relation grows while it is being scanned. *)
let fire db ~delta ~next r steps =
  let out = ref [] in
  exec db.rels delta steps [] (fun env ->
      let row = Array.of_list (List.map (value env) r.head.args) in
      let d = if db.prov = Off then None else Some (derivation_of r env) in
      out := (row, d) :: !out);
  List.iter
    (fun (row, d) ->
      let p = r.head.pred in
      let fresh = rel_add (rel_of db.rels p) row in
      if fresh then ignore (rel_add (rel_of next p) row);
      match d with
      | None -> ()
      | Some d ->
        let f = (p, Array.to_list row) in
        let record () =
          match Fact.find_opt db.derivs f with
          | Some l -> l := d :: !l
          | None -> Fact.add db.derivs f (ref [ d ])
        in
        if db.prov = All then begin
          if not (Seen.mem db.seen (f, d)) then begin
            Seen.add db.seen (f, d) ();
            record ()
          end
        end
        else if fresh then record ())
    (List.rev !out)

let is_empty (rels : rels) =
  Hashtbl.fold (fun _ r acc -> acc && Dynarray.length r.rows = 0) rels true

(* Semi-naive evaluation of one stratum.  One full pass seeds the delta.
   After that a rule is re-run once per positive atom that reads a relation
   defined in this stratum, with that atom restricted to the last round's new
   rows.  Every rule instance has a newest premise, so it is found in the
   round after that premise appears. *)
let eval_stratum db rules =
  let heads = List.map (fun r -> r.head.pred) rules in
  let compiled =
    List.map
      (fun r ->
        let positives =
          List.filter_map (function Pos a -> Some a.pred | Neg _ | Cmp _ -> None) r.body
        in
        let variants =
          List.mapi (fun i p -> if List.mem p heads then Some (plan ~delta:i r) else None) positives
          |> List.filter_map Fun.id
        in
        (r, plan r, variants))
      rules
  in
  let delta = ref (Hashtbl.create 8) in
  List.iter (fun (r, full, _) -> fire db ~delta:!delta ~next:!delta r full) compiled;
  while not (is_empty !delta) do
    let next = Hashtbl.create 8 in
    List.iter
      (fun (r, _, variants) -> List.iter (fire db ~delta:!delta ~next r) variants)
      compiled;
    delta := next
  done

let run ?(provenance = First) prog facts =
  try
    let db =
      { rels = Hashtbl.create 16;
        prov = provenance;
        base = Fact.create 64;
        derivs = Fact.create 64;
        seen = Seen.create 64 }
    in
    List.iter
      (fun ((p, t) as f) ->
        let got = List.length t in
        (match Hashtbl.find_opt prog.arities p with
         | Some expected when expected <> got ->
           raise (E (Arity_mismatch { pred = p; expected; got }))
         | _ -> ());
        ignore (rel_add (rel_of db.rels p) (Array.of_list t));
        Fact.replace db.base f ())
      (prog.own_facts @ facts);
    List.iter (eval_stratum db) prog.strata;
    Ok db
  with E e -> Error e

(* ── Queries and provenance ───────────────────────────────────────────── *)

let facts db pred =
  match Hashtbl.find_opt db.rels pred with
  | None -> []
  | Some r -> Dynarray.to_list r.rows |> List.map Array.to_list |> List.sort compare

let mem db (p, t) =
  match Hashtbl.find_opt db.rels p with
  | None -> false
  | Some r -> Row.mem r.members (Array.of_list t)

let query db a =
  match Hashtbl.find_opt db.rels a.pred with
  | None -> []
  | Some r ->
    let cols, terms = bound_cols [] a in
    let out = ref [] in
    rel_scan r cols (List.map (value []) terms) (fun row ->
        if Array.length row = List.length a.args then
          match match_row [] a.args row with
          | Some env ->
            out := List.sort compare (List.filter (fun (v, _) -> not (is_wild v)) env) :: !out
          | None -> ());
    List.sort_uniq compare !out

let derivations db f =
  match Fact.find_opt db.derivs f with Some l -> List.rev !l | None -> []

type proof = { fact : fact; why : why }
and why = Given | By of { rule : string; premises : proof list; absent : atom list }

(* A fact's first derivation only uses facts that were added before it, so
   following first derivations always ends at base facts. *)
let rec explain db f =
  if not (mem db f) then None
  else if Fact.mem db.base f then Some { fact = f; why = Given }
  else
    match derivations db f with
    | [] -> None
    | d :: _ ->
      let premises = List.filter_map (explain db) d.premises in
      Some { fact = f; why = By { rule = d.rule; premises; absent = d.absent } }

let string_of_proof p =
  let b = Buffer.create 256 in
  let rec go indent p =
    Buffer.add_string b indent;
    Buffer.add_string b (string_of_fact p.fact);
    (match p.why with
     | Given -> Buffer.add_string b "\n"
     | By { rule; premises; absent } ->
       Buffer.add_string b (Printf.sprintf "  [%s]\n" rule);
       List.iter (go (indent ^ "  ")) premises;
       List.iter
         (fun a -> Buffer.add_string b (Printf.sprintf "%s  not %s\n" indent (string_of_atom a)))
         absent)
  in
  go "" p;
  Buffer.contents b

(* ── Text syntax ──────────────────────────────────────────────────────── *)

type token =
  | T_ident of string
  | T_var of string
  | T_str of string
  | T_int of int
  | T_op of cmp
  | T_lparen | T_rparen | T_lbrack | T_rbrack | T_comma | T_dot | T_if | T_eof

let tokenize src =
  let n = String.length src in
  let line = ref 1 in
  let fail msg = raise (E (Parse_error { line = !line; msg })) in
  let toks = ref [] in
  let push t = toks := (t, !line) :: !toks in
  let is_word = function
    | 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '_' -> true
    | _ -> false
  in
  let is_digit = function '0' .. '9' -> true | _ -> false in
  let span i p =
    let j = ref i in
    while !j < n && p src.[!j] do incr j done;
    !j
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
      | ':' when i + 1 < n && src.[i + 1] = '-' -> push T_if; go (i + 2)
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
      | '-' when i + 1 < n && is_digit src.[i + 1] ->
        let j = span (i + 1) is_digit in
        push (T_int (int_of_string (String.sub src i (j - i))));
        go j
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

let parse src =
  try
    let toks = ref (tokenize src) in
    let wild = ref 0 in
    let counts = Hashtbl.create 16 in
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
    let rec rules acc = if peek () = T_eof then List.rev acc else rules (rule () :: acc) in
    Ok (rules [])
  with E e -> Error e

let of_string src = Result.bind (parse src) compile
