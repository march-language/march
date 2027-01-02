(** Refinement checking, §7–§11: reflection, rendering, and the fact channels.

    Moved VERBATIM out of [Refine_check] (R2 of
    [specs/plans/2026-08-28-refine-check-decomposition.md]).  Sections, using
    the numbering of [Refine_check]'s own table of contents:

      §7  Reflection: March expressions into SMT terms
      §8  Rendering: predicates, models, counterexamples
      §9  Scope — the refined bindings in scope
      §10 The other fact channels: path, launder, recenv, cbenv
      §11 Signature extraction and definition collection

    §9 and §10 are the pass's TWO fact channels — the lexical scope of refined
    bindings, and the path conditions accumulated by the traversal.  A name
    retired from one but not the other is the shadowing bug this pass has had
    before; only a test asserting SILENCE catches it, which is why the reject
    corpus (`dune build @types-check --force`) is part of this file's
    verification and `ir-oracle` is not.

    [include Refine_encode] rather than qualified references: this band reads
    the mutable registries that layer owns, and they must be the SAME ref
    cells the rest of the pass writes. *)

include Refine_encode

(* Keep the operand's span for type lookup, while marking the tester itself
   as a checker-generated condition. *)
let pattern_tester_span = { A.dummy_span with A.file = "<pattern-tester>" }

let pattern_tester (operand : A.name) ctor =
  A.EApp (A.EVar { A.txt = "is_" ^ ctor; A.span = pattern_tester_span },
          [A.EVar operand], pattern_tester_span)

(* =================================================================
   §7  Reflection: March expressions into SMT terms
   ================================================================= *)

(* ── Translate the decidable predicate fragment to an SMT term ────────────── *)
(* [resolve_var] maps a scalar variable to its SMT term; [resolve_measure]
   maps a (measure-name, argument-name) to its measure term.  None => outside
   the supported Int/Bool linear fragment. *)
(* ── Float constant folding ────────────────────────────────────────────────
   The VALUE of an expression built only from float literals and the float
   operators.  `0.0 -. 1.0` is how March spells the negative literal `-1.0`, so
   without this an obviously-violating argument would be untranslatable and the
   call skipped.

   Deliberately literal-only.  SYMBOLIC float arithmetic (`_ +. 1.0`, where one
   operand is the refined binder) is OUT of scope: modelling it needs Z3's
   rounding-mode surface, and this returns [None] for it, which makes the whole
   predicate untranslatable and the check silently skipped.  Skipping costs
   completeness; guessing at rounding would cost correctness.

   Division by zero yields [None] rather than an infinity — an infinity has no
   SMT-LIB decimal form, and inventing one would be a fact nobody stated. *)
let rec float_const_of (e : A.expr) : float option =
  let bin op a b =
    match float_const_of a, float_const_of b with
    | Some x, Some y -> op x y
    | _ -> None
  in
  match e with
  | A.ELit (A.LitFloat f, _) -> Some f
  | A.EAnnot (inner, _, _) -> float_const_of inner
  | A.EApp (A.EVar { A.txt = "+."; _ }, [ a; b ], _) -> bin (fun x y -> Some (x +. y)) a b
  | A.EApp (A.EVar { A.txt = "-."; _ }, [ a; b ], _) -> bin (fun x y -> Some (x -. y)) a b
  | A.EApp (A.EVar { A.txt = "*."; _ }, [ a; b ], _) -> bin (fun x y -> Some (x *. y)) a b
  | A.EApp (A.EVar { A.txt = "/."; _ }, [ a; b ], _) ->
    bin (fun x y -> if y = 0.0 then None else Some (x /. y)) a b
  | A.EApp (A.EVar { A.txt = "negate"; _ }, [ a ], nsp) when !Reflect_state.negate_builtin_at nsp ->
    Option.map (fun x -> -.x) (float_const_of a)
  | _ -> None

(* A folded float value as an SMT term, or [None] when it has no exact
   plain-decimal form (see [Smt.float_decimal]). *)
let float_lit_term (f : float) : Smt.term option =
  Option.map (fun (neg, d) -> Smt.FloatLit (neg, d)) (Smt.float_decimal f)

(* ── Integer division: March's truncation, encoded over SMT's Euclid ──────
   March's `/` and `%` truncate toward zero (`-7 / 2` is `-3`, `-7 % 2` is
   `-1`: the remainder takes the DIVIDEND's sign; specs/lang/core-march.md,
   δ-Div-I/δ-Mod-I).  SMT-LIB's `div`/`mod` are Euclidean (`(div (- 7) 2)` is
   `-4`, `(mod (- 7) 2)` is `1`: the remainder is always in [0, |d|)).

   Where they agree.  For a NON-NEGATIVE dividend `a` and a non-zero divisor
   `d` of EITHER sign, truncation gives `q = sign(d) * (a div |d|)` and
   `r = a - d*q = a mod |d|`, which satisfies `a = d*q + r` with
   `0 <= r < |d|` — the Euclidean definition, whose quotient and remainder
   are unique.  So there `a / d` is exactly `(div a d)` and `a % d` exactly
   `(mod a d)`.

   The general encoding ([truncating_division]).  Truncation is odd in the
   dividend — `(-a) / d == -(a / d)` and `(-a) % d == -(a % d)`, since
   truncation toward zero commutes with negation — so a negative dividend
   is reduced to the non-negative case:

     a / d  ~>  (ite (>= a 0) (div a d) (- (div (- a) d)))
     a % d  ~>  (ite (>= a 0) (mod a d) (- (mod (- a) d)))

   for any non-zero `d`, positive or negative.  (`(-7) / 2`: `-(div 7 2)` =
   -3; `7 / -2`: `(div 7 (- 2))` = -3; `(-7) % -2`: `-(mod 7 (- 2))` = -1 —
   OCaml's, hence March's, answers.)

   The fast path.  When the dividend is KNOWN non-negative by one of the
   syntactic rules in [known_nonneg], the `ite` is dropped and the plain
   `div`/`mod` emitted — the increment-1 fragment, kept so the common
   `_ >= 0 && _ / 2 < 10` shape stays a plain, `ite`-free LIA query.

   The contextual non-negativity rule: `{Int | _ >= 0 && _ / 2 < 10}`.
   Inside a conjunction chain, a conjunct `t >= c` (with `c >= 0`, [t] a
   variable, a field of one, or a measure over one) makes `t` usable as a
   non-negative dividend ANYWHERE in the chain.  Soundness: the fact
   conjunct contains no division, so it reflects exactly.  Where it holds,
   the fast-path division equals the general one.  Where it fails, the
   chain reflects to `false`, which is also its true value.  (A predicate
   has no binders, so the same [t] denotes the same value everywhere.)

   The divisor.  A non-zero integer literal (either sign) is a
   [Smt.DivLit]/[Smt.ModLit] and keeps the query linear.  Any other divisor
   is a [Smt.Div]/[Smt.Mod] (non-linear), and brings a side condition: at a
   zero divisor March's `/` PANICS, so the predicate has no value there.
   A refinement's value set is the values on which its predicate evaluates
   to `true`, and a panic is not `true`; so a Boolean predicate [p] is
   reflected as `defined(p) && p'`, where [defined] ([definedness]) is the
   condition under which evaluating [p] reaches no zero divisor — following
   `&&`/`||` short-circuiting, exactly as March evaluates.  That conjunct is
   what makes the reflection exact in every polarity: as a goal it demands
   the divisor be non-zero, as an assumption it supplies that fact, and
   under `not` a zero divisor is still "not true".

   Only a Boolean-SHAPED predicate top ([bool_shaped]) gets that treatment.
   An Int-valued reflection (a call's actual argument, a return expression)
   has nowhere to put the conjunct, so there a non-literal divisor must be
   syntactically positive ([known_pos]); otherwise the division itself is
   the failing leaf, with [division_outside_fragment_hint] explaining why. *)
let int_lit_of (e : A.expr) : int option =
  match e with
  | A.ELit (A.LitInt n, _) -> Some n
  | A.EApp (A.EVar { A.txt = "negate"; _ }, [ A.ELit (A.LitInt n, _) ], nsp) when !Reflect_state.negate_builtin_at nsp -> Some (-n)
  | _ -> None

(* The syntactic identity a non-negativity fact is recorded under.  Only
   division-free shapes, so the fact conjunct itself always reflects exactly. *)
let nonneg_atom_key (e : A.expr) : string option =
  match e with
  | A.EVar { A.txt; _ } -> Some ("v:" ^ txt)
  | A.EField (A.EVar { A.txt = x; _ }, { A.txt = f; _ }, _) -> Some ("f:" ^ x ^ "." ^ f)
  | A.EApp (A.EVar { A.txt = m; _ }, [ A.EVar { A.txt = x; _ } ], _) when is_measure_app m ->
    Some ("m:" ^ measure_name m ^ ":" ^ x)
  | _ -> None

(* The atoms one conjunct proves non-negative: `t >= c`/`t == c` (c >= 0),
   `t > c` (c >= -1), and the mirrored spellings. *)
let nonneg_facts_of_conjunct (c : A.expr) : string list =
  match c with
  | A.EApp (A.EVar { A.txt = op; _ }, [ a; b ], _) ->
    (match op, nonneg_atom_key a, int_lit_of b, int_lit_of a, nonneg_atom_key b with
     | (">=" | "=="), Some k, Some n, _, _ when n >= 0 -> [ k ]
     | ">", Some k, Some n, _, _ when n >= -1 -> [ k ]
     | ("<=" | "=="), _, _, Some n, Some k when n >= 0 -> [ k ]
     | "<", _, _, Some n, Some k when n >= -1 -> [ k ]
     | _ -> [])
  | _ -> []

let rec conjuncts_of (e : A.expr) : A.expr list =
  match e with
  | A.EApp (A.EVar { A.txt = "&&"; _ }, [ a; b ], _) -> conjuncts_of a @ conjuncts_of b
  | e -> [ e ]

(* Is [e] non-negative in every environment where the facts [ctx] hold? *)
let rec known_nonneg ~vocab (ctx : string list) (e : A.expr) : bool =
  let go = known_nonneg ~vocab ctx in
  match e with
  | A.ELit (A.LitInt n, _) -> n >= 0
  | A.EApp (A.EVar { A.txt = "+" | "*"; _ }, [ a; b ], _) -> go a && go b
  (* A quotient of a non-negative dividend by a POSITIVE literal, and any
     in-fragment remainder (which lies in [0, |k|)), are non-negative. *)
  | A.EApp (A.EVar { A.txt = "/"; _ }, [ a; d ], _) ->
    (match nonzero_int_literal d with Some k when k > 0 -> go a | _ -> false)
  | A.EApp (A.EVar { A.txt = "%"; _ }, [ a; d ], _) -> nonzero_int_literal d <> None && go a
  (* A measure the checker already axiomatises as `m(x) >= 0` ([len], or a
     user measure whose body is syntactically non-negative), and a set's
     cardinality. *)
  | A.EApp (A.EVar { A.txt = m; _ }, [ _ ], _)
    when is_measure_app m && is_nonneg_measure (measure_name m) -> true
  | A.EApp (A.EVar { A.txt = "card"; _ }, [ _ ], _) when vocab -> true
  | _ -> (match nonneg_atom_key e with Some k -> List.mem k ctx | None -> false)

(* Is [e] strictly positive in every environment where the facts [ctx]
   hold?  Syntactic, like [known_nonneg]: a positive literal, a sum of a
   positive and a non-negative term (`len(xs) + 1`), a product of positives.
   Used only to admit a non-literal divisor OUTSIDE a Boolean predicate. *)
let rec known_pos ~vocab (ctx : string list) (e : A.expr) : bool =
  let pos = known_pos ~vocab ctx and nn = known_nonneg ~vocab ctx in
  match e with
  | A.ELit (A.LitInt n, _) -> n > 0
  | A.EApp (A.EVar { A.txt = "+"; _ }, [ a; b ], _) -> (pos a && nn b) || (nn a && pos b)
  | A.EApp (A.EVar { A.txt = "*"; _ }, [ a; b ], _) -> pos a && pos b
  | _ -> false

(* A predicate top the reflector treats as Boolean, and therefore wraps in
   its division-definedness condition (see the header above).  Anything
   else — an arithmetic subject, a bare variable, a call — is reflected
   without the wrap, so a non-literal divisor there must be [known_pos]. *)
let rec bool_shaped (e : A.expr) : bool =
  if March_ast.Bounded_pred.view e <> None || March_ast.Bounded_pred.opening e <> None then true else
  match e with
  | A.ELit (A.LitBool _, _) -> true
  | A.EIf (_, t, f, _) -> bool_shaped t && bool_shaped f
  | A.EApp
      (A.EVar { A.txt = "&&" | "||" | "not" | "==" | "!=" | "<" | "<=" | ">" | ">="; _ }, _, _) ->
    true
  | _ -> false

(* Would the reflector translate a division by [d] somewhere inside the
   predicate [top]?  Its dividend never matters: a possibly-negative one
   takes the `ite` encoding rather than a skip. *)
let division_reflects ~vocab ~(top : A.expr) (d : A.expr) : bool =
  bool_shaped top || nonzero_int_literal d <> None || known_pos ~vocab [] d

(* March's truncating `a / d` (or `a % d`, by [op]) over SMT-LIB's Euclidean
   operators: the encoding derived in the header above.  [divisor] is
   [`Lit k] for a non-zero literal (linear) or [`Term t] for anything else
   (non-linear; the caller owns its non-zero side condition).
   [nonneg_dividend] is the [known_nonneg] fast path: no `ite`. *)
