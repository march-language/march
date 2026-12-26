(* See dl_check.mli.  The first half is the static stage of the Datalog
   engine, kept line for line with stdlib/datalog.march (`parse`, then the
   checks at the head of `compile`): the same tokens, the same grammar, the
   same order of checks, so the first error is the same one.  Each syntax
   node also carries where it stands in the text.  The second half is the
   schema check, which the engine does not have. *)

type col_ty = Sym | Int
type relation = { rel_type : string; rel_cols : (string * col_ty) list }
type problem = { off : int; len : int; line : int; col : int; msg : string; note : string option }

type loc = { o : int; l : int }

type const = CSym of string | CInt of int
type term = Var of string | Const of const
type atom = { pred : string; args : term list; at : loc; arg_at : loc list }
type cmp = Eq | Ne | Lt | Le | Gt | Ge
type expr = Term of term * loc | Add of expr * expr | Sub of expr * expr | Mul of expr * expr

type literal =
  | Pos of atom
  | Neg of atom
  | Cmp of cmp * term * term * loc * loc
  | Let of string * expr * loc

type rule = { label : string; head : atom; body : literal list }
type lattice = Min | Max
type source = { rules : rule list; lattices : (string * lattice * loc) list }

type error =
  | Arity_mismatch of { pred : string; expected : int; got : int }
  | Unsafe_variable of { rule : string; var : string }
  | Unstratified of { pred : string }
  | Bad_lattice of { pred : string }
  | Parse_error of { line : int; msg : string }

exception E of error * loc

(* ── Printing, as Datalog.error_to_string ──────────────────────────────── *)

let string_of_var v = if String.length v > 1 && v.[0] = '_' && v.[1] = '#' then "_" else v

let string_of_error = function
  | Arity_mismatch { pred; expected; got } ->
    Printf.sprintf "`%s` is used with %d argument(s) here and %d elsewhere" pred got expected
  | Unsafe_variable { rule; var } ->
    Printf.sprintf "rule `%s`: variable `%s` is not bound by a positive atom in the body" rule
      (string_of_var var)
  | Unstratified { pred } ->
    Printf.sprintf
      "`%s` depends on its own negation, or on a lattice value that is still changing, so the \
       rules have no stratification"
      pred
  | Bad_lattice { pred } ->
    Printf.sprintf "`%s` cannot be a lattice relation: it needs a value column and one declaration" pred
  | Parse_error { line; msg } -> Printf.sprintf "line %d: %s" line msg

(* ── Tokens ────────────────────────────────────────────────────────────── *)

type token =
  | T_ident of string
  | T_var of string
  | T_str of string
  | T_int of int
  | T_op of cmp
  | T_lparen | T_rparen | T_lbrack | T_rbrack | T_comma | T_dot | T_if
  | T_assign | T_plus | T_minus | T_star | T_eof

(* A token, the line it is on, and where it stands. *)
type tok = { t : token; line : int; loc : loc }