let truncating_division ~(op : string) ~(nonneg_dividend : bool) (a : Smt.term)
    (divisor : [ `Lit of int | `Term of Smt.term ]) : Smt.term =
  let euclid x =
    match op = "/", divisor with
    | true, `Lit k -> Smt.DivLit (x, k)
    | false, `Lit k -> Smt.ModLit (x, k)
    | true, `Term t -> Smt.Div (x, t)
    | false, `Term t -> Smt.Mod (x, t)
  in
  if nonneg_dividend then euclid a
  else
    let trunc = Smt.Ite (Smt.Ge (a, Smt.IntLit 0), euclid a, Smt.Neg (euclid (Smt.Neg a))) in
    (* The one wrap left in Int arithmetic (reflection phase 6, D8): `/` on
       the smallest Int by -1 returns the smallest Int in both backends, not
       2^62 (specs/lang/type-system.md, "Int width and overflow").  `+ - *`
       and negation panic instead, so they need nothing; `%` gives 0, the
       mathematical value.  A non-negative dividend (above) is never the
       smallest Int, and a literal divisor other than -1 never wraps.
       Test-only [div-wrap-off] is this rule's RED control. *)
    let min_int = Smt.IntLit Stdlib.min_int in
    if op <> "/" || Sys.getenv_opt "MARCH_REFLECT_PERTURB" = Some "div-wrap-off" then trunc
    else
      match divisor with
      | `Lit k when k <> -1 -> trunc
      | `Lit _ -> Smt.Ite (Smt.Eq (a, min_int), min_int, trunc)
      | `Term d -> Smt.Ite (Smt.And (Smt.Eq (a, min_int), Smt.Eq (d, Smt.IntLit (-1))), min_int, trunc)

(* The condition under which evaluating the reflected Boolean term [t]
   divides by no zero: [None] when it is trivially true (no [Smt.Div]/
   [Smt.Mod] anywhere — a literal divisor needs nothing).  Computed on the
   REFLECTED term rather than the source so no sub-expression is reflected
   twice (a resolver may stand a call up as a fresh constant each time it
   is asked).  The reflector maps `&&`/`||`/`not` to [And]/[Or]/[Not]
   one-for-one, so short-circuiting is followed exactly as March evaluates:
   `d != 0 && x / d > 0` is defined everywhere, `x / d > 0 && d != 0` is
   not. An [Ite] needs its condition and only the selected branch defined. *)
let rec definedness (t : Smt.term) : Smt.term option =
  let conj a b =
    match a, b with
    | None, x | x, None -> x
    | Some a, Some b -> Some (Smt.And (a, b))
  in
  let all ts = List.fold_left (fun acc c -> conj acc (definedness c)) None ts in
  match t with
  | Smt.Ite (c, t, f) ->
    let branch = match definedness t, definedness f with
      | None, None -> None
      | Some dt, Some df when dt = df -> Some dt
      | dt, df ->
        let default = Smt.BoolLit true in
        Some (Smt.Ite (c, Option.value dt ~default, Option.value df ~default))
    in
    conj (definedness c) branch
  | Smt.Quant (_, n, sort, guard, body) ->
    Option.map (fun d -> Smt.Quant (true, n, sort, Smt.BoolLit true, d))
      (conj (definedness guard) (Option.map (fun d -> Smt.Implies (guard, d)) (definedness body)))
  | Smt.And (a, b) | Smt.Implies (a, b) ->
    conj (definedness a) (Option.map (fun db -> Smt.Implies (a, db)) (definedness b))
  | Smt.Or (a, b) -> conj (definedness a) (Option.map (fun db -> Smt.Or (a, db)) (definedness b))
  | Smt.App (m, [xs; i]) when m = list_nth_measure ->
    conj (all [xs; i]) (Some (Smt.And (Smt.Le (Smt.IntLit 0, i),
      Smt.Lt (i, Smt.App (list_len_measure, [xs])))))
  | Smt.Div (x, d) | Smt.Mod (x, d) -> conj (all [ x; d ]) (Some (Smt.Ne (d, Smt.IntLit 0)))
  | t -> all (Smt.children t)

(* [smt_of_r] is [smt_of]'s body, made to name its failure: [Error e] carries
   the innermost sub-expression that returned [None] in the [option] version —
   the leaf itself where reflection bottoms out (an opaque call, an unhandled
   operator, a resolver returning [None]), or, at a recursive arm, the CHILD's
   [Error] propagated unchanged rather than wrapped, so a failure three levels
   down still names the leaf, not each ancestor on the way up. [smt_of] is now
   this function with [Result.to_option] on the outside; the 18 existing
   callers, which want only the [option], are unchanged. *)
let rec smt_of_r_marked ?(term_decls = fun () -> []) ?(logical_binders = []) ?(vocab = true) ?(nonneg = []) ?(total_div = false) ~resolve_var
    ~resolve_measure
    ?(resolve_field = fun _ _ -> None)
    ?project_field
    ?(resolve_measure_app = fun _ _ -> None) ?(resolve_tester = fun _ _ -> None)
    ?(resolve_str_lit = fun _ -> None)
    ?(resolve_measure_call = fun _ _ _ -> None)
    (e : A.expr) : (Smt.term, A.expr) result =
  (* [nonneg]: atoms ([nonneg_atom_key]) an enclosing `&&` chain proves
     non-negative — the context the division arm's fast path consults.
     [total_div]: set by [smt_of_r] for a [bool_shaped] predicate, which it
     wraps in [definedness]; only then may a divisor be an arbitrary term. *)
  let r_in nonneg =
    smt_of_r_marked ~term_decls ~logical_binders ~vocab ~nonneg ~total_div ~resolve_var ~resolve_measure ~resolve_field
      ?project_field ~resolve_measure_app ~resolve_tester ~resolve_str_lit ~resolve_measure_call
  in
  let r = r_in nonneg in
  let b2 f a b =
    match r a, r b with
    | Ok x, Ok y -> Ok (f x y)
    | Error e, _ -> Error e
    | _, Error e -> Error e
  in
  match March_ast.Bounded_pred.opening e with
  | Some (projection, quantified, point) ->
    (match r quantified, r point with
     | Ok (Smt.Quant (universal, binder, _, guard, body) as bounded), Ok point ->
       let at = Smt.substitute binder point in
       (match universal, projection with
        | true, March_ast.Bounded_pred.Guard -> Ok (at guard)
        | true, Claim -> Ok (at body)
        | false, Witness ->
          let instance = Smt.And (at guard, at body) in
          Ok (match definedness bounded with
            | Some defined -> Smt.And (defined, instance)
            | None -> instance)
        | _ -> Error e)
     | Error why, _ | _, Error why -> Error why
     | _ -> Error e)
  | None ->
  match March_ast.Bounded_pred.view e with
  | Some q ->
    if !Reflect_state.active && not !Reflect_state.arm_on then Reflect_state.frontier_seen := true;
    let vocab = true in
    let r = smt_of_r_marked ~term_decls ~logical_binders ~vocab ~nonneg ~total_div ~resolve_var ~resolve_measure ~resolve_field
      ?project_field ~resolve_measure_app ~resolve_tester ~resolve_str_lit ~resolve_measure_call in
    let stem = Printf.sprintf "$quant$%d$%d" q.binder.span.start_line q.binder.span.start_col in
    let rec fresh n =
      let name = if n = 0 then stem else stem ^ "$" ^ string_of_int n in
      if List.mem name logical_binders then fresh (n + 1) else name in
    let name = fresh 0 in
    let variable = Smt.Const name in
    let inner x = if x = q.binder.txt then Some variable else resolve_var x in
    let inner_measure m x =
      if x <> q.binder.txt then resolve_measure m x
      else if m = "len" then Some (Smt.App (list_len_measure, [variable]))
      else if m = elts_measure then Some (Smt.App (list_elts_measure, [variable]))
      else if is_axiom_measure m then Some (Smt.App (m, [variable]))
      else None in
    let inner_field x f = if x = q.binder.txt then None else resolve_field x f in
    (* These two resolvers receive RAW argument expressions and resolve their
       names in the enclosing scope, where the binder is unknown (or names a
       different, free variable).  A binder-dependent call or tester would
       become one constant shared by every instance of the quantifier, so
       refuse it: the predicate is then skipped, never wrongly assumed. *)
    let mentions_binder e = March_ast.Bounded_pred.may_mention q.binder.txt e in
    let inner_measure_call m f cargs =
      if List.exists mentions_binder cargs then None else resolve_measure_call m f cargs in
    let inner_tester ctor arg = if mentions_binder arg then None else resolve_tester ctor arg in
    let body = smt_of_r_marked ~term_decls ~logical_binders:(name :: logical_binders) ~vocab ~nonneg:[] ~total_div:true ~resolve_var:inner
      ~resolve_measure:inner_measure ~resolve_field:inner_field ~resolve_measure_app ~resolve_tester:inner_tester
      ?project_field ~resolve_str_lit ~resolve_measure_call:inner_measure_call q.body in
    let domain = match q.domain with
      | March_ast.Bounded_pred.Range (lo, hi) ->
        (match r lo, r hi with
         | Ok lo, Ok hi -> Ok (Smt.SInt, Smt.And (Smt.Le (lo, variable), Smt.Lt (variable, hi)))
         | Error e, _ | _, Error e -> Error e)
      | March_ast.Bounded_pred.Elements set ->
        Result.map (fun s -> (Smt.set_unknown_elem, Smt.SetMem (variable, s))) (r set) in
    (match domain, body with
     | Ok (sort, guard), Ok body -> Ok (Smt.Quant (q.kind = March_ast.Bounded_pred.Forall, name, sort, guard, body))
     | Error e, _ | _, Error e -> Error e)
  | None -> match e with
  | A.EIf (c, t, f, _) ->
    (match r c, r t, r f with
     | Ok c, Ok t, Ok f -> Ok (Smt.Ite (c, t, f))
     | Error why, _, _ | _, Error why, _ | _, _, Error why -> Error why)
  | A.ELit (A.LitInt n, _) -> Ok (Smt.IntLit n)
  | A.ELit (A.LitBool b, _) -> Ok (Smt.BoolLit b)
  (* A record literal with no parameter to type it (`== { x: 1, y: n }`): the
     one record whose fields are exactly these names, when exactly one
     unambiguous record declares that set; any other literal declines.  A
     literal at a reflected call's record parameter is typed by the parameter
     (the reflected-call arm below).  The field terms' sorts are checked by
     the query's well-sortedness test like any other term's. *)
  | A.ERecord (fs, _) -> (
    let given = List.sort compare (List.map (fun ((n : A.name), _) -> n.A.txt) fs) in
    let cands =
      Hashtbl.fold
        (fun adt ctors acc ->
          match ctors with
          | [ ctor ] when (not (Hashtbl.mem ambiguous_adts adt)) && Hashtbl.mem ctor_field_names ctor
                          && Hashtbl.find_opt adt_arity adt |> Option.value ~default:0 = 0
                          && List.sort compare (Hashtbl.find ctor_field_names ctor) = given ->
            (adt, ctor) :: acc
          | _ -> acc)
        adt_ctors []
    in
    match cands with
    | [ (adt, ctor) ] when List.length (List.sort_uniq compare given) = List.length given ->
      let names = Hashtbl.find ctor_field_names ctor in
      let rec all = function
        | [] -> Ok []
        | n :: rest ->
          (match r (snd (List.find (fun ((m : A.name), _) -> m.A.txt = n) fs)) with
           | Ok t -> Result.map (fun ts -> t :: ts) (all rest)
           | Error e -> Error e)
      in
      Result.map (ctor_term adt ctor) (all names)
    | _ -> Error e)
  (* A zero-argument constant function IS its literal (see [const_fns]);
     `_ < size_x()` reflects exactly as `_ < 128` does. *)
  | A.EApp (A.EVar { A.txt = f; _ }, [], _) when is_const_fn f ->
    Ok (Hashtbl.find const_fns f)
  (* A float literal, and float arithmetic over literals ONLY, folded to one.
     A `+.` with a non-literal operand falls through to [None] here, which makes
     the enclosing predicate untranslatable — the documented skip for symbolic
     float arithmetic. [float_const_of] does not itself recurse through
     [smt_of_r], so a failure here is blamed on the whole arithmetic
     sub-expression [e], not some inner piece of it. *)
  | A.ELit (A.LitFloat _, _)
  | A.EApp (A.EVar { A.txt = "+." | "-." | "*." | "/."; _ }, [ _; _ ], _) ->
    (match float_const_of e with Some f -> (match float_lit_term f with Some t -> Ok t | None -> Error e) | None -> Error e)
  | A.EApp (A.EVar { A.txt = "negate"; _ }, [ a ], nsp) when !Reflect_state.negate_builtin_at nsp && float_const_of a <> None ->
    (match float_const_of e with Some f -> (match float_lit_term f with Some t -> Ok t | None -> Error e) | None -> Error e)
  (* A string literal reflects to its per-VC constant, when the caller supplies
     a table.  Callers that cannot model strings leave [resolve_str_lit] at its
     default and the literal stays untranslatable — i.e. skipped. *)
  | A.ELit (A.LitString s, _) -> (match resolve_str_lit s with Some t -> Ok t | None -> Error e)
  (* A measure application m(e): m(var) reflects to a consistent measure symbol;
     m(expr) is evaluated via resolve_measure_app (e.g. concrete_len for a list);
     len(list-literal) is computed concretely without needing resolve_measure_app. *)
  (* An abstract refinement of the function being checked: uninterpreted
     (design 2026-09-20 §2a).  Only inside its declaring definition —
     [current_abstracts] is empty everywhere else. *)
  | A.EApp (A.EVar { A.txt = p; _ }, (_ :: _ as args), _) when List.mem p !current_abstracts ->
    (* n-ary (multi-arg design §3a): one argument per position. *)
    let rec all = function
      | [] -> Ok []
      | a :: rest -> (match r a with Ok t -> Result.map (fun ts -> t :: ts) (all rest) | Error e -> Error e)
    in
    Result.map (fun ts -> Smt.App (abs_sym p, ts)) (all args)
  | A.EApp (A.EVar { A.txt = m0; _ }, [ a ], _)
    when is_measure_app m0 && (vocab || not (is_builtin_set_measure (measure_name m0))) ->
    (* One normalization point for BOTH sides: a path condition and a predicate
       are translated by this same function, so aliasing here is what makes
       `List.length(ys) > 0` and `len(_) > 0` land on the same SMT symbol. *)
    let m = measure_name m0 in
    (match a with
     | A.EVar { A.txt = x; _ } -> (match resolve_measure m x with Some t -> Ok t | None -> Error e)
     | _ ->
       (match if m = "len" then list_len a else None with
        | Some n -> Ok (Smt.IntLit n)
        | None ->
          (match r a with
           | Ok arg_term ->
             (* `elts` of a LITERAL list is the concrete set of its (reflected)
                heads, needing no resolver and no axiom; element sorts are
                settled later by [resolve_set_sorts]. *)
             (match if m = elts_measure then concrete_elts arg_term else None with
              | Some t -> Ok t
              | None ->
                (match resolve_measure_app m arg_term with Some t -> Ok t | None -> Error e))
           (* A measure over a CALL — `elts(Set.empty())` inside a substituted
              contract — is the caller's business: [resolve_measure_call] may
              stand the call up as a constant carrying its own contract. *)
           | Error _ when (match a with A.EApp (A.EVar _, _, _) -> true | _ -> false) ->
             (match a with
              | A.EApp (A.EVar { A.txt = f; _ }, cargs, _) ->
                (match resolve_measure_call m f cargs with Some t -> Ok t | None -> Error e)
              | _ -> Error e)
           | Error e2 -> Error e2)))
  (* ── The set vocabulary (specs/2026-09-13-set-refinements-design.md §3) ──
     Off under [~vocab:false] (program text; see [smt_of_r]).
     Predicate-only names, exactly like `len`: `member(x, s)`, `union(a, b)`,
     `inter(a, b)`, `diff(a, b)`, `subset(a, b)`, `singleton(x)` and the
     literal `empty`.  A set term's ELEMENT sort is left as the placeholder and
     unified per VC by [resolve_set_sorts], so no resolver here needs to know
     what a list holds. *)
  (* ── IEEE class tests (2026-11-15) ──
     `is_nan(x)`, `is_infinite(x)` and `is_finite(x)` are predicate words like
     `len`; the program builtins `float_is_nan(x)` and `float_is_infinite(x)`
     mean the same in a predicate and in program text.  `is_finite` is neither
     NaN nor an infinity, so `{Float | is_finite(_)}` rules out every value
     that compares false against itself or overflows. *)
  | A.EApp (A.EVar { A.txt = "is_nan"; _ }, [ x ], _) when vocab -> Result.map (fun t -> Smt.FpNaN t) (r x)
  | A.EApp (A.EVar { A.txt = "is_infinite"; _ }, [ x ], _) when vocab -> Result.map (fun t -> Smt.FpInf t) (r x)
  | A.EApp (A.EVar { A.txt = "is_finite"; _ }, [ x ], _) when vocab ->
    Result.map (fun t -> Smt.And (Smt.Not (Smt.FpNaN t), Smt.Not (Smt.FpInf t))) (r x)
  | A.EApp (A.EVar { A.txt = "float_is_nan"; _ }, [ x ], _) -> Result.map (fun t -> Smt.FpNaN t) (r x)
  | A.EApp (A.EVar { A.txt = "float_is_infinite"; _ }, [ x ], _) -> Result.map (fun t -> Smt.FpInf t) (r x)
  | A.EApp (A.EVar { A.txt = "nth"; _ }, [xs; i], _) when vocab ->
    b2 (fun xs i -> Smt.App (list_nth_measure, [xs; i])) xs i
  | A.EApp (A.EVar { A.txt = name; _ }, args, _)
    when (vocab && List.mem name multiset_vocabulary) || String.starts_with ~prefix:multiset_marker name ->
    (match Option.value ~default:name (marked_multiset_name name), args with
     | "multiset", [xs] ->
       (* A symbolic list gets its datatype sort in the structural pass.
          Literal lists can already be reduced on the first pass. *)
       if !Reflect_state.active && not !Reflect_state.arm_on then Reflect_state.frontier_seen := true;
       Result.map (fun v -> Smt.App (list_multiset_measure, [v])) (r xs)
     | "multiset_count", [bag; x] -> b2 (fun b x -> Smt.MultisetCount (b, x)) bag x
     | "multiset_add", [bag; x] -> b2 (fun b x -> Smt.MultisetAdd (b, x)) bag x
     | "multiset_sum", [a; b] -> b2 (fun a b -> Smt.MultisetSum (a, b)) a b
     | _ -> Error e)
  | A.EApp (A.EVar { A.txt = "member"; _ }, [ x; st ], _) when vocab -> b2 (fun x s -> Smt.SetMem (x, s)) x st
  | A.EApp (A.EVar { A.txt = "union"; _ }, [ a; b ], _) when vocab -> b2 (fun x y -> Smt.SetUnion (x, y)) a b
  | A.EApp (A.EVar { A.txt = "inter"; _ }, [ a; b ], _) when vocab -> b2 (fun x y -> Smt.SetInter (x, y)) a b
  | A.EApp (A.EVar { A.txt = "diff"; _ }, [ a; b ], _) when vocab -> b2 (fun x y -> Smt.SetDiff (x, y)) a b
  | A.EApp (A.EVar { A.txt = "subset"; _ }, [ a; b ], _) when vocab -> b2 (fun x y -> Smt.SetSub (x, y)) a b
  | A.EApp (A.EVar { A.txt = "card"; _ }, [ st ], _) when vocab ->
    Result.map (fun t -> Smt.SetCard (Smt.set_unknown_elem, t)) (r st)
  | A.EApp (A.EVar { A.txt = "singleton"; _ }, [ x ], _) when vocab ->
    Result.map (fun t -> Smt.SetSng (Smt.set_unknown_elem, t)) (r x)
  (* The empty-set literal exists only where [mark_set_empty] put it — a set
     position.  A bare `empty` falls through to the ordinary variable arm
     below, so a parameter or local of that name keeps its meaning. *)
  | A.EVar { A.txt; _ } when vocab && txt = set_empty_literal -> Ok (Smt.SetEmpty Smt.set_unknown_elem)
  (* A constructor tester `is_Ctor(e)`: reflects to the Z3 datatype tester
     ((_ is Ctor) e).  [resolve_tester] owns reflecting [e] into a term of the
     right datatype sort (and declaring/registering it); a context that cannot
     do that returns None and the predicate is skipped. *)
  | A.EApp (A.EVar { A.txt = m; _ }, [ arg ], sp)
    when ctor_of_tester m <> None
         && (vocab || sp = pattern_tester_span
             || not (Option.fold ~none:false ~some:(fun types -> Hashtbl.mem types sp) !call_type_map)) ->
    (match ctor_of_tester m with
     | Some ctor -> (
       match resolve_tester ctor arg with
       | Some t -> Ok t
       | None when !Reflect_state.active &&
                   (vocab || Option.fold ~none:false
                      ~some:(fun types -> not (Hashtbl.mem types sp)) !call_type_map) ->
         (* A reflected call has a known result datatype even in a predicate
            with no type-map entry at the call site. A lemma fact keeps its
            predicate span when it is used in a path. A typed program guard
            must keep the meaning of its own call. *)
         (match r arg with
          | Ok (Smt.App (sym, _) as t) ->
            let tag =
              Option.bind (Reflect_state.sig_of sym) (fun fs ->
                match fs.Reflect_state.fs_ret with
                | Smt.SParam _ ->
                  (* The argument resolvers may just have declared variables.
                     Read their sorts after reflecting the complete call. *)
                  Option.bind (reflected_result_sort (term_decls ()) t)
                    (fun srt -> tester_ctor ~srt ctor)
                | srt -> tester_ctor ~srt ctor)
            in
            (match tag with Some k -> Ok (Smt.IsCtor (k, t)) | None -> Error e)
          | _ -> Error e)
       | None -> Error e)
     | None -> Error e)
  | A.EVar { A.txt; _ } -> (match resolve_var txt with Some t -> Ok t | None -> Error e)
  (* Zero/multi-arity constructors: Nil → App("Nil",[]), Cons(h,t) → App("Cons",[h,t]).
     Only constructors registered in ctor_field_sorts are handled (builtins + user ADTs).
     [List.map] evaluates EVERY argument regardless of an earlier failure, matching
     [smt_of]'s side-effecting resolvers ([reflect_cache] et al.); the first [Error]
     found (left to right) is what's reported. *)
  | A.ECon ({ A.txt = ctor; _ }, args, sp) when is_source_ctor ctor ->
    let reflected = List.map r args in
    (match List.find_map (function Error e -> Some e | Ok _ -> None) reflected with
     | Some e -> Error e
     | None ->
       let ts = List.map (function Ok t -> t | Error _ -> assert false) reflected in
       (* The constructor by the expression's type (2026-11-02); a name no
          type pins to one datatype is not reflected. *)
       (match resolve_source_ctor ?adt:(tc_adt_at sp) ctor with
        | Some (adt, k) -> Ok (ctor_term adt k ts)
        | None -> Error e))
  (* A tuple literal: the tuple datatype's one constructor (S3 tuples).  The
     datatype is named by arity, so it needs no type at the site. *)
  | A.ETuple ((_ :: _ :: _ as xs), _) ->
    let reflected = List.map r xs in
    (match List.find_map (function Error e -> Some e | Ok _ -> None) reflected with
     | Some e -> Error e
     | None ->
       let n = List.length xs in
       Ok (ctor_term (tuple_adt n) (tuple_ctor n) (List.map (function Ok t -> t | Error _ -> assert false) reflected)))
  (* s.count uses the scope's record binder. A caller that knows the sort
     of compound terms can also supply a selector for a nested receiver. *)
  | A.EField (A.EVar { A.txt = x; _ }, { A.txt = fname; _ }, _) ->
    (match resolve_field x fname with Some t -> Ok t | None -> Error e)
  | A.EField (receiver, { A.txt = name; _ }, _) ->
    (match project_field with
     | None -> Error e
     | Some project ->
       match r receiver with
       | Ok t -> (match project t name with Some field -> Ok field | None -> Error e)
       | Error _ as error -> error)
  | A.EApp (A.EVar { A.txt = "&&"; _ }, [ a; b ], _) ->
    let facts = List.concat_map nonneg_facts_of_conjunct (conjuncts_of e) in
    if facts = [] then b2 (fun x y -> Smt.And (x, y)) a b
    else
      let r' = r_in (facts @ nonneg) in
      (match r' a, r' b with
       | Ok x, Ok y -> Ok (Smt.And (x, y))
       | Error e, _ | _, Error e -> Error e)
  | A.EApp (A.EVar { A.txt = "||"; _ }, [ a; b ], _) -> b2 (fun x y -> Smt.Or (x, y)) a b
  | A.EApp (A.EVar { A.txt = "not"; _ }, [ a ], _) -> Result.map (fun x -> Smt.Not x) (r a)
  | A.EApp (A.EVar { A.txt = ">="; _ }, [ a; b ], _) -> b2 (fun x y -> Smt.Ge (x, y)) a b
  | A.EApp (A.EVar { A.txt = "<="; _ }, [ a; b ], _) -> b2 (fun x y -> Smt.Le (x, y)) a b
  | A.EApp (A.EVar { A.txt = ">"; _ }, [ a; b ], _) -> b2 (fun x y -> Smt.Gt (x, y)) a b
  | A.EApp (A.EVar { A.txt = "<"; _ }, [ a; b ], _) -> b2 (fun x y -> Smt.Lt (x, y)) a b
  | A.EApp (A.EVar { A.txt = "=="; _ }, [ a; b ], _) -> b2 (fun x y -> Smt.Eq (x, y)) a b
  | A.EApp (A.EVar { A.txt = "!="; _ }, [ a; b ], _) -> b2 (fun x y -> Smt.Ne (x, y)) a b
  | A.EApp (A.EVar { A.txt = "+"; _ }, [ a; b ], _) -> b2 (fun x y -> Smt.Add (x, y)) a b
  | A.EApp (A.EVar { A.txt = "-"; _ }, [ a; b ], _) -> b2 (fun x y -> Smt.Sub (x, y)) a b
  | A.EApp (A.EVar { A.txt = "negate"; _ }, [ a ], nsp) when !Reflect_state.negate_builtin_at nsp -> Result.map (fun x -> Smt.Neg x) (r a)
  (* A literal factor still reflects as [MulLit], which keeps the query in
     LIA where z3 is complete and fast.  Two non-literal factors reflect as a
     general [Smt.Mul] rather than failing: refusing them was never a safety
     measure — `{v : Int | v * v > 0}` is exactly `v != 0` over the integers
     and z3 decides it instantly — it only turned a decidable predicate into
     an `unreflectable-predicate` skip.  Where z3 cannot decide a non-linear
     goal the answer is `unknown`, which is already not-proved, and
     [Undecided.diagnose] names it [Nonlinear_goal] rather than leaving it in
     the residual bucket.  [Division_safety] has reflected general products
     this way since it shipped; this is the predicate translator catching up. *)
  | A.EApp (A.EVar { A.txt = "*"; _ }, [ a; b ], _) ->
    (match a, b with
     | A.ELit (A.LitInt k, _), _ -> Result.map (fun y -> Smt.MulLit (k, y)) (r b)
     | _, A.ELit (A.LitInt k, _) -> Result.map (fun x -> Smt.MulLit (k, x)) (r a)
     | _ -> b2 (fun x y -> Smt.Mul (x, y)) a b)
  (* Integer `/` and `%` with March's truncating semantics
     ([truncating_division]; the derivation is in the header above).  A
     non-literal divisor is admitted inside a Boolean predicate ([total_div],
     whose [definedness] conjunct [smt_of_r] adds) or when it is
     syntactically positive; otherwise the division node itself is the
     failing leaf. *)
  | A.EApp (A.EVar { A.txt = ("/" | "%") as op; _ }, [ a; d ], _) ->
    let lit = nonzero_int_literal d in
    if lit = None && (not total_div) && not (known_pos ~vocab nonneg d) then Error e
    else
      (match r a with
       | Error e -> Error e
       | Ok x ->
         let divisor =
           match lit with
           | Some k -> Ok (`Lit k)
           | None -> Result.map (fun t -> `Term t) (r d)
         in
         Result.map
           (truncating_division ~op ~nonneg_dividend:(known_nonneg ~vocab nonneg a) x)
           divisor)
  (* A call of a REFLECTED function (reflection §3.7): its logic symbol,
     resolved by identity at its site ([Reflect_state.resolve_site]), never by a vocabulary
     spelling (those arms come first).  Stage 1 is today's translator, so
     there the arm only notes that stage 2 has a frontier and fails exactly
     as the fallback below does. *)
  | A.EApp (A.EVar _, args, csp)
    when !Reflect_state.active && Reflect_state.resolve_site ~args csp <> None ->
    if not !Reflect_state.arm_on then begin
      Reflect_state.frontier_seen := true;
      Error e
    end
    else
      let sym = Option.get (Reflect_state.resolve_site csp) in
      let args = Reflect_state.args_at csp args in
      let psorts = match Reflect_state.sig_of sym with Some s -> s.Reflect_state.fs_params | None -> [] in
      if List.length args <> List.length psorts then Error e
      else
        (* A construction filling a parameter of a known datatype is that
           datatype's constructor, though another declares the name too
           (`Reply`, also `Channel.HandleResult`'s): no other reading of the
           call is well-typed.  Never through a conflated short name. *)
        let rec all = function
          | [] -> Ok []
          | a :: rest -> (match a with Ok t -> Result.map (fun ts -> t :: ts) (all rest) | Error e -> Error e)
        and arg a p =
          match a, p with
          | A.ECon ({ A.txt = c; _ }, fargs, _), Smt.SData (adt, _)
            when (not (Hashtbl.mem ambiguous_adts adt)) && ctor_of_adt adt c <> None ->
            Result.map (ctor_term adt (Option.get (ctor_of_adt adt c))) (all (List.map r fargs))
          (* A tuple literal at a tuple parameter, a record literal naming
             every field at a record parameter: the datatype's constructor. *)
          | A.ETuple ((_ :: _ :: _ as xs), _), Smt.SData (adt, _)
            when adt = Printf.sprintf "$Tup%d" (List.length xs) ->
            Result.map (ctor_term adt (tuple_ctor (List.length xs))) (all (List.map r xs))
          | A.ERecord (fs, _), Smt.SData (adt, _) when not (Hashtbl.mem ambiguous_adts adt) -> (
            match Hashtbl.find_opt adt_ctors adt with
            | Some [ ctor ] when Hashtbl.mem ctor_field_names ctor ->
              let names = Hashtbl.find ctor_field_names ctor in
              let given = List.map (fun ((n : A.name), _) -> n.A.txt) fs in
              if List.sort compare given <> List.sort compare names then r a
              else
                Result.map (ctor_term adt ctor)
                  (all (List.map (fun n -> r (snd (List.find (fun ((m : A.name), _) -> m.A.txt = n) fs))) names))
            | _ -> r a)
          (* A function named as a value in a lemma: its constant
             ([Reflect_state.fn_value_term]). *)
          | A.EVar x, _ when !Reflect_state.fn_value_term x.A.span <> None ->
            Ok (Option.get (!Reflect_state.fn_value_term x.A.span))
          | _ -> r a
        in
        Result.bind (all (List.map2 arg args psorts)) (fun ts ->
          (* An Int builtin called directly: its arithmetic, not a symbol. *)
          match Reflect_state.int_op_of_sym sym with
          | Some (("int_div" | "int_mod") as op) -> (
            (* The operators under another name; here only by a constant. *)
            match ts with
            | [ x; d ] -> (
              match Reflect_state.const d with
              | Some k when k <> 0 ->
                Ok (truncating_division ~op:(if op = "int_div" then "/" else "%") ~nonneg_dividend:false x (`Lit k))
              | _ -> Error e)
            | _ -> Error e)
          | Some op -> (match Reflect_state.int_term op ts with Some t -> Ok t | None -> Error e)
          | None -> Ok (Smt.App (sym, ts)))
  | _ -> Error e