let tokenize src =
  let n = String.length src in
  let line = ref 1 in
  let fail o l msg = raise (E (Parse_error { line = !line; msg }, { o; l })) in
  let toks = ref [] in
  let push t o l = toks := { t; line = !line; loc = { o; l } } :: !toks in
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
    | { t = T_ident _ | T_var _ | T_str _ | T_int _ | T_rparen; _ } :: _ -> true
    | _ -> false
  in
  let int_of i j =
    match int_of_string_opt (String.sub src i (j - i)) with
    | Some v -> v
    | None -> fail i (j - i) "integer out of range"
  in
  let rec go i =
    if i >= n then push T_eof n 0
    else
      match src.[i] with
      | '\n' -> incr line; go (i + 1)
      | ' ' | '\t' | '\r' -> go (i + 1)
      | '%' -> go (span i (fun c -> c <> '\n'))
      | '(' -> push T_lparen i 1; go (i + 1)
      | ')' -> push T_rparen i 1; go (i + 1)
      | '[' -> push T_lbrack i 1; go (i + 1)
      | ']' -> push T_rbrack i 1; go (i + 1)
      | ',' -> push T_comma i 1; go (i + 1)
      | '.' -> push T_dot i 1; go (i + 1)
      | '+' -> push T_plus i 1; go (i + 1)
      | '*' -> push T_star i 1; go (i + 1)
      | ':' when i + 1 < n && src.[i + 1] = '-' -> push T_if i 2; go (i + 2)
      | ':' when i + 1 < n && src.[i + 1] = '=' -> push T_assign i 2; go (i + 2)
      | '!' when i + 1 < n && src.[i + 1] = '=' -> push (T_op Ne) i 2; go (i + 2)
      | '<' when i + 1 < n && src.[i + 1] = '=' -> push (T_op Le) i 2; go (i + 2)
      | '>' when i + 1 < n && src.[i + 1] = '=' -> push (T_op Ge) i 2; go (i + 2)
      | '<' -> push (T_op Lt) i 1; go (i + 1)
      | '>' -> push (T_op Gt) i 1; go (i + 1)
      | '=' -> push (T_op Eq) i 1; go (i + 1)
      | '"' ->
        let b = Buffer.create 16 in
        let rec str j =
          if j >= n then fail i (n - i) "unterminated string"
          else
            match src.[j] with
            | '"' -> j + 1
            | '\\' when j + 1 < n -> Buffer.add_char b src.[j + 1]; str (j + 2)
            | '\n' -> fail i (j - i) "unterminated string"
            | c -> Buffer.add_char b c; str (j + 1)
        in
        let j = str (i + 1) in
        push (T_str (Buffer.contents b)) i (j - i);
        go j
      | '-' when i + 1 < n && is_digit src.[i + 1] && not (after_term ()) ->
        let j = span (i + 1) is_digit in
        push (T_int (int_of i j)) i (j - i);
        go j
      | '-' -> push T_minus i 1; go (i + 1)
      | '0' .. '9' ->
        let j = span i is_digit in
        push (T_int (int_of i j)) i (j - i);
        go j
      | 'a' .. 'z' ->
        let j = span i is_word in
        push (T_ident (String.sub src i (j - i))) i (j - i);
        go j
      | 'A' .. 'Z' | '_' ->
        let j = span i is_word in
        push (T_var (String.sub src i (j - i))) i (j - i);
        go j
      | c -> fail i 1 (Printf.sprintf "unexpected character `%c`" c)
  in
  go 0;
  List.rev !toks

(* ── Grammar ───────────────────────────────────────────────────────────── *)