(* Every predicate and guard is marked once, here at the entry, so the
   recursion only ever sees [set_empty_literal] in set positions.

   [~vocab:false] is for PROGRAM TEXT — a path condition, i.e. an `if`/`cond`
   guard or a match-arm guard.  The set vocabulary (`elts`, `keys`, `member`,
   `union`, …) is logic: body code cannot call it, so a guard spelling one of
   those names is necessarily a call to the program's OWN function of that
   name (`fn keys(r)`, `fn member(xs, x)`), and reading it as a set term
   asserted a fact about the wrong thing — or, as `keys(r) == []` did, made
   the element sorts clash and skipped the whole call, hiding a definite
   violation.  So a guard's vocabulary names reflect as the opaque calls they
   are (and `empty` stays a variable).  Only the guard's own syntax is
   affected: a resolver callback that reflects a callee's CONTRACT (a
   `Set.contains` guard's promise) calls back in with the default. *)
let smt_of_r ?term_decls ?(vocab = true) ~resolve_var ~resolve_measure ?(resolve_field = fun _ _ -> None)
    ?project_field
    ?(resolve_measure_app = fun _ _ -> None) ?(resolve_tester = fun _ _ -> None)
    ?(resolve_str_lit = fun _ -> None)
    ?(resolve_measure_call = fun _ _ _ -> None)
    (e : A.expr) : (Smt.term, A.expr) result =
  let total_div = bool_shaped e in
  let reflected =
    smt_of_r_marked ?term_decls ~vocab ~total_div ~resolve_var ~resolve_measure ~resolve_field ?project_field
      ~resolve_measure_app ~resolve_tester ~resolve_str_lit ~resolve_measure_call
      (if vocab then mark_set_empty e else e)
  in
  (* A Boolean predicate that divides by a non-literal is true exactly where
     it is defined AND its reflection holds (see [definedness]).  Without a
     non-literal division the term is returned untouched, so every query
     that reflected before this existed keeps its exact text (and cache key). *)
  if not total_div then reflected
  else
    Result.map
      (fun t -> match definedness t with None -> t | Some def -> Smt.And (def, t))
      reflected

let smt_of ?term_decls ?(vocab = true) ~resolve_var ~resolve_measure ?(resolve_field = fun _ _ -> None)
    ?project_field
    ?(resolve_measure_app = fun _ _ -> None) ?(resolve_tester = fun _ _ -> None)
    ?(resolve_str_lit = fun _ -> None)
    ?(resolve_measure_call = fun _ _ _ -> None)
    (e : A.expr) : Smt.term option =
  Result.to_option
    (smt_of_r ?term_decls ~vocab ~resolve_var ~resolve_measure ~resolve_field ?project_field ~resolve_measure_app
       ~resolve_tester ~resolve_str_lit ~resolve_measure_call e)

(* =================================================================
   §8  Rendering: predicates, models, counterexamples
   ================================================================= *)

(* User-facing infix rendering of a predicate (best-effort). *)
(* An impl method's copy for an interface law (`__law_<method>__<impl>`,
   [March_desugar.Interface_laws]) reads back as the method's own name. *)
let law_method_display (s : string) : string =
  let p = "__law_" in
  if String.starts_with ~prefix:p s then
    let rest = String.sub s (String.length p) (String.length s - String.length p) in
    let n = String.length rest in
    let rec cut i = if i + 1 >= n then rest else if rest.[i] = '_' && rest.[i + 1] = '_' then String.sub rest 0 i else cut (i + 1) in
    cut 0
  else s

(* The levels follow parser.mly's expr_or through expr_field. Comparisons
   are non-associative; every other binary level associates to the left. *)
let pred_infix_precedence = function
  | "||" -> Some 1
  | "&&" -> Some 2
  | ">=" | "<=" | ">" | "<" | "==" | "!=" -> Some 3
  | "+" | "-" | "+." | "-." -> Some 4
  | "*" | "/" | "%" | "*." | "/." -> Some 5
  | _ -> None

let rec pred_precedence = function
  | A.EIf _ -> 0
  | A.ERefineMsg (inner, _, _) -> pred_precedence inner
  | A.EApp (A.EVar { A.txt = op; _ }, [ _; _ ], _) ->
    Option.value (pred_infix_precedence op) ~default:7
  | A.EApp (A.EVar { A.txt = "not"; _ }, [ _ ], _) -> 6
  | A.EApp (A.EVar { A.txt = "negate"; _ }, [ _ ], sp)
    when !Reflect_state.negate_builtin_at sp -> 6
  | A.EApp _ -> 7
  | A.EField _ -> 8
  | _ -> 9

(* `M.N.f` as the parser leaves a qualified name: field accesses on a
   nullary constructor that names the module. *)
let rec qualified_head (e : A.expr) : string option =
  match e with
  | A.ECon ({ A.txt = m; _ }, [], _) -> Some m
  | A.EField (inner, { A.txt = f; _ }, _) -> Option.map (fun p -> p ^ "." ^ f) (qualified_head inner)
  | _ -> None

let rec pred_str (e : A.expr) : string = pred_str_prec 0 e
and pred_str_prec context (e : A.expr) : string =
  let precedence = if March_ast.Bounded_pred.view e <> None then 0 else pred_precedence e in
  let binop op a b =
    (* Even associative operators retain right-nested grouping: the report
       should reparse to the original tree, not merely an equivalent one. *)
    let left_context = if precedence = 3 then precedence + 1 else precedence in
    pred_str_prec left_context a ^ " " ^ op ^ " " ^ pred_str_prec (precedence + 1) b
  in
  let rendered = match March_ast.Bounded_pred.opening e with
  | Some (March_ast.Bounded_pred.Claim, q, _) ->
    (match March_ast.Bounded_pred.view q with Some q -> pred_str q.body | None -> pred_str q)
  | Some (March_ast.Bounded_pred.Guard, q, _) -> pred_str q
  | Some (March_ast.Bounded_pred.Witness, q, point) -> pred_str q ^ " with witness " ^ pred_str point
  | None -> match March_ast.Bounded_pred.view e with
  | Some q ->
    let domain = match q.domain with
      | March_ast.Bounded_pred.Range (lo, hi) -> pred_str lo ^ ".." ^ pred_str hi
      | March_ast.Bounded_pred.Elements set -> pred_str set in
    (if q.kind = March_ast.Bounded_pred.Forall then "forall " else "exists ")
    ^ q.binder.txt ^ " in " ^ domain ^ ", " ^ pred_str q.body
  | None -> match e with
  (* Only an undesugared predicate still carries an author message
     ([March_ast.Refine_msg]); the text is the conjunct's alone, so
     [Refine_audit.desugar_dropped] matches it against the desugared copy. *)
  | A.EIf (c, t, f, _) -> "if " ^ pred_str c ^ " do " ^ pred_str t ^ " else " ^ pred_str f ^ " end"
  | A.ERefineMsg (inner, _, _) -> pred_str inner
  | A.ELit (A.LitInt n, _) -> string_of_int n
  | A.ELit (A.LitBool b, _) -> if b then "true" else "false"
  (* `%h`-free rendering that always keeps the point, so `{Float | _ != 0.0}`
     reads back as it was written rather than as `<predicate>`. *)
  | A.ELit (A.LitFloat f, _) ->
    let s = Printf.sprintf "%.12g" f in
    if String.exists (fun c -> c = '.' || c = 'e' || c = 'E') s then s else s ^ ".0"
  (* Embedded tabs and newlines must not split a site report row. *)
  | A.ELit (A.LitString s, _) -> March_format.Format.quote_string s
  (* Rendering keeps the name AS WRITTEN — an aliased `List.length(_)` reads
     back as `List.length(_)`, not as the `len` it was normalized to. *)
  | A.EApp (A.EVar { A.txt = m; _ }, [ a ], _) when is_measure_app m || ctor_of_tester m <> None ->
    m ^ "(" ^ pred_str a ^ ")"
  | A.ECon ({ A.txt = ctor; _ }, [], _) -> ctor
  | A.ECon ({ A.txt = ctor; _ }, args, _) ->
    ctor ^ "(" ^ String.concat ", " (List.map pred_str args) ^ ")"
  | A.EVar { A.txt; _ } ->
    if txt = set_empty_literal then "empty"
    else
      (match String.index_opt txt '$' with
       | Some i when String.starts_with ~prefix:"$forall$" (String.sub txt i (String.length txt - i)) ->
         String.sub txt 0 i
       | _ -> law_method_display txt)
  | A.EField (recv, { A.txt = fname; _ }, _) -> pred_str_prec 8 recv ^ "." ^ fname
  | A.EApp (A.EVar { A.txt = ("&&" | "||" | ">=" | "<=" | ">" | "<" | "==" | "!="
                             | "+" | "-" | "*" | "/" | "%" | "+." | "-." | "*." | "/.") as op; _ },
            [ a; b ], _) ->
    binop op a b
  | A.EApp (A.EVar { A.txt = "not"; _ }, [ a ], _) -> "!" ^ pred_str_prec 6 a
  | A.EApp (A.EVar { A.txt = "negate"; _ }, [ a ], nsp) when !Reflect_state.negate_builtin_at nsp ->
    let operand = pred_str_prec 6 a in
    (* Adjacent minus signs would begin a line comment. *)
    "-" ^ (if String.starts_with ~prefix:"-" operand then "(" ^ operand ^ ")" else operand)
  | A.EApp (A.EVar { A.txt = name; _ }, args, _) when marked_multiset_name name <> None ->
    Option.get (marked_multiset_name name) ^ "(" ^ String.concat ", " (List.map pred_str args) ^ ")"
  (* Any other application of a plain IDENTIFIER — an unrecognised predicate
     such as `is_prime(_)`.  It reflects to nothing, so it is exactly the case
     `cap verified` reports, and rendering it `<predicate>` would name the
     obligation in a way the user cannot match against their own source.
     Restricted to identifier heads so operator spellings keep the infix
     rendering the arms above give them. *)
  | A.EApp (A.EVar { A.txt = f; _ }, args, _)
    when f <> ""
         && (match f.[0] with 'a' .. 'z' | 'A' .. 'Z' | '_' -> true | _ -> false) ->
    law_method_display f ^ "(" ^ String.concat ", " (List.map pred_str args) ^ ")"
  (* A module-qualified call in an UNDESUGARED predicate: `Option.is_some(x)`
     is still `EApp (EField (ECon "Option", "is_some"), …)` there, and reads
     back as the desugared copy does (`EVar "Option.is_some"`, the arm
     above).  The coverage audit matches the two texts; rendering this one
     `<predicate>` made every lemma whose theorem calls another module an
     "unenforced" refinement (todo
     2026-11-15-refine-checker-gaps-from-stdlib-laws, item 6). *)
  | A.EApp ((A.EField _ as head), args, _) when qualified_head head <> None ->
    Option.get (qualified_head head) ^ "(" ^ String.concat ", " (List.map pred_str args) ^ ")"
  | A.ETuple ([], _) -> "()"
  | A.ETuple (xs, _) -> "(" ^ String.concat ", " (List.map pred_str xs) ^ ")"
  (* A record literal, as written (field order kept). *)
  | A.ERecord (fs, _) ->
    "{ " ^ String.concat ", " (List.map (fun ((n : A.name), v) -> n.A.txt ^ ": " ^ pred_str v) fs) ^ " }"
  | _ -> "<predicate>" in
  if precedence < context then "(" ^ rendered ^ ")" else rendered

(* Why a `/`/`%` leaf did not reflect, for the `unreflectable-predicate`
   detail and the definition-site warning; [None] for any other leaf.  Since
   general truncation landed only one reason is left: a non-literal divisor
   outside a Boolean predicate that is not syntactically positive. *)
let division_outside_fragment_hint (e : A.expr) : string option =
  match e with
  | A.EApp (A.EVar { A.txt = ("/" | "%") as op; _ }, [ _; d ], _) ->
    Some
      (Printf.sprintf
         "`%s` by a divisor that is not a non-zero integer literal is translated only \
          inside a comparison, or a `&&`/`||`/`not` of comparisons, where a zero divisor \
          makes the predicate false (March's `%s` panics there); elsewhere the divisor \
          must be syntactically positive, and `%s` is not"
         op op (pred_str d))
  | _ -> None

(* Split a rendered S-expression string into its top-level tokens,
   respecting nested parentheses.  "1 (as nil (List Int))" → ["1";"(as nil (List Int))"] *)
let sexp_tokens (s : string) : string list =
  let n = String.length s in
  let depth = ref 0 in
  let start = ref 0 in
  let acc = ref [] in
  for i = 0 to n - 1 do
    (match s.[i] with
     | '(' -> incr depth
     | ')' -> decr depth
     | ' ' when !depth = 0 ->
       if i > !start then
         acc := String.sub s !start (i - !start) :: !acc;
       start := i + 1
     | _ -> ())
  done;
  if !start < n then acc := String.sub s !start (n - !start) :: !acc;
  List.rev !acc

(* Pretty-print an SMT value string for human-readable counterexamples.
   "(RawRecord 1)" → "{ count: 1 }" when ctor_field_names["RawRecord"] = ["count"].
   "(as nil ...)" → "[]".  Falls back to the raw string for unknown shapes. *)
let rec pretty_smt_value (v : string) : string =
  let n = String.length v in
  (* A SET model is a `store` chain over an all-false constant array:
       ((as const (Array Int Bool)) false)                -> {}
       (store ((as const (Array Int Bool)) false) 4 true) -> {4}
     Anything else in array shape (a lambda, an `as-array`) stays raw. *)
  (* Two spellings reach here depending on the z3 version, and both must
     render: z3 4.16 prints a finite set as a `store` chain over an all-false
     constant array, while z3 4.8 (the version Ubuntu 24.04 ships, and hence
     CI) prints the same set as a membership lambda,
     `(lambda ((x!1 Int)) (or (= x!1 4) (= x!1 5)))`.  A co-finite or
     otherwise unrecognised array stays raw.  Elements are kept in the order
     they are added, a later `store` overriding an earlier one. *)
  let parens (t : string) : string option =
    let m = String.length t in
    if m >= 2 && t.[0] = '(' && t.[m - 1] = ')' then Some (String.sub t 1 (m - 2)) else None
  in
  (* The base constant's value (a co-finite set sits on an all-TRUE array)
     and the stores over it, in order. *)
  let rec store_chain (t : string) : (bool * (string * bool) list) option =
    match parens t with
    | None -> None
    | Some inner ->
      match sexp_tokens inner with
      | [ c; ("true" | "false" as b) ] when String.length c > 8 && String.sub c 0 8 = "(as cons" ->
        Some (b = "true", [])
      | [ "store"; rest; x; ("true" | "false" as b) ] ->
        Option.map (fun (base, ops) -> (base, ops @ [ (x, b = "true") ])) (store_chain rest)
      | _ -> None
  in
  let rec lambda_members (var : string) (body : string) : string list option =
    if body = "false" then Some []
    else
      match parens body with
      | None -> None
      | Some inner ->
        match sexp_tokens inner with
        | [ "="; a; b ] when a = var -> Some [ b ]
        | [ "="; a; b ] when b = var -> Some [ a ]
        | "or" :: disjuncts ->
          List.fold_left
            (fun acc d ->
              match acc, lambda_members var d with
              | Some xs, Some ys -> Some (xs @ ys)
              | _ -> None)
            (Some []) disjuncts
        | _ -> None
  in
  let set_elems (t : string) : string list option =
    let add xs x = if List.mem x xs then xs else xs @ [ x ] in
    match store_chain t with
    | Some (false, ops) ->
      Some
        (List.fold_left
           (fun xs (x, present) ->
             let x = pretty_smt_value x in
             if present then add xs x else List.filter (( <> ) x) xs)
           [] ops)
    | Some (true, _) -> None
    | None ->
      match Option.map sexp_tokens (parens t) with
      | Some [ "lambda"; binders; body ] ->
        (match Option.map sexp_tokens (parens binders) with
         | Some [ binder ] ->
           (match Option.map sexp_tokens (parens binder) with
            | Some [ var; _sort ] ->
              Option.map
                (fun xs -> List.fold_left add [] (List.map pretty_smt_value xs))
                (lambda_members var body)
            | _ -> None)
         | _ -> None)
      | _ -> None
  in
  match set_elems v with
  | Some xs -> "{" ^ String.concat ", " xs ^ "}"
  | None ->
  (* A co-finite set: every value, less the ones stored false. *)
  match store_chain v with
  | Some (true, ops) ->
    let missing =
      List.fold_left
        (fun xs (x, present) ->
          let x = pretty_smt_value x in
          if present then List.filter (( <> ) x) xs else if List.mem x xs then xs else xs @ [ x ])
        [] ops
    in
    if missing = [] then "{every value}"
    else "{every value except " ^ String.concat ", " missing ^ "}"
  | _ ->
  (* z3 4.8's spelling of the full set. *)
  match Option.map sexp_tokens (parens v) with
  | Some [ "lambda"; _; "true" ] -> "{every value}"
  | _ ->
  if n >= 2 && v.[0] = '(' && v.[n - 1] = ')' then begin
    let inner = String.sub v 1 (n - 2) in
    match sexp_tokens inner with
    | "as" :: "nil" :: _ -> "[]"
    (* SMT-LIB writes a negative integer as `(- 1)`; show it as `-1`. *)
    | [ "-"; n ] when n <> "" && String.for_all (fun c -> c >= '0' && c <= '9') n -> "-" ^ n
    | ctor :: args ->
      (match Hashtbl.find_opt ctor_field_names ctor with
       | Some fields when List.length fields = List.length args ->
         "{ " ^ String.concat ", "
           (List.map2 (fun f a -> f ^ ": " ^ pretty_smt_value a) fields args) ^ " }"
       | _ -> unqualify_ctors v)
    | _ -> unqualify_ctors v
  end else unqualify_ctors v

(* True for the "ret<N>" suffix of a propagated-postcondition constant. *)
let is_ret_suffix (s : string) : bool =
  let tagged tag =
    let k = String.length tag in
    String.length s > k
    && String.sub s 0 k = tag
    && String.for_all (fun c -> c >= '0' && c <= '9') (String.sub s k (String.length s - k))
  in
  (* `ret<N>` (a scalar result), `set<N>` (a result's element set) and
     `dt<N>` (a datatype result) are all "what this call can return". *)
  tagged "ret" || tagged "set" || tagged "dt" || tagged "len"

(* Render one model entry.  Internal SMT constants use `$` to join a symbol to
   its subject:
     - a measure application, "len$xs"        -> "len(xs) = 3"
     - a propagated call result, "f$ret1"     -> "f() can return -1"   (the
       `ret1` part is an internal freshness tag, NOT an argument — rendering
       it as "f(ret1)" reads as a call to `f` with a variable named `ret1`).
       The model gives a WITNESS satisfying f's postcondition, not a claim
       about what f actually returns, so the phrasing must not assert fact.
   Anything else prints as "k = v". *)
let render_model_entry (k, v) : string =
  let v' = pretty_smt_value v in
  (* A fresh entry constant of element subtyping (`$elem_<j>_<binder>`,
     [Refine_check.entry_implies]): the binder the declarations spell for
     slot [j], or the slot's position. *)
  let elem_const =
    let pre = "$elem_" in
    let lp = String.length pre in
    if String.length k > lp && String.sub k 0 lp = pre then
      let rest = String.sub k lp (String.length k - lp) in
      match String.index_opt rest '_' with
      | Some i when i > 0 && String.for_all (fun c -> c >= '0' && c <= '9') (String.sub rest 0 i) ->
        Some (String.sub rest (i + 1) (String.length rest - i - 1))
      | None when rest <> "" && String.for_all (fun c -> c >= '0' && c <= '9') rest ->
        Some (Printf.sprintf "(slot %d)" (int_of_string rest + 1))
      | _ -> None
    else None
  in
  match elem_const with
  | Some name -> Printf.sprintf "%s = %s" name v'
  | None ->
  match String.index_opt k '$' with
  | Some i ->
    let head = String.sub k 0 i in
    let tail = String.sub k (i + 1) (String.length k - i - 1) in
    if is_ret_suffix tail && String.length tail > 3 && String.sub tail 0 3 = "len" then
      (* `f$len1`: the built-in length of what `f` returns. *)
      Printf.sprintf "len(%s()) can be %s" head v'
    else if is_ret_suffix tail then Printf.sprintf "%s() can return %s" head v'
    else Printf.sprintf "%s(%s) = %s" head tail v'
  | None -> Printf.sprintf "%s = %s" k v'

(* Drop model entries whose value is an uninterpreted-sort witness such as
   `Str!val!0`.  Z3 invents those names for elements of a sort it knows nothing
   about; printing one tells the reader nothing about their program and reads
   like internal noise.  The useful facts about a string (its length) come
   through as ordinary `(len c)` entries and survive this filter. *)
let is_opaque_witness (v : string) : bool =
  match String.index_opt v '!' with
  | None -> false
  | Some i ->
    let rest = String.sub v i (String.length v - i) in
    String.length rest > 5 && String.sub rest 0 5 = "!val!"

(* A stage-2 unfolding's assumption literal (`|$ru_0:L.f|`, see
   [Refine.stage2_literal_prefix]) is solver bookkeeping, not a program value. *)
let is_stage2_literal (k : string) : bool =
  let bare = String.sub Refine.stage2_literal_prefix 1 (String.length Refine.stage2_literal_prefix - 1) in
  String.starts_with ~prefix:Refine.stage2_literal_prefix k || String.starts_with ~prefix:bare k

(* The bindings every counterexample shows, ordered by constant name (byte
   order; a model names each constant once).  z3 lists a model in an order
   that follows the shared solver's history, so the same query printed its
   bindings differently after a warm or a cold VC cache; sorted, the text
   depends on the query alone.  A variable precedes its derived entries
   (`n` before `n$in`, shown `n(in)`). *)
let visible_model (model : (string * string) list) : (string * string) list =
  List.filter (fun (k, v) -> not (is_opaque_witness v || is_stage2_literal k || Reflect_state.is_fn_const_name k)) model
  |> List.stable_sort (fun (a, _) (b, _) -> String.compare a b)

(* Inline counterexample suffix for call-site errors (e.g. precondition checks).
   Returns "" when the model is empty. *)
let format_cx (model : (string * string) list) : string =
  let model = visible_model model in
  if model = [] then ""
  else " (e.g. " ^ String.concat ", " (List.map render_model_entry model) ^ ")"

(* Multi-line counterexample block for return-type constraint errors. Returns "" when empty. *)
let cx_block (model : (string * string) list) : string =
  let model = visible_model model in
  if model = [] then ""
  else
    "\n\nA counterexample was found:\n\n    " ^
    String.concat "\n    " (List.map render_model_entry model)

let model_of = function Refine.Refuted m -> m | _ -> []

(* =================================================================
   §9  Scope — the refined bindings in scope
   ================================================================= *)

(* ── Scope of refined locals/params: name -> (binder, predicate) ─────────── *)
type scope = (string * (string * A.expr * string option)) list

let proof_source_facts (sc : scope) path =
  let rendered e = match pred_str e with "<predicate>" -> None | s -> Some s in
  let bindings = List.filter_map (fun (name, (binder, predicate, _)) ->
    Option.map (fun s -> Printf.sprintf "%s satisfies {%s | %s}" name binder s) (rendered predicate)) sc in
  let guards = List.rev path |> List.filter_map (fun (e, negative) ->
    Option.map (fun s -> if negative then "!(" ^ s ^ ")" else s) (rendered e)) in
  List.sort_uniq String.compare (bindings @ guards)

(* A refined PARAMETER, for the call-site check: `Int` (no sort), `String`
   ([str_sort], reflected as an opaque `Str` constant), or any registered ADT —
   applied or not, so `{Option(Int) | is_Some(_)}` counts — carrying that ADT's
   SMT sort name.  Deliberately wider than [refined_scope_ty] on the ADT side:
   an ADT refinement is a fact the call site can discharge from a constructor
   literal or a `match` narrowing, but it is not (yet) something the checker
   carries through a local binding.

   RECORDS need no clause of their own: a record type IS a registered
   1-constructor ADT, so [is_adt_base] already admits `{v : Config | v.port >=
   1}` and hands back the same `M_Config` sort name the record path in
   [check_call] keys on (see [is_record_sort]). *)
(* A linearity wrapper is transparent to a VALUE's refinement: `linear {Int |
   _ > 0}` promises `_ > 0` of the same Int.  Every extractor below strips it
   first (plan phase 4); before that a refinement under `linear` parsed,
   typechecked, and obliged nobody. *)
let rec unlinear : A.ty -> A.ty = function
  | A.TyLinear (_, t) -> unlinear t
  | t -> t

let refined_param_ty : A.ty option -> (string * A.expr * string option) option = fun t ->
  match Option.map unlinear t with
  | Some (A.TyRefine (base, binder, pred)) when is_int_base base ->
    Some (binder_name binder, pred, None)
  | Some (A.TyRefine (base, binder, pred)) when is_string_base base ->
    Some (binder_name binder, pred, Some str_sort)
  | Some (A.TyRefine (base, binder, pred)) when is_bool_base base ->
    Some (binder_name binder, pred, Some bool_sort)
  | Some (A.TyRefine (base, binder, pred)) when is_float_base base ->
    Some (binder_name binder, pred, Some float_sort)
  | Some (A.TyRefine ((A.TyCon ({ A.txt = name; _ }, targs) as base), binder, pred))
    when is_adt_base base ->
    Some (binder_name binder, pred, Some (adt_sort_name ~arity:(List.length targs) name))
  (* A tuple (S3): the tuple datatype, named by [tuple_adt] so it is
     registered before any query declares a constant at it. *)
  | Some (A.TyRefine (A.TyTuple (_ :: _ :: _ as ts), binder, pred)) ->
    Some (binder_name binder, pred, Some (tuple_adt (List.length ts)))
  | _ -> None

let input_only_forall binder pred =
  let module Q = March_ast.Bounded_pred in
  Q.forall_view pred <> None && not (Q.may_mention binder pred || Q.may_mention "_" pred)

(* A function's declared RETURN refinement together with the SMT sort of the
   returned value: [None] sort for an Int return (Tier 0 / Tier 1, unchanged),
   [Some "M_…"] for a value at a registered ADT sort.

   The ADT arm is what Tier 2 adds.  Widening it here is safe on its own
   because nothing propagates until [gate_unverified_posts] has seen the
   definition side PROVE the postcondition, and the definition side proves an
   ADT-returning relational postcondition only through
   [check_post_induction] — which applies the structural induction hypothesis
   under [structural_subvars]. *)
let return_refine_sorted (fd : A.fn_def) : (string * A.expr * string option) option =
  match Option.map unlinear fd.A.fn_ret_ty with
  | Some (A.TyRefine (base, binder, pred)) when is_int_base base ->
    Some (binder_name binder, pred, None)
  | Some (A.TyRefine (base, binder, pred)) when is_bool_base base ->
    Some (binder_name binder, pred, Some bool_sort)
  | Some (A.TyRefine (base, binder, pred)) when is_float_base base ->
    Some (binder_name binder, pred, Some float_sort)
  | Some (A.TyRefine ((A.TyCon ({ A.txt = name; _ }, targs) as base), binder, pred))
    when is_adt_base base ->
    Some (binder_name binder, pred, Some (adt_sort_name ~arity:(List.length targs) name))
  (* A tuple result, at its datatype `$Tup<n>` (the definition side proves it
     through the walk, [Refine_post.check_tuple_post]).  The marker carries no
     component sorts: only [Refine_resolve.reflect_scalar], which knows the
     instance sort the caller expects, stands the contract up. *)
  | Some (A.TyRefine (A.TyTuple ts, binder, pred)) when List.length ts >= 2 ->
    Some (binder_name binder, pred, Some (tuple_adt (List.length ts)))
  (* A lemma's `{Unit | P}` (reflection design §4.1): [P] never mentions the
     unit value (L1), so the result's sort is never read; the declared theorem
     is what a call admits once the lemma is proved. *)
  | Some (A.TyRefine ((A.TyCon ({ A.txt = "Unit"; _ }, []) | A.TyTuple []), binder, pred))
    when List.mem "lemma" fd.A.fn_attrs ->
    Some (binder_name binder, pred, None)
  (* A marker distinct from the scalar sorts keeps an ordinary Unit result
     out of the value encoder. Its checked postcondition describes inputs. *)
  | Some (A.TyRefine (A.TyCon ({ A.txt = "Unit"; _ }, []), binder, pred))
    when input_only_forall (binder_name binder) pred ->
    Some (binder_name binder, pred, Some "$Unit")
  | _ -> None

(* Positional placeholder name for a synthesized callback [fn_sig] — it is
   only ever used to look up [rparam]/[param_names] by INDEX in [check_call],
   never displayed or looked up by name, so it need not be a real identifier. *)
let callback_param_name = "$cb_arg"

(* Synthesize a one-parameter [fn_sig] from a callback's declared arrow type,
   for checking a call made THROUGH a refined function-typed parameter (e.g.
   `f : ({Int | _ >= 0}) -> Int`) exactly like a call to a named function.
   Reuses [refined_param_ty] on the arrow's domain so Int/String/ADT/record
   domains all behave identically to a directly-refined parameter.

   Returns [None] for anything but a single-argument arrow with a REFINED
   domain — a non-arrow, an unrefined domain (nothing to check), or a
   multi-argument callback (a tupled domain, which [refined_param_ty] does not
   recognize as Int/String/ADT and so already falls through to [None]; a
   CURRIED arrow `(Int) -> (Int) -> Int` has an unrefined `Int` domain at this
   level for the same reason).  Per plan fact 2, multi-argument callbacks are
   out of scope and calling one fails typecheck anyway. *)
(* The name a callback's DOMAIN gives its argument (`x` in `({x : Int | …})
   -> …`), when it gives one.  The codomain may mention it; the synthesized
   signature names its one parameter [callback_param_name], so the codomain
   is rewritten to match (see [callback_sig_of_ty]). *)
let dom_binder (dom : A.ty) : string option =
  match unlinear dom with
  | A.TyRefine (_, Some n, _) when n.A.txt <> "_" -> Some n.A.txt
  | _ -> None

(* A callback CHAIN `D1 -> … -> Dn -> {Bool | _ == p(x1, …, xn)}` (n ≥ 2,
   multi-arg design §5.3 shape (i)) as an n-parameter signature `[$cb_arg;
   $cb_arg2; …]`: the domains its parameters, each domain binder renamed to
   its position's name in the result's definition (and in a later domain's
   refinement).  ONLY a DEFINER of a current abstract refinement [p]
   ([current_abstracts]), applied to the chain's own binders in order, so no
   other chain gains a fact; every other chain keeps the one-parameter
   signature below.  A call through it with all n arguments, `keep(k, v)`,
   reflects to `keep$ret == $abs_p(k, v)` ([postcond_of]); a call with fewer
   gets no fact ([postcond_of_declared]'s arity rule).

   Review C2 (2026-10-21, a controller ruling): the design's shape (ii), a
   CONCRETE predicate contract (`{Bool | _ == (x > 0)}`), is no longer an
   n-parameter signature.  It gave the body the fact `keep$ret == (k > 0)`,
   and no pass site obliged the callable passed for it (a chain's codomain
   is an arrow, which [check_pass_sites] owes nothing for): `h(fn (_a, _b)
   -> true, 0 - 5, 1)` was proved.  The fact for a definer is sound for the
   opposite reason: [p] is uninterpreted in the body and instantiated at each
   call from the very callable passed.  The pass-site obligation `q ⇔ e`
   that would bring shape (ii) back is filed
   (specs/todos/2026-10-21-chain-predicate-contract-pass-site.md). *)
let chain_sig_of_ty (t : A.ty) : fn_sig option =
  let rec doms (t : A.ty) acc =
    match t with A.TyArrow (d, c) -> doms c (d :: acc) | c -> (List.rev acc, c)
  in
  match t with
  | A.TyArrow _ ->
    let ds, cod = doms t [] in
    (match unlinear cod with
     | A.TyRefine (base, b, (A.EApp (A.EVar { A.txt = "=="; _ }, [ l; r ], _) as pred))
       when List.length ds >= 2 && is_bool_base base ->
       let bn = binder_name b in
       let is_b = function A.EVar { A.txt; _ } -> txt = bn || txt = "_" | _ -> false in
       let e = if is_b l then Some r else if is_b r then Some l else None in
       (* Shape (i) only: `p(x1, …, xn)`, [p] a current abstract refinement,
          its arguments the chain's own domain binders, in order. *)
       let definer =
         match e with
         | Some (A.EApp (A.EVar { A.txt = p; _ }, args, _)) when List.mem p !current_abstracts ->
           List.length args = List.length ds
           && List.for_all2
                (fun a d ->
                  match a, dom_binder d with
                  | A.EVar { A.txt; _ }, Some x -> txt = x && x <> bn
                  | _ -> false)
                args ds
         | _ -> false
       in
       if not definer then None
       else
         let names =
           List.mapi
             (fun i _ -> if i = 0 then callback_param_name else callback_param_name ^ string_of_int (i + 1))
             ds
         in
         let env =
           List.concat
             (List.map2
                (fun d n ->
                  match dom_binder d with
                  | Some x when x <> bn -> [ (x, A.EVar { A.txt = n; A.span = A.dummy_span }) ]
                  | _ -> [])
                ds names)
         in
         let refined =
           List.concat
             (List.mapi
                (fun i d ->
                  match refined_param_ty (Some d) with
                  | Some (binder, p, sort) ->
                    let env' = List.filter (fun (x, _) -> x <> binder) env in
                    [ { idx = i; binder; pred = subst_params env' p; sort } ]
                  | None -> [])
                ds)
         in
         let sort_at i = List.find_map (fun (rp : rparam) -> if rp.idx = i then Some rp.sort else None) refined in
         Some
           { param_names = names
           ; param_str = List.mapi (fun i _ -> sort_at i = Some (Some str_sort)) ds
           ; param_scalar =
               List.mapi (fun i _ -> match sort_at i with Some s -> scalar_sort_or_int s | None -> Smt.SInt) ds
           ; param_tys = List.map (fun d -> Some d) ds
           ; refined
           ; ret = Some (bn, subst_params env pred)
           ; ret_sort = Some bool_sort
           ; ret_ty = Some cod
           }
     | _ -> None)
  | _ -> None

let callback_sig_of_ty (t : A.ty) : fn_sig option =
  match chain_sig_of_ty t with
  | Some sg -> Some sg
  | None ->
  match t with
  | A.TyArrow (dom, cod) ->
    (* The CODOMAIN's refinement is the callback's postcondition (P3 design
       §1b): `let y = f(x)` inside `apply(f : Int -> {Int | _ > 0})` may learn
       `y > 0`, because every callable passed for `f` was obliged at the pass
       site to return a value satisfying it (§1c).  Extracted through the
       same arms a named function's return uses, on a stand-in definition. *)
    let ret, ret_sort =
      match cod with
      | A.TyRefine _ ->
        let stand_in =
          { A.fn_name = { A.txt = callback_param_name; A.span = A.dummy_span }; fn_vis = A.Private
          ; fn_doc = None; fn_attrs = []; fn_ret_ty = Some cod; fn_clauses = []; fn_bounds = []; fn_attr_args = []; fn_needs = None }
        in
        (match return_refine_sorted stand_in with
         | Some (b, p, srt) -> (Some (b, p), srt)
         | None -> (None, None))
      | _ -> (None, None)
    in
    (* The codomain names the argument by the DOMAIN's binder; the signature
       names it [callback_param_name].  Rename, so [postcond_of] sees a
       relational return over the one parameter and substitutes the actual
       (`keep(h)` then reflects to `keep$ret == (h > 0)`).  A codomain binder
       spelled like the domain's shadows it: leave that predicate alone. *)
    let ret =
      match ret, dom_binder dom with
      | Some (b, p), Some x when x <> b ->
        Some (b, subst_params [ (x, A.EVar { A.txt = callback_param_name; A.span = A.dummy_span }) ] p)
      | r, _ -> r
    in
    (match refined_param_ty (Some dom) with
     | Some (binder, pred, sort) ->
       Some
         { param_names = [ callback_param_name ]
         ; param_str = [ sort = Some str_sort ]
         ; param_scalar = [ scalar_sort_or_int sort ]
         ; param_tys = [ Some dom ]
         ; refined = [ { idx = 0; binder; pred; sort } ]
         ; ret
         ; ret_sort
         ; ret_ty = Some cod
         }
     | None
       when ret <> None
            || (match cod with A.TyRefine _ -> false | _ -> ty_has_refinement cod)
            || (match unlinear dom with
                | A.TyCon (_, (_ :: _ as args)) -> List.exists ty_has_refinement args
                | _ -> false) ->
       (* An unrefined domain with a refined codomain still carries a
          contract: no call through it is obliged, but its RESULT is known.
          A refinement INSIDE the codomain (`Int -> List({Int | p})`) is an
          element contract on the result, read from [ret_ty] (2026-09-18
          plan, Phase 2).  A refinement INSIDE the domain (`g : (List({Int |
          _ < 5})) -> Int`, 2026-12-13) is an element demand on the actual:
          a refinement inside a type constructor's argument only; a TUPLED
          domain (`({Int | _ > 0}, Int) -> Int`) is still not modelled and
          gets no signature.
          [param_tys] carries it, and the call's element check
          ([check_arg_elements]) obliges it as it does for a named callee.
          Before, such a parameter had no signature at all and `g(ys)` filed
          nothing. *)
       Some
         { param_names = [ callback_param_name ]
         ; param_str = [ false ]
         ; param_scalar = [ Smt.SInt ]
         ; param_tys = [ Some dom ]
         ; refined = []
         ; ret
         ; ret_sort
         ; ret_ty = Some cod
         }
     | None -> None)
  | _ -> None

(* True when a parameter's declared type is String, refined or not. *)
let is_string_param_ty : A.ty option -> bool = function
  | Some (A.TyRefine (base, _, _)) -> is_string_base base
  | Some t -> is_string_base t
  | None -> false

(* The SCALAR SMT sort a parameter's declared base type reflects into, refined
   or not.  Anything that is not a recognised scalar answers `Int` — the sort
   every parameter was declared at before, so nothing but Bool (and later
   Float) changes behaviour.  Driven by the DECLARED type, never by the actual:
   an unknown must stay unknown rather than be guessed from its argument. *)
(* The record sort a parameter's declared type names, refined or not: `p : Pt`
   and `p : {Pt | _.x > 0}` both answer Pt's sort name, a non-record [None]. *)
let record_sort_of_param_ty (t : A.ty option) : string option =
  match Option.map unlinear t with
  | Some (A.TyRefine (b, _, _)) | Some b ->
    (match b with
     | A.TyCon ({ A.txt = name; _ }, []) when is_record_base b -> Some (adt_sort_name name)
     | _ -> None)
  | None -> None

let scalar_sort_of_param_ty (t : A.ty option) : Smt.sort =
  let base = match t with Some (A.TyRefine (b, _, _)) -> Some b | t -> t in
  match base with
  | Some b when is_bool_base b -> Smt.SBool
  | Some b when is_float_base b -> Smt.SFloat
  | _ -> Smt.SInt

(* Like refined_param_ty but for the refined-LOCAL scope: admits Int, String
   ([str_sort]), record TyCon params and — since 2026-07-29 — any other
   registered ADT (`List(Int)`, a user `Tree`) at the MEASURE-ONLY marker
   ([meas_sort_name], see the arm below), reporting the SMT sort name — Some
   "M_…" for a record, Some [str_sort] for a String, Some "$Meas:…" for an ADT,
   None for an Int.  NOTE for consumers: `Some _` does NOT mean "record" —
   check against [str_sort], and against [is_meas_sort], before taking a
   record-specific path. *)
let refined_scope_ty : A.ty option -> (string * A.expr * string option) option = fun t ->
  match Option.map unlinear t with
  | Some (A.TyRefine (base, binder, pred)) when is_int_base base ->
    Some (binder_name binder, pred, None)
  | Some (A.TyRefine (base, binder, pred)) when is_string_base base ->
    Some (binder_name binder, pred, Some str_sort)
  | Some (A.TyRefine (base, binder, pred)) when is_bool_base base ->
    Some (binder_name binder, pred, Some bool_sort)
  | Some (A.TyRefine (base, binder, pred)) when is_float_base base ->
    Some (binder_name binder, pred, Some float_sort)
  | Some (A.TyRefine ((A.TyCon ({ A.txt = name; _ }, []) as base), binder, pred))
    when is_record_base base ->
    Some (binder_name binder, pred, Some (adt_sort_name ~arity:0 name))
  (* Any OTHER registered ADT — `List(Int)`, `List(a)`, a user `Tree` — at the
     MEASURE-ONLY marker.  The record arm above wins for a record, so this arm
     sees variants and applied type constructors only.

     Admitting the type here is what lets a refined list PARAMETER's own
     promise reach the body at all; who reads the entry decides what is done
     with it.  Today exactly one consumer does: [check_call]'s `Other`-mode
     measure path, which loads `len(_) > 0` as an assumption over the same
     `len$x` symbol its goal already uses.  Every other consumer of [scope]
     tests the marker against a specific sort ([str_sort], a record's `M_…`) or
     through [scalar_sort_of_marker], so a `$Meas:` entry matches none of them
     and behaves exactly as the previous `None` (no entry at all) did — with the
     single exception of [scope_facts], which had a catch-all and is given an
     explicit skip arm for this marker. *)
  | Some (A.TyRefine ((A.TyCon ({ A.txt = name; _ }, _) as base), binder, pred))
    when is_adt_base base ->
    Some (binder_name binder, pred, Some (meas_sort_name name))
  | _ -> None

(* Names a pattern binds (so a binding construct can shadow them). *)
let rec pat_binders (p : A.pattern) : string list =
  match p with
  | A.PatVar n -> [ n.A.txt ]
  | A.PatAs (sub, n, _) -> n.A.txt :: pat_binders sub
  | A.PatCon (_, ps) | A.PatAtom (_, ps, _) | A.PatTuple (ps, _) ->
    List.concat_map pat_binders ps
  | A.PatRecord (fps, _) -> List.concat_map (fun (_, sub) -> pat_binders sub) fps
  (* UNION across alternatives, not intersection.  This list drives
     [scope_shadow], so a name that is missed here leaves an outer refined
     entry visible and lets the checker attribute the outer value's predicate
     to the inner binder — a false positive, the one failure this subsystem
     must never have.  Retiring a name an alternative did not actually bind
     only discards a fact, which is safe.  (Typecheck rejects or-patterns
     whose alternatives bind, so today this recursion finds names only in
     patterns nested around one; it is written for the contract, not the
     current restriction.) *)
  | A.PatOr (ps, _) -> List.concat_map pat_binders ps
  | A.PatWild _ | A.PatLit _ -> []

(* Drop shadowed entries.  [scope] is an assoc list read with [List.assoc_opt],
   so an inner binder that is itself UNREFINED would otherwise leave the outer
   refined entry visible and the checker would attribute the outer value's
   predicate to the inner binder — a false positive.  Every binding construct
   must remove its binders' names before adding any refined ones. *)

(* Does [e] mention any of [names]?  Deliberately syntactic and deliberately
   OVER-approximate: an occurrence anywhere in the subtree counts, including
   under a nested binder of the same name.  [path_shadow] only ever uses this
   to DISCARD a fact, so over-approximating loses information (silence) rather
   than inventing it (a false positive). *)
let rec expr_mentions (names : string list) (e : A.expr) : bool =
  let any = List.exists (expr_mentions names) in
  let bound ps = List.exists (fun n -> List.mem n names) ps in
  let params ps = List.exists (fun (p : A.param) -> List.mem p.A.param_name.A.txt names) ps in
  match e with
  | A.EVar n -> List.mem n.A.txt names
  | A.ELit _ | A.EHole _ | A.EResultRef _ | A.EDbg (None, _) -> false
  | A.EApp (f, args, _) -> expr_mentions names f || any args
  | A.ECon (_, args, _) | A.EAtom (_, args, _) | A.ETuple (args, _) -> any args
  | A.ELam (ps, body, _) -> params ps || expr_mentions names body
  | A.EBlock (es, _) -> any es
  | A.ELet (b, _) -> bound (pat_binders b.A.bind_pat) || expr_mentions names b.A.bind_expr
  | A.ELetFn (n, ps, _, body, _) ->
    List.mem n.A.txt names || params ps || expr_mentions names body
  | A.ELetQ (p, e1, e2, _) | A.ELetStar (p, e1, e2, _) ->
    bound (pat_binders p) || expr_mentions names e1 || expr_mentions names e2
  | A.EMatch (subj, brs, _) ->
    expr_mentions names subj
    || List.exists
         (fun (br : A.branch) ->
           bound (pat_binders br.A.branch_pat)
           || (match br.A.branch_guard with Some g -> expr_mentions names g | None -> false)
           || expr_mentions names br.A.branch_body)
         brs
  | A.ERecord (fs, _) -> List.exists (fun (_, v) -> expr_mentions names v) fs
  | A.ERecordUpdate (r, fs, _) ->
    expr_mentions names r || List.exists (fun (_, v) -> expr_mentions names v) fs
  | A.EField (r, _, _) -> expr_mentions names r
  | A.EIf (c, t, el, _) -> any [ c; t; el ]
  | A.ERestrict (es, b, _) -> any (es @ [ b ])
  | A.EMock (es, h, b, _) -> any ((es @ [ h ]) @ [ b ])
  | A.ECond (arms, _) ->
    List.exists (fun (c, b) -> expr_mentions names c || expr_mentions names b) arms
  | A.EPipe (a, b, _) | A.ESend (a, b, _) -> expr_mentions names a || expr_mentions names b
  | A.EAnnot (e, _, _) | A.ESpawn (e, _) | A.EAssert (e, _) | A.ESigil (_, e, _) | A.ERefineMsg (e, _, _)
  | A.EDbg (Some e, _) -> expr_mentions names e
  | A.EProof (p, _) -> List.exists (expr_mentions names) (A.proof_children p)

(* Does the local function [n] ESCAPE in [e] — occur anywhere other than as
   the head of a call `n(...)`?  Passed as a value (`apply(n, 0)`), returned,
   stored in a tuple, aliased by a `let`: all escapes.  A call through the
   escaped value is not obliged by [n]'s own parameter refinements (only a
   direct `n(...)` reaches the [cbenv] entry [visit] registers), so a body
   that ASSUMED them would be assume-without-check exactly as before phase 0.
   [visit] restores the assumption only when this is false for the body and
   for every later statement of the enclosing block.

   [pass_checked callee i] is the one exception: passing [n] as argument [i]
   of a call to [callee] is NOT an escape when the caller tells us the pass
   site is itself obliged — [Refine_check.visit]'s contravariant check proved
   (or reported) that [callee]'s declared domain there implies [n]'s own
   parameter refinement, so a call through that copy is covered.  Defaults
   to "never", the conservative answer.

   Deliberately OVER-approximate like [expr_mentions]: a rebinding of the
   same name and every occurrence under it count as escapes.  Over-reporting
   an escape only STRIPS an assumption (silence), never invents one. *)
let rec name_escapes ?(pass_checked : string -> int -> bool = fun _ _ -> false) (n : string)
    (e : A.expr) : bool =
  let esc = name_escapes ~pass_checked n in
  let any = List.exists esc in
  match e with
  | A.EApp (A.EVar m, args, _) when m.A.txt = n -> any args
  | A.EApp (A.EVar f, args, _) ->
    List.exists
      (fun (i, a) ->
        match a with
        | A.EVar m when m.A.txt = n -> not (pass_checked f.A.txt i)
        | a -> esc a)
      (List.mapi (fun i a -> (i, a)) args)
  | A.EVar m -> m.A.txt = n
  | A.ELit _ | A.EHole _ | A.EResultRef _ | A.EDbg (None, _) -> false
  | A.EApp (f, args, _) -> esc f || any args
  | A.ECon (_, args, _) | A.EAtom (_, args, _) | A.ETuple (args, _) -> any args
  | A.ELam (_, body, _) -> esc body
  | A.EBlock (es, _) -> any es
  | A.ELet (b, _) -> esc b.A.bind_expr
  | A.ELetFn (_, _, _, body, _) -> esc body
  | A.ELetQ (_, e1, e2, _) | A.ELetStar (_, e1, e2, _) -> esc e1 || esc e2
  | A.EMatch (subj, brs, _) ->
    esc subj
    || List.exists
         (fun (br : A.branch) ->
           (match br.A.branch_guard with Some g -> esc g | None -> false)
           || esc br.A.branch_body)
         brs
  | A.ERecord (fs, _) -> List.exists (fun (_, v) -> esc v) fs
  | A.ERecordUpdate (r, fs, _) -> esc r || List.exists (fun (_, v) -> esc v) fs
  | A.EField (r, _, _) -> esc r
  | A.EIf (c, t, el, _) -> any [ c; t; el ]
  | A.ERestrict (es, b, _) -> any (es @ [ b ])
  | A.EMock (es, h, b, _) -> any ((es @ [ h ]) @ [ b ])
  | A.ECond (arms, _) -> List.exists (fun (c, b) -> esc c || esc b) arms
  | A.EPipe (a, b, _) | A.ESend (a, b, _) -> esc a || esc b
  | A.EAnnot (e, _, _) | A.ESpawn (e, _) | A.EAssert (e, _) | A.ESigil (_, e, _) | A.ERefineMsg (e, _, _)
  | A.EDbg (Some e, _) -> esc e
  | A.EProof (p, _) -> List.exists (esc) (A.proof_children p)

(* Does [e] mention [m] FREE — an occurrence not captured by an intervening
   binder of the same name?

   This exists because [expr_mentions] above is only safe in a DISCARDING
   position: it counts a lambda parameter (and occurrences under it) as
   mentions, which over-retires facts — silence, never a lie.  Used in an
   ACCEPTING position that direction inverts: `if any(ys, fn n -> n > 0)`
   would count as "the guard mentions `n`" when the guard's `n` is the
   lambda's own parameter and says nothing about the laundered value.  That
   shipped once (caught in review, 2026-07-31): the laundered-guard
   attribution blamed a withdrawal for a guard that never used the length.
   Anything that CONSUMES a mention as evidence must use this; anything that
   discards on a mention should keep [expr_mentions]. *)
let rec expr_mentions_free (m : string) (e : A.expr) : bool =
  let free = expr_mentions_free m in
  let any = List.exists free in
  let binds ps = List.mem m ps in
  let pbinds ps = List.exists (fun (p : A.param) -> p.A.param_name.A.txt = m) ps in
  match e with
  | A.EVar n -> n.A.txt = m
  | A.ELit _ | A.EHole _ | A.EResultRef _ | A.EDbg (None, _) -> false
  | A.EApp (f, args, _) -> free f || any args
  | A.ECon (_, args, _) | A.EAtom (_, args, _) | A.ETuple (args, _) -> any args
  | A.ELam (ps, body, _) -> if pbinds ps then false else free body
  | A.EBlock (es, _) ->
    (* Sequential: a `let` (or `let fn`) rebinding [m] shadows the REST of the
       block, but its own RHS still sees the outer [m]. *)
    let rec go = function
      | [] -> false
      | e :: rest ->
        free e
        ||
        (match e with
         | A.ELet (b, _) when binds (pat_binders b.A.bind_pat) -> false
         | A.ELetFn (n, _, _, _, _) when n.A.txt = m -> false
         | A.ELetQ (p, _, _, _) | A.ELetStar (p, _, _, _) when binds (pat_binders p) -> false
         | _ -> go rest)
    in
    go es
  | A.ELet (b, _) -> free b.A.bind_expr
  | A.ELetFn (n, ps, _, body, _) ->
    if n.A.txt = m || pbinds ps then false else free body
  | A.ELetQ (p, e1, e2, _) | A.ELetStar (p, e1, e2, _) ->
    free e1 || (if binds (pat_binders p) then false else free e2)
  | A.EMatch (subj, brs, _) ->
    free subj
    || List.exists
         (fun (br : A.branch) ->
           if binds (pat_binders br.A.branch_pat) then false
           else
             (match br.A.branch_guard with Some g -> free g | None -> false)
             || free br.A.branch_body)
         brs
  | A.ERecord (fs, _) -> List.exists (fun (_, v) -> free v) fs
  | A.ERecordUpdate (r, fs, _) -> free r || List.exists (fun (_, v) -> free v) fs
  | A.EField (r, _, _) -> free r
  | A.EIf (c, t, el, _) -> any [ c; t; el ]
  | A.ERestrict (es, b, _) -> any (es @ [ b ])
  | A.EMock (es, h, b, _) -> any ((es @ [ h ]) @ [ b ])
  | A.ECond (arms, _) -> List.exists (fun (c, b) -> free c || free b) arms
  | A.EPipe (a, b, _) | A.ESend (a, b, _) -> free a || free b
  | A.EAnnot (e, _, _) | A.ESpawn (e, _) | A.EAssert (e, _) | A.ESigil (_, e, _) | A.ERefineMsg (e, _, _)
  | A.EDbg (Some e, _) -> free e
  | A.EProof (A.PAssertBy (p, hints), _) ->
    free p
    || (match March_ast.Bounded_pred.forall_view p with
        | Some q when q.binder.txt = m -> false
        | _ -> any hints)
  | A.EProof (p, _) -> List.exists free (A.proof_children p)

(* The path-context companion to [scope_shadow].  A path condition is recorded
   against a VARIABLE NAME (`is_None(x)`, `x < 0`); when an inner scope rebinds
   that name, the fact is about the OUTER value and saying it about the inner
   one is a false positive:

     match x do
       None ->
         let x = Some(1)
         unwrap(x)     -- `is_None(x)` must not survive to here
       ...

   So every binding construct in [visit] must drop any condition mentioning one
   of its binders before descending — exactly the discipline [scope_shadow]
   already imposes on the refined-local scope.  Dropping a fact is always sound
   under the definite-failure stance: fewer assumptions means fewer definite
   contradictions, i.e. more silence. *)
(* Retiring a scope entry has TWO triggers, not one.

   The obvious one: the entry's own name is rebound, so the refinement describes
   a value this binding no longer denotes.

   The second only became load-bearing once a caller's promise could MENTION
   another name (see [reflect_scalar]'s [foreign_var]).  Given

     fn bad(n : Int, i : {Int | _ < n}) do
       let n = 0
       at(n, i)          -- `at` needs `i < n`
     end

   `i` is not rebound, so its entry survives — but its predicate's `n` refers to
   the PARAMETER, while `n` at the call site is `0`.  Keeping the entry lets the
   stale fact and the fresh goal collapse onto one `n` symbol and the call
   "proves", which is unsound: `i < n_param` does not give `i < 0`.  Attributing
   an outer fact to an inner binding is the cardinal error in this subsystem and
   has shipped from three different directions; [expr_mentions] is deliberately
   over-approximate, so this errs toward dropping a fact (silence) rather than
   inventing one. *)
let scope_shadow (sc : scope) (names : string list) : scope =
  if names = [] then sc
  else
    List.filter
      (fun (n, (_, q, _)) ->
        (not (List.mem n names)) && not (expr_mentions names q))
      sc

(* An arm whose pattern is a bare constructor with only irrefutable sub-patterns
   and NO guard fails exactly when the scrutinee's TAG differs.  That is what
   makes an earlier arm's failure informative to a later one.  `Cons(0, _)` and
   `Nil when c` both fail for reasons other than the tag, so neither licenses
   any conclusion — see [arm_excludes_tag]. *)
let rec irrefutable_pat (p : A.pattern) : bool =
  match p with
  | A.PatWild _ | A.PatVar _ -> true
  | A.PatAs (p, _, _) -> irrefutable_pat p
  | _ -> false

(* [Some ctor] when reaching a LATER arm implies the scrutinee is not [ctor]. *)
let arm_excludes_tag (br : A.branch) : string option =
  match br.A.branch_pat, br.A.branch_guard with
  | A.PatCon (ctor, subs), None when List.for_all irrefutable_pat subs ->
    Some ctor.A.txt
  | _ -> None

(* [Some (ctor, i, d)] when reaching a LATER arm with head [ctor] implies
   that its binder at field [i] is not [d]: the earlier arm is unguarded, has
   head [ctor], and is irrefutable everywhere except a nullary constructor
   [d] at exactly one position.  One level only, nullary only: that is the
   `Cons(x, Nil)` shape, and it is the only shape whose negation is a single
   tester over a single binder. *)
let arm_excludes_nested (br : A.branch) : (string * int * string) option =
  match br.A.branch_pat, br.A.branch_guard with
  | A.PatCon (ctor, subs), None ->
    let refutable =
      List.mapi (fun i p -> (i, p)) subs
      |> List.filter (fun (_, p) -> not (irrefutable_pat p))
    in
    (match refutable with
     | [ (i, A.PatCon (d, [])) ] -> Some (ctor.A.txt, i, d.A.txt)
     | _ -> None)
  | _ -> None

let path_shadow (path : (A.expr * bool) list) (names : string list) : (A.expr * bool) list =
  if names = [] then path else List.filter (fun (c, _) -> not (expr_mentions names c)) path

(* ── List-pattern facts (2026-11-08) ──────────────────────────────────────
   Reaching a `Nil ->` arm of `match xs` means `elts(xs)` is empty, and a
   `Cons(h, t) ->` arm means `elts(xs) == union(singleton(h), elts(t))`,
   whatever arm order.  The walk used to put only the opaque marker there, so
   a Bool-valued `_ == member(x, elts(xs))` over a list match had nothing
   connecting `elts(xs)` to the arm.  The fact is a PREDICATE, not program
   text, so it is tagged and read with the set vocabulary on
   ([is_pattern_fact]); the path translators otherwise read conditions with
   it off, since `union` in a guard is the user's function. *)
let pattern_fact_file = "<pattern-fact>"

(* The LENGTH fact of the same arm ([list_pattern_len_fact]) carries its own
   tag, so a reader that already knows the arm's shape from a pattern
   equation (Tier 2's [check_tail]) can leave it out. *)
let pattern_len_fact_file = "<pattern-fact-len>"

let is_len_pattern_fact (e : A.expr) : bool =
  match e with A.EApp (_, _, sp) -> sp.A.file = pattern_len_fact_file | _ -> false

let is_pattern_fact (e : A.expr) : bool =
  match e with
  | A.EApp (_, _, sp) -> sp.A.file = pattern_fact_file || sp.A.file = pattern_len_fact_file
  | _ -> false

let list_pattern_fact (scrut : A.expr) (pat : A.pattern) : A.expr option =
  let sp = { A.dummy_span with A.file = pattern_fact_file } in
  let v n = A.EVar { A.txt = n; A.span = sp } in
  let app f args = A.EApp (v f, args, sp) in
  match scrut, pat with
  | A.EVar { A.txt = xs; _ }, A.PatCon ({ A.txt = "Nil"; _ }, []) ->
    Some (app "==" [ app "elts" [ v xs ]; v "empty" ])
  | A.EVar { A.txt = xs; _ }, A.PatCon ({ A.txt = "Cons"; _ }, [ A.PatVar h; A.PatVar t ])
    when h.A.txt <> xs && t.A.txt <> xs ->
    Some (app "==" [ app "elts" [ v xs ]; app "union" [ app "singleton" [ v h.A.txt ]; app "elts" [ v t.A.txt ] ] ])
  | _ -> None

(* Reaching `Nil ->` of `match xs` also means `len(xs) == 0`, `Cons(_, t) ->`
   means `len(xs) == len(t) + 1`, and any other `Cons` arm `len(xs) > 0`
   (2026-12-13).  The return check needs it to connect a parameter's length
   promise (`xs : {List(Int) | len(_) == n}`) to the arm: `Nil -> 0` against
   `{Int | _ == n}`.  Not when the program declares its own `len` measure:
   that one is defined by its clauses, not by this rule. *)
let list_pattern_len_fact (scrut : A.expr) (pat : A.pattern) : A.expr option =
  if is_axiom_measure "len" then None
  else
    let sp = { A.dummy_span with A.file = pattern_len_fact_file } in
    let v n = A.EVar { A.txt = n; A.span = sp } in
    let app f args = A.EApp (v f, args, sp) in
    let int n = A.ELit (A.LitInt n, sp) in
    match scrut, pat with
    | A.EVar { A.txt = xs; _ }, A.PatCon ({ A.txt = "Nil"; _ }, []) ->
      Some (app "==" [ app "len" [ v xs ]; int 0 ])
    | A.EVar { A.txt = xs; _ }, A.PatCon ({ A.txt = "Cons"; _ }, [ h; A.PatVar t ])
      when t.A.txt <> xs && not (List.mem xs (pat_binders h)) && not (List.mem t.A.txt (pat_binders h)) ->
      Some (app "==" [ app "len" [ v xs ]; app "+" [ app "len" [ v t.A.txt ]; int 1 ] ])
    | A.EVar { A.txt = xs; _ }, A.PatCon ({ A.txt = "Cons"; _ }, [ h; tl ])
      when not (List.mem xs (pat_binders h @ pat_binders tl)) ->
      Some (app ">" [ app "len" [ v xs ]; int 0 ])
    | _ -> None

(* =================================================================
   §10 The other fact channels: path, launder, recenv, cbenv
   ================================================================= *)

(* ── Right-hand sides a `let` may turn into the path fact `n == rhs` ───────
   Pure, deterministic, and inside the linear fragment the path translator
   ([smt_of] above / [check_call]'s [path_resolve_var]) already reflects.
   Calls are excluded (a refined return is handled by [scope_add_binding];
   an unrefined one carries no fact); `if` is excluded (its encoding is a
   separate decision); floats are excluded (symbolic float arithmetic does
   not reflect — see the float-constant-folding note above).

   A BARE variable is excluded too, deliberately: [smt_of]'s path translator
   reflects a variable at the INTEGER sort, but an ADT-typed alias
   (`let u = o` with `o : Option(Int)`) has tester facts about `o` sitting
   at the datatype sort. Pushing `u == o` then mixes sorts in the same VC,
   and the sort-conflict gate drops the WHOLE VC — not just the alias's own
   obligations, but unrelated ones too (e.g. `unwrap(o)`, which never
   mentions `u`). An alias also carries no exclusion fact through on its
   own (`let u = t; last(u)` stays undecided either way), so admitting it
   only had a cost, never a benefit. A variable remains admitted as an
   OPERAND of `+`/`-`/`*`, where it is always at the integer sort. *)
let rec let_equality_operand (e : A.expr) : bool =
  match e with
  | A.ELit (A.LitInt _, _) -> true
  | A.EVar _ -> true
  | A.EApp (A.EVar { A.txt = ("+" | "-"); _ }, [ a; b ], _) ->
    let_equality_operand a && let_equality_operand b
  | A.EApp (A.EVar { A.txt = "*"; _ }, [ a; b ], _) ->
    (match a, b with
     | A.ELit (A.LitInt _, _), _ -> let_equality_operand b
     | _, A.ELit (A.LitInt _, _) -> let_equality_operand a
     | _ -> false)
  | _ -> false

(* ── The opaque-path marker (review of 8e5c15c48) ──────────────────────
   A program point whose reachability depends on something the path does
   not record — a literal-pattern arm the walk cannot state, an EARLIER
   arm's failure, a later `cond` arm (the earlier conditions' negations are
   not pushed) — gets this entry in its path.  It reads as `true` to every
   consumer (no fact, and nothing to mis-sort), and [Refine_call.check_call]
   detects it: a solver model there may be a state the program never
   reaches, so it is no definite counterexample.  Recognised by its span's
   file, which no source file can be named. *)
let opaque_path_file = "<opaque-path>"

let opaque_path_marker : A.expr * bool =
  (A.ELit (A.LitBool true, { A.dummy_span with A.file = opaque_path_file }), false)

let path_is_opaque (path : (A.expr * bool) list) : bool =
  List.exists (function A.ELit (_, sp), _ -> sp.A.file = opaque_path_file | _ -> false) path

(* ── Opaque NAMES (re-review of fece9d212) ───────────────────────────────
   The same marker, about one name: a local whose value the query does not
   pin down although the program does — `let ok = small(k)`, a lambda's or
   local `fn`'s parameter, a binder destructured from a computed value, or a
   name whose defining fact (`ok == …`, `j == k + 1`) was retired when
   something it mentions was rebound.  A solver model may give such a name a
   value it never has at this point (`ok = true` with `k = 6` after `let ok =
   k < 5`), so [check_call] takes no model naming it as a definite
   counterexample.  Like the path marker it reads as `true` to every consumer;
   the name rides in the span's file.  It is never retired (a rebinding
   leaves the tag behind): conservative, it only ever loses a violation. *)
let opaque_name_prefix = "<opaque-name>:"

let opaque_name_marker (n : string) : A.expr * bool =
  (A.ELit (A.LitBool true, { A.dummy_span with A.file = opaque_name_prefix ^ n }), false)

let path_opaque_names (path : (A.expr * bool) list) : string list =
  let k = String.length opaque_name_prefix in
  List.filter_map
    (function
      | A.ELit (_, sp), _
        when String.length sp.A.file > k && String.sub sp.A.file 0 k = opaque_name_prefix ->
        Some (String.sub sp.A.file k (String.length sp.A.file - k))
      | _ -> None)
    path

let tag_opaque (path : (A.expr * bool) list) (names : string list) : (A.expr * bool) list =
  List.fold_left (fun p n -> opaque_name_marker n :: p) path names

(* A Bool-valued application the path translator reads exactly: a
   comparison or a connective.  [let ok = k < 5] binds such a value, and
   [check_call] reads a later `if ok` as `if k < 5` through [lets]. *)
let predicate_shaped (e : A.expr) : bool =
  match e with
  | A.EApp (A.EVar { A.txt = ("<" | "<=" | ">" | ">=" | "==" | "!=" | "&&" | "||" | "not"); _ }, _, _) -> true
  | _ -> false

(* The names a rebinding of [names] leaves UNTIED: every value name of a
   path fact about to be retired by mention (`j == k + 1` when `k` is
   rebound loses `j`'s definition), other than [names] themselves. *)
let untied_by_rebinding (path : (A.expr * bool) list) (names : string list) : string list =
  if names = [] then []
  else
    let rec value_names (e : A.expr) : string list =
      match e with
      | A.EVar { A.txt; _ } -> [ txt ]
      | A.EIf (c, t, f, _) -> List.concat_map value_names [ c; t; f ]
      | A.EApp (A.EVar _, xs, _) -> List.concat_map value_names xs
      | A.EApp (f, xs, _) -> value_names f @ List.concat_map value_names xs
      | A.ECon (_, xs, _) | A.ETuple (xs, _) | A.EAtom (_, xs, _) -> List.concat_map value_names xs
      | A.EField (r, _, _) | A.EAnnot (r, _, _) -> value_names r
      | _ -> []
    in
    List.concat_map
      (fun (c, _) -> if expr_mentions names c then value_names c else [])
      path
    |> List.filter (fun n -> not (List.mem n names))
    |> List.sort_uniq compare

let let_equality_rhs (e : A.expr) : bool =
  match e with
  | A.EVar _ -> false
  | _ -> let_equality_operand e

(* ── Laundered guards: name -> the application it was let-bound to ─────────
   [visit] records, per program point, which local names are ONE `let` away
   from a direct application: `let n = List.length(ys)` records
   `n -> List.length(ys)`, so a later `if n > 0` can be recognised by
   [alias_withdrawal_cause] as the same author intent as guarding directly.
   One level ONLY — through a chain (`let a = …; let n = a`) "the guard is
   about this value" stops being syntactically evident, and the fallback is
   the honest general message, not a guess.

   Since 2026-10-07 it also maps a name to the LAMBDA a `let` bound it to
   (`let f = fn y -> y > 0`), read only to instantiate an abstract
   refinement from that name; the wording consumer
   ([Refine_call.alias_withdrawal_cause]) reads application entries only.

   The channel carries NO solver-visible fact of its own — it is consulted
   when choosing the WORDING of a skip, and (since 2026-10-06) by
   [Refine_check.check_elements] to RE-EXAMINE a let-bound call to a
   combinator with an abstract refinement (`let zs = List.filter(…)`), whose
   instantiated element fact has no [contenv] entry.  It obeys the same
   shadow discipline as [scope]/[path], and for the same reason: an entry
   surviving a rebinding attributes an outer value's guard to an inner
   binding.  For the wording that is a wrong SENTENCE; for the abstract
   re-examination it would be a wrong VERDICT, which is why the retirement
   below must stay exactly as strict as it is.  Hence BOTH tests below: the KEY
   retires when the laundering name rebinds (`let n = 5` after the laundering
   `let` makes the guard's `n` a literal), and the entry retires when any name
   its RHS mentions rebinds (`let ys = zs` in between leaves `n` measuring the
   OUTER list while the obligation is about the new one). *)
type launder = (string * A.expr) list

(* A constructor value a `let` may record in [launder] for stage 2: a
   constructor over variables, Int and Bool literals and such constructors.
   Anything else (a call, arithmetic, a string) is left out, so the fact
   `n == rhs` always translates or is not offered at all. *)
let rec let_ctor_value (e : A.expr) : bool =
  match e with
  | A.ECon (_, args, _) ->
    List.for_all
      (function
        | A.EVar _ | A.ELit ((A.LitInt _ | A.LitBool _), _) -> true
        | A.ECon _ as c -> let_ctor_value c
        | _ -> false)
      args
  | _ -> false

let launder_shadow (lets : launder) (names : string list) : launder =
  if names = [] then lets
  else
    List.filter
      (fun (n, rhs) -> not (List.mem n names) && not (expr_mentions names rhs))
      lets

(* ── Record-typed variables in scope, refined or not ───────────────────────
   [scope] carries only REFINED locals, so a plain `c : Config` parameter is
   invisible to it — and a guard `if c.port >= 1` had nowhere to attach: the
   path condition's `c.port` translated to `None` and the fact was dropped.

   This env maps a variable whose DECLARED type is a registered record to that
   record's SMT sort.  [check_call] uses it for exactly two things:
     - a PATH CONDITION mentioning `c.field` reflects as the record's SMT
       selector applied to the constant `c`;
     - a record ARGUMENT that is such a variable reflects to that SAME
       constant, so the guard constrains the very value the goal projects from.
   Those two must agree or the fact is about a different value than the goal.

   It carries NO predicate.  A variable here is a wholly UNCONSTRAINED datatype
   constant: on its own neither the goal nor its negation is provable, so the
   call stays skipped exactly as before unless the path context settles it.
   Adding an entry can therefore only turn a skip into a check the guards
   actually decide — never into a guess.

   Like [scope] and [path] it obeys the shadow discipline: every binding
   construct must retire its binders' names before descending, or an outer
   record's identity is attributed to an inner binding.  Note the two channels
   are independent and BOTH matter here — [recenv_shadow] stops the inner
   binding being reflected as the outer constant, [path_shadow] stops the outer
   fact surviving; either one alone leaves a false positive. *)
type recenv = (string * string) list

let recenv_shadow (re : recenv) (names : string list) : recenv =
  if names = [] then re else List.filter (fun (n, _) -> not (List.mem n names)) re

(* ── Callee environment: variable name -> synthesized [fn_sig] ────────────
   [resolve_call] only resolves a NAMED callee.  This third fact channel
   covers the two shapes that fall through it: a call made THROUGH a refined
   function-typed parameter (`f(-3)` where `f : ({Int | _ >= 0}) -> Int`), and
   a call through a LOCAL ALIAS of a named function (`let g = takepos
   g(-3)`).  [EApp]'s `resolve_call` path is tried first; only when it finds
   nothing does [visit] consult this env.

   Exactly like [scope] and [recenv], every binding construct must retire a
   shadowed name here — an outer callback/alias fact attributed to an inner,
   unrelated binding of the same name is a false positive. *)
type cbenv = (string * fn_sig) list

let cb_shadow (cb : cbenv) (names : string list) : cbenv =
  if names = [] then cb else List.filter (fun (n, _) -> not (List.mem n names)) cb

(* Populate from a refined function-typed PARAMETER (Task 1). *)
let cb_add_param (cb : cbenv) (p : A.param) : cbenv =
  let cb = cb_shadow cb [ p.A.param_name.A.txt ] in
  match Option.bind p.A.param_ty callback_sig_of_ty with
  | Some sg -> (p.A.param_name.A.txt, sg) :: cb
  | None -> cb

let cb_add_fnparam (cb : cbenv) : A.fn_param -> cbenv = function
  | A.FPNamed p | A.FPDefault (p, _) -> cb_add_param cb p
  | A.FPPat pat -> cb_shadow cb (pat_binders pat)

(* ── Container environment: variable name -> element refinement ───────────
   `xs : List({Int | _ > 0})` promises every ELEMENT satisfies `_ > 0`; the
   promise is a contract on every value that flows into such a position (a
   list literal element-wise, another container-typed variable by
   implication, anything else a recorded skip — see
   [Refine_check.check_elements]) and a fact about every element taken out
   of it (`match xs do Cons(h, t) -> …` gives `h` the predicate and `t` the
   same element refinement).  Until 2026-09-13 a refinement inside a type
   argument parsed, typechecked, and obliged nobody
   (specs/todos/2026-09-01-nested-refinement-enforcement.md).

   The fourth fact channel, exactly like [scope] / [recenv] / [cbenv]: every
   binding construct retires a name it rebinds before adding any.  The
   element refinement is stored in [refined_param_ty]'s shape so [elem_sig]
   can hand it to [check_call] unchanged.  Containers: `List` and `Option`,
   the two whose constructors the checker's ADT registry already knows
   ([register_builtin_adts]); a refinement inside any other type argument
   is still unenforced and the audit still says so. *)
(* One SLOT per type parameter of the container: the element refinement at
   that parameter, a nested container carrying its own slots
   (`List(List({Int | p}))`, P3 design §2b), or nothing.  A container entry
   is the container's bare type name plus its slots; [elem_refinement]
   returns one only when some slot is non-empty.

   [rels] (multi-arg design 2026-10-18 §2.2, R1): RELATIONS between scalar
   slots, each holding of every entry's components jointly (`Assoc({x : Int
   | true}, {y : Int | y > x})`).  Phase 1a is the inert migration: no
   constructor builds one, so every [rels] is [[]]; the type is here so every
   reader of an entry is a site the compiler enumerates. *)
type elem =
  | Refined of (string * A.expr * string option)
  | Container of entry

and entry = { cont : string; slots : elem option list; rels : rel list }

(* [rel_args]: (slot index, binder, sort marker), at least two distinct
   slots once normalised ([normalize_entry]); [rel_pred] is over those
   binders. *)
and rel = { rel_args : (int * string * string option) list; rel_pred : A.expr }

type contenv = (string * entry) list

(* Today's (container, slots) pair as an entry: no relation. *)
let entry_of_slots (cont : string) (slots : elem option list) : entry = { cont; slots; rels = [] }

(* [p] conjoined with [q] at one binder, [p]'s first (AR design §3.4: the
   incoming fact first, for stable rendering).  [q]'s binder is renamed to
   [p]'s, unless [q] mentions [p]'s binder as an outer name: then both move
   to the first `$r`, `$r1`, … neither mentions (deterministic, no counter). *)
let conj_refined ((b, p, s) : string * A.expr * string option) ((b', q, s') : string * A.expr * string option)
  : string * A.expr * string option =
  let sp = A.dummy_span in
  let ev x = A.EVar { A.txt = x; A.span = sp } in
  let rn from x e = if from = x then e else subst_params [ (from, ev x) ] e in
  let b, p =
    if b = b' || not (expr_mentions [ b ] q) then (b, p)
    else
      let rec fresh k =
        let x = if k = 0 then "$r" else Printf.sprintf "$r%d" k in
        if expr_mentions [ x ] p || expr_mentions [ x ] q then fresh (k + 1) else x
      in
      let x = fresh 0 in
      (x, rn b x p)
  in
  let sort = match s with Some _ -> s | None -> s' in
  (b, A.EApp (ev "&&", [ p; rn b' b q ], sp), sort)

(* The normal form every entry is built in (§2.2):
   (I1) a relation over ONE slot is conjoined into that slot (its binders
        renamed to the slot's), and a literally `true` relation drops, so a
        fact over one slot is always a slot fact;
   (I2) a relation over a nested-container slot drops (no scalar stand-in);
   (I3) a relation's sort markers come from the slot's declared base.
   With [rels = []] it is the identity on the slots (nested entries included),
   which is what keeps phase 1a byte-identical. *)
let rec normalize_entry (e : entry) : entry =
  let slots =
    List.map (function Some (Container inner) -> Some (Container (normalize_entry inner)) | s -> s) e.slots
  in
  if e.rels = [] then { e with slots }
  else
    let slots = Array.of_list slots in
    let slot_at j = if j >= 0 && j < Array.length slots then Some slots.(j) else None in
    let rels =
      List.filter_map
        (fun (r : rel) ->
          let idxs = List.sort_uniq compare (List.map (fun (j, _, _) -> j) r.rel_args) in
          let is_true = match r.rel_pred with A.ELit (A.LitBool true, _) -> true | _ -> false in
          let scalar j = match slot_at j with Some (None | Some (Refined _)) -> true | _ -> false in
          (* [idxs = []] is never built (review C1): every constructor keeps
             at least the slots a relation was declared over, even when its
             instantiated predicate names none of them; dropping such a
             relation here would be sound on a have side only. *)
          if is_true || idxs = [] || not (List.for_all scalar idxs) then None
          else
            match idxs, r.rel_args with
            | [ j ], (_, b0, s0) :: rest ->
              (* Every binder of the one slot spelled as the first. *)
              let pred =
                List.fold_left
                  (fun p (_, b, _) ->
                    if b = b0 then p else subst_params [ (b, A.EVar { A.txt = b0; A.span = A.dummy_span }) ] p)
                  r.rel_pred rest
              in
              slots.(j) <-
                (match slots.(j) with
                 | Some (Refined have) -> Some (Refined (conj_refined have (b0, pred, s0)))
                 | _ -> Some (Refined (b0, pred, s0)));
              None
            | _ ->
              let rel_args =
                List.map
                  (fun (j, b, s) ->
                    match slot_at j with Some (Some (Refined (_, _, (Some _ as s')))) -> (j, b, s') | _ -> (j, b, s))
                  r.rel_args
              in
              Some { r with rel_args })
        e.rels
    in
    { e with slots = Array.to_list slots; rels }

(* The conjunction of two facts about one container (§2.3, AR §3.4): slots
   pairwise, [a]'s (the incoming fact) first; relations concatenated, [a]'s
   first; normalised.  Two entries that do not line up (another container, a
   different slot count, a scalar against a nested slot) keep [a]'s side:
   a lost assumption, sound for the have side this is used on. *)
let rec entry_meet (a : entry) (b : entry) : entry =
  if a.cont <> b.cont || List.length a.slots <> List.length b.slots then a
  else
    let slot x y =
      match x, y with
      | None, s | s, None -> s
      | Some (Refined p), Some (Refined q) -> Some (Refined (conj_refined p q))
      | Some (Container ea), Some (Container eb) -> Some (Container (entry_meet ea eb))
      | s, Some _ -> s
    in
    normalize_entry { a with slots = List.map2 slot a.slots b.slots; rels = a.rels @ b.rels }

(* Does any element predicate of [entry] mention one of [names] (other than
   that slot's own binder, or a relation's own binders)?  Over-approximate
   exactly as [expr_mentions]. *)
let rec elem_entry_mentions (names : string list) (e : entry) : bool =
  names <> []
  && (List.exists
        (function
          | None -> false
          | Some (Refined (b, p, _)) -> expr_mentions (List.filter (( <> ) b) names) p
          | Some (Container inner) -> elem_entry_mentions names inner)
        e.slots
     || List.exists
          (fun (r : rel) ->
            let own = List.map (fun (_, b, _) -> b) r.rel_args in
            expr_mentions (List.filter (fun n -> not (List.mem n own)) names) r.rel_pred)
          e.rels)

(* Retires an entry by its KEY and also any entry one of whose slot
   predicates MENTIONS a rebound name — the same rule as [scope_shadow].
   Until 2026-10-18 only the key retired, so `xs : List({Int | _ < n})`
   survived `let n = 0` and was read as a fact about the NEW `n` the moment a
   `match` handed an element its slot (design 2026-10-18 element-flow
   follow-ups, row z3: `need_neg(h)` "proved"). *)
let cont_shadow (ce : contenv) (names : string list) : contenv =
  if names = [] then ce
  else
    List.filter (fun (n, entry) -> (not (List.mem n names)) && not (elem_entry_mentions names entry)) ce

(* A registered container: any ADT whose constructors' field roles are known
   ([ctor_param_fields]) — the builtins `List` / `Option`
   / `Result`, every user variant type, and every stdlib type defined as one
   (`Map` is, so under the driver it is modelled too; its values come from
   calls, so they flow as recorded skips or through the parametric rule).
   A tuple, an arrow, or a type this module never registered is not. *)
let is_container_type (name : string) : bool =
  match Hashtbl.find_opt adt_ctors (adt_sort_name name) with
  | Some ctors -> ctors <> [] && List.for_all (Hashtbl.mem ctor_param_fields) ctors
  | None -> false

(* An element refinement over a TYPE VARIABLE (`{a | p(_)}`) has a meaning only
   where the predicate applies one of the abstract refinements of the function
   being checked: there `p` is uninterpreted ([current_abstracts]) and the
   element an erased value, sort Int.  Anywhere else — a call site, where `p`
   is instantiated by [Refine_check.abstract_flow] instead, or a type-variable
   refinement with no abstract refinement in it — the slot stays empty, as it
   always was. *)
let abstract_tyvar_slot (arg : A.ty) : (string * A.expr * string option) option =
  match unlinear arg with
  | A.TyRefine (A.TyVar _, binder, pred)
    when !current_abstracts <> []
         && List.exists (fun (n, _, _) -> List.mem n !current_abstracts)
              (Refine_abstract.applications_n pred) ->
    Some (binder_name binder, pred, None)
  | _ -> None

(* The binders an application of a current abstract refinement names, over
   every slot predicate of one type application (multi-arg design §5.2): a
   type-variable slot `{x : k | true}` whose binder a sibling's `p(x, y)`
   names is a slot of the relation, inside the declaring definition only. *)
let abstract_rel_binders (args : A.ty list) : string list =
  if !current_abstracts = [] then []
  else
    List.concat_map
      (fun (t : A.ty) ->
        match unlinear t with
        | A.TyRefine (_, _, pred) ->
          List.concat_map
            (fun (n, xs, _) ->
              if List.mem n !current_abstracts && List.length xs >= 2 then List.filter_map Fun.id xs else [])
            (Refine_abstract.applications_n pred)
        | _ -> [])
      args

(* The span of a slot predicate, for a declaration warning; [fallback] (the
   container name's) for a shape with no span of its own. *)
let pred_span (fallback : A.span) (e : A.expr) : A.span =
  match e with
  | A.EApp (_, _, sp) | A.ELit (_, sp) | A.EIf (_, _, _, sp) | A.ECon (_, _, sp) | A.EField (_, _, sp) -> sp
  | A.EVar n -> n.A.span
  | _ -> fallback

(* One container application's entry and the RELATION issues found at this
   application (not inside its arguments; each nested application reports its
   own when the declaration walk reaches it).

   Relations (multi-arg design 2026-10-18 §1.3, phase 1b): inside one type
   application a slot predicate sees the binders of ALL sibling slots, in any
   order, and a sibling binder shadows a value parameter of the same name.
   Each top-level conjunct of slot [i]'s predicate that names a sibling
   binder goes into one relation over [i] and those siblings; the other
   conjuncts stay slot [i]'s fact (a slot left with none is empty, its sort
   marker kept in the relation).  A relation is kept only when it is
   well-formed for a CONCRETE relation (§1.4); otherwise it is dropped (never
   assumed, never obliged) and an issue says why, for [warn_predicate_ty]:

   - W2: every related slot is a scalar (its base is no container type);
   - W4: the container is entry-shaped for the related slots ([entry_shaped]);
   - a sibling binder spelled on two other slots is ambiguous;
   - a slot INSIDE a nested container naming a sibling binder (`Assoc({x :
     Int | true}, List({y : Int | y > x}))`) relates values across nesting
     levels: the nested slot is dropped (I2, §8).

   Without a sibling-binder reference this is exactly the pre-1b reading:
   the same slots, [rels = []]. *)
let rec elem_app (cname : A.name) (args : A.ty list) : entry option * (A.span * string) list =
  (* The entry's container is the declaration's own spelling, so a
     qualified `Deque.Deque({…})` and the callee's `Deque(a)` agree. *)
  let c = canonical_type_name cname.A.txt in
  let rel_binders = abstract_rel_binders args in
  (* A type-variable slot admitted only because a sibling's abstract
     relation names its binder (§5.2); a literally-`true` one is emptied
     once the relations are read. *)
  let via_rel = ref [] in
  let read (i : int) (arg : A.ty) : elem option =
    match refined_param_ty (Some arg) with
    | Some r -> Some (Refined r)
    | None ->
      match abstract_tyvar_slot arg with
      | Some r -> Some (Refined r)
      | None ->
        (match unlinear arg with
         | A.TyRefine (A.TyVar _, Some { A.txt = b; _ }, pred) when b <> "_" && List.mem b rel_binders ->
           via_rel := i :: !via_rel;
           Some (Refined (b, pred, None))
         | _ ->
           (match elem_refinement (Some arg) with
            | Some inner -> Some (Container inner)
            | None -> None))
  in
  let slots = Array.of_list (List.mapi read args) in
  let n = Array.length slots in
  let issues = ref [] in
  let warn sp text = issues := (sp, "This relation is not checked: " ^ text) :: !issues in
  (* Every slot's binder and sort marker as READ, before the loop below
     empties a slot whose conjuncts all became relations: two slots naming
     each other (`Assoc({x : Int | x < y}, {y : Int | y > x})`) would
     otherwise find the first slot already emptied (review I1). *)
  let read_binders = Array.map (function Some (Refined (b, _, _)) when b <> "_" -> Some b | _ -> None) slots in
  let read_markers = Array.map (function Some (Refined (_, _, m)) -> m | _ -> None) slots in
  let binder_at j = read_binders.(j) in
  let binders = List.init n (fun j -> (j, binder_at j)) |> List.filter_map (fun (j, b) -> Option.map (fun b -> (j, b)) b) in
  let base_is_container (j : int) : string option =
    let rec base (t : A.ty) =
      match unlinear t with A.TyRefine (b, _, _) -> base b | t -> t
    in
    match List.nth_opt args j with
    | Some t ->
      (match base t with
       | A.TyCon ({ A.txt = bc; _ }, _) when is_container_type bc -> Some bc
       | _ -> None)
    | None -> None
  in
  let rels = ref [] in
  for i = 0 to n - 1 do
    match slots.(i) with
    | Some (Refined (b, p, srt)) ->
      (* The sibling binders slot [i] can see: every other slot's, except one
         its own binder shadows. *)
      let sibs = List.filter (fun (j, bj) -> j <> i && bj <> b) binders in
      let names_of q = List.filter (fun (_, bj) -> expr_mentions [ bj ] q) sibs in
      let cs = conjuncts_of p in
      let rel_cs, own_cs = List.partition (fun q -> names_of q <> []) cs in
      if rel_cs <> [] then begin
        let conj = function
          | [] -> A.ELit (A.LitBool true, A.dummy_span)
          | q :: qs -> List.fold_left (fun a q -> A.EApp (A.EVar { A.txt = "&&"; A.span = A.dummy_span }, [ a; q ], A.dummy_span)) q qs
        in
        let rel_pred = conj rel_cs in
        let sp = pred_span cname.A.span (List.hd rel_cs) in
        let named = List.concat_map names_of rel_cs in
        let js = List.sort_uniq compare (List.map fst named) in
        let related = List.sort_uniq compare (i :: js) in
        let name_of j = if j = i then (if b = "_" then "_" else b) else Option.value ~default:"_" (binder_at j) in
        let dup =
          List.find_opt
            (fun (_, bj) -> List.length (List.filter (fun (_, bk) -> bk = bj) sibs) > 1)
            named
        in
        (match dup with
         | Some (_, bj) ->
           warn sp
             (Printf.sprintf "`%s` names two sibling slots of this `%s`, so the relation does not say which" bj c)
         | None ->
           (match List.find_map (fun j -> Option.map (fun bc -> (j, bc)) (base_is_container j)) related with
            | Some (j, bc) ->
              warn sp
                (Printf.sprintf
                   "`%s` is a `%s` slot, and a relation between element slots relates scalar slots \
                    (Int, Bool, String, Float, a record or a type variable), not a nested container"
                   (name_of j) bc)
            | None ->
              (match entry_shaped ~name_of c related with
               | Error why -> warn sp why
               | Ok () ->
                 let marker j = read_markers.(j) in
                 rels :=
                   { rel_args = List.map (fun j -> (j, (if j = i then b else Option.get (binder_at j)), (if j = i then srt else marker j))) related
                   ; rel_pred }
                   :: !rels)));
        slots.(i) <- (if own_cs = [] then None else Some (Refined (b, conj own_cs, srt)))
      end
    | _ -> ()
  done;
  (* A nested slot naming one of this application's binders: across nesting
     levels, dropped. *)
  Array.iteri
    (fun i s ->
      match s with
      | Some (Container inner) ->
        let sibs = List.filter_map (fun (j, b) -> if j <> i then Some b else None) binders in
        if elem_entry_mentions sibs inner then begin
          warn cname.A.span
            (Printf.sprintf
               "a slot inside the nested `%s` names a binder of this `%s`, and a relation relates \
                slots of one type application, not values across nesting levels"
               inner.cont c);
          slots.(i) <- None
        end
      | _ -> ())
    slots;
  List.iter
    (fun i ->
      match slots.(i) with
      | Some (Refined (_, A.ELit (A.LitBool true, _), _)) -> slots.(i) <- None
      | _ -> ())
    !via_rel;
  let slots = Array.to_list slots and rels = List.rev !rels in
  ( (if List.exists Option.is_some slots || rels <> [] then Some (normalize_entry { cont = c; slots; rels })
     else None)
  , List.rev !issues )

and elem_refinement (t : A.ty option) : entry option =
  match Option.map unlinear t with
  (* A refinement on the CONTAINER itself (`{List({Int | p}) | len(_) > 0}`)
     is a fact about the container, carried by [scope]; the element slots are
     those of its base. *)
  | Some (A.TyRefine (base, _, _)) -> elem_refinement (Some base)
  | Some (A.TyCon (cn, args)) when args <> [] && is_container_type cn.A.txt -> fst (elem_app cn args)
  | _ -> None

(* The relation issues of the application at the top of [t] (see [elem_app]),
   for the declaration walk ([Refine_check.warn_predicate_ty]), which reaches
   every nested application itself. *)
let relation_issues (t : A.ty) : (A.span * string) list =
  match unlinear t with
  | A.TyCon (cn, args) when args <> [] && is_container_type cn.A.txt -> snd (elem_app cn args)
  | _ -> []

(* Every relation issue anywhere in [t] (the audit asks whether ITS site's
   predicate was dropped). *)
let rec relation_issues_deep (t : A.ty) : (A.span * string) list =
  let here = relation_issues t in
  here
  @
  match t with
  | A.TyRefine (b, _, _) | A.TyLinear (_, b) | A.TyScoped b | A.TyNeeds (b, _) -> relation_issues_deep b
  | A.TyCon (_, ts) | A.TyTuple ts -> List.concat_map relation_issues_deep ts
  | A.TyArrow (a, b) -> relation_issues_deep a @ relation_issues_deep b
  | A.TyRecord fs -> List.concat_map (fun (_, t) -> relation_issues_deep t) fs
  | A.TyChan _ | A.TyVar _ | A.TyNat _ | A.TyNatOp _ -> []

(* A function's element RETURN (leftovers design 2026-10-18 §5.1): today's
   container return, or a TUPLE of them, one entry per component (`None`: that
   component carries no element refinement).  A tuple counts only when some
   component has an entry; a nested tuple or a tuple inside a container reads
   [None] for that component (out of scope).  Read under whatever
   [current_abstracts] the caller set, exactly as [elem_refinement]. *)
type ret_elems =
  | Single of entry
  | Tuple of entry option list

let ret_elems_of_ty (t : A.ty option) : ret_elems option =
  let rec strip (t : A.ty) = match unlinear t with A.TyRefine (b, _, _) -> strip b | t -> t in
  match Option.map strip t with
  | Some (A.TyTuple ts) ->
    let comps = List.map (fun c -> elem_refinement (Some c)) ts in
    if List.exists Option.is_some comps then Some (Tuple comps) else None
  | _ -> Option.map (fun e -> Single e) (elem_refinement t)

(* Every entry of a [ret_elems] (never empty: a [Tuple] has at least one). *)
let ret_entries : ret_elems -> entry list = function
  | Single e -> [ e ]
  | Tuple comps -> List.filter_map Fun.id comps

let cont_add_param (ce : contenv) (p : A.param) : contenv =
  let ce = cont_shadow ce [ p.A.param_name.A.txt ] in
  match elem_refinement p.A.param_ty with
  | Some e -> (p.A.param_name.A.txt, e) :: ce
  | None -> ce

let cont_add_fnparam (ce : contenv) : A.fn_param -> contenv = function
  | A.FPNamed p | A.FPDefault (p, _) -> cont_add_param ce p
  | A.FPPat pat -> cont_shadow ce (pat_binders pat)

(* A parameter LIST binds simultaneously: an entry naming a sibling parameter
   (`fn f(xs : List({Int | _ < n}), n : Int)`) is about that very parameter,
   so it must not be retired by the sibling's own binding the way a later
   rebinding retires it ([cont_add_param] folded left would drop `xs` when it
   reaches `n`).  The outer env is shadowed by every name first, by mention;
   the parameters' own entries then go in by key only. *)
let cont_add_params (ce : contenv) (ps : A.param list) : contenv =
  let names = List.map (fun (p : A.param) -> p.A.param_name.A.txt) ps in
  List.fold_left
    (fun ce (p : A.param) ->
      let n = p.A.param_name.A.txt in
      let ce = List.filter (fun (k, _) -> k <> n) ce in
      match elem_refinement p.A.param_ty with Some e -> (n, e) :: ce | None -> ce)
    (cont_shadow ce names) ps

(* The same for a function's clause parameters, into an EMPTY env. *)
let cont_of_fnparams (ps : A.fn_param list) : contenv =
  List.fold_left
    (fun ce -> function
      | A.FPNamed p | A.FPDefault (p, _) ->
        let n = p.A.param_name.A.txt in
        let ce = List.filter (fun (k, _) -> k <> n) ce in
        (match elem_refinement p.A.param_ty with Some e -> (n, e) :: ce | None -> ce)
      | A.FPPat pat ->
        let bs = pat_binders pat in
        List.filter (fun (k, _) -> not (List.mem k bs)) ce)
    [] ps

(* A `let` enters the channel through an ANNOTATION only when its element
   obligations were PROVED (the caller passes [~proved]; the same rule
   [check_let_annotation] applies to a scalar annotation: an unproven
   annotation grants nothing), or as a straight alias of a variable already
   in it. *)
let cont_add_binding ~(proved : bool) (ce : contenv) (b : A.binding) : contenv =
  let ce = cont_shadow ce (pat_binders b.A.bind_pat) in
  match b.A.bind_pat with
  | A.PatVar n ->
    (match elem_refinement b.A.bind_ty with
     | Some e when proved -> (n.A.txt, e) :: ce
     | Some _ -> ce
     | None ->
       (match b.A.bind_expr with
        | A.EVar { A.txt = y; _ } ->
          (match List.assoc_opt y ce with Some e -> (n.A.txt, e) :: ce | None -> ce)
        | _ -> ce))
  | _ -> ce

(* A one-parameter signature carrying an element refinement, so one element
   (or the symbolic element of a container-typed variable) is checked by
   [check_call] exactly like an argument. *)
let elem_sig ~(name : string) ((binder, pred, sort) : string * A.expr * string option) : fn_sig =
  { param_names = [ name ]
  ; param_str = [ sort = Some str_sort ]
  ; param_scalar = [ scalar_sort_or_int sort ]
  ; param_tys = [ None ]
  ; refined = [ { idx = 0; binder; pred; sort } ]
  ; ret = None
  ; ret_sort = None
  ; ret_ty = None }

(* The SMT sort of a declared type when it names a registered record — through
   a refinement wrapper too, so `c : {v : Config | …}` is tracked as well (its
   predicate still travels through [scope]; this records only the sort). *)
let record_sort_of_ty : A.ty option -> string option = function
  | Some (A.TyCon ({ A.txt = name; _ }, []) as t) when is_record_base t ->
    Some (adt_sort_name ~arity:0 name)
  | Some (A.TyRefine ((A.TyCon ({ A.txt = name; _ }, []) as b), _, _)) when is_record_base b ->
    Some (adt_sort_name name)
  | _ -> None

let recenv_add_param (re : recenv) (p : A.param) : recenv =
  let re = recenv_shadow re [ p.A.param_name.A.txt ] in
  match record_sort_of_ty p.A.param_ty with
  | Some s -> (p.A.param_name.A.txt, s) :: re
  | None -> re

let recenv_add_fnparam (re : recenv) : A.fn_param -> recenv = function
  | A.FPNamed p | A.FPDefault (p, _) -> recenv_add_param re p
  | A.FPPat pat -> recenv_shadow re (pat_binders pat)

(* `let c : Config = …` takes the sort from the annotation; an UNANNOTATED
   `let c = d` whose RHS is a variable already known to be a record propagates
   that sort, since `c` and `d` denote the same value and so may share one SMT
   constant.  Everything else only shadows.  Note the shadowing happens FIRST,
   so `let c = c` finds nothing to propagate and the name simply leaves the
   env — the conservative direction. *)
let recenv_add_binding (re : recenv) (b : A.binding) : recenv =
  let re = recenv_shadow re (pat_binders b.A.bind_pat) in
  match b.A.bind_pat with
  | A.PatVar n ->
    (match record_sort_of_ty b.A.bind_ty with
     | Some s -> (n.A.txt, s) :: re
     | None ->
       (match b.A.bind_expr with
        | A.EVar { A.txt = y; _ } ->
          (match List.assoc_opt y re with Some s -> (n.A.txt, s) :: re | None -> re)
        | _ -> re))
  | _ -> re

let scope_add_param (sc : scope) (p : A.param) : scope =
  let sc = scope_shadow sc [ p.A.param_name.A.txt ] in
  match refined_scope_ty p.A.param_ty with
  | Some r -> (p.A.param_name.A.txt, r) :: sc
  | None -> sc

let scope_add_fnparam (sc : scope) : A.fn_param -> scope = function
  | A.FPNamed p | A.FPDefault (p, _) -> scope_add_param sc p
  | A.FPPat pat -> scope_shadow sc (pat_binders pat)

(* A postcondition-derived entry whose predicate mentions the `let`'s own
   binder denotes the PRE-binding value under the post-binding name (the
   actuals were substituted by [postcond_of] before the binding took effect).
   Filing it would collapse two values onto one SMT symbol and, for a
   relational promise like `_ == n + 1`, manufacture a contradiction that
   proves every goal.  Declining is the only sound choice: the pre-binding
   symbol has already been retired by [scope_shadow]. *)
let self_mentioning (pat : A.pattern) (pred : A.expr) : bool =
  expr_mentions (pat_binders pat) pred

(* `len(_) == k` for a Cons/Nil chain ending in `Nil` (k cells), or
   `len(_) == len(t) + k` for one ending in a variable `t`; [None] for any
   other expression.  Only a constructor chain counts: a bare `let ys = xs`
   is an alias, not a length fact, and is left to the other channels. *)
let list_len_pred ~(span : A.span) (e : A.expr) : A.expr option =
  let v x = A.EVar { A.txt = x; A.span = span } in
  let app f args = A.EApp (v f, args, span) in
  let lit k = A.ELit (A.LitInt k, span) in
  let rec go k e =
    match e with
    | A.ECon ({ A.txt = "Nil"; _ }, [], _) -> Some (lit k)
    | A.ECon ({ A.txt = "Cons"; _ }, [ _; tl ], _) -> go (k + 1) tl
    | A.EVar { A.txt = t; _ } when k > 0 && t <> "_" ->
      Some (app "+" [ app "len" [ v t ]; lit k ])
    | _ -> None
  in
  match e with
  | A.ECon ({ A.txt = ("Nil" | "Cons"); _ }, _, _) ->
    Option.map (fun rhs -> app "==" [ app "len" [ v "_" ]; rhs ]) (go 0 e)
  | _ -> None

(* [postcond] resolves a callee name AND the call's actual arguments to the
   callee's return refinement, already instantiated in the CALLER's namespace.
   An explicit annotation always wins; only an UNANNOTATED `let` whose RHS is a
   direct named call falls back to the callee's declared postcondition. *)
let scope_add_binding
    ~(postcond : string -> A.expr list -> (string * A.expr * string option) option)
    (sc : scope) (b : A.binding) : scope =
  (* Shadow first: `let c = neg()` followed by `let c = 5` must not leave the
     first `c`'s postcondition attached to the second. *)
  let sc = scope_shadow sc (pat_binders b.A.bind_pat) in
  match b.A.bind_pat, refined_scope_ty b.A.bind_ty with
  | A.PatVar n, Some r -> (n.A.txt, r) :: sc
  | A.PatVar n, None ->
    (match b.A.bind_expr with
     (* `let n = List.length(xs)` (gap L4): `n == len(xs)`, an Int entry the
        scalar consumers read through their measure resolver onto the very
        `len$xs` a `List.nth(xs, i)` goal uses, so `if i < n` bounds the
        index.  The `len` alias's own gate (the stdlib's `List.length`, not
        withdrawn).  It mentions `xs`, so [scope_shadow] retires it when `xs`
        is rebound, and [self_mentioning] declines `let xs = List.length(xs)`. *)
     | A.EApp (A.EVar { A.txt = "List.length"; _ }, [ (A.EVar _ as arg) ], _)
       when measure_alias "List.length" = Some "len" && not (is_axiom_measure "len") ->
       let sp = n.A.span in
       let v x = A.EVar { A.txt = x; A.span = sp } in
       let pred = A.EApp (v "==", [ v "_"; A.EApp (v "len", [ arg ], sp) ], sp) in
       if self_mentioning b.A.bind_pat pred then sc else (n.A.txt, ("_", pred, None)) :: sc
     | A.EApp (A.EVar { A.txt = fname; _ }, args, _) ->
       (* An INT-sorted postcondition seeds the refined-local scope: [scope]
          entries with sort [None] are declared `Int` by [scope_facts] and
          [reflect_scalar].

          A RECORD-sorted one may too.  [record_self]'s variable branch already
          knows how to read such an entry — it declares the name at the
          record's datatype sort and resolves the carried predicate's
          `b.field` projections against that same term — it simply never saw
          one, because an annotated `let c : {v : Cfg | …} = …` was the only
          way to produce it.  So `let c = mk()` followed by `needLow(c)` was
          skipped even though the direct `needLow(mk())` is now checked; the
          two spellings must agree.

          A plain multi-constructor ADT (`Tree`, `List(a)`) may too, at the
          MEASURE-ONLY marker ([meas_sort_prefix]): [load_scope_measure_facts]
          already reads exactly this shape for a refined PARAMETER
          ([scope_add_param]) and treats a `$Meas:`-marked entry as an
          assumption over the same measure-application symbol its goal uses,
          so seeding one here for an unannotated `let` makes the two spellings
          agree the same way the record case above does.

          [postcond] (via [return_refine_sorted]) reports a plain ADT return at
          its bare registered sort (`"M_Tree"`, from [is_adt_base]/
          [adt_sort_name]) — the same convention [refined_param_ty] uses for a
          refined PARAMETER — not at the `$Meas:`-prefixed marker
          [refined_scope_ty] gives a directly-annotated local.  A non-record
          registered ADT sort is re-tagged with [meas_sort_prefix] here so the
          entry lands on the one spelling every scope consumer
          ([load_scope_measure_facts] and its constructor-tag analogue) already
          reads.

          A String postcondition is still refused, but not because
          [refined_scope_ty] cannot carry one — it has a `str_sort` arm.  The
          gap is one step earlier: [return_refine_sorted] has no String arm at
          all, so [postcond] never REPORTS a String return in the first place
          and there is nothing here to admit.

          ── The SELF-REBINDING guard on the ADT arm ────────────────────────
          [scope_shadow] above retires PRE-EXISTING entries whose predicate
          mentions one of this binding's binders.  The entry created HERE needs
          the identical test applied to itself, and for the identical reason:

            let t = push2(t, u)   -- push2 : {Tree | size(_) > size(t) + size(u)}
            needs_smaller(w, t)   -- wants size(t) < size(w), for arbitrary w

          [postcond_of] substitutes the call's ACTUALS, so `t` in the stored
          predicate denotes the value BEFORE this binding.  But the entry is
          filed under the name `t`, and [load_scope_measure_facts] accepts the
          entry's own name as a spelling of the promised value ([is_self_spelling]
          — correct for a refined PARAMETER, where the two really are the same
          value, and wrong here).  The two collide onto one symbol and the
          assumption becomes `size(t) > size(t) + size(u)`, i.e. `0 > size(u)` —
          a CONTRADICTION under the `size >= 0` axiom, which discharges any goal
          whatsoever.  A vacuously valid VC is a false proof, the one outcome
          this subsystem exists to prevent.

          Refusing to file such an entry is the whole fix: the predicate is
          simply not usable at this name.  Note this hazard predates the
          relational widening only in the sense that it was ACCIDENTALLY
          masked — before it, `size(u)` was untranslatable and [smt_of] dropped
          the predicate whole.

          The guard ([self_mentioning], defined above) applies to all THREE
          arms below, not just this ADT one.  The scalar and record arms have
          the identical shape and the identical latent hole (reachable on the
          parent commit through [reflect_scalar]'s `foreign_var` channel,
          which never went through [load_scope_measure_facts] at all); there
          is nothing ADT-specific about the hazard, so there is nothing
          ADT-specific about the fix. *)
       (match postcond fname args with
        | Some (binder, pred, m)
          when scalar_sort_of_marker m <> None
               && not (self_mentioning b.A.bind_pat pred) ->
          (n.A.txt, (binder, pred, m)) :: sc
        | Some (binder, pred, Some srt)
          when is_record_sort srt && not (self_mentioning b.A.bind_pat pred) ->
          (n.A.txt, (binder, pred, Some srt)) :: sc
        | Some (binder, pred, Some srt)
          when Hashtbl.mem adt_ctors srt && (not (is_tuple_adt srt))
               && not (self_mentioning b.A.bind_pat pred) ->
          (n.A.txt, (binder, pred, Some (meas_sort_prefix ^ srt))) :: sc
        | Some _ | None -> sc)
     (* A list of EXACTLY-KNOWN length — a literal `[a, b, c]`, `[]`, or any
        Cons/Nil chain ending in `Nil` ([list_len]) — files `len(_) == k`,
        the very entry a parameter `n : {List(_) | len(_) == k}` gets from
        [refined_scope_ty], so [load_scope_measure_facts] reads it with no
        new consumer.  The direct call `List.head([1, 2, 3])` already reflects
        the literal's length at the argument; this makes `let t = [1, 2, 3]`
        then `List.head(t)` agree with it (2026-10-24 stdlib audit, row 2).

        Sound by construction: the length of a Cons/Nil chain is the number
        of its cells whatever the heads are, and the predicate names nothing
        but `_`, so no rebinding can make it stale except one of [n] itself,
        which [scope_shadow] above (and at every later binder) retires.
        Declined when a user `@[measure]` took the name `len` (then `len` is
        not list length) or `List` is not a registered datatype. *)
     (* The same for a chain ending in a NAME, `Cons(h, t)`: `len(_) ==
        len(t) + 1`, the measure's own defining equation (gap L2).  That
        predicate mentions `t`, so it takes [self_mentioning]'s guard like
        every relational entry above (`let t = Cons(x, t)` is about the NEW
        `t`: declined), and [scope_shadow] retires it when `t` is rebound
        later. *)
     | rhs ->
       (match list_len_pred ~span:n.A.span rhs with
        | Some pred
          when (not (is_axiom_measure "len"))
               && Hashtbl.mem adt_ctors (adt_sort_name "List")
               && not (self_mentioning b.A.bind_pat pred) ->
          (n.A.txt, ("_", pred, Some (meas_sort_name "List"))) :: sc
        | _ -> sc))
  | _ -> sc

(* =================================================================
   §11 Signature extraction and definition collection
   ================================================================= *)

(* ── Collect signatures, keyed by bare + qualified name ──────────────────── *)
(* An UNANNOTATED parameter (`fn insert(s, elem, cmp)`) is parsed as a
   pattern parameter `FPPat (PatVar s)`, not an `FPNamed`.  Until 2026-09-13
   it was recorded as "_" here, so a relational postcondition mentioning it
   (`elts(_) == union(elts(s), singleton(elem))`) was [Unusable] and never
   reached a call site — every unannotated stdlib function's contract was
   silently inert.  A variable pattern IS a name; only a genuinely
   destructuring pattern has none. *)
let param_name_of : A.fn_param -> string = function
  | A.FPNamed p | A.FPDefault (p, _) -> p.A.param_name.A.txt
  | A.FPPat (A.PatVar n) -> n.A.txt
  | A.FPPat _ -> "_"

let param_ty_of : A.fn_param -> A.ty option = function
  | A.FPNamed p | A.FPDefault (p, _) -> p.A.param_ty
  | A.FPPat _ -> None

let sig_of_clause (c : A.fn_clause) : fn_sig =
  let param_names = List.map param_name_of c.A.fc_params in
  let param_str = List.map (fun fp -> is_string_param_ty (param_ty_of fp)) c.A.fc_params in
  let param_scalar =
    List.map (fun fp -> scalar_sort_of_param_ty (param_ty_of fp)) c.A.fc_params
  in
  let refined =
    List.mapi (fun idx fp -> (idx, fp)) c.A.fc_params
    |> List.filter_map (fun (idx, fp) ->
           match fp with
           | A.FPNamed p | A.FPDefault (p, _) ->
             (* [refined_param_ty] admits all four refinable bases — Int,
                String, variant ADT and record — so a record-refined parameter
                (`{v : Config | v.port >= 1}`) reaches [fn_sig.refined] and its
                field predicate is discharged at call sites.  The reported
                `sort` is what selects the String / ADT / record path in
                [check_call]; `None` keeps the Int path unchanged. *)
             (match refined_param_ty p.A.param_ty with
              | Some (binder, pred, sort) -> Some { idx; binder; pred; sort }
              | None -> None)
           | A.FPPat _ -> None)
  in
  let param_tys = List.map param_ty_of c.A.fc_params in
  { param_names; param_str; param_scalar; param_tys; refined; ret = None; ret_sort = None
  ; ret_ty = None }

(* Every function definition keyed by its fully-qualified name (e.g. "A.B.foo"),
   mapping to Some sig when it carries a refinement, None when it does not.
   Recording NON-refined defs too is essential for correct lexical resolution: a
   bare call that resolves to a non-refined sibling must NOT fall through to a
   refined function of the same name in an enclosing module — that would check
   the wrong predicate (a false positive). *)
let sig_of_fn (fd : A.fn_def) : fn_sig =
  let base =
    match fd.A.fn_clauses with
    | c :: _ -> sig_of_clause c
    | [] ->
      { param_names = []; param_str = []; param_scalar = []; param_tys = []; refined = []
      ; ret = None; ret_sort = None; ret_ty = None }
  in
  match return_refine_sorted fd with
  | Some (b, p, srt) -> { base with ret = Some (b, p); ret_sort = srt; ret_ty = fd.A.fn_ret_ty }
  | None -> { base with ret = None; ret_sort = None; ret_ty = fd.A.fn_ret_ty }

(* A block-level `fn n(ps) : ret do body end` ([A.ELetFn]) as the [A.fn_def]
   every piece of function-level machinery consumes — [sig_of_fn] for its
   callers' obligations, [check_fn_post_verdict] for its return refinement,
   [strip_param_refinements] when the local escapes.  One clause, no guard,
   no attributes: that is all the surface syntax of a local function admits.
   Both spans are the [ELetFn]'s own; a diagnostic about the local's return
   points at the whole definition, which is where the contract is written. *)
let local_fn_def (n : A.name) (ps : A.param list) (ret_ty : A.ty option) (body : A.expr)
    (sp : A.span) : A.fn_def =
  { A.fn_name = n; fn_vis = A.Private; fn_doc = None; fn_attrs = []; fn_ret_ty = ret_ty
  ; fn_clauses =
      [ { A.fc_params = List.map (fun p -> A.FPNamed p) ps; fc_guard = None; fc_body = body
        ; fc_span = sp; fc_params_span = sp } ]
  ; fn_bounds = []; fn_attr_args = []; fn_needs = None }

(* Record the signature when EITHER side carries a refinement: a function with
   only a refined *return* must be resolvable so its postcondition reaches call
   sites, even though it has no refined params of its own to check. *)
let has_arrow_param (sg : fn_sig) : bool =
  List.exists (function Some (A.TyArrow _) -> true | _ -> false) sg.param_tys

(* …or a parameter whose CONTAINER type carries an element refinement
   (`xs : List({Int | _ > 0})`): [fn_sig.refined] is empty for it (the
   refinement is not outermost), but [Refine_check.check_arg_elements] needs
   the signature to file the element obligations, so it must be resolvable. *)
let has_elem_param (sg : fn_sig) : bool =
  List.exists (fun t -> elem_refinement t <> None) sg.param_tys

(* …and when a parameter is FUNCTION-typed (`apply(f : Int -> Int, x)`):
   such a signature carries no obligation of its own ([refined] is empty, so
   every consumer that iterates it does nothing), but the pass-site check in
   [Refine_check.visit] needs the arrow's domain to oblige whoever passes a
   refined callable there — see [fn_sig.param_tys]. *)
(* Every definition keeps its signature since 2026-09-13 (P3 design §2c):
   `List.head : List(a) -> Option(a)` carries no refinement, arrow or element
   contract of its own, yet its DECLARED types are what lets a container's
   element refinement flow through it ([Refine_check]'s block walk).  Every
   consumer iterates [refined] (empty here) or reads [ret] ([None] here), so
   an unrefined signature obliges and assumes nothing; the resolution result
   `Some None` ("a real but unrefined callee") is thereby retired in favour
   of `Some (Some sg)` with nothing in it. *)
let entry_of_sig (sg : fn_sig) : fn_sig option =
  ignore (has_arrow_param, has_elem_param);
  Some sg

(* ── Which `impl` method contracts may be trusted ──────────────────────────
   An `impl` method is callable under the enclosing module's spelling exactly
   like a `fn`, and [visit_decl] now walks its BODY and would ASSUME its
   parameter refinements as facts.  A predicate assumed inside a body but never
   demanded of any caller is assume-without-check: `fn run(b, k : {Int|k != 0})`
   made `m / k` dischargeable under `cap no_panic` while `run(Box(4), 0)` was
   accepted, and the program divided by zero at run time.  Registering the
   contract in [collect_all_defs] is what obliges the caller.

   But a name only denotes ONE contract when it is unambiguous.  It is not when

     - a `fn` in the same decl list already owns the name (a module with both
       `fn map` and `impl Functor(T) do fn map`), or
     - two impls define the method (`impl Show(Int)` / `impl Show(String)` both
       give `show`), or
     - a `use` in the same decl list imports the name from elsewhere
       (`use Other.{run}` beside `impl Runner(Box) do fn run`),

   because a call resolved by NAME cannot tell which contract applies, and
   checking correct code against a predicate it never touches is the one
   failure this subsystem must never have.  So: adoptable names get their
   contract registered (callers obliged, body may assume); the rest are
   registered nowhere AND have their bodies walked with parameter refinements
   STRIPPED.  Unenforced means unusable in BOTH directions.

   `use` is the third competitor, and the one this function used to miss: a
   `use Other.{run}` binds a bare `run` in exactly the scope the impl method is
   callable from, so the name no longer denotes one contract even though only
   one impl in this decl list defines it.  Adopting it would oblige callers to
   satisfy a predicate the call may never reach — the false positive above,
   arrived at from the other direction.

   Which names a `use` binds is only knowable for the ENUMERATED selector
   ([UseNames]: `use Other.{run}`, `use Other.run`, `import Other, only: [run]`).
   [UseAll] and [UseExcept] name a module this function cannot see, so their
   import set is undecidable HERE and the rule fails CLOSED: every impl method
   in the decl list is withdrawn.  Note [UseAll] is NOT only the `.*` spelling —
   a bare `import Other` parses to it too (parser.mly, `import_path_tail`'s
   empty alternative), and that is the spelling real programs use.  [UseSingle]
   (`use Other`) binds the module itself, not any bare name, so it competes with
   nothing.  Failing closed costs only silence; failing open costs a false
   positive, and this subsystem trades the first for the second by design.

   Scope note: the competition is decl-list-local, matching this function's
   own input.  A `use` in an ENCLOSING module also binds names lexically inside
   a nested one; that case is still adopted.  Widening it is a further
   withdrawal, safe in the same direction, and deliberately not taken here
   without a witness.

   This function is the single definition of that rule.  [division_safety]
   consults it too, so the two passes cannot drift apart. *)
let adoptable_impl_methods (decls : A.decl list) : string list =
  let fns = Hashtbl.create 16 in
  let counts = Hashtbl.create 16 in
  (* An unresolvable import: some name set we cannot enumerate is in scope. *)
  let opaque_import = ref false in
  List.iter
    (function
      | A.DFn (fd, _) -> Hashtbl.replace fns fd.A.fn_name.A.txt ()
      | A.DUse (ud, _) ->
        (match ud.A.use_sel with
         | A.UseNames ns ->
           List.iter (fun (n : A.name) -> Hashtbl.replace fns n.A.txt ()) ns
         | A.UseAll | A.UseExcept _ -> opaque_import := true
         | A.UseSingle -> ())
      | A.DImpl (idf, _) ->
        List.iter
          (fun ((mn : A.name), _) ->
            Hashtbl.replace counts mn.A.txt
              (1 + Option.value ~default:0 (Hashtbl.find_opt counts mn.A.txt)))
          idf.A.impl_methods
      | _ -> ())
    decls;
  if !opaque_import then []
  else
    Hashtbl.fold
      (fun name n acc -> if n = 1 && not (Hashtbl.mem fns name) then name :: acc else acc)
      counts []

let collect_all_defs (decls : A.decl list) : (string, fn_sig option) Hashtbl.t =
  let tbl = Hashtbl.create 128 in
  let qualify prefix n = if prefix = "" then n else prefix ^ "." ^ n in
  let rec go prefix decls =
    let adoptable = adoptable_impl_methods decls in
    List.iter
      (function
        | A.DFn (fd, _) ->
          Hashtbl.replace tbl (qualify prefix fd.A.fn_name.A.txt) (entry_of_sig (sig_of_fn fd))
        | A.DImpl (idf, _) ->
          List.iter
            (fun ((mn : A.name), (fd : A.fn_def)) ->
              if List.mem mn.A.txt adoptable then begin
                let name = qualify prefix mn.A.txt in
                let sg = sig_of_fn fd in
                let sg =
                  if sg.ret <> None && List.mem "assume" fd.A.fn_attrs
                     && not (Proof_trust.allow Proof_trust.Assumed_return name fd.A.fn_name.A.span)
                  then { sg with ret = None }
                  else sg
                in
                Hashtbl.replace tbl name (entry_of_sig sg)
              end)
            idf.A.impl_methods
        | A.DMod (name, _, ds, _) -> go (qualify prefix name.A.txt) ds
        | _ -> ())
      decls
  in
  go "" decls;
  tbl

(* The qualified key of actor [actor]'s handler [msg] in the table
   [collect_handler_sigs] builds: `<Actor>_Msg.<Msg>`, the typechecker's name
   for the actor's message type, dot, the message. *)
let actor_msg_suffix = "_Msg"
let handler_key (actor : string) (msg : string) : string = actor ^ actor_msg_suffix ^ "." ^ msg

(* ── Actor handler contracts ───────────────────────────────────────────────
   `on Inc(n : {Int | n > 0}) do ... end` declares a contract on the MESSAGE
   `Inc(...)`: the typechecker registers each handler's message as an ordinary
   constructor (`typecheck.ml`, the `DActor` arm of the env builder), so the
   single place every route to the handler passes through — `send`,
   `Actor.call`, a generated session endpoint, a message bound to a `let`
   first — is the construction `Inc(x)` itself.  That is where [visit]'s
   [ECon] arm files the obligation, against the signature built here.

   Message constructors are registered by BARE name, program-wide, last one
   wins.  So a name denotes one contract only when exactly one handler in the
   whole decl tree defines it and no `type` variant constructor shares it;
   any clash withdraws the name entirely — no caller obliged, and (see
   [Refine_check.visit_decl]'s `DActor` arm) no handler body assuming.
   Failing closed costs silence; failing open would check a user variant
   `Inc(-1)` against an unrelated actor's predicate, the one failure this
   subsystem must never have.

   Every refined handler is ALSO registered under `<Actor>_Msg.<Msg>`, clash
   or not (gap G4 of specs/2026-11-04-lemmas-hcr-actors-choreography-design.md).
   [Refine_check.handler_resolution] uses that key for a construction it can
   attribute to one actor: written `Tally.Bump(..)`, or bare with a recorded
   type `Tally_Msg`.  A shared name is then obliged per actor instead of
   not at all, and the handler body assumes it (both backends drop another
   actor's or a variant's same-named value; see [Refine_check.visit_decl]'s
   `DActor` arm).  Two actors of the same name (in different modules)
   withdraw the qualified key too. *)
let collect_handler_sigs (decls : A.decl list) : (string, fn_sig) Hashtbl.t =
  let handlers : (string, fn_sig) Hashtbl.t = Hashtbl.create 16 in
  let count : (string, int) Hashtbl.t = Hashtbl.create 16 in
  let ctors : (string, unit) Hashtbl.t = Hashtbl.create 16 in
  let bump n = Hashtbl.replace count n (1 + Option.value ~default:0 (Hashtbl.find_opt count n)) in
  let qualified : (string, fn_sig) Hashtbl.t = Hashtbl.create 16 in
  let actors : (string, int) Hashtbl.t = Hashtbl.create 8 in
  let rec go decls =
    List.iter
      (function
        | A.DActor (_, aname, ad, _) ->
          Hashtbl.replace actors aname.A.txt
            (1 + Option.value ~default:0 (Hashtbl.find_opt actors aname.A.txt));
          List.iter
            (fun (h : A.actor_handler) ->
              bump h.A.ah_msg.A.txt;
              let fd =
                local_fn_def h.A.ah_msg h.A.ah_params None h.A.ah_body h.A.ah_msg.A.span
              in
              let sg = sig_of_fn fd in
              Hashtbl.replace handlers h.A.ah_msg.A.txt sg;
              Hashtbl.replace qualified (handler_key aname.A.txt h.A.ah_msg.A.txt) sg)
            ad.A.actor_handlers
        | A.DType (_, _, _, A.TDVariant vs, _) | A.DAlwaysLinearType (_, _, _, _, A.TDVariant vs, _) ->
          List.iter (fun (v : A.variant) -> Hashtbl.replace ctors v.A.var_name.A.txt ()) vs
        | A.DMod (_, _, ds, _) -> go ds
        | _ -> ())
      decls
  in
  go decls;
  let out = Hashtbl.create 16 in
  Hashtbl.iter
    (fun n sg ->
      (* An ELEMENT-only parameter (`on Push(xs : List({Int | _ > 0}))`)
         counts too (2026-10-29): the handler body assumes it through its
         [contenv], so leaving the message unregistered was
         assume-without-check, the same hole [collect_ctor_sigs] had. *)
      if Hashtbl.find_opt count n = Some 1 && not (Hashtbl.mem ctors n)
         && (sg.refined <> [] || has_elem_param sg) then
        Hashtbl.replace out n sg)
    handlers;
  Hashtbl.iter
    (fun k sg ->
      let actor = String.sub k 0 (String.index k '.' - String.length actor_msg_suffix) in
      if Hashtbl.find_opt actors actor = Some 1 && (sg.refined <> [] || has_elem_param sg) then
        Hashtbl.replace out k sg)
    qualified;
  out

(* ── Stored-field contracts ────────────────────────────────────────────────
   `type Box = { v : {Int | _ > 0} }`, `type W = W({Int | _ > 0})`, and an
   actor's `state { value : {Int | value >= 0} }` each declare a contract on a
   CONSTRUCTION: every record literal, `{ r with ... }` update, or constructor
   application that builds the value must establish the field's predicate,
   and every reader of a stored field may assume it.  The obligation side is
   phrased as a call to a synthesised "constructor signature" — one parameter
   per field, in declaration order, refined where the field is — so
   [check_call] does the work unchanged; the assumption side is
   [field_facts], pushed into the path context whenever a variable of that
   type enters scope ([recenv] is the trigger, since it already tracks
   exactly those variables).

   Keyed by the CONSTRUCTOR's bare name: a record's is its type name, an
   actor's its own name, a variant's the constructor's.  Fail closed on any
   clash — two constructors, or a constructor and an actor message, sharing
   a name withdraw the contract entirely (neither obliged nor assumed),
   exactly as [collect_handler_sigs] does. *)
let ctor_sig_of_fields (ctor : A.name) (fields : (string * A.ty) list) : fn_sig =
  (* A field's binder is normalised to `_`.  `value : {Int | value >= 0}` names
     its binder after the field itself, and inside [check_call] a binder that
     is also the parameter's name collides with the projected actual
     `state.value`: the obligation on `{ state with value: state.value }` came
     back undecided while the identical predicate over `_` proved.  The
     rewrite is exact — the binder is bound by the refinement, so renaming it
     changes nothing the predicate says — and keeps this contract on the path
     every other `_`-bound refinement already takes. *)
  let anon (t : A.ty) : A.ty =
    match unlinear t with
    | A.TyRefine (base, Some b, pred) ->
      A.TyRefine (base, None, subst_params [ (b.A.txt, A.EVar { A.txt = "_"; A.span = b.A.span }) ] pred)
    | t -> t
  in
  let ps =
    List.map
      (fun (n, t) ->
        A.FPNamed { A.param_name = { A.txt = n; A.span = ctor.A.span }; param_ty = Some (anon t)
                  ; param_lin = A.Unrestricted })
      fields
  in
  sig_of_clause
    { A.fc_params = ps; fc_guard = None; fc_body = A.ELit (A.LitBool true, ctor.A.span)
    ; fc_span = ctor.A.span; fc_params_span = ctor.A.span }

type ctor_sigs = {
  by_ctor : (string, fn_sig) Hashtbl.t;
      (* constructor name -> signature; only unambiguous ones with a scalar
         or an element refinement on some field *)
  by_fields : (string list, string) Hashtbl.t;
      (* sorted field-name set -> the unique record/actor constructor with
         exactly those fields, for typing a bare literal `{ v: 0 }`; absent
         when two types share the shape (fail closed) *)
}

let collect_ctor_sigs (decls : A.decl list) : ctor_sigs =
  let all : (string, fn_sig) Hashtbl.t = Hashtbl.create 32 in
  let count : (string, int) Hashtbl.t = Hashtbl.create 32 in
  let shapes : (string list, string list) Hashtbl.t = Hashtbl.create 32 in
  let bump n = Hashtbl.replace count n (1 + Option.value ~default:0 (Hashtbl.find_opt count n)) in
  let add_record (name : A.name) (fields : A.field list) =
    bump name.A.txt;
    let fs = List.map (fun (f : A.field) -> (f.A.fld_name.A.txt, f.A.fld_ty)) fields in
    Hashtbl.replace all name.A.txt (ctor_sig_of_fields name fs);
    let key = List.sort compare (List.map fst fs) in
    Hashtbl.replace shapes key (name.A.txt :: Option.value ~default:[] (Hashtbl.find_opt shapes key))
  in
  let rec go decls =
    List.iter
      (function
        | A.DType (_, name, _, A.TDRecord fields, _)
        | A.DAlwaysLinearType (_, _, name, _, A.TDRecord fields, _) -> add_record name fields
        | A.DActor (_, name, ad, _) ->
          add_record name ad.A.actor_state;
          List.iter (fun (h : A.actor_handler) -> bump h.A.ah_msg.A.txt) ad.A.actor_handlers
        | A.DType (_, _, _, A.TDVariant vs, _) | A.DAlwaysLinearType (_, _, _, _, A.TDVariant vs, _) ->
          List.iter
            (fun (v : A.variant) ->
              bump v.A.var_name.A.txt;
              let fs = List.mapi (fun i t -> (Printf.sprintf "$%d" i, t)) v.A.var_args in
              Hashtbl.replace all v.A.var_name.A.txt (ctor_sig_of_fields v.A.var_name fs))
            vs
        | A.DMod (_, _, ds, _) -> go ds
        | _ -> ())
      decls
  in
  go decls;
  (* A constructor is enforced when a field carries a SCALAR refinement
     ([refined]) or a container field carries an ELEMENT refinement
     ([has_elem_param]: `xs : List({Int | _ > 0})`).  Before 2026-10-29 only
     the first counted, so `type Box = { n : Int, xs : List({Int | _ > 0}) }`
     was never registered and `{ n: 10, xs: [0 - 5] }` filed no obligation at
     all, even under `cap verified`; [Refine_check.check_field_elements] only
     runs for a registered constructor.  An element-only signature has an
     empty [refined], so [field_facts] (the assumption side) adds nothing for
     it: registering it only adds obligations. *)
  let by_ctor = Hashtbl.create 32 in
  Hashtbl.iter
    (fun n sg ->
      if Hashtbl.find_opt count n = Some 1 && (sg.refined <> [] || has_elem_param sg) then
        Hashtbl.replace by_ctor n sg)
    all;
  let by_fields = Hashtbl.create 32 in
  Hashtbl.iter
    (fun key names ->
      (* A synthetic anonymous-parameter record ([Refine_anon]) never takes a
         shape a declared type already has: a literal typed before is typed
         the same way. *)
      let names =
        if List.exists (fun n -> not (Refine_anon.is_synthetic n)) names
        then List.filter (fun n -> not (Refine_anon.is_synthetic n)) names else names in
      match names with [ n ] -> Hashtbl.replace by_fields key n | _ -> ())
    shapes;
  { by_ctor; by_fields }

(* The facts a variable [x] of a refined record/actor type contributes:
   each refined field's predicate with the binder replaced by `x.field`,
   which the path translator reflects through the sort's selector
   ([path_resolve_field]).  Pushed as ordinary path facts, so the shadow
   discipline that retires a fact when [x] is rebound applies unchanged. *)
let field_facts (x : string) ~(span : A.span) (sg : fn_sig) : (A.expr * bool) list =
  List.map
    (fun rp ->
      let fname = List.nth sg.param_names rp.idx in
      let proj = A.EField (A.EVar { A.txt = x; A.span = span }, { A.txt = fname; A.span = span }, span) in
      (* Both spellings of the subject: the binder (`_`, or a declared one),
         AND the field's own name used free — `value : {Int | value >= 0}`
         has binder [None] and refers to `value` exactly as `k : {Int | k >
         0}` refers to its parameter, which [check_call] resolves through
         [param_names]; a fact built here must resolve it the same way or
         it mentions an unbound `value` and is silently dropped. *)
      (subst_params [ (rp.binder, proj); (fname, proj) ] rp.pred, false))
    sg.refined

(* The constructor a [recenv] sort name denotes, when it is a record/actor. *)
let ctor_of_sort (sort : string) : string option =
  match Hashtbl.find_opt adt_ctors sort with
  | Some [ ctor ] when Hashtbl.mem ctor_field_names ctor -> Some ctor
  | _ -> None

(* ── `impl` method contracts, by receiver type ─────────────────────────────
   [collect_all_defs] adopts an `impl` method's contract only when its bare
   name denotes ONE definition.  When it does not — two impls of `at`, or a
   `fn at` beside one — a call `at(Crate(0), -1)` resolves to nothing and no
   caller is obliged.  The call still has exactly one target at runtime: the
   impl for the FIRST argument's type, which is the rule compilation applies
   (`Lower_state.resolve_iface_method`).  This table holds every impl
   method's signature keyed by bare method name, then by the impl's bare type
   name, so [Refine_check.visit] can make that same choice from the
   typechecker's [type_map] (plan phase 5).  Only refined signatures are
   kept; an impl whose type is not a plain constructor (a tuple, a type
   variable) is not indexed, since nothing dispatches on it by name. *)
let collect_impl_sigs (decls : A.decl list) : (string, (string * fn_sig) list) Hashtbl.t =
  let tbl : (string, (string * fn_sig) list) Hashtbl.t = Hashtbl.create 16 in
  let bare n = match String.rindex_opt n '.' with Some i -> String.sub n (i + 1) (String.length n - i - 1) | None -> n in
  let rec go decls =
    List.iter
      (function
        | A.DImpl (idf, _) ->
          (match idf.A.impl_ty with
           | A.TyCon (tn, _) ->
             List.iter
               (fun ((mn : A.name), (fd : A.fn_def)) ->
                 let sg = sig_of_fn fd in
                 if sg.refined <> [] then
                   Hashtbl.replace tbl mn.A.txt
                     ((bare tn.A.txt, sg) :: Option.value ~default:[] (Hashtbl.find_opt tbl mn.A.txt)))
               idf.A.impl_methods
           | _ -> ())
        | A.DMod (_, _, ds, _) -> go ds
        | _ -> ())
      decls
  in
  go decls;
  tbl

(* Erase parameter refinements from [fd], leaving the return refinement alone.
   A stripped parameter contributes no fact to [scope], so a body checked with
   it can discharge nothing from a predicate no caller was obliged to
   establish.  The return refinement is CHECKED rather than assumed, so it
   stays: dropping it would lose a real check, and checking it against the
   original (unstripped) parameters is what [visit_fn] keeps doing. *)
let strip_param_refinement (p : A.param) : A.param =
  let rec strip = function
    | A.TyRefine (t, _, _) -> strip t
    | A.TyLinear (l, t) -> A.TyLinear (l, strip t)
    | t -> t
  in
  { p with A.param_ty = Option.map strip p.A.param_ty }

(* The same erasure over a bare [A.param list] — a lambda's or an actor
   handler's parameters, which carry no [fn_def].  Used by [visit] for exactly
   the reason [strip_param_refinements] exists: until every construction of a
   call through that binder is obliged (see
   specs/plans/2026-09-13-refinement-enforcement-holes-plan.md), a refinement
   declared there is assume-without-check, and `cap verified` accepted
   `need(0)` through `let g = fn (n : {Int | n > 0}) -> need(n)  g(0)`. *)
let strip_params_refinements (ps : A.param list) : A.param list =
  List.map strip_param_refinement ps

let strip_param_refinements (fd : A.fn_def) : A.fn_def =
  let param = strip_param_refinement in
  let fp = function
    | A.FPNamed p -> A.FPNamed (param p)
    | A.FPDefault (p, e) -> A.FPDefault (param p, e)
    | A.FPPat _ as x -> x
  in
  { fd with
    A.fn_clauses =
      List.map
        (fun (c : A.fn_clause) -> { c with A.fc_params = List.map fp c.A.fc_params })
        fd.A.fn_clauses }