let parse text : source =
  let toks = ref (tokenize text) in
  let wild = ref 0 in
  let counts = Hashtbl.create 16 in
  let lattices = ref [] in
  let cur () = List.hd !toks in
  let peek () = (cur ()).t in
  let peek2 () = match !toks with _ :: { t; _ } :: _ -> t | _ -> T_eof in
  let fail msg = raise (E (Parse_error { line = (cur ()).line; msg }, (cur ()).loc)) in
  let advance () = match !toks with _ :: (_ :: _ as tl) -> toks := tl | _ -> () in
  let expect t what = if peek () = t then advance () else fail ("expected " ^ what) in
  let term () =
    let loc = (cur ()).loc in
    let t =
      match peek () with
      | T_var "_" -> incr wild; Var (Printf.sprintf "_#%d" !wild)
      | T_var v -> Var v
      | T_ident s | T_str s -> Const (CSym s)
      | T_int n -> Const (CInt n)
      | _ -> fail "expected a term"
    in
    advance ();
    (t, loc)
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
    else
      let t, loc = term () in
      Term (t, loc)
  in
  let atom () =
    let at = (cur ()).loc in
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
    { pred; args = List.map fst args; at; arg_at = List.map snd args }
  in
  let literal () =
    match (peek (), peek2 ()) with
    | T_ident "not", T_ident _ -> advance (); Neg (atom ())
    | T_ident _, T_lparen -> Pos (atom ())
    | T_var v, T_assign when v <> "_" ->
      let loc = (cur ()).loc in
      advance (); advance (); Let (v, sum (), loc)
    | _ -> (
      let l, lloc = term () in
      match peek () with
      | T_op op ->
        advance ();
        let r, rloc = term () in
        Cmp (op, l, r, lloc, rloc)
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
      let loc = (cur ()).loc in
      advance ();
      let l =
        match peek () with
        | T_ident "min" -> Min
        | T_ident "max" -> Max
        | _ -> fail "expected `min` or `max`"
      in
      advance ();
      expect T_dot "`.`";
      lattices := (p, l, loc) :: !lattices;
      items acc
    | _ -> items (rule () :: acc)
  in
  let rules = items [] in
  { rules; lattices = List.rev !lattices }

(* ── Static checks, as the head of Datalog.compile ─────────────────────── *)

let is_wild v = v <> "" && v.[0] = '_'
let term_vars = function Var v -> [ v ] | Const _ -> []
let atom_vars a = List.concat_map term_vars a.args

let rec expr_vars = function
  | Term (t, _) -> term_vars t
  | Add (a, b) | Sub (a, b) | Mul (a, b) -> expr_vars a @ expr_vars b

let rec expr_terms = function
  | Term (t, loc) -> [ (t, loc) ]
  | Add (a, b) | Sub (a, b) | Mul (a, b) -> expr_terms a @ expr_terms b

let subset xs ys = List.for_all (fun x -> List.mem x ys) xs

(* Variables bound by the positive atoms, then by every `:=` whose right-hand
   side is bound, to a fixpoint. *)
let bound_vars r =
  let start = List.concat_map (function Pos a -> atom_vars a | _ -> []) r.body in
  let rec grow bound =
    let more =
      List.filter_map
        (function
          | Let (v, e, _) when (not (List.mem v bound)) && subset (expr_vars e) bound -> Some v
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
    if expected <> got then raise (E (Arity_mismatch { pred = a.pred; expected; got }, a.at))

let atom_var_locs a = List.concat (List.map2 (fun t l -> match t with Var v -> [ (v, l) ] | Const _ -> []) a.args a.arg_at)

let check_safe r =
  let bound = bound_vars r in
  let need (v, loc) =
    if not (List.mem v bound) then raise (E (Unsafe_variable { rule = r.label; var = v }, loc))
  in
  List.iter
    (function
      | Pos _ -> ()
      | Neg a -> List.iter (fun (v, l) -> if not (is_wild v) then need (v, l)) (atom_var_locs a)
      | Cmp (_, l, r, ll, rl) ->
        List.iter need
          ((match l with Var v -> [ (v, ll) ] | Const _ -> [])
           @ (match r with Var v -> [ (v, rl) ] | Const _ -> []))
      | Let (_, e, _) ->
        List.iter (fun (t, l) -> match t with Var v -> need (v, l) | Const _ -> ()) (expr_terms e))
    r.body;
  List.iter need (atom_var_locs r.head)

(* Does [r] read the lattice atom [a] in a way that stays correct while a's
   value is still improving?  See the same function in stdlib/datalog.march. *)
let monotone_use lattices r a =
  match (List.assoc_opt a.pred lattices, List.assoc_opt r.head.pred lattices) with
  | Some k, Some k' when k = k' -> (
    match (List.rev a.args, List.rev r.head.args) with
    | Var v :: akeys, _ :: hkeys ->
      let rec taint ts =
        let more =
          List.filter_map
            (function
              | Let (t, e, _) when (not (List.mem t ts)) && List.exists (fun x -> List.mem x ts) (expr_vars e) ->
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
        | Mul (Term (Const (CInt n), _), e) when n >= 0 -> mono e
        | Mul (e, Term (Const (CInt n), _)) when n >= 0 -> mono e
        | Mul (x, y) -> not (hit (expr_vars x) || hit (expr_vars y))
      in
      (not (hit (List.concat_map term_vars akeys)))
      && (not (hit (List.concat_map term_vars hkeys)))
      && (not (hit positives))
      && List.for_all
           (function
             | Pos _ -> true
             | Neg b -> not (hit (atom_vars b))
             | Cmp (_, l, r, _, _) -> not (hit (term_vars l @ term_vars r))
             | Let (t, e, _) ->
               (not (hit (expr_vars e))) || (mono e && not (List.mem t positives) && t <> v))
           r.body
    | _ -> false)
  | _ -> false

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
            if n > limit then raise (E (Unstratified { pred = h }, r.head.at));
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
  done

let static (src : source) =
  let arities = Hashtbl.create 16 in
  (* The engine checks every rule's widths, then every rule's variables: a
     width mistake in a later rule is reported before an unsafe variable in an
     earlier one. *)
  List.iter
    (fun r ->
      check_arity arities r.head;
      List.iter (function Pos a | Neg a -> check_arity arities a | Cmp _ | Let _ -> ()) r.body)
    src.rules;
  List.iter check_safe src.rules;
  let lats = List.map (fun (p, l, _) -> (p, l)) src.lattices in
  List.iter
    (fun (p, _, loc) ->
      let once = List.length (List.filter (fun (q, _) -> q = p) lats) = 1 in
      if (not once) || Hashtbl.find_opt arities p = Some 0 then raise (E (Bad_lattice { pred = p }, loc)))
    src.lattices;
  let rules = List.filter (fun r -> r.body <> []) src.rules in
  stratify lats arities rules

let engine_error text =
  match static (parse text) with
  | () -> None
  | exception E (e, _) -> Some (string_of_error e)

(* ── Positions ─────────────────────────────────────────────────────────── *)

let line_col text off =
  let line = ref 1 and bol = ref 0 in
  String.iteri (fun i c -> if i < off && c = '\n' then (incr line; bol := i + 1)) text;
  (!line, off - !bol + 1)

let problem text (loc : loc) ?note msg =
  let line, col = line_col text loc.o in
  { off = loc.o; len = loc.l; line; col; msg; note }

(* ── The schema check ──────────────────────────────────────────────────── *)

let ty_name = function Sym -> "String" | Int -> "Int"

(* Edit distance, for "did you mean". *)
let distance a b =
  let la = String.length a and lb = String.length b in
  let prev = Array.init (lb + 1) Fun.id in
  for i = 1 to la do
    let cur = Array.make (lb + 1) i in
    for j = 1 to lb do
      let cost = if a.[i - 1] = b.[j - 1] then 0 else 1 in
      cur.(j) <- min (min (prev.(j) + 1) (cur.(j - 1) + 1)) (prev.(j - 1) + cost)
    done;
    Array.blit cur 0 prev 0 (lb + 1)
  done;
  prev.(lb)

let nearest name candidates =
  let scored =
    List.filter_map
      (fun c ->
        let d = distance name c in
        if c <> name && d <= (if String.length name >= 4 then 2 else 1) then Some (d, c) else None)
      candidates
  in
  match List.sort compare scored with (_, c) :: _ -> Some c | [] -> None

(* A kind that is not known yet, or known with the place that fixed it.  Kinds
   are unified across the whole text: a column of a relation the schema does
   not declare has one kind in every rule, and so has a variable in its rule. *)
type cell = { mutable parent : cell option; mutable known : (col_ty * string) option }

let rec find c = match c.parent with None -> c | Some p -> let r = find p in c.parent <- Some r; r
let fresh () = { parent = None; known = None }

let schema_check ~schema ~known text (src : source) : problem list =
  let out = ref [] in
  let add loc ?note msg = out := problem text loc ?note msg :: !out in
  let heads = List.map (fun r -> r.head.pred) src.rules in
  let width_ok a =
    match schema a.pred with
    | None -> true
    | Some rel -> List.length rel.rel_cols = List.length a.args
  in
  (* 1. Relations nothing defines, and declared relations at the wrong width. *)
  let look ~read a =
    match schema a.pred with
    | Some rel ->
      let want = List.length rel.rel_cols and got = List.length a.args in
      if want <> got then
        add a.at
          ~note:(Printf.sprintf "`%s` is the relation of `%s`, whose fields are: %s."
                   a.pred rel.rel_type
                   (String.concat ", " (List.map (fun (f, t) -> f ^ " : " ^ ty_name t) rel.rel_cols)))
          (Printf.sprintf "`%s` has %d column%s, but it is written with %d here." a.pred want
             (if want = 1 then "" else "s") got)
    | None ->
      if read && not (List.mem a.pred heads) then
        add a.at
          ?note:(match nearest a.pred (heads @ known) with
              | Some c -> Some (Printf.sprintf "Did you mean `%s`?" c)
              | None ->
                Some "A relation is defined by a rule or fact with it at the head, or declared \
                      with `derive Relation` on a record type in scope.")
          (Printf.sprintf "Nothing defines the relation `%s`." a.pred)
  in
  List.iter
    (fun r ->
      look ~read:false r.head;
      List.iter (function Pos a | Neg a -> look ~read:true a | Cmp _ | Let _ -> ()) r.body)
    src.rules;
  (* 2. Kinds. *)
  let columns : (string * int, cell) Hashtbl.t = Hashtbl.create 32 in
  let column pred i =
    match Hashtbl.find_opt columns (pred, i) with
    | Some c -> c
    | None ->
      let c = fresh () in
      (match schema pred with
       | Some rel when i < List.length rel.rel_cols ->
         let f, t = List.nth rel.rel_cols i in
         c.known <- Some (t, Printf.sprintf "the column `%s` of `%s`" f pred)
       | _ -> ());
      Hashtbl.add columns (pred, i) c;
      c
  in
  let clash loc what (t1, why1) (t2, why2) =
    add loc
      (Printf.sprintf "%s is used as %s and as %s: %s is %s, and %s is %s." what
         (match t1 with Sym -> "a String" | Int -> "an Int")
         (match t2 with Sym -> "a String" | Int -> "an Int")
         why1 (match t1 with Sym -> "a String" | Int -> "an Int")
         why2 (match t2 with Sym -> "a String" | Int -> "an Int"))
  in
  let unify loc what a b =
    let a = find a and b = find b in
    if a != b then
      match (a.known, b.known) with
      | Some ((t1, _) as k1), Some ((t2, _) as k2) when t1 <> t2 -> clash loc what k1 k2
      | _ ->
        if a.known = None then a.known <- b.known;
        b.parent <- Some a
  in
  let is loc what c ty why =
    let c = find c in
    match c.known with
    | Some ((t, _) as k) when t <> ty -> clash loc what k (ty, why)
    | Some _ -> ()
    | None -> c.known <- Some (ty, why)
  in
  List.iter
    (fun r ->
      let vars : (string, cell) Hashtbl.t = Hashtbl.create 8 in
      let var v =
        match Hashtbl.find_opt vars v with
        | Some c -> c
        | None -> let c = fresh () in Hashtbl.add vars v c; c
      in
      let const_ty = function CSym _ -> Sym | CInt _ -> Int in
      let const_text = function CSym s -> Printf.sprintf "the constant `%s`" s | CInt n -> Printf.sprintf "the constant `%d`" n in
      let atom a =
        if width_ok a then
          List.iteri
            (fun i (t, loc) ->
              let col = column a.pred i in
              match t with
              | Var v -> unify loc (Printf.sprintf "`%s`" (string_of_var v)) (var v) col
              | Const c ->
                is loc (Printf.sprintf "Column %d of `%s`" (i + 1) a.pred) col (const_ty c) (const_text c))
            (List.combine a.args a.arg_at)
      in
      let term_cell (t, loc) =
        match t with
        | Var v -> (var v, Printf.sprintf "`%s`" (string_of_var v), loc)
        | Const c ->
          let cell = fresh () in
          cell.known <- Some (const_ty c, const_text c);
          (cell, const_text c, loc)
      in
      atom r.head;
      List.iter
        (function
          | Pos a | Neg a -> atom a
          | Cmp (_, l, rt, ll, rl) ->
            let lc, lwhat, _ = term_cell (l, ll) in
            let rc, _, _ = term_cell (rt, rl) in
            unify ll (Printf.sprintf "The comparison of %s" lwhat) lc rc
          | Let (v, e, loc) ->
            List.iter
              (fun (t, tl) ->
                let c, what, _ = term_cell (t, tl) in
                is tl what c Int "an operand of arithmetic")
              (expr_terms e);
            is loc (Printf.sprintf "`%s`" v) (var v) Int "the result of arithmetic")
        r.body)
    src.rules;
  List.sort_uniq compare (List.rev !out)
  |> List.sort (fun a b -> compare (a.off, a.msg) (b.off, b.msg))

(* An engine error as the compiler words it: a sentence, without the rule
   label (the caret says which rule), and with what to do about it. *)
let diagnostic_of_error = function
  | Parse_error { msg; _ } -> (String.capitalize_ascii msg ^ " here.", None)
  | Arity_mismatch { pred; expected; got } ->
    (Printf.sprintf "`%s` is written with %d argument%s here and %d elsewhere." pred got
       (if got = 1 then "" else "s") expected,
     Some "A relation has one number of columns in every rule and fact.")
  | Unsafe_variable { var; _ } ->
    (Printf.sprintf "The variable `%s` is not bound by a positive atom in the rule's body."
       (string_of_var var),
     Some "A variable in the head, under `not`, in a comparison or in arithmetic must also \
           stand in an atom of the body that is not negated, or be given by `:=`.")
  | Unstratified { pred } ->
    (Printf.sprintf
       "`%s` depends on its own negation, or on a lattice value that is still changing, so \
        the rules have no stratification." pred,
     Some "Negation may only read relations that are complete before the rule runs.")
  | Bad_lattice { pred } ->
    (Printf.sprintf "`%s` cannot be a lattice relation: it needs a value column and one declaration."
       pred,
     None)

(* The end of the text has no character to point at: point at the last one. *)
let at_text text (loc : loc) =
  let n = String.length text in
  if loc.l = 0 && loc.o >= n && n > 0 then
    let rec back i = if i > 0 && (text.[i] = ' ' || text.[i] = '\n' || text.[i] = '\t' || text.[i] = '\r') then back (i - 1) else i in
    { o = back (n - 1); l = 1 }
  else loc

let check ~schema ~known text =
  let refused e loc =
    let msg, note = diagnostic_of_error e in
    [ problem text (at_text text loc) ?note msg ]
  in
  match parse text with
  | exception E (e, loc) -> refused e loc
  | src -> (
    match static src with
    | exception E (e, loc) -> refused e loc
    | () -> schema_check ~schema ~known text src)
