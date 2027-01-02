(** Refinement checking, §1–§6: the SMT encoding and sort discipline.

    The bottom of the refinement pipeline, moved VERBATIM out of
    [Refine_check] (see
    [specs/plans/2026-08-28-refine-check-decomposition.md]).  It is the one
    band in that file with ZERO backward dependencies — nothing here refers to
    anything defined later in the pass — which is why it comes out first.

    Sections, using the numbering of [Refine_check]'s own table of contents:

      §1  Refined parameters and base-type classification
      §2  SMT sorts: strings, scalars, measures, well-sortedness
      §3  Predicate scope and parameter substitution
      §4  Function signatures, measures, and stdlib-provided names
      §5  ADT and record sorts: registry and SMT preamble builders
      §6  AST traversal helpers and measure gating

    ── Why [Refine_check] pulls this back in with [include] ─────────────────

    Not aliases.  This band owns SIXTEEN of the pass's twenty top-level
    mutable cells — [registered_measures], [withdrawals], [adt_ctors],
    [axiom_measures], [ctor_field_sorts], the measure preambles — and every
    one of them is MUTATED from the far end of the pass ([registered_measures]
    is cleared and rebuilt during registration; [withdrawals] is reset per
    module).  [include] re-exports the same ref cell, so those writes still
    land where the readers here look.  Re-declaring a cell instead would
    silently create a SECOND one: the reset would clear a ref nobody reads,
    and every fixture that merely ACCEPTS would still pass.  [refine_check.mli]
    also exports several of these names, which [include] preserves for free. *)

module A = March_ast.Ast
module Smt = March_refine.Smt
module Refine = March_refine.Refine
module Err = March_errors.Errors

(* =================================================================
   §1  Refined parameters and base-type classification
   ================================================================= *)

(* A refined parameter: position, predicate binder, predicate expression, and
   the SMT sort of its base type when that base is NOT `Int`:
     - [str_sort] when the base is `String` — the binder reflects into the
       opaque `Str` sort rather than `Int`;
     - a registered ADT's sort name — the call site reflects the actual
       argument as a datatype term instead of a scalar;
     - a registered 1-constructor RECORD's sort name (`Some "M_Config"`), a
       special case of the ADT line above: the call site additionally resolves
       the predicate's `v.field` projections through that sort's selectors;
     - [None] for a plain `Int`.
   Use [rp_is_str] rather than comparing against [str_sort] by hand, and
   [is_record_sort] rather than testing for a record shape by hand. *)
type rparam = { idx : int; binder : string; pred : A.expr; sort : string option }

let binder_name : A.name option -> string = function
  | None -> "_"
  | Some n -> n.A.txt

let is_int_base : A.ty -> bool = function
  | A.TyCon ({ A.txt = "Int"; _ }, []) -> true
  | _ -> false

let is_string_base : A.ty -> bool = function
  | A.TyCon ({ A.txt = "String"; _ }, []) -> true
  | _ -> false

let is_bool_base : A.ty -> bool = function
  | A.TyCon ({ A.txt = "Bool"; _ }, []) -> true
  | _ -> false

let is_float_base : A.ty -> bool = function
  | A.TyCon ({ A.txt = "Float"; _ }, []) -> true
  | _ -> false

(* =================================================================
   §2  SMT sorts: strings, scalars, measures, well-sortedness
   ================================================================= *)

(* ── The String encoding ───────────────────────────────────────────────────
   `String` is modelled as an UNINTERPRETED SORT and `len` as an uninterpreted
   function `Str -> Int` constrained only by non-negativity.  Each distinct
   string literal appearing in a VC becomes a declared constant with its length
   pinned and its distinctness from every other literal asserted.

   This deliberately stays inside the EUF + linear-arithmetic fragment that
   `Smt.render` already emits — structurally the same trick as list `len`.  We
   do NOT use Z3's string theory (`str.len`, `str.++`, the built-in `String`
   sort, regex): staying decidable and cheap is the whole point of the scoping.

   `Str` is otherwise opaque, with one fact added back: since 2026-09-16 each
   declared string constant carries the ground implication
   `c != "" -> $strlen(c) > 0` (pushed by [Refine_call]'s [pin_nonempty_len]),
   so an `s == ""` guard DOES establish `len(s) > 0` in the else-branch.  That
   is true of byte length — the empty string is the only string of length 0 —
   and it stays inside this fragment: a ground implication per constant, not a
   quantified injectivity axiom, since quantified axioms are what once turned
   every stdlib `Array` bounds check into a 1.5 s `unknown`.  Nothing else
   relates a string's identity to its length.

   All three SMT names below contain `$`, which is legal in an SMT-LIB simple
   symbol but CANNOT occur in a March identifier.  That is load-bearing, not
   cosmetic: a plain `len` symbol collides with any user or stdlib variable
   named `len`, and a colliding `(declare-const len Int)` next to
   `(declare-fun len …)` makes z3 emit an error line.  The solver is one
   long-lived `z3 -in` process shared by the whole compilation and the driver
   reads exactly one verdict line per query, so a single such error
   DESYNCHRONISES the channel and corrupts every subsequent VC in the run. *)
let str_sort = Smt.str_sort
let strlen_fn = Smt.strlen_fn

(* Abstract refinements (design 2026-09-20 §2a).  Inside the definition that
   declares `p`, `p(e)` is the uninterpreted Bool function [abs_sym p] over the
   element.  [current_abstracts] is the declaring function's set, set by
   [Refine_check.visit_fn] for the duration of its walk and empty everywhere
   else, so a call site never translates `p` (it is instantiated there, §2b).
   The `$` prefix keeps the symbol out of the March namespace, as for
   [strlen_fn]. *)
let current_abstracts : string list ref = ref []
let abs_prefix = "$abs_"
let abs_sym (p : string) : string = abs_prefix ^ p
let is_abs_sym (f : string) : bool =
  String.length f > String.length abs_prefix
  && String.sub f 0 (String.length abs_prefix) = abs_prefix

let string_preamble = Smt.string_preamble

(* Does this refined parameter's base type reflect into the `Str` sort?  The
   one place [rparam.sort] is compared against [str_sort]; every other consumer
   of [sort] treats a `Some _` it does not recognise as an ADT sort name. *)
let rp_is_str (rp : rparam) : bool = rp.sort = Some str_sort

(* ── Bool and Float: markers for BUILT-IN SMT sorts ───────────────────────
   The `sort` marker channel ([rparam.sort], [scope]'s third component,
   [fn_sig.ret_sort]) was originally "None = Int, Some s = a DECLARED sort
   name" — an ADT's `M_Foo`, or the opaque `$Str`.  Bool and Float need a third
   shape: a scalar that is neither Int nor a declared sort, but one of Z3's
   BUILT-IN sorts (`Bool`, `Float64`).

   They travel as markers in the same channel, so every consumer that reads a
   `Some s` it does not recognise as an ADT sort name MUST test [is_scalar_sort]
   first.  Handing `$Bool` to the ADT path would emit `(declare-const b $Bool)`
   for a sort nobody declared, and a z3 `(error …)` on the shared `z3 -in`
   channel is the failure this subsystem guards hardest against (it used to
   desynchronise the channel outright; since the containment fix it merely
   makes the VC silently undecidable, which is a quieter but equally real loss).

   Like [str_sort] both names contain `$`, which is a legal SMT-LIB simple
   symbol character but cannot occur in a March identifier or in
   [adt_sort_name]'s output, so neither can ever collide with a real sort. *)
let bool_sort = "$Bool"
let float_sort = "$Float"

let is_scalar_sort (s : string) : bool = s = bool_sort || s = float_sort

(* ── The MEASURE-ONLY marker ───────────────────────────────────────────────
   A fourth shape in the same marker channel, for a refined LOCAL/PARAMETER at
   an ADT base type that the checker carries only through its MEASURES (`len`
   over a list, a user measure over a variant), never as a datatype term.

   It must be readable as "not a scalar, not a record, not `$Str`, and NOT a
   sort any VC may declare a constant at": the value never becomes an SMT term
   here, only `len$x`-style Int symbols standing for measures OF it.  Hence the
   `$Meas:` prefix, which
     - contains `$`, illegal in a March identifier and in [adt_sort_name]'s
       output, so it can never collide with a real declared sort;
     - is distinct from `$Str`/`$Bool`/`$Float` by the `:` and the payload;
     - carries the underlying `M_…` sort name after the prefix, so a future
       consumer that DOES want the datatype sort can recover it, while every
       existing consumer (which tests marker equality against a specific sort
       name, or [is_record_sort], or [scalar_sort_of_marker]) sees a value none
       of its tests match and keeps its previous behaviour.

   The one consumer that had a CATCH-ALL `Some sort_name ->` arm is
   [scope_facts]; it is given an explicit arm below, because declaring a
   constant at the sort `$Meas:M_List` would be a `(declare-const … )` for a
   sort nobody declared — exactly the z3 `(error …)` the marker channel's
   comment above warns about.

   ([meas_sort_name], which needs [adt_sort_name], is defined alongside it.) *)
let meas_sort_prefix = "$Meas:"
let is_meas_sort (s : string) : bool = String.starts_with ~prefix:meas_sort_prefix s

(* The BUILT-IN SMT sort a marker denotes, or [None] when the marker names a
   declared sort (an ADT, a record, `$Str`) and so is not a scalar at all.
   [None] marker = Int is the original, unchanged meaning. *)
let scalar_sort_of_marker : string option -> Smt.sort option = function
  | None -> Some Smt.SInt
  | Some s when s = bool_sort -> Some Smt.SBool
  | Some s when s = float_sort -> Some Smt.SFloat
  | Some _ -> None

(* Same, defaulted to `Int` — for the many sites whose pre-existing behaviour
   for an unrecognised marker was "declare it Int". *)
let scalar_sort_or_int (m : string option) : Smt.sort =
  match scalar_sort_of_marker m with Some s -> s | None -> Smt.SInt

(* A datatype sort's number of type parameters; see [ctor_field_sorts_poly]
   below.  Declared this early because [smt_sort_of_marker] needs it. *)
let adt_arity : (string, int) Hashtbl.t = Hashtbl.create 16

(* The instance of datatype [adt] every term uses today: each type argument is
   the opaque `Elem`.  A name that is not a registered datatype (`$Str`,
   `Elem`) is its own nullary sort. *)
let adt_sort (adt : string) : Smt.sort =
  match Hashtbl.find_opt adt_arity adt with
  | Some n when n > 0 -> Smt.SData (adt, List.init n (fun _ -> Smt.sdata "Elem"))
  | _ -> Smt.sdata adt

(* The full SMT sort a marker denotes, scalar or declared. *)
let smt_sort_of_marker (m : string option) : Smt.sort =
  match scalar_sort_of_marker m with
  | Some s -> s
  | None -> (match m with Some s -> adt_sort s | None -> Smt.SInt)

(* A VC that declares one symbol at two different sorts is REJECTED by z3.  Each
   producer is supposed to agree with every other on a name's sort, and the
   [str_names] / [is_recvar] guards enforce that for the two sorts that existed
   before; this is the belt-and-braces check over the finished declaration list,
   so a path nobody anticipated costs a silent SKIP rather than an `(error …)`
   line on the shared solver channel. *)
let sort_conflict (ds : (string * Smt.sort) list) : bool =
  (* Reflection stage 2: a reflected call's argument is declared at its
     parameter's sort with type variables open (`Elem`), which
     [resolve_sorts] unifies with the concrete declaration of the same name;
     only a clash that no instance reconciles is a conflict there.  Stage 1
     keeps the exact rule. *)
  let rec compatible a b =
    a = b
    ||
    match a, b with
    | Smt.SData ("Elem", []), _ | _, Smt.SData ("Elem", []) -> true
    | Smt.SData (n, xs), Smt.SData (m, ys) -> n = m && List.length xs = List.length ys && List.for_all2 compatible xs ys
    | _ -> false
  in
  let same = if !Reflect_state.arm_on then compatible else ( = ) in
  List.exists (fun (n, s) -> List.exists (fun (n', s') -> n = n' && not (same s s')) ds) ds

(* ── Well-sortedness guard ────────────────────────────────────────────────
   `$Str` is a sort apart, and the rest of the VC language is Int/Bool.  A term
   that mixes them (`(= caller_var $str0)` where the caller variable was
   reflected as an Int) is not merely useless — z3 REJECTS it, with the
   channel-desynchronising consequence described above.  So a term mentioning a
   string is admitted only where it is genuinely well-sorted: as the argument of
   [strlen_fn], or with both sides of an =/≠ being string constants.

   [mentions_str] deliberately stops at [strlen_fn]: `($strlen c)` is an Int and
   may be added, compared and multiplied like any other. *)
(* A reflected symbol's signature (reflection §3.2): its `$Str` positions. *)
let reflected_sig (f : string) : (Smt.sort list * Smt.sort) option =
  match Reflect_state.sig_of f with
  | Some s -> Some (s.Reflect_state.fs_params, s.Reflect_state.fs_ret)
  | None -> None

(* ctor name -> field sorts as the measure sees them (recursive self -> SData adt,
   type params / other ADTs -> opaque "Elem", Int/Bool/String/Float concrete);
   see §5 below.  Here because [mentions_str] and [mentions_float] read it. *)
let ctor_field_sorts : (string, Smt.sort list) Hashtbl.t = Hashtbl.create 32

let str_sorted (s : Smt.sort) = s = Smt.sdata str_sort

(* A constructor application, in either form the translators build. *)
let is_ctor_term (t : Smt.term) : bool =
  match t with
  | Smt.Ctor _ -> true
  | Smt.App (c, _) -> Hashtbl.mem ctor_field_sorts c && reflected_sig c = None
  | _ -> false

let rec mentions_str (is_str : string -> bool) (t : Smt.term) : bool =
  let m = mentions_str is_str in
  match t with
  | Smt.Quant (_, n, sort, g, b) ->
    let local x = if x = n then str_sorted sort else is_str x in
    mentions_str local g || mentions_str local b
  | Smt.App (f, [ _ ]) when f = strlen_fn -> false
  (* Bool-valued; its arguments' sorts are [abstract_preamble]'s concern. *)
  | Smt.App (f, _) when is_abs_sym f -> false
  (* A reflected function (D9): a `$Str` result is a string; a string at a
     `$Str` parameter is well sorted there. *)
  | Smt.App (f, args) when reflected_sig f <> None ->
    let ps, r = Option.get (reflected_sig f) in
    let at_str = str_positions is_str ps args in
    at_str r
    || (if List.length ps <> List.length args then List.exists m args
        else
          List.exists2
            (fun p a ->
              if at_str p && str_term is_str a then false
              else
                (* A constructor term at a datatype or type-variable
                   parameter is a datatype value; [wellsorted] checks its
                   fields. *)
                match p with
                | (Smt.SData _ | Smt.SParam _) when (not (str_sorted p)) && is_ctor_term a -> false
                | _ -> m a)
            ps args)
  (* A constructor carrying a String in a declared String field is a
     datatype value. Retain the guard for unknown or mismatched fields. *)
  | Smt.App (c, args) | Smt.Ctor (c, _, args) when Hashtbl.mem ctor_field_sorts c ->
    let fields = Hashtbl.find ctor_field_sorts c in
    if List.length fields <> List.length args then List.exists m args
    else List.exists2 (fun s a -> if str_sorted s && str_term is_str a then false else m a) fields args
  | Smt.Const c -> is_str c
  | Smt.App (_, args) | Smt.Ctor (_, _, args) -> List.exists m args
  (* A datatype tester ranges over an ADT sort, never over `Str`; it only
     "mentions a string" if its subject somehow does. *)
  | Smt.IsCtor (_, a) | Smt.IsCtorAt (_, _, _, a) -> m a
  | Smt.IntLit _ | Smt.BoolLit _ | Smt.FloatLit _ -> false
  | Smt.Not a | Smt.Neg a | Smt.MulLit (_, a) | Smt.DivLit (a, _) | Smt.ModLit (a, _) -> m a
  | Smt.Ite (c, a, b) -> m c || m a || m b
  | Smt.Add (a, b) | Smt.Sub (a, b) | Smt.Mul (a, b) | Smt.Div (a, b) | Smt.Mod (a, b)
  | Smt.And (a, b)
  | Smt.Or (a, b)
  | Smt.Implies (a, b) | Smt.Eq (a, b) | Smt.Ne (a, b) | Smt.Lt (a, b)
  | Smt.Le (a, b) | Smt.Gt (a, b) | Smt.Ge (a, b)
  | Smt.FpEq (a, b) | Smt.FpLt (a, b) | Smt.FpLe (a, b) | Smt.FpGt (a, b)
  | Smt.FpGe (a, b) -> m a || m b
  | Smt.FpNaN a | Smt.FpInf a -> m a
  (* A set is never itself `Str`-sorted; a `Str` constant INSIDE one (as an
     element) is well-sorted there, and is [wellsorted]'s business. *)
  | Smt.SetEmpty _ | Smt.SetSng _ | Smt.SetMem _ | Smt.SetUnion _ | Smt.SetInter _
  | Smt.SetDiff _ | Smt.SetSub _ | Smt.SetCard _
  | Smt.MultisetCount _ | Smt.MultisetAdd _ | Smt.MultisetSum _ -> false

(* A `$Str`-sorted term: a string constant, or a reflected function's `$Str`
   result over well-placed arguments. *)
and str_term (is_str : string -> bool) (t : Smt.term) : bool =
  match t with
  | Smt.Const c -> is_str c
  | Smt.App (f, args) -> (
    match reflected_sig f with
    | Some (ps, r) when List.length ps = List.length args ->
      let at_str = str_positions is_str ps args in
      at_str r && List.for_all2 (fun p a -> if at_str p then str_term is_str a else not (mentions_str is_str a)) ps args
    | _ -> false)
  | _ -> false

(* Which sorts of a reflected function's signature are `$Str` at this
   application (2027-01-01): `$Str` itself, and a type variable that the
   arguments put at `$Str`.

   The guard used to know only the first kind, so `pick(s, t)` with
   `fn pick(x : k, y : k) : k` and strings `s`, `t` was refused as a sort
   conflict, and a lemma about `pick` called with a string gave its caller no
   fact.  That was the safe answer while the signature's own sorts were all
   the guard read: a type variable looked like "not a string".  It is not a
   conflict.  The instance pass ([resolve_set_sorts]) gives the application
   the symbol of `pick` at `$Str`, the one a reflected body that calls
   `pick` on strings already uses, and that symbol's only meaning is the
   function's own equation at that sort.  Nothing is assumed that the body
   path does not state.

   A variable is at `$Str` only when EVERY parameter whose sort is exactly
   that variable has a `$Str` argument.  One `$Str` and one other argument at
   the same variable is a conflict, and then no variable counts: the
   application is judged as before and refused.  A variable inside another
   sort (`List(k)`) is not read here; such an argument is a datatype term and
   stays under the rules for those. *)
and str_positions (is_str : string -> bool) (ps : Smt.sort list) (args : Smt.term list) : Smt.sort -> bool =
  let vars =
    if List.length ps <> List.length args then []
    else begin
      let strs = ref [] and others = ref [] in
      List.iter2
        (fun p a ->
          match p with
          | Smt.SParam i -> if str_term is_str a then strs := i :: !strs else others := i :: !others
          | _ -> ())
        ps args;
      if List.exists (fun i -> List.mem i !others) !strs then [] else !strs
    end
  in
  fun s -> str_sorted s || (match s with Smt.SParam i -> List.mem i vars | _ -> false)

(* Is [t] a set-valued term?  Used by the guards below so a set operand is
   never mistaken for an Int one. *)
let is_set_term (sort_of : string -> Smt.sort option) (t : Smt.term) : bool =
  match t with
  | Smt.SetEmpty _ | Smt.SetSng _ | Smt.SetUnion _ | Smt.SetInter _ | Smt.SetDiff _ -> true
  | Smt.Const c -> (match sort_of c with Some (Smt.SSet _) -> true | _ -> false)
  | _ -> false

let rec wellsorted (is_str : string -> bool) (t : Smt.term) : bool =
  let w = wellsorted is_str and m = mentions_str is_str in
  let int_side a = (not (m a)) && w a in
  (* A constructor term is a datatype value wherever it stands, and a `$Str`
     in one of its fields is that field's business (the [Ctor] arm), not a
     string where an Int was wanted (2027-01-01: `Some(s)`, `Cons((s, v),
     rest)` with a String `s`, as a side of `=` or as the argument of a
     reflected function at a datatype or type-variable parameter).  Its
     field sorts come from the typechecker's types in the instance pass, as
     for the constant fields the [Ctor] arm has always accepted. *)
  let value a = if is_ctor_term a then w a else int_side a in
  match t with
  | Smt.Quant (_, n, sort, g, b) ->
    let local x = if x = n then str_sorted sort else is_str x in
    wellsorted local g && wellsorted local b
  | Smt.Const _ | Smt.IntLit _ | Smt.BoolLit _ | Smt.FloatLit _ -> true
  | Smt.App (f, [ a ]) when f = strlen_fn -> str_term is_str a
  (* Declared at its arguments' own sorts by [abstract_preamble]. *)
  | Smt.App (f, _) when is_abs_sym f -> true
  | Smt.App (f, args) when reflected_sig f <> None && List.length args = List.length (fst (Option.get (reflected_sig f))) ->
    let ps = fst (Option.get (reflected_sig f)) in
    (* A type variable the arguments put at `$Str` is a `$Str` position
       ([str_positions]). *)
    let at_str = str_positions is_str ps args in
    List.for_all2
      (fun p a ->
        if at_str p then str_term is_str a
        else match p with Smt.SData _ | Smt.SParam _ -> value a | _ -> int_side a)
      ps args
  (* A constructor argument (a measure over `Ent("a", Done)`) is a datatype
     term, never a string itself; its `Str` fields are the [Ctor] arm's to
     check, so one carrying a String payload is not an "int side" failure. *)
  | Smt.App (_, args) -> List.for_all (fun a -> match a with Smt.Ctor _ -> w a | _ -> int_side a) args
  (* A constructor field may be a `Str` constant (a `String` payload) as
     readily as an Int term; each argument is checked on its own. *)
  | Smt.Ctor (_, _, args) ->
    List.for_all
      (fun a -> match a with Smt.Const c when is_str c -> true | a when str_term is_str a -> true | a -> value a)
      args
  (* `((_ is Ctor) x)` is a Bool over a datatype subject.  It is well-sorted
     exactly when its subject is a datatype term, i.e. does not drag a `Str`
     constant in — which cannot happen, but is checked rather than assumed. *)
  | Smt.IsCtor (_, a) | Smt.IsCtorAt (_, _, _, a) -> not (m a)
  | Smt.Eq (a, b) | Smt.Ne (a, b) ->
    (match a, b with
     | Smt.Const x, Smt.Const y when is_str x && is_str y -> true
     | a, b when str_term is_str a && str_term is_str b -> true
     (* Set equality is extensional array equality; both sides are checked as
        set terms.  A set constant (`elts$xs`) is a bare [Const] here and
        passes as an "int side" — [resolve_set_sorts] is what pins its sort
        against the other side. *)
     | (Smt.SetEmpty _ | Smt.SetSng _ | Smt.SetUnion _ | Smt.SetInter _ | Smt.SetDiff _), _
     | _, (Smt.SetEmpty _ | Smt.SetSng _ | Smt.SetUnion _ | Smt.SetInter _ | Smt.SetDiff _) ->
       w a && w b
     (* A constructor term against a datatype term: never against a string. *)
     | a, b when is_ctor_term a || is_ctor_term b -> value a && value b
     | _ -> int_side a && int_side b)
  | Smt.Not a -> w a
  | Smt.Neg a | Smt.MulLit (_, a) | Smt.DivLit (a, _) | Smt.ModLit (a, _) -> int_side a
  | Smt.And (a, b) | Smt.Or (a, b) | Smt.Implies (a, b) -> w a && w b
  (* The condition is a formula; the branches are Int terms (the only [Ite]
     the reflector builds is truncating division's sign split). *)
  | Smt.Ite (c, a, b) -> w c && int_side a && int_side b
  | Smt.Add (a, b) | Smt.Sub (a, b) | Smt.Mul (a, b) | Smt.Div (a, b) | Smt.Mod (a, b)
  | Smt.Lt (a, b)
  | Smt.Le (a, b) | Smt.Gt (a, b) | Smt.Ge (a, b) -> int_side a && int_side b
  (* Floats and `$Str` are disjoint sorts; an `fp.*` term is well-sorted here
     exactly when neither operand drags a string in.  Whether its operands are
     genuinely FLOATS is [float_wellsorted]'s job, not this guard's. *)
  | Smt.FpEq (a, b) | Smt.FpLt (a, b) | Smt.FpLe (a, b) | Smt.FpGt (a, b)
  | Smt.FpGe (a, b) -> (not (m a)) && not (m b)
  | Smt.FpNaN a | Smt.FpInf a -> not (m a)
  (* A set ELEMENT may be a `Str` constant (a string-element set) or an Int
     term; a set OPERAND is a set term, checked recursively.  Whether the
     element sorts AGREE across a formula is [resolve_set_sorts]'s job. *)
  | Smt.SetEmpty _ -> true
  | Smt.SetSng (_, x) | Smt.SetMem (x, _) ->
    (match x with Smt.Const c when is_str c -> true | _ -> int_side x)
    && (match t with Smt.SetMem (_, s) -> w s | _ -> true)
  | Smt.SetUnion (a, b) | Smt.SetInter (a, b) | Smt.SetDiff (a, b) | Smt.SetSub (a, b) ->
    w a && w b
  (* An Int whose operand is a set term. *)
  | Smt.SetCard (_, a) -> w a
  | Smt.MultisetAdd (a, x) | Smt.MultisetCount (a, x) ->
    w a && (match x with Smt.Const c when is_str c -> true | _ -> int_side x)
  | Smt.MultisetSum (a, b) -> w a && w b

(* Every abstract-refinement application in [t], with its arguments (one
   per position: an arity-n `p` is n-ary, multi-arg design §3a). *)
let rec abs_apps (t : Smt.term) : (string * Smt.term list) list =
  let m = abs_apps in
  match t with
  | Smt.Quant (_, _, _, g, b) -> m g @ m b
  | Smt.App (f, args) when is_abs_sym f -> (f, args) :: List.concat_map m args
  | Smt.App (_, args) | Smt.Ctor (_, _, args) -> List.concat_map m args
  | Smt.IsCtor (_, a) | Smt.IsCtorAt (_, _, _, a) -> m a
  | Smt.Const _ | Smt.IntLit _ | Smt.BoolLit _ | Smt.FloatLit _ | Smt.SetEmpty _ -> []
  | Smt.Not a | Smt.Neg a | Smt.MulLit (_, a) | Smt.DivLit (a, _) | Smt.ModLit (a, _)
  | Smt.SetSng (_, a) | Smt.SetCard (_, a) -> m a
  | Smt.Ite (c, a, b) -> m c @ m a @ m b
  | Smt.Add (a, b) | Smt.Sub (a, b) | Smt.Mul (a, b) | Smt.Div (a, b) | Smt.Mod (a, b)
  | Smt.And (a, b) | Smt.Or (a, b) | Smt.Implies (a, b) | Smt.Eq (a, b) | Smt.Ne (a, b)
  | Smt.Lt (a, b) | Smt.Le (a, b) | Smt.Gt (a, b) | Smt.Ge (a, b)
  | Smt.FpEq (a, b) | Smt.FpLt (a, b) | Smt.FpLe (a, b) | Smt.FpGt (a, b) | Smt.FpGe (a, b)
  | Smt.SetMem (a, b) | Smt.SetUnion (a, b) | Smt.SetInter (a, b) | Smt.SetDiff (a, b)
  | Smt.SetSub (a, b) | Smt.MultisetCount (a, b) | Smt.MultisetAdd (a, b) | Smt.MultisetSum (a, b) ->
    m a @ m b
  | Smt.FpNaN a | Smt.FpInf a -> m a

(* One `declare-fun` per abstract symbol the query mentions, at the sort of
   its argument (a declared constant: well-formedness rule 2 makes the
   argument the element binder, which reflects to a constant; anything else
   defaults to Int, the sort an erased type variable's value takes).  Appended
   LAST to a preamble, so a `$Str` or datatype argument sort is already
   declared.  [""] for a query that mentions none, so every other query keeps
   its exact text and cache key. *)
let abs_sorts (vc : Smt.vc) : (string * Smt.sort list) list =
  let sort_of (a : Smt.term) =
    match a with
    | Smt.Const c -> (match List.assoc_opt c vc.Smt.decls with Some s -> s | None -> Smt.SInt)
    | _ -> Smt.SInt
  in
  List.map (fun (f, args) -> (f, List.map sort_of args)) (List.concat_map abs_apps (vc.Smt.goal :: vc.Smt.assumptions))

(* Does [vc] apply one abstract symbol at two different sort tuples (or
   arities)?  Such a query cannot be declared ([abstract_preamble] declares
   one signature per symbol) and is refused as [sort_conflict]; W3 makes it
   unreachable from a well-formed signature. *)
let abs_sort_conflict (vc : Smt.vc) : bool =
  let ds = abs_sorts vc in
  List.exists (fun (f, ss) -> List.exists (fun (f', ss') -> f = f' && ss <> ss') ds) ds

let abstract_preamble (vc : Smt.vc) : string =
  let seen : (string * Smt.sort list) list ref = ref [] in
  List.iter
    (fun (f, ss) -> if not (List.mem_assoc f !seen) then seen := (f, ss) :: !seen)
    (abs_sorts vc);
  String.concat ""
    (List.rev_map
       (fun (f, ss) ->
         Printf.sprintf "(declare-fun %s (%s) Bool)\n" f (String.concat " " (List.map Smt.string_of_sort ss)))
       !seen)

(* ── Float: the IEEE rewrite and its well-sortedness guard ─────────────────
   March spells float comparison with the ORDINARY operators — `x >= 0.0`, not a
   float-specific `>=.` — so [smt_of] cannot tell an Int comparison from a Float
   one and builds [Smt.Ge] for both.  This pass runs over the finished term and
   rewrites a comparison whose operands are both float-sorted into its IEEE
   form.  Integer comparisons are untouched: [float_term] is true only of a
   float literal or a constant this VC declared at `Float64`.

   `==` becomes `fp.eq` (and `!=` its negation), NOT `=`.  `=` on Float64 is
   BITWISE identity, under which `-0.0 ≠ 0.0`; the contract `{Float | _ != 0.0}`
   would then accept `-0.0`, a divisor every bit as bad as `+0.0`.  `fp.eq` is
   IEEE equality: `+0.0 = -0.0`, and NaN equals nothing including itself. *)
let float_term (is_float : string -> bool) (t : Smt.term) : bool =
  match t with
  | Smt.FloatLit _ -> true
  | Smt.Const c -> is_float c
  (* A reflected function's Float result (reflection D9: the checker's Float
     sort; its body's operations defined by their IEEE meaning). *)
  | Smt.App (f, _) -> (
    match Reflect_state.sig_of f with Some s -> s.Reflect_state.fs_ret = Smt.SFloat | None -> false)
  | _ -> false

let rec fp_rewrite (is_float : string -> bool) (t : Smt.term) : Smt.term =
  let f = fp_rewrite is_float and fl = float_term is_float in
  let both a b = fl a && fl b in
  match t with
  | Smt.Ge (a, b) when both a b -> Smt.FpGe (a, b)
  | Smt.Gt (a, b) when both a b -> Smt.FpGt (a, b)
  | Smt.Le (a, b) when both a b -> Smt.FpLe (a, b)
  | Smt.Lt (a, b) when both a b -> Smt.FpLt (a, b)
  | Smt.Eq (a, b) when both a b -> Smt.FpEq (a, b)
  | Smt.Ne (a, b) when both a b -> Smt.Not (Smt.FpEq (a, b))
  | Smt.Not a -> Smt.Not (f a)
  | Smt.And (a, b) -> Smt.And (f a, f b)
  | Smt.Or (a, b) -> Smt.Or (f a, f b)
  | Smt.Implies (a, b) -> Smt.Implies (f a, f b)
  | t -> t

(* `<ctor>_<i>`: a selector's constructor and field index. *)
let selector_of (f : string) : (string * int) option =
  match String.rindex_opt f '_' with
  | None -> None
  | Some i ->
    let ctor = String.sub f 0 i and index = String.sub f (i + 1) (String.length f - i - 1) in
    match int_of_string_opt index with
    | Some k when k >= 0 && index = string_of_int k && Hashtbl.mem ctor_field_sorts ctor ->
      Some (ctor, k)
    | _ -> None

(* Does [t] mention a float anywhere? *)
let rec mentions_float (is_float : string -> bool) (t : Smt.term) : bool =
  let m = mentions_float is_float in
  match t with
  | Smt.Quant (_, n, sort, g, b) ->
    let local x = if x = n then sort = Smt.SFloat else is_float x in
    mentions_float local g || mentions_float local b
  | Smt.FloatLit _ -> true
  | Smt.Const c -> is_float c
  | Smt.IntLit _ | Smt.BoolLit _ -> false
  (* A reflected function applied to a float at a Float parameter is well
     sorted there; its result is a float only through [float_term]. *)
  | Smt.App (f, args) when Reflect_state.sig_of f <> None -> (
    let ps = (Option.get (Reflect_state.sig_of f)).Reflect_state.fs_params in
    (match Reflect_state.sig_of f with Some s -> s.Reflect_state.fs_ret = Smt.SFloat | None -> false)
    ||
    if List.length ps <> List.length args then List.exists m args
    else List.exists2 (fun p a -> if p = Smt.SFloat && float_term is_float a then false else m a) ps args)
  (* Likewise a float at a constructor's Float field ([smt_sort_of_field],
     since 2026-11-09): `F(2, 1.5)` is well sorted. *)
  | Smt.App (c, args) | Smt.Ctor (c, _, args) when Hashtbl.mem ctor_field_sorts c -> (
    let fs = Hashtbl.find ctor_field_sorts c in
    if List.length fs <> List.length args then List.exists m args
    else List.exists2 (fun s a -> if s = Smt.SFloat && float_term is_float a then false else m a) fs args)
  | Smt.App (_, args) | Smt.Ctor (_, _, args) -> List.exists m args
  | Smt.IsCtor (_, a) | Smt.IsCtorAt (_, _, _, a) | Smt.Not a | Smt.Neg a | Smt.MulLit (_, a)
  | Smt.DivLit (a, _) | Smt.ModLit (a, _) -> m a
  | Smt.Ite (c, a, b) -> m c || m a || m b
  | Smt.Mul (a, b) | Smt.Div (a, b) | Smt.Mod (a, b)
  | Smt.Add (a, b) | Smt.Sub (a, b) | Smt.And (a, b) | Smt.Or (a, b)
  | Smt.Implies (a, b) | Smt.Eq (a, b) | Smt.Ne (a, b) | Smt.Lt (a, b)
  | Smt.Le (a, b) | Smt.Gt (a, b) | Smt.Ge (a, b)
  | Smt.FpEq (a, b) | Smt.FpLt (a, b) | Smt.FpLe (a, b) | Smt.FpGt (a, b)
  | Smt.FpGe (a, b) -> m a || m b
  | Smt.FpNaN a | Smt.FpInf a -> m a
  | Smt.SetEmpty _ -> false
  | Smt.SetSng (_, a) -> m a
  | Smt.SetMem (a, b) | Smt.SetUnion (a, b) | Smt.SetInter (a, b) | Smt.SetDiff (a, b)
  | Smt.SetSub (a, b) | Smt.MultisetCount (a, b) | Smt.MultisetAdd (a, b) | Smt.MultisetSum (a, b) -> m a || m b
  | Smt.SetCard (_, a) -> m a

(* After [fp_rewrite], a float may appear ONLY as a direct operand of an `fp.*`
   comparison.  Anywhere else — an Int comparison [fp_rewrite] declined because
   only one side was float, an arithmetic term, a measure argument — the term
   mixes sorts, and z3 REJECTS such a query.  Before the error containment that
   desynchronised the shared `z3 -in` channel outright; it now costs only this
   VC, but silently, so the mixing is caught here instead of being emitted.

   The direction is the safe one: a term that fails this is DROPPED (an
   assumption) or abandons the VC (a goal), i.e. silence. *)
let rec float_wellsorted (is_float : string -> bool) (t : Smt.term) : bool =
  let w = float_wellsorted is_float in
  match t with
  | Smt.FpEq (a, b) | Smt.FpLt (a, b) | Smt.FpLe (a, b) | Smt.FpGt (a, b)
  | Smt.FpGe (a, b) -> float_term is_float a && float_term is_float b
  | Smt.FpNaN a | Smt.FpInf a -> float_term is_float a
  | Smt.Not a -> w a
  | Smt.And (a, b) | Smt.Or (a, b) | Smt.Implies (a, b) -> w a && w b
  (* A bare float where the enclosing context wants a Bool or an Int. *)
  | t -> not (mentions_float is_float t)

(* ── Boolean-position guard ────────────────────────────────────────────────
   A term asserted as a hypothesis, or used as a goal, must actually BE a
   formula.  March lets a bare Bool variable stand as a condition — `if j do …`,
   `{Bool | _}` — and [smt_of] reflects that to `Const "j"`.  If the variable
   was declared `Int` (the historical default for any caller-scope name), the
   VC contains `(assert j)` over an integer and z3 answers
   `invalid assert command, term is not Boolean`.

   Now that a symbol CAN be declared `Bool`, the honest test is possible: a bare
   constant is a formula exactly when this VC declared it at `Bool`.  Anything
   else is dropped — an assumption is discarded (weaker hypotheses, so only more
   silence) and a goal abandons the VC.  Both directions are skips, never
   reports. *)
let rec formula_wellsorted (sort_of : string -> Smt.sort option) (t : Smt.term) : bool =
  let w = formula_wellsorted sort_of in
  match t with
  | Smt.Quant (_, n, sort, g, b) ->
    (* An unresolved element binder is constrained to Bool here; exact sort
       inference later checks that constraint against its membership domain. *)
    let local x = if x = n then Some (if sort = Smt.set_unknown_elem then Smt.SBool else sort) else sort_of x in
    formula_wellsorted local g && formula_wellsorted local b
  | Smt.BoolLit _ | Smt.IsCtor _ | Smt.IsCtorAt _ -> true
  | Smt.Const c -> sort_of c = Some Smt.SBool
  | Smt.Not a -> w a
  | Smt.And (a, b) | Smt.Or (a, b) | Smt.Implies (a, b) -> w a && w b
  | Smt.Eq _ | Smt.Ne _ | Smt.Lt _ | Smt.Le _ | Smt.Gt _ | Smt.Ge _
  | Smt.FpEq _ | Smt.FpLt _ | Smt.FpLe _ | Smt.FpGt _ | Smt.FpGe _ | Smt.FpNaN _ | Smt.FpInf _ -> true
  (* Membership and subset are the two Bool-valued set operators. *)
  | Smt.SetMem _ | Smt.SetSub _ -> true
  (* An `ite` is Bool-valued exactly when its branches are.  The reflector's
     only [Ite] is truncating division's Int-valued sign split, so in Boolean
     position it is (correctly) refused like any other Int term. *)
  | Smt.Ite (_, a, b) -> w a && w b
  (* An abstract refinement is the one uninterpreted function declared at
     `Bool` ([abstract_preamble]). *)
  | Smt.App (f, _) when is_abs_sym f -> true
  (* A reflected Bool-valued function (reflection §3.2: Bool is a sort). *)
  | Smt.App (f, _) when Reflect_state.returns_bool f -> true
  | Smt.App ("$nth", [_; _]) -> true
  | Smt.App (f, [_]) ->
    (match selector_of f with
     | Some (ctor, index) -> List.nth_opt (Hashtbl.find ctor_field_sorts ctor) index = Some Smt.SBool
     | None -> false)
  | Smt.App _ | Smt.Ctor _ | Smt.IntLit _ | Smt.FloatLit _ | Smt.Add _ | Smt.Sub _
  | Smt.MulLit _ | Smt.Mul _ | Smt.DivLit _ | Smt.ModLit _ | Smt.Div _ | Smt.Mod _ | Smt.Neg _
  | Smt.SetEmpty _ | Smt.SetSng _ | Smt.SetUnion _ | Smt.SetInter _ | Smt.SetDiff _
  | Smt.SetCard _ | Smt.MultisetCount _ | Smt.MultisetAdd _ | Smt.MultisetSum _ -> false

(* =================================================================
   §3  Predicate scope and parameter substitution
   ================================================================= *)

(* How a return refinement's predicate relates to the callee's parameters.

   [Closed]      — mentions only the refinement binder; usable as-is (Tier 0).
                   `{Int | _ >= 0}`
   [Relational]  — mentions the binder plus exactly these parameters; usable at
                   a call site only after substituting the call's actuals for
                   them (Tier 1).
                   `{Int | _ == n + 1}`, `{Int | _ < len(xs)}`
   [Unusable]    — mentions a name that is neither the binder nor a parameter,
                   or contains syntax the checker cannot reason about; never
                   propagated.

   The `_ -> Unusable` fallback is what keeps unfamiliar syntax out: an
   unrecognised predicate is skipped rather than trusted. *)
type pred_scope = Closed | Relational of string list | Unusable

(* ── The built-in set measures and the set-valued user measure table ──────
   Declared here, ahead of [classify_pred], because deciding whether a bare
   `empty` is the empty set or a variable ([mark_set_empty]) needs to know
   which applications are set-valued.  [set_measure_elem] is populated per
   [check_module]; see its use in [set_ret_elem]. *)
let elts_measure = "elts"
(* `keys` is the same thing over a `Map(k, v)`: the set of its keys (plan
   Phase C).  Both are "built-in set measures": predicate-only, uninterpreted
   over an opaque carrier, connected to the program solely through the
   `@[assume]`d stdlib contracts and the concrete-literal fold for `elts`. *)
let keys_measure = "keys"
let builtin_set_measures = [ elts_measure; keys_measure ]
let is_builtin_set_measure (m : string) : bool = List.mem m builtin_set_measures

(* name -> element sort of a `@[measure]` declared `: Set(T)`.  Populated once
   per [check_module] from the declared return type, INDEPENDENTLY of whether
   the measure was axiomatised: a call-site resolver must declare `m$x` at a
   set sort for such a measure even under `--no-measure-axioms`, or the symbol
   lands at `Int` and every set predicate over it is a sort conflict.
   `Int` elements are concrete; everything else — including `String`, whose
   constructor fields are the opaque `Elem` — is `Elem`. *)
let set_measure_elem : (string, Smt.sort) Hashtbl.t = Hashtbl.create 8
let is_set_measure (m : string) : bool = Hashtbl.mem set_measure_elem m

(* ── `empty`: the empty set in a set position, a variable everywhere else ──
   `empty` is an ordinary identifier — a parameter, a local, a Bool flag.
   Reserving it outright (as the first cut of set refinements did) turned a
   parameter named `empty` into a set term in every guard, relational
   contract and scope fact, so `if empty > 0 do takepos(empty) end` lost its
   proof and the else-branch `takepos(empty)` violation was silently
   accepted.  It is the literal only where a SET is the only thing that can
   stand: an operand of `union`/`inter`/`diff`/`subset`, the set operand of
   `member`, and either side of `==`/`!=` whose other side is set-shaped.

   [mark_set_empty] rewrites exactly those occurrences to [set_empty_literal],
   whose `$` cannot occur in a March identifier, so no variable and no
   parameter substitution can ever collide with it.  Every consumer that
   reasons about a predicate's names — [classify_pred], [subst_params],
   [smt_of_r] — marks before it looks, and the rewrite is idempotent.

   [smt_of_r] marks again AFTER [subst_params] has put actuals in, so an actual
   that is literally the variable `empty` is re-examined.  That can only
   change it where it sits in a set position, and no program value is a set
   (sets exist only in the logic), so a well-typed contract never puts an
   actual there: element positions (`member(x, …)`, `singleton(x)`) are never
   marked. *)
let set_empty_literal = "$empty"

let multiset_vocabulary = [ "multiset"; "multiset_count"; "multiset_add"; "multiset_sum" ]
let multiset_marker = "$multiset$"

let marked_multiset_name name =
  if String.starts_with ~prefix:multiset_marker name then
    Some (String.sub name (String.length multiset_marker) (String.length name - String.length multiset_marker))
  else None

(* Preserve logical calls when a theorem becomes a path fact, where bare
   calls use program semantics. Mark before substituting call arguments. *)
let rec mark_multiset_ops (e : A.expr) : A.expr =
  let m = mark_multiset_ops in
  match e with
  | A.EApp (A.EVar name, args, sp) when List.mem name.A.txt multiset_vocabulary ->
    A.EApp (A.EVar { name with A.txt = multiset_marker ^ name.A.txt }, List.map m args, sp)
  | A.EIf (c, t, f, sp) -> A.EIf (m c, m t, m f, sp)
  | A.EApp (f, args, sp) -> A.EApp (m f, List.map m args, sp)
  | A.ETuple (es, sp) -> A.ETuple (List.map m es, sp)
  | A.ECon (c, es, sp) -> A.ECon (c, List.map m es, sp)
  | A.EAtom (a, es, sp) -> A.EAtom (a, List.map m es, sp)
  | A.EField (r, n, sp) -> A.EField (m r, n, sp)
  | A.EAnnot (inner, t, sp) -> A.EAnnot (m inner, t, sp)
  | A.ELam (ps, body, sp) -> A.ELam (ps, m body, sp)
  | A.ERecord (fs, sp) -> A.ERecord (List.map (fun (n, v) -> n, m v) fs, sp)
  | _ -> e

(* Set-valued WITHOUT relying on `empty` itself: `elts(_) == empty` marks the
   right-hand side, but `_ == empty` (an Int binder against a parameter named
   `empty`, the shape a relational contract takes after substitution) does
   not, because neither side is set-valued on its own. *)
let rec is_set_shaped (e : A.expr) : bool =
  match e with
  | A.EVar { A.txt; _ } -> txt = set_empty_literal
  | A.EApp (A.EVar { A.txt = ("union" | "inter" | "diff" | "singleton"); _ }, _, _) -> true
  | A.EApp (A.EVar { A.txt = m; _ }, [ _ ], _) -> is_builtin_set_measure m || is_set_measure m
  | A.EIf (_, t, f, _) -> is_set_shaped t || is_set_shaped f
  | A.EAnnot (inner, _, _) -> is_set_shaped inner
  | _ -> false

let rec mark_set_empty (e : A.expr) : A.expr =
  let m = mark_set_empty in
  let rec as_set (x : A.expr) : A.expr =
    match x with
    | A.EVar ({ A.txt = "empty"; _ } as n) -> A.EVar { n with A.txt = set_empty_literal }
    | A.EIf (c, t, f, sp) -> A.EIf (m c, as_set t, as_set f, sp)
    | _ -> m x
  in
  match e with
  | A.ELam (ps, b, sp) -> A.ELam (ps, m b, sp)
  | A.EApp ((A.EVar { A.txt = ("union" | "inter" | "diff" | "subset"); _ } as hd), [ a; b ], sp) ->
    A.EApp (hd, [ as_set a; as_set b ], sp)
  | A.EApp ((A.EVar { A.txt = "member"; _ } as hd), [ x; st ], sp) ->
    A.EApp (hd, [ m x; as_set st ], sp)
  | A.EApp ((A.EVar { A.txt = "card"; _ } as hd), [ st ], sp) -> A.EApp (hd, [ as_set st ], sp)
  | A.EApp ((A.EVar { A.txt = ("==" | "!="); _ } as hd), [ a; b ], sp)
    when is_set_shaped a || is_set_shaped b ->
    A.EApp (hd, [ as_set a; as_set b ], sp)
  | A.EApp ((A.EVar _ as hd), args, sp) -> A.EApp (hd, List.map m args, sp)
  | A.EIf (c, t, f, sp) -> A.EIf (m c, m t, m f, sp)
  | A.EApp (f, args, sp) -> A.EApp (m f, List.map m args, sp)
  | A.ETuple (es, sp) -> A.ETuple (List.map m es, sp)
  | A.ECon (c, es, sp) -> A.ECon (c, List.map m es, sp)
  | A.EAtom (a, es, sp) -> A.EAtom (a, List.map m es, sp)
  | A.EField (r, n, sp) -> A.EField (m r, n, sp)
  | A.EAnnot (inner, t, sp) -> A.EAnnot (m inner, t, sp)
  | _ -> e

let classify_pred (binder : string) (params : string list) (pred : A.expr) : pred_scope =
  let used = ref [] and bad = ref false in
  let bound = ref [] in
  let rec go (e : A.expr) =
    match March_ast.Bounded_pred.view e with
    | Some q ->
      List.iter go (March_ast.Bounded_pred.domain_exprs q.domain);
      let old = !bound in
      bound := q.binder.txt :: old;
      go q.body;
      bound := old
    | None -> match e with
    | A.EVar { A.txt; span } ->
      if List.mem txt !bound || txt = binder || txt = "_" then ()
      (* The set literal, as marked by [mark_set_empty], names no value.  A
         bare `empty` anywhere else is an ordinary name and is classified
         like one below. *)
      else if txt = set_empty_literal then ()
      else if List.mem txt params then
        (if not (List.mem txt !used) then used := txt :: !used)
      (* A function named as a value in a lemma's theorem
         ([Reflect_state.fn_value_term], by the name's span): a constant,
         the same at every call of the lemma. *)
      else if !Reflect_state.fn_value_term span <> None then ()
      else bad := true
    (* The head of an application is a function/operator name, not a value
       reference: only its arguments can carry free variables. *)
    | A.EApp (A.EVar _, args, _) -> List.iter go args
    | A.EIf (c, t, f, _) -> go c; go t; go f
    | A.EApp (f, args, _) -> go f; List.iter go args
    | A.ETuple (es, _) | A.ECon (_, es, _) | A.EAtom (_, es, _) -> List.iter go es
    (* A field projection is classified by its RECEIVER: `v.port` on the binder
       is closed, `c.port` on a parameter is relational, anything else is
       unusable — exactly the variable's own classification.  Without this arm
       every record postcondition fell to the catch-all below and was reported
       [Unusable], so a record-returning function's postcondition could never
       reach a call site even though the definition side had proven it.
       [subst_params] has the mirror-image arm, so a relational one is
       rewritten into the caller's namespace rather than left half-translated. *)
    | A.EField (r, _, _) -> go r
    | A.EAnnot (e, _, _) -> go e
    | A.ELit _ -> ()
    | _ -> bad := true
  in
  go (mark_set_empty pred);
  if !bad then Unusable
  else if !used = [] then Closed
  else Relational (List.rev !used)

(* Simultaneous substitution of formals by actual expressions.  Simultaneous,
   not sequential: with `f(m, 1)` against `{Int | _ < n + m}`, rewriting n := m
   and then m := 1 would rewrite the freshly-introduced `m` and yield
   `_ < 1 + 1` — a fact about the caller that was never proven.  One traversal
   consulting the original map avoids that.

   The arms mirror what [classify_pred] admits; anything it rejects as
   [Unusable] never reaches here, so the `_ -> e` fallback is unreachable in
   practice and inert if reached.  An application's HEAD is deliberately left
   alone: it names a function, operator or measure, not a value, so a parameter
   that happens to share a measure's name must not rewrite the call itself. *)
let rec subst_params_marked (env : (string * A.expr) list) (e : A.expr) : A.expr =
  let go = subst_params_marked env in
  match March_ast.Bounded_pred.view e with
  | Some q ->
    let used = March_ast.Bounded_pred.names e
      @ List.concat_map (fun (n, e) -> n :: March_ast.Bounded_pred.names e) env in
    let rec fresh i =
      let n = "$bound$" ^ string_of_int i in
      if List.mem n used then fresh (i + 1) else n in
    let binder = {q.binder with A.txt = fresh 0} in
    let body = subst_params_marked [(q.binder.txt, A.EVar binder)] q.body in
    March_ast.Bounded_pred.make {q with binder;
      domain = March_ast.Bounded_pred.map_domain go q.domain;
      body = subst_params_marked (List.remove_assoc q.binder.txt env) body}
  | None -> match e with
  | A.EVar { A.txt; _ } -> (match List.assoc_opt txt env with Some a -> a | None -> e)
  | A.EApp ((A.EVar _ as hd), args, sp) -> A.EApp (hd, List.map go args, sp)
  | A.EIf (c, t, f, sp) -> A.EIf (go c, go t, go f, sp)
  | A.EApp (f, args, sp) -> A.EApp (go f, List.map go args, sp)
  | A.ETuple (es, sp) -> A.ETuple (List.map go es, sp)
  | A.ECon (c, es, sp) -> A.ECon (c, List.map go es, sp)
  | A.EAtom (a, es, sp) -> A.EAtom (a, List.map go es, sp)
  (* Mirrors [classify_pred]'s [EField] arm: the RECEIVER is the value
     reference, the field name is a selector.  Rewriting the receiver is what
     keeps a relational record postcondition entirely in the caller's
     namespace; leaving it would mix the two, the conflation that has produced
     false positives here before. *)
  | A.EField (r, n, sp) -> A.EField (go r, n, sp)
  | A.EAnnot (inner, t, sp) -> A.EAnnot (go inner, t, sp)
  | _ -> e

(* Marking first means a set-position `empty` is already [set_empty_literal],
   which no formal can be named, so a parameter called `empty` is substituted
   everywhere it is a VALUE and nowhere it is the empty set. *)
let subst_params (env : (string * A.expr) list) (e : A.expr) : A.expr =
  subst_params_marked env (mark_set_empty e)

(* =================================================================
   §4  Function signatures, measures, and stdlib-provided names
   ================================================================= *)

(* A function's signature: parameter names by position, its refined params, and
   its declared return refinement (binder + predicate) when the return type is
   an Int refinement.  [ret] is stored UNFILTERED — the closedness test is
   applied at the use sites via [postcond_of], so relaxing it for relational
   postconditions (Tier 1) is a one-place change. *)
type fn_sig = {
  param_names : string list;
  (* Parallel to [param_names]: true where the parameter's declared base type is
     String (bare or refined).  This is what makes the `len` OVERLOAD safe — the
     string meaning is chosen only from a declared type, never guessed. *)
  param_str : bool list;
  (* Parallel to [param_names]: the SCALAR SMT sort each parameter's declared
     base type reflects into — `Bool` for a (refined or bare) `Bool`, `Float64`
     for a `Float`, `Int` for everything else including the sorts that are not
     scalars at all (a String or ADT parameter is routed by [param_str] /
     [rparam.sort] before its scalar sort is ever consulted).  This is what lets
     an argument at a Bool/Float position be DECLARED at that sort rather than
     silently at `Int`, which z3 rejects the moment the predicate uses it. *)
  param_scalar : Smt.sort list;
  (* Parallel to [param_names]: each parameter's DECLARED type, refined or
     not, [None] for a pattern parameter or an unannotated one.  Read by
     exactly one consumer: the pass-site check in [Refine_check.visit], which
     needs to know that `apply`'s first parameter is `Int -> Int` (an arrow
     whose domain promises nothing) to oblige `apply(take_n, -3)` — a shape
     that has no refined parameter of its own, which is why [entry_of_sig]
     keeps a signature with an arrow parameter even when [refined] is empty. *)
  param_tys : A.ty option list;
  refined : rparam list;
  ret : (string * A.expr) option;
  (* SMT sort of the refined RETURN value: [None] for an Int return (the Tier 0
     / Tier 1 case), [Some "M_Tree"] for a value at a registered ADT sort
     (Tier 2).  Consumers of a propagated postcondition MUST branch on this: the
     Int consumers ([reflect_scalar], [scope_add_binding]) declare an `Int`
     constant, and handing them an ADT-valued fact would put one symbol at two
     sorts — the z3 `(error …)` that desynchronises the shared solver channel
     and silently disables refinement checking for the rest of the
     compilation. *)
  ret_sort : string option;
  (* The DECLARED return type, refined or not ([None] when unannotated): what
     lets a container's element refinement flow through a polymorphic
     signature such as `List.head : List(a) -> Option(a)` (P3 design §2c). *)
  ret_ty : A.ty option;
}

(* Length of a list literal (a Cons/Nil ECon chain); None if not a literal. *)
let rec list_len (e : A.expr) : int option =
  match e with
  | A.ECon ({ A.txt = "Nil"; _ }, _, _) -> Some 0
  | A.ECon ({ A.txt = "Cons"; _ }, [ _; tl ], _) ->
    (match list_len tl with Some n -> Some (n + 1) | None -> None)
  | _ -> None

(* Registered measure names for this compilation: the builtin `len` plus any
   user function annotated `@[measure]`.  Set once per [check_module]. *)
let registered_measures : string list ref = ref []

(* ── The set vocabulary (specs/2026-09-13-set-refinements-design.md §3) ──
   `elts` is a BUILT-IN measure exactly as `len` is: meaningful only inside a
   `{...}` predicate, never a callable function.  It maps a list to the set of
   its elements.  It is deliberately NOT axiomatised over the datatype in v1
   (the built-in `List` datatype's head field is the opaque `Elem`, so a list
   of Ints is not a datatype term at all); it reflects the way non-axiom `len`
   does — a concrete set term for a literal, a per-variable constant
   `elts$xs` otherwise — which is what makes literal membership, relational
   contracts and propagated postconditions provable without a quantifier. *)
let is_measure (m : string) : bool =
  m = "len" || is_builtin_set_measure m || List.mem m !registered_measures

(* The predicate-only set operators.  `empty` is the empty-set literal ONLY in
   a set position; see [mark_set_empty]. *)
let set_operators = [ "member"; "union"; "inter"; "diff"; "subset"; "singleton"; "card" ]
let is_set_operator (m : string) : bool = List.mem m set_operators

(* ── Zero-argument constant functions ──────────────────────────────────────
   `fn size_x() : Int do 128 end` is, after inlining, the literal 128, so a
   predicate `{Int | _ < size_x()}` can be checked exactly like `{Int | _ < 128}`
   — which is what lets a program name its array dimensions once instead of
   freezing them as literals at every refinement.  [const_fns] maps every
   spelling a predicate may use for such a function (bare name, and each
   module-qualified suffix `World.size` / `M.World.size`) to the literal its
   body folds to; [register_const_fns] populates it once per [check_module].

   [const_fn_rejected] records, for a zero-argument function that did NOT
   qualify, why — its body does not fold, or the spelling is ambiguous — so the
   vocabulary warning can say what would make it usable rather than sending
   the user to `@[measure]`, which cannot help here (see
   [measure_shape_error]). *)
let const_fns : (string, Smt.term) Hashtbl.t = Hashtbl.create 16
let const_fn_rejected : (string, string) Hashtbl.t = Hashtbl.create 16

(* ── Return contracts on BUILTINS ──────────────────────────────────────────
   A builtin has no [fn_def], so [postcond_of] can compute nothing for it and
   a `let n = pmap_threshold()` reaches the next call site as an
   unconstrained constant — three of `stdlib/list.march`'s four user-code
   skips were exactly that (see
   specs/progress/2026-09-16-refine-skip-census.md).  This table supplies the
   missing contract, as (builtin name -> binder, predicate) in the same shape
   [fn_sig.ret] uses, so [postcond_of] can hand it back unchanged.

   THE BAR FOR ADDING AN ENTRY, which is higher than `@[assume]`'s: the
   contract must be true BY CONSTRUCTION, enforced somewhere a test pins, not
   merely believed.  A propagated postcondition is added to the assumption
   set of every downstream proof, so a wrong entry here is a false-POSITIVE
   engine — it would make the checker certify code that can fail.  `@[assume]`
   at least declares its trust in the source and counts itself in the ledger's
   `trusted` column; an entry here is invisible to a reader of the program,
   which is why "somebody enforces it" is the price of admission.

   `pmap_threshold` qualifies: its only producer is `--pmap-threshold`, and
   bin/main.ml rejects a value below 1 before the flag reaches the
   interpreter or codegen (a non-positive cutoff hangs `List.pmap` outright,
   so the check earns its place independently of this table). *)
let builtin_ret_refinements : (string * (string * A.expr)) list =
  let v (n : string) : A.expr = A.EVar { A.txt = n; A.span = A.dummy_span } in
  let app (op : string) (a : A.expr) (b : A.expr) : A.expr =
    A.EApp (v op, [ a; b ], A.dummy_span)
  in
  let int_lit (n : int) : A.expr = A.ELit (A.LitInt n, A.dummy_span) in
  [ ("pmap_threshold", ("_", app ">" (v "_") (int_lit 0))) ]

let builtin_ret_refinement (fname : string) : (string * A.expr) option =
  List.assoc_opt fname builtin_ret_refinements

(* Names bound ANYWHERE inside the function currently being visited
   ([Refine_check.visit_fn] sets and restores it; see [fn_binders]).  A
   constant function is folded wherever [smt_of_r] runs — a predicate, a
   guard, an actual, a tail — and in a BODY a local `let size_x = fn -> 7`
   can shadow the top-level `size_x`; folding `size_x()` to 128 there would
   assert a false fact.  So a name bound anywhere in the enclosing function
   is not folded in that function at all.  Over-retiring is the safe
   direction: it costs a proof, never soundness.  (A parameter refinement
   cannot see locals, so the vocabulary warning, which runs outside any
   [visit_fn], sees the table empty and judges the unshadowed name.) *)
let const_shadowed : (string, unit) Hashtbl.t = Hashtbl.create 16
let is_const_fn (m : string) : bool =
  Hashtbl.mem const_fns m && not (Hashtbl.mem const_shadowed m)

(* ── Measure aliases ───────────────────────────────────────────────────────
   Runtime functions that ARE a measure under a different name.  Reflecting
   `List.length(xs)` to the same SMT term as `len(xs)` is what lets an ordinary
   runtime guard discharge a `len` obligation; without it the two are
   unconnected symbols, the guard translates to nothing, and a guarded call is
   SKIPPED rather than proved.

   For LIST length, only the QUALIFIED spelling is aliased.  A bare `length`
   would also catch a user module's own unrelated `fn length(...)`, and an alias
   is a fact ADDED to the assumption set that `discharge(¬goal)` proves against
   — so a wrong alias makes violations easier to prove ON CORRECT CODE.  A
   missed proof is always cheaper than a wrong fact.

   ── STRING length is BYTES, and only byte-valued spellings may be aliased ──
   `len` over a String reflects to [strlen_fn] (`$strlen`), whose meaning is
   pinned in BYTES: the string-literal axiom below fixes `($strlen c)` to
   OCaml's `String.length`, i.e. the literal's UTF-8 byte count.  So only a
   function that returns a BYTE count may be equated with it.  Aliasing a
   codepoint count would assert bytes == codepoints, false for every
   non-ASCII string, and — since assumptions make `discharge(¬goal)` STRONGER
   — would manufacture violations on correct code.

   Aliased:
     - `String.byte_size` — stdlib, defined as `string_byte_length(s)`.
     - `string_byte_length` — the compiler builtin it forwards to.

   NOT aliased:
     - `String.codepoint_count` / `String.grapheme_count` — codepoints, not
       bytes.  Equating either with `$strlen` is the unsoundness above.
     - `string_length` — a deliberate abstention, NOT a semantic claim.  It is
       byte length today in every backend (typecheck's builtin table types it
       `String -> Int`; llvm_builtins lowers it to the same
       `march_string_byte_length` C symbol as `string_byte_length`; eval uses
       OCaml `String.length`; the wasm runtime reads the same `length` field —
       all four measured at 2 for "é").  But the NAME does not say "byte", the
       String module's own documentation steers callers to `byte_size` for
       bytes and `codepoint_count` for characters, and a future correction of
       `string_length` to codepoints would silently turn this alias into the
       false assumption described above.  Callers who want the proof have two
       precisely-named spellings; abstaining costs them nothing but a rename. *)

(* ── The shadowing gate ────────────────────────────────────────────────────
   The alias keys on a SPELLING, and March lets a program define its own
   `List.length`, which then wins at runtime.  Aliasing that to `len` attaches
   the list-length meaning to a function that is not the list's length: the
   wrong fact enters the assumption set `discharge(¬goal)` proves against, and
   a violation becomes provable on code that cannot violate anything.  This is
   the same hazard [string_len_available] already guards for bare `len` — the
   moment the name is taken, the built-in meaning is withdrawn.

   Set once per [check_module] by [list_length_defs_ok].  The default is the
   SUPPRESSING one: a path that forgets to set it loses a proof rather than
   gains a wrong fact. *)
let list_length_is_stdlib : bool ref = ref false

(* Same gate, same default, for the `String.byte_size` spelling: true only while
   it still denotes the standard library's own byte-length function.  A program
   may define `mod String do fn byte_size … end`, which then wins at runtime;
   aliasing that would attach `$strlen`'s meaning to an arbitrary function. *)
let string_byte_size_is_stdlib : bool ref = ref false

(* `Array.length` is the stdlib's persistent-vector count, i.e. the same value
   as the private `@[measure] pvec_length` its bounds contracts are written
   over (stdlib/array.march).  Aliased only while no competing `Array.length`
   is in scope, by the same gate as `List.length` ([stdlib_member_defs_ok]).
   Without it a guard `if i < Array.length(v)` reflects to a different symbol
   than the contract's `pvec_length(v)` and the two never meet, so no
   bounds-checked `Array.get` could ever be proved (found by the 2026-09-13
   contract sweep). *)
let array_length_is_stdlib : bool ref = ref false

(* And for the BARE `string_byte_length`.  This one is not a stdlib March
   function to be identified — it is a COMPILER BUILTIN (typecheck's builtin
   table; lowered to the `march_string_byte_length` C symbol), so there is no
   "the stdlib's own definition" to allow: every binding of that name is a
   competing one, and withdraws the alias.

   "Every binding" means the ones [bare_builtin_undefined] actually scans —
   declaration forms plus expression binders (`let`, lambda/`fn` parameters,
   local `fn`, match binders) throughout every `DFn` clause.  That is exactly
   the region the checker visits, so it is complete where it needs to be; see
   that function for the argument.  Default suppressing, like the two above. *)
let string_byte_length_is_builtin : bool ref = ref false

(* The source files the CALLER loaded as the standard library, supplied to
   [check_module].  This is an IDENTITY, not a path pattern: bin/main.ml reads
   it off the stdlib declarations it actually prepended, so it follows
   `MARCH_STDLIB`, the installed `share/march` layout, and the marshalled
   stdlib-AST cache automatically, and a vendored `MARCH_LIB_PATH` copy — which
   arrives as user decls, not stdlib decls — is correctly excluded.

   Empty (the default) means "the caller told us nothing", under which no
   definition is the stdlib's and the alias is withdrawn the moment any
   `List.length` is in scope. *)
let stdlib_source_files : string list ref = ref []

(* The single predicate for "this span came from the standard library's own
   sources".  Defined HERE rather than beside its first caller because it now
   has two very different callers at two different depths: the measure-alias
   gates in [Refine_check] (see the long comment there for why the identity
   must not be inferred from the path's shape), and the call-site PROMOTION in
   [Refine_call], which must decline a span the user can never see a
   diagnostic for.  Two copies of this test would be two things to keep in
   agreement; there is one. *)
let stdlib_source_set : (string list * (string, unit) Hashtbl.t) ref = ref ([], Hashtbl.create 1)

(* A set lookup, not [List.mem]: asked per resolved name, over about 150
   files.  Rebuilt whenever [stdlib_source_files] holds another list. *)
let is_stdlib_source_file (f : string) : bool =
  let files = !stdlib_source_files in
  let cached, set = !stdlib_source_set in
  let set =
    if cached == files then set
    else begin
      let set = Hashtbl.create (2 * List.length files + 1) in
      List.iter (fun x -> Hashtbl.replace set x ()) files;
      stdlib_source_set := (files, set);
      set
    end
  in
  Hashtbl.mem set f

(* ── Why an alias was withdrawn ────────────────────────────────────────────
   The three gates above are unit-global, syntactic, and default to
   SUPPRESSING — all correct, and none of it changes here.  What a withdrawal
   costs under the default stance is a missed proof, i.e. silence.  Under
   `cap verified` a skipped obligation is a hard ERROR, and then the withdrawal
   becomes invisible in the worst way: the author wrote exactly the guard the
   feature asks for, the alias silently did not apply, and the error text
   blames the solver and the predicate.  Both remedies it offers are ones the
   author already took.

   So record, at the point a gate withdraws, WHICH spelling went and WHERE the
   competing binding is.  This is observation only: nothing here is consulted
   by [measure_alias], and suppression is bit-for-bit what it was. *)
type withdrawal = {
  wd_spelling : string;      (* the spelling whose alias was withdrawn *)
  wd_measure : string;       (* the measure it would have aliased to *)
  (* Which KIND of subject the spelling measures.  All three spellings route to
     the single measure name `len`, so [wd_measure] alone cannot tell a list
     length from a string byte length — and without this a withdrawn
     `List.length` was blamed for an undischarged `{String | len(_) > 0}`,
     naming a list definition that had nothing to do with it. *)
  wd_str : bool;
  wd_span : A.span option;   (* the binding that caused it, when identified *)
}

let withdrawals : withdrawal list ref = ref []

(* All three route to the single name `len`.  Whether `len` then resolves to a
   `len$x` constant or to `($strlen t)` is decided downstream by
   [resolve_measure], on the DECLARED BASE TYPE of the argument — so the String
   spellings need no separate reflection path, and a `String.byte_size` applied
   to something the checker does not see as a String simply fails to reflect
   (skipped) rather than asserting a list fact.

   ADDING A QUALIFIED (dotted) SPELLING HERE?  Mirror it in
   [qualified_measure_spelling] too, or the predicate warning silently drops to
   its generic remedy for that spelling — degraded advice, not wrong advice,
   but the two lists are meant to agree.  A bare spelling like
   [string_byte_length] needs no mirror: that warning only fires on dotted
   paths. *)
let measure_alias (m : string) : string option =
  match m with
  | "List.length" when !list_length_is_stdlib -> Some "len"
  | "String.byte_size" when !string_byte_size_is_stdlib -> Some "len"
  | "Array.length" when !array_length_is_stdlib -> Some "pvec_length"
  | "string_byte_length" when !string_byte_length_is_builtin -> Some "len"
  | _ -> None

(* The measure name [m] denotes, following an alias.  Every dispatch site must
   normalize through this BEFORE consulting [is_measure]/[resolve_measure], or
   the guard reflects to one symbol and the predicate to another and the two
   never meet. *)
(* User-facing spelling of a measure that user code cannot write.  The stdlib
   `Array` contracts are stated over the private measure `pvec_length`, so a
   diagnostic that quotes the predicate verbatim tells the user to guard with
   a name that does not compile; the public spelling is the `Array.length`
   alias above.  Applied to finished message TEXT at the call-site
   diagnostic sites (the predicate, the held/missing conjuncts in a
   [Partial_conjunct] detail, the suggested guard), never to the ledger's
   [Obligation.predicate], which keeps the raw spelling as a stable identity
   for `--refine-report`, the audit baselines and the oracles.  Gated like the
   alias: only when the stdlib `Array.length` is the one in scope.  A match
   must start at an identifier boundary, so `my_pvec_length(` is left alone. *)
let display_measures (text : string) : string =
  if not !array_length_is_stdlib then text
  else begin
    let from = "pvec_length(" and into = "Array.length(" in
    let n = String.length text and k = String.length from in
    let buf = Buffer.create (n + 16) in
    let is_ident c =
      match c with 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '_' | '.' -> true | _ -> false
    in
    let i = ref 0 in
    while !i < n do
      if !i + k <= n && String.sub text !i k = from && (!i = 0 || not (is_ident text.[!i - 1]))
      then (Buffer.add_string buf into; i := !i + k)
      else (Buffer.add_char buf text.[!i]; incr i)
    done;
    Buffer.contents buf
  end

let measure_name (m : string) : string =
  match measure_alias m with Some m' -> m' | None -> m

(* The divisor of a `/` or `%` when it is a NON-ZERO integer literal (`2`, or
   `-2`, which parses as `negate(2)`), else [None].  Shared by the two places
   that reason about division syntactically: the `@[measure]` totality gate
   (a literal non-zero divisor cannot divide by zero) and the predicate
   reflector's division arm in [Refine_scope.smt_of_r_marked] (a literal
   divisor is half of the fragment where truncating and Euclidean division
   agree).  A non-literal divisor — a variable, a constant function, an
   expression — is never admitted here, whatever the solver could prove about
   it: that is [Division_safety]'s job, not a syntactic check's. *)
let nonzero_int_literal (d : A.expr) : int option =
  match d with
  | A.ELit (A.LitInt n, _) when n <> 0 -> Some n
  | A.EApp (A.EVar { A.txt = "negate"; _ }, [ A.ELit (A.LitInt n, _) ], nsp) when !Reflect_state.negate_builtin_at nsp && n <> 0 -> Some (-n)
  | _ -> None

let is_measure_app (m : string) : bool = measure_alias m <> None || is_measure m

(* Measures known to be non-negative (so `m(x) >= 0` is a sound axiom).  `len`
   always; a user measure when its body is syntactically non-negative. *)
let measure_nonneg : string list ref = ref []
let is_nonneg_measure (m : string) : bool = m = "len" || List.mem m !measure_nonneg

(* `len` over strings is only safe to encode while `len` still MEANS the builtin
   measure.  A user `@[measure] fn len(…)` would be axiomatised over its own ADT
   sort, and declaring a second `len : Str -> Int` in the same VC would either
   collide or silently assert a fact about the wrong function.  When the name is
   taken, we disable the string meaning entirely and skip — a wrong resolution
   asserts a wrong fact, which is the one thing that must never happen. *)
let string_len_available () : bool = not (List.mem "len" !registered_measures)

(* ── The predicate vocabulary ──────────────────────────────────────────────
   Which names carry meaning inside a refinement predicate.  Previously this
   knowledge was implicit: spread across [is_measure], [is_nonneg_measure] and
   inline "len" comparisons at four sites, and otherwise encoded only in
   [smt_of]'s match arms.  Naming it lets us (a) warn about a predicate the
   checker will silently ignore, and (b) give the ADT feature one place to
   register its constructor testers. *)

(* Operators [smt_of] translates.  Kept in sync with its match arms by the
   `every operator is known vocabulary` test in test_refinecheck.ml. *)
let predicate_operators =
  [ "+"; "-"; "*"; "negate"; "not"; "&&"; "||"
  ; "=="; "!="; "<"; "<="; ">"; ">="
  (* The float operators are vocabulary even though [smt_of] translates them
     only over LITERALS: a predicate using one symbolically is skipped by
     design, and warning "this has no effect" about a deliberate scope boundary
     would be misleading. *)
  ; "+."; "-."; "*."; "/."
  (* Integer division is vocabulary, translated only in the fragment where
     March's truncation agrees with SMT's Euclidean `div`/`mod`
     ([Refine_scope.known_nonneg]); a use outside it gets its own, specific
     warning ([Refine_check.warn_predicate_expr]), not the generic one. *)
  ; "/"; "%" ]

let is_predicate_operator (m : string) : bool =
  List.mem m predicate_operators || is_set_operator m

(* [known_predicate_fn] is defined below [adt_ctors], since the vocabulary now
   includes the auto-derived `is_<Ctor>` testers. *)

(* Conservative syntactic non-negativity of a measure body: every return path is
   a non-negative literal, a sum/product of non-negatives, or a call to a measure
   already known non-negative (incl. the measure itself, inductively). *)
let measure_body_nonneg (self : string) (known : string list) (body : A.expr) : bool =
  let rec go e =
    match e with
    | A.ELit (A.LitInt n, _) -> n >= 0
    | A.EApp (A.EVar { A.txt = ("+" | "*"); _ }, [ a; b ], _) -> go a && go b
    | A.EApp (A.EVar { A.txt = m; _ }, [ _ ], _)
      when m = self || m = "len" || List.mem m known -> true
    | A.EIf (_, t, e, _) -> go t && go e
    | A.ECond (arms, _) -> List.for_all (fun (_, b) -> go b) arms
    | A.EMatch (_, brs, _) -> List.for_all (fun (br : A.branch) -> go br.A.branch_body) brs
    | A.EBlock (es, _) -> (match List.rev es with last :: _ -> go last | [] -> false)
    | _ -> false (* variables, subtraction, arbitrary calls: unknown sign *)
  in
  go body

(* =================================================================
   §5  ADT and record sorts: registry and SMT preamble builders
   ================================================================= *)

(* ── Measure axioms (M-a): datatype model + recursion-equation preamble ───── *)
(* [ctor_field_sorts] is defined near [mentions_float], which reads it. *)
let adt_ctors : (string, string list) Hashtbl.t = Hashtbl.create 16

(* Constructor -> the ADT [adt_of_ctor_scan] finds for it, built on first use
   after [adt_ctors] changed.  [adt_ctors] is written only through
   [adt_ctors_replace] / [adt_ctors_remove] / [adt_ctors_reset]; a hit is
   also checked against the table, and anything else falls back to the scan,
   so a stale entry can cost time but not change an answer unless two ADTs
   list the same constructor AND some new code writes the table directly. *)
let adt_of_ctor_index : (string, string) Hashtbl.t option ref = ref None
let adt_ctors_changed () = adt_of_ctor_index := None
let adt_ctors_replace k v = adt_ctors_changed (); Hashtbl.replace adt_ctors k v
let adt_ctors_remove k = adt_ctors_changed (); Hashtbl.remove adt_ctors k
let adt_ctors_reset () = adt_ctors_changed (); Hashtbl.reset adt_ctors
(* [clear] keeps the bucket array, and with it the fold order of what is added next. *)
let adt_ctors_clear () = adt_ctors_changed (); Hashtbl.clear adt_ctors

(* The first ADT, in [Hashtbl.fold] order, whose constructor list holds [c]. *)
let adt_of_ctor_scan (c : string) : string option =
  Hashtbl.fold (fun adt ctors acc -> if acc = None && List.mem c ctors then Some adt else acc) adt_ctors None

let adt_of_ctor (c : string) : string option =
  let index =
    match !adt_of_ctor_index with
    | Some ix -> ix
    | None ->
      let ix = Hashtbl.create 256 in
      (* Same order as the scan, first binding kept. *)
      Hashtbl.iter (fun adt ctors -> List.iter (fun k -> if not (Hashtbl.mem ix k) then Hashtbl.replace ix k adt) ctors) adt_ctors;
      adt_of_ctor_index := Some ix;
      ix
  in
  match Hashtbl.find_opt index c with
  | Some adt when (match Hashtbl.find_opt adt_ctors adt with Some cs -> List.mem c cs | None -> false) -> Some adt
  | _ -> adt_of_ctor_scan c

(* ── Constructor names: SOURCE vs SMT (2026-11-02) ────────────────────────
   March lets two datatypes declare the same constructor name (`Some` in a
   user `type Mb = Some(Int) | None` and in the built-in `Option`).  Every
   constructor-keyed table here ([ctor_field_sorts], [ctor_field_sorts_poly],
   [ctor_field_names], [ctor_param_fields], [ctor_field_params],
   [ctor_field_joint]) and every constructor list in [adt_ctors] is keyed by
   the constructor's SMT NAME, which is also the name its `declare-datatypes`
   entry, its tester `(_ is C)` and its selectors `C_<i>` use:

     - a constructor name only ONE datatype declares keeps its source
       spelling (`Cons`, `Some` in a program with no other `Some`): the
       queries of a program without a collision are byte-for-byte unchanged;
     - a name TWO OR MORE datatypes declare is qualified by its datatype's
       sort, `<sort>$<Ctor>` (`M_Option$Some`, `M_Mb$Some`), for every one of
       them.  `$` cannot occur in a March name, so the qualified spelling
       never meets a source one.

   Before this, the tables were keyed by the source name alone, so the last
   declaration registered overwrote the others' fields (`Option`'s `Some`
   was declared with the user type's `Int` payload, review of reflection
   phase 1a).

   A SOURCE name (an `ECon`/`PatCon`, an `is_Some` tester) is turned into
   the SMT one only through [ctor_of_adt] (the datatype is known: the
   scrutinee's or expected type) or [unique_ctor] (exactly one datatype
   declares it).  A colliding source name looked up directly in any table
   above simply misses, so a reader that was not taught the resolution
   declines rather than guesses.  Filled by [finalize_ctor_names], right
   after the datatype keys are final. *)

(* Source constructor name -> every datatype key declaring it. *)
let ctor_decls : (string, string list) Hashtbl.t = Hashtbl.create 64

(* SMT constructor name -> its source name, for messages and for decoding a
   model value back into a March value. *)
let ctor_source : (string, string) Hashtbl.t = Hashtbl.create 64

(* The SMT name of source constructor [ctor] of datatype [adt] (whether or
   not [adt] declares it; see [ctor_of_adt] for the checked lookup). *)
let ctor_smt_name (adt : string) (ctor : string) : string =
  match Hashtbl.find_opt ctor_decls ctor with
  | Some (_ :: _ :: _) -> adt ^ "$" ^ ctor
  | _ -> ctor

(* The SMT name of source constructor [ctor] AS A CONSTRUCTOR OF [adt], or
   [None] when [adt] does not declare it. *)
let ctor_of_adt_raw (adt : string) (ctor : string) : string option =
  let s = ctor_smt_name adt ctor in
  match Hashtbl.find_opt adt_ctors adt with
  | Some cs when List.mem s cs -> Some s
  | _ -> None

(* Datatype keys whose TYPE NAME two or more modules (or a module and a
   built-in) declare (review round 1 of 2026-11-02, C1).  Such a key may have
   reached a caller through [adt_sort_name]'s PREFERRED declarant (a field
   declared `Tq`, a measure parameter, a container entry), which is a guess
   about which `Tq` is meant; a constructor is never resolved through it.
   Filled by [finalize_ctor_names]. *)
let ambiguous_adts : (string, unit) Hashtbl.t = Hashtbl.create 16

(* The datatype key a site uses for "the value's type is KNOWN, but no
   constructor can be resolved through it": its short name is one two or
   more declarants share (review round 2), or it is not a registered variant
   at all (`Int`, a record, a built-in or synthesised type; review round 3).
   It is in [ambiguous_adts] and declares nothing.  Distinct from [None], "no
   type information" (a type variable, no type map). *)
let ambiguous_adt_sentinel = "$ambiguous"

(* [ctor_of_adt_raw], but [None] for every key in [ambiguous_adts] (review
   round 2): the typechecker conflates two types of one short name, so a value
   typed `Tq` may be either declarant's, and no constructor of either is
   known to be its. *)
let ctor_of_adt (adt : string) (ctor : string) : string option =
  if adt = ambiguous_adt_sentinel || Hashtbl.mem ambiguous_adts adt then None
  else ctor_of_adt_raw adt ctor

(* (datatype, SMT name) of a source constructor exactly one datatype
   declares; [None] for an unknown or an ambiguous name. *)
let unique_ctor (ctor : string) : (string * string) option =
  match Hashtbl.find_opt ctor_decls ctor with
  (* One datatype declares the name AND no other declarant shares its type's
     short name: then every value whose type has that short name is that
     datatype's (the typechecker conflates by short name, review round 2), so
     a site with no type information may still use it.  A datatype whose
     short name is shared ([ambiguous_adts]) is never picked by name. *)
  | Some [ adt ] -> Option.map (fun s -> (adt, s)) (ctor_of_adt adt ctor)
  | _ -> None

(* The built-in list's constructors, by SMT name (qualified only in a
   program that declares its own `Nil`/`Cons`). *)
let list_nil () : string = ctor_smt_name "M_List" "Nil"
let list_cons () : string = ctor_smt_name "M_List" "Cons"

(* Does some registered datatype declare source constructor [ctor]? *)
let is_source_ctor (ctor : string) : bool = Hashtbl.mem ctor_decls ctor

(* The source spelling of an SMT constructor name (itself when unqualified). *)
let ctor_display (smt : string) : string =
  match Hashtbl.find_opt ctor_source smt with Some c -> c | None -> smt

(* [s] with every qualified SMT constructor name replaced by its source name:
   a rendered model value or term shown to the user. *)
let unqualify_ctors (s : string) : string =
  if not (String.contains s '$') then s
  else
    Hashtbl.fold (fun smt c acc -> if smt = c then acc else (smt, c) :: acc) ctor_source []
    (* Longest first, so `M_T$Ab` is never rewritten inside `M_T$Abc`. *)
    |> List.sort (fun (a, _) (b, _) -> compare (String.length b, b) (String.length a, a))
    |> List.fold_left
         (fun acc (smt, c) ->
           let n = String.length smt in
           let b = Buffer.create (String.length acc) in
           let ident ch = ch = '_' || ch = '$' || (ch >= '0' && ch <= '9') || (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') in
           let i = ref 0 and m = String.length acc in
           while !i < m do
             if !i + n <= m && String.sub acc !i n = smt
                && (!i = 0 || not (ident acc.[!i - 1]))
                && (!i + n = m || not (ident acc.[!i + n]))
             then (Buffer.add_string b c; i := !i + n)
             else (Buffer.add_char b acc.[!i]; incr i)
           done;
           Buffer.contents b)
         s

(* ── Parametric datatypes (specs/plans/set-refinements-strengthening-plan.md
   step 1.2) ───────────────────────────────────────────────────────────────
   [adt_arity]: a datatype sort's number of type parameters (0 for a
   monomorphic one).  [ctor_field_sorts_poly]: a constructor's field sorts as
   DECLARED, with [Smt.SParam i] for the datatype's own [i]th parameter, used
   only to emit `(par (T0 …) …)` declarations.  [ctor_field_sorts] stays the
   table every reader uses, holding the same sorts instantiated at the opaque
   `Elem` — the instance every datatype term uses until leaf sorts come from
   March types (step 1.3). *)
let ctor_field_sorts_poly : (string, Smt.sort list) Hashtbl.t = Hashtbl.create 32

(* A constructor application at datatype [adt]'s instance.  Every producer of
   a constructor term goes through this, so the instance z3 needs to resolve
   a parametric constructor is never missing. *)
let ctor_term (adt : string) (ctor : string) (args : Smt.term list) : Smt.term =
  Smt.Ctor (ctor, adt_sort adt, args)

(* A constructor application seen by a reader: the typed [Smt.Ctor], or a
   plain [Smt.App] whose head is a registered constructor (the shape before
   [ctor_term] existed, still produced for a constructor whose datatype is
   ambiguous). *)
let ctor_view (t : Smt.term) : (string * Smt.term list) option =
  match t with
  | Smt.Ctor (c, _, args) -> Some (c, args)
  | Smt.App (c, args) when Hashtbl.mem ctor_field_sorts c -> Some (c, args)
  | _ -> None

(* Does a sort need the opaque `Elem` sort declared — at any depth, since a
   field `(M_List Elem)` needs it as much as a bare `Elem` field does? *)
let rec sort_mentions_elem (s : Smt.sort) : bool =
  match s with
  | Smt.SData ("Elem", []) -> true
  | Smt.SData (_, args) -> List.exists sort_mentions_elem args
  | Smt.SSet e | Smt.SMultiset e -> sort_mentions_elem e
  | _ -> false

(* Record a constructor's declared field sorts and their `Elem` instance. *)
let set_ctor_fields (adt : string) (ctor : string) (poly : Smt.sort list) : unit =
  Hashtbl.replace ctor_field_sorts_poly ctor poly;
  let n = try Hashtbl.find adt_arity adt with Not_found -> 0 in
  let elem_args = List.init n (fun _ -> Smt.sdata "Elem") in
  Hashtbl.replace ctor_field_sorts ctor (List.map (Smt.instantiate elem_args) poly)

(* ── Set-valued user measures (design §4.4) ────────────────────────────────
   name -> element sort of a `@[measure]` declared `: Set(T)`.  Populated once
   per [check_module] from the declared return type, INDEPENDENTLY of whether
   the measure was axiomatised: a call-site resolver must declare `m$x` at a
   set sort for such a measure even under `--no-measure-axioms`, or the symbol
   lands at `Int` and every set predicate over it is a sort conflict.
   `Int`, `Bool` and `String` elements are concrete, matching the sorts
   [smt_sort_of_field] gives an `Int`/`Bool`/`String` constructor field
   (`String` is [str_sort]); everything else — a type parameter, whose
   constructor fields are the opaque `Elem` — is `Elem`.  (A measure whose declared element sort
   still disagrees with a payload field it collects, `fv : Expr(Int) ->
   Set(Int)` over `Var(a)`, is refused an axiom by [arm_axiom]'s sort check.) *)

let set_ret_elem (fd : A.fn_def) : Smt.sort option =
  let rec go = function
    | A.TyRefine (b, _, _) | A.TyLinear (_, b) -> go b
    | A.TyCon ({ A.txt = "Set"; _ }, [ A.TyCon ({ A.txt = "Int"; _ }, []) ]) -> Some Smt.SInt
    | A.TyCon ({ A.txt = "Set"; _ }, [ A.TyCon ({ A.txt = "Bool"; _ }, []) ]) -> Some Smt.SBool
    | A.TyCon ({ A.txt = "Set"; _ }, [ A.TyCon ({ A.txt = "String"; _ }, []) ]) -> Some (Smt.sdata str_sort)
    | A.TyCon ({ A.txt = "Set"; _ }, [ _ ]) -> Some (Smt.sdata "Elem")
    | _ -> None
  in
  match fd.A.fn_ret_ty with Some t -> go t | None -> None

(* ── A generic set measure's element PARAMETER (P3, 2026-09-15) ───────────
   `fn tree_elts(t : Tree(a)) : Set(a)` returns the opaque `Elem` from
   [set_ret_elem] — sound at the measure's own DECLARED (generic) instance,
   but every consumer that reads a result sort at a CONCRETE instance
   (`tree_elts` applied to a `Tree(Int)` term) used to read the same fixed
   `Elem` there too, which z3 rejects once anything pins the element to a
   real sort.  [set_ret_elem_param] instead records WHICH type parameter of
   the measure's own declared argument type the `Set(_)` element names — `0`
   for `Tree(a)`'s `a` — so [set_measure_elem_at] can substitute the
   INSTANCE's own argument at that position ([Int] for `Tree(Int)`) wherever
   a result sort is read at a concrete instance: [instance_measure_text]'s
   `declare-fun`, [arm_axiom]'s pin and body-sort check, and
   [resolve_sorts_exact]'s inference and rewrite of the application.  [None]
   when the return type does not name a single type variable this way (a
   measure declared with a concrete element, `Set(Int)`, needs no
   substitution: [set_measure_elem] already carries the right, fixed sort). *)
let set_measure_elem_param : (string, int) Hashtbl.t = Hashtbl.create 8

let set_ret_elem_param (fd : A.fn_def) : int option =
  let rec ret_tv = function
    | A.TyRefine (b, _, _) | A.TyLinear (_, b) -> ret_tv b
    | A.TyCon ({ A.txt = "Set"; _ }, [ A.TyVar v ]) -> Some v.A.txt
    | _ -> None
  in
  match fd.A.fn_ret_ty with
  | None -> None
  | Some ret_ty -> (
    match ret_tv ret_ty with
    | None -> None
    | Some v -> (
      match fd.A.fn_clauses with
      | { A.fc_params = (A.FPNamed p | A.FPDefault (p, _)) :: _; _ } :: _ -> (
        match p.A.param_ty with
        | Some (A.TyCon (_, targs)) ->
          List.find_index (function A.TyVar w -> w.A.txt = v | _ -> false) targs
        | _ -> None)
      | _ -> None))

(* The concrete element sort of set measure [name] at ADT instance arguments
   [inst_args] — the instance's own argument at [set_measure_elem_param]'s
   recorded index, falling back to the measure's globally DECLARED element
   sort ([set_measure_elem]) when no parameter is recorded, or the index is
   out of range (an ill-formed instance — safe to leave opaque, exactly the
   pre-existing behaviour). *)
let set_measure_elem_at (name : string) (inst_args : Smt.sort list) : Smt.sort option =
  match Hashtbl.find_opt set_measure_elem_param name with
  | Some i -> (
    match List.nth_opt inst_args i with
    | Some concrete -> Some concrete
    | None -> Hashtbl.find_opt set_measure_elem name)
  | None -> Hashtbl.find_opt set_measure_elem name

(* Replace the placeholder element sort throughout a term with [elem] — for
   measure AXIOMS, whose element sort is fixed by the declaration and which
   are rendered once, outside any VC and hence outside [resolve_set_sorts]. *)
let rec pin_set_sorts (elem : Smt.sort) (t : Smt.term) : Smt.term =
  let p = pin_set_sorts elem in
  match t with
  | Smt.SetEmpty e -> Smt.SetEmpty (if e = Smt.set_unknown_elem then elem else e)
  | Smt.SetSng (e, x) -> Smt.SetSng ((if e = Smt.set_unknown_elem then elem else e), p x)
  | Smt.SetMem (a, b) -> Smt.SetMem (p a, p b)
  | Smt.SetUnion (a, b) -> Smt.SetUnion (p a, p b)
  | Smt.SetInter (a, b) -> Smt.SetInter (p a, p b)
  | Smt.SetDiff (a, b) -> Smt.SetDiff (p a, p b)
  | Smt.SetSub (a, b) -> Smt.SetSub (p a, p b)
  | Smt.SetCard (e, a) -> Smt.SetCard ((if e = Smt.set_unknown_elem then elem else e), p a)
  | Smt.App (f, args) -> Smt.App (f, List.map p args)
  | Smt.Add (a, b) -> Smt.Add (p a, p b)
  | Smt.Sub (a, b) -> Smt.Sub (p a, p b)
  | Smt.MulLit (k, a) -> Smt.MulLit (k, p a)
  | Smt.DivLit (a, k) -> Smt.DivLit (p a, k)
  | Smt.ModLit (a, k) -> Smt.ModLit (p a, k)
  | Smt.Div (a, b) -> Smt.Div (p a, p b)
  | Smt.Mod (a, b) -> Smt.Mod (p a, p b)
  | Smt.Ite (c, a, b) -> Smt.Ite (p c, p a, p b)
  | Smt.Eq (a, b) -> Smt.Eq (p a, p b)
  | Smt.Ne (a, b) -> Smt.Ne (p a, p b)
  | Smt.And (a, b) -> Smt.And (p a, p b)
  | Smt.Or (a, b) -> Smt.Or (p a, p b)
  | Smt.Not a -> Smt.Not (p a)
  | t -> t

(* Set sorts the measure preamble has already `define-sort`ed, so a VC that
   attaches it must not define them again (z3 rejects a duplicate inside one
   push). *)
let measure_preamble_set_sorts : (Smt.sort, unit) Hashtbl.t = Hashtbl.create 4

(* Every element sort a (resolved) VC's sets range over. *)
let vc_set_elem_sorts (vc : Smt.vc) : Smt.sort list =
  let acc = ref [] in
  let add e = if not (List.mem e !acc) then acc := e :: !acc in
  List.iter (fun (_, s) -> match s with Smt.SSet e -> add e | _ -> ()) vc.Smt.decls;
  let rec go (t : Smt.term) =
    match t with
    | Smt.Quant (_, _, _, g, b) -> go g; go b
    | Smt.SetEmpty e -> add e
    | Smt.SetSng (e, x) -> add e; go x
    | Smt.SetMem (a, b) | Smt.SetUnion (a, b) | Smt.SetInter (a, b) | Smt.SetDiff (a, b)
    | Smt.SetSub (a, b) -> go a; go b
    | Smt.SetCard (e, a) -> add e; go a
    | Smt.Const _ | Smt.IntLit _ | Smt.BoolLit _ | Smt.FloatLit _ -> ()
    | Smt.App (_, args) | Smt.Ctor (_, _, args) -> List.iter go args
    | Smt.IsCtor (_, a) | Smt.IsCtorAt (_, _, _, a) | Smt.Not a | Smt.Neg a | Smt.MulLit (_, a)
    | Smt.DivLit (a, _) | Smt.ModLit (a, _) -> go a
    | Smt.Ite (c, a, b) -> go c; go a; go b
    | Smt.Add (a, b) | Smt.Sub (a, b) | Smt.Mul (a, b) | Smt.Div (a, b) | Smt.Mod (a, b)
    | Smt.And (a, b) | Smt.Or (a, b)
    | Smt.Implies (a, b) | Smt.Eq (a, b) | Smt.Ne (a, b) | Smt.Lt (a, b) | Smt.Le (a, b)
    | Smt.Gt (a, b) | Smt.Ge (a, b) | Smt.FpEq (a, b) | Smt.FpLt (a, b) | Smt.FpLe (a, b)
    | Smt.FpGt (a, b) | Smt.FpGe (a, b)
    | Smt.MultisetCount (a, b) | Smt.MultisetAdd (a, b) | Smt.MultisetSum (a, b) -> go a; go b
    | Smt.FpNaN a | Smt.FpInf a -> go a
  in
  go vc.Smt.goal;
  List.iter go vc.Smt.assumptions;
  !acc

(* The set-sort preamble for a VC: the `define-sort`s its sets need, preceded
   by whichever underlying sort (`Elem`, `$Str`) is needed and not already
   declared by the preambles the caller has assembled.  Empty when the VC has
   no sets, so a set-free VC pays nothing and its cache key is unchanged. *)
let set_preamble ~(elem_declared : bool) ~(str_declared : bool) ?(measure_attached = false)
    (vc : Smt.vc) : string =
  let elems = List.map Smt.render_elem_sort (vc_set_elem_sorts vc) in
  let elems =
    if measure_attached then
      List.filter (fun e -> not (Hashtbl.mem measure_preamble_set_sorts e)) elems
    else elems
  in
  (* One `card$<elem>` per element sort a `card` term uses (plan step 3.1);
     no module preamble declares these, so they are never filtered. *)
  let card_elems =
    let acc = ref [] in
    let rec go (t : Smt.term) =
      (match t with
       | Smt.SetCard (e, _) ->
         let e = Smt.render_elem_sort e in
         if not (List.mem e !acc) then acc := e :: !acc
       | _ -> ());
      List.iter go (Smt.children t)
    in
    List.iter go (vc.Smt.goal :: vc.Smt.assumptions);
    List.rev !acc
  in
  let card_decls =
    String.concat ""
      (List.map
         (fun e ->
           Printf.sprintf "(declare-fun %s (%s) Int)\n" (Smt.card_fn e) (Smt.string_of_sort (Smt.SSet e)))
         card_elems)
  in
  match elems with
  | [] -> card_decls
  | elems ->
    let needs_elem = List.mem (Smt.sdata "Elem") elems && not elem_declared in
    let needs_str = List.mem (Smt.sdata str_sort) elems && not str_declared in
    (if needs_elem then "(declare-sort Elem 0)\n" else "")
    ^ (if needs_str then Printf.sprintf "(declare-sort %s 0)\n" str_sort else "")
    ^ Smt.set_sort_defs elems
    ^ card_decls

(* The set of a CONCRETE list term (a `Cons`/`Nil` constructor chain whose
   heads already reflected): `{h1, h2, …}` as nested singletons and unions,
   element sorts left for [resolve_set_sorts].  None for anything opaque. *)
let rec concrete_elts (t : Smt.term) : Smt.term option =
  match ctor_view t with
  | Some (c, []) when c = list_nil () -> Some (Smt.SetEmpty Smt.set_unknown_elem)
  | Some (c, [ h; tl ]) when c = list_cons () ->
    (match ctor_view h with
     | Some _ -> None
     | None ->
       Option.map
         (fun rest -> Smt.SetUnion (Smt.SetSng (Smt.set_unknown_elem, h), rest))
         (concrete_elts tl))
  | _ -> None

(* The SMT symbol standing for `elts(x)` / `keys(x)` over a March name. *)
let set_const (m : string) (x : string) : string = m ^ "$" ^ x
let elts_const (x : string) : string = set_const elts_measure x

(* ── Constructor testers ───────────────────────────────────────────────────
   Every constructor of every registered ADT implicitly gains an `is_<Ctor>`
   predicate: "is_Some" -> Some "Some", when `Some` is a constructor of some
   registered ADT.  The match is EXACT-CASE, so `is_some` (the lowercase
   stdlib helper `Option.is_some`) is NOT a tester: a misspelling keeps drawing
   the unrecognized-predicate warning rather than silently meaning something. *)
let ctor_of_tester (m : string) : string option =
  let pfx = "is_" in
  let n = String.length pfx in
  if String.length m <= n || String.sub m 0 n <> pfx then None
  else
    let ctor = String.sub m n (String.length m - n) in
    (* The SOURCE name: a site building the tester resolves it to the SMT
       constructor by the argument's datatype ([tester_ctor]). *)
    if is_source_ctor ctor then Some ctor else None

(* True iff the checker attaches meaning to [m] applied inside a predicate. *)
let known_predicate_fn (m : string) : bool =
  m = "nth" || March_ast.Bounded_pred.is_symbol m || is_predicate_operator m || is_measure_app m || ctor_of_tester m <> None
  || is_const_fn m || List.mem m multiset_vocabulary || marked_multiset_name m <> None

(* ── Set vocabulary: reserved names, and the well-formed application ──────
   Every name the set feature gives meaning to in a predicate.  A `@[measure]`
   may not take one ([measure_shape_error]): `is_measure` answers true for
   `elts`/`keys` unconditionally, so a user measure of that name was folded
   into the built-in meaning and rendered over an array constant. *)
let set_vocabulary = builtin_set_measures @ set_operators @ [ "empty" ]

(* Is `f(args)` a well-formed set-vocabulary application?  The vocabulary is
   keyed on a NAME, and a predicate that calls a program function of the same
   name with some other shape (`member(xs, 3)` for a list helper
   `member(xs, x)`) is not a set operation at all — it translates to nothing
   and the refinement enforces nothing, which is exactly what the predicate
   vocabulary warning exists to say.  A set operand is anything set-shaped
   ([is_set_shaped]) or the bare literal `empty`. *)
let set_app_well_formed (f : string) (args : A.expr list) : bool =
  let set_operand (x : A.expr) =
    match x with A.EVar { A.txt = "empty"; _ } -> true | _ -> is_set_shaped x
  in
  match f, args with
  | ("elts" | "keys"), [ _ ] -> true
  | "singleton", [ _ ] -> true
  | "card", [ st ] -> set_operand st
  | "member", [ _; st ] -> set_operand st
  | ("union" | "inter" | "diff" | "subset"), [ a; b ] -> set_operand a && set_operand b
  | _ -> false

(* measures we soundly axiomatize: name -> its argument ADT name. *)
let axiom_measures : (string, string) Hashtbl.t = Hashtbl.create 16

(* ── Measures at datatype instances (plan step 1.4) ───────────────────────
   [measure_decl_args]: the instance arguments of an axiomatised measure's
   DECLARED parameter type (`size : Tree(a)` → [Elem]; `sum : Tree(Int)` →
   [Int]).  The measure is validated, declared and axiomatised at that
   instance under its own name.  An application [resolve_sorts] finds at a
   different instance (a generic `size` applied to a `Tree(Int)` term) is
   renamed to [measure_instance_name] and declared on demand from the same arm
   templates, kept in [axiom_measure_arms]. *)
let measure_decl_args : (string, Smt.sort list) Hashtbl.t = Hashtbl.create 16
let axiom_measure_arms : (string, (string * string list * A.expr) list) Hashtbl.t = Hashtbl.create 16

let measure_arg_sort (m : string) : Smt.sort option =
  match Hashtbl.find_opt axiom_measures m with
  | None -> None
  | Some adt ->
    let args = try Hashtbl.find measure_decl_args m with Not_found -> [] in
    Some (if args = [] then adt_sort adt else Smt.SData (adt, args))
let is_axiom_measure m = Hashtbl.mem axiom_measures m

(* Axiomatised measures whose VALUE depends on a scalar (non-datatype)
   constructor field, e.g. `PVec(n,_,_,_) -> n`.  Such a measure is axiomatised
   correctly and is nonetheless INERT at every call site: [reflect_field] below
   replaces every non-datatype constructor field with a fresh unconstrained
   constant (a sound choice for a structurally recursive measure, whose value
   depends only on tags and sub-measures), so the measure applied to a literal
   constructor evaluates to an unknown and neither the predicate nor its
   negation is provable.

   Populated purely to WARN.  It feeds no axiom, no VC and no verdict — adding
   a name here cannot change what any existing contract proves.  It exists
   because the failure it names is silent: the measure compiles clean, the
   soundness gate passes, the preamble is correct, obligations are raised, and
   nothing ever discharges.  See
   specs/todos/2026-08-05-measure-over-scalar-ctor-field.md. *)
let measure_scalar_field_dep : (string, unit) Hashtbl.t = Hashtbl.create 8

(* Base-case ground values for axiom measures: name -> [(ctor_name, int_value)].
   Populated for arms whose body is a concrete integer (no recursion).
   Used to evaluate measures over concrete SMT terms without quantifier axioms,
   avoiding Z3 returning `unknown` for trivially SAT queries. *)
let measure_base_cases : (string, (string * int) list) Hashtbl.t = Hashtbl.create 8
let measure_preamble : string ref = ref ""

(* ctor name -> field names in declaration order.  Populated for TDRecord
   1-ctor datatypes; used to map EField/ERecord field names to selector indices. *)
let ctor_field_names : (string, string list) Hashtbl.t = Hashtbl.create 16

(* The datatypes that are an actor's state ([register_field_sorts_once]'s
   `DActor` arm), by datatype key: a record sort no value outside the
   actor's own handlers has, which [Refine_reflect.record_of_fields_inst]
   sets aside when another record sort shares its field set. *)
let actor_state_adts : (string, unit) Hashtbl.t = Hashtbl.create 8

(* ── Which constructor field carries which TYPE PARAMETER ──────────────────
   Container subtyping (P3 design §2a) needs, per constructor, whether each
   field holds an element of the container's type parameter `i` ([Param i]),
   the container itself ([Self], `Cons`'s tail), or something else
   ([Other]).  A refinement inside a type argument is then a contract on
   every [Param i] field of every construction, and a fact about every
   [Param i] binder of every `match` — table-driven, so `Cons`/`Some` are
   the same case as a user `Tree(a)`'s `Node`.  Populated for the builtins
   by hand below and for user variants by [register_field_sorts] from the
   type's own parameter list; cleared with the other registries.

   [Within (c, m)] (leftovers design 2026-10-18 phase E, §6.5): the field has
   type `c(args)` for another registered container [c] whose every argument is
   a bare parameter of this type or mentions none, and [m.(k) = Some j] when
   [c]'s slot [k] holds this type's parameter [j] (`List(a)` in
   `Deque(Int, List(a), List(a))` is [Within ("List", [Some 0])]).  [c]'s
   mapped slots are not hidden in [c], so every value of parameter [j] in
   such a field sits in an element slot of the nested container: a
   construction checks the field against [c]'s entry with the slots mapped,
   and a `match` binder at the field takes that entry.  A relational
   (multi-slot) fact must NOT pair a [Within] field with a [Param] field
   position-wise: the nested container holds many values per slot, so a
   relation over slots that meet only through [Within] fields is either the
   nested container's own relation (all of its slots mapped from one [Within]
   field) or owed nothing / skipped (multi-arg design §2.5). *)
type field_role = Param of int | Self | Within of string * int option list | Other

let ctor_param_fields : (string, field_role list) Hashtbl.t = Hashtbl.create 32

(* Per variant type (keyed by [adt_sort_name], as [is_container_type]
   resolves it): the type parameters that occur somewhere OTHER than as a direct
   [Param] field — inside a function, tuple, record or other type in an
   [Other] field (`type Box(b) = Box(Int -> b)`), or in a self-reference whose
   arguments are not exactly the parameters.  The element model's "slot [j]"
   is the [Param j] fields only, so a value of parameter [j] can sit in such a
   container outside every slot; [Refine_param.container_paths] refuses to
   treat slot [j] as covering them (2026-09-18 plan). *)
let ctor_hidden_params : (string, int list) Hashtbl.t = Hashtbl.create 32

(* Variant types (keyed by [adt_sort_name]) declared OPAQUE: `ptype`, or a
   variant type every constructor of which is private (`opaque type`,
   `alwayslinear opaque type`).  [Refine_param.container_paths] reads it for
   the opaque-container source rule (container-gap batch 2026-10-26, gap 2):
   such a type's hidden parameters are still sources of a parametric callee,
   because no construction can establish a slot fact on a hidden field
   (phase 0: a hidden-field construction is a recorded skip), so every slot
   fact a value of it carries came from a declared parameter, an assumed
   return or a parametric call, each of which means EVERY value of that
   parameter in it.  Keyed by the DECLARATION's qualified key
   ([adt_sort_name_at path name]), never the bare name: a user's plain `type
   Set(k, v)` must not inherit the stdlib `ptype Set`'s status (soundness
   review, 2026-10-26).  Read through [is_opaque_container]. *)
let opaque_containers : (string, unit) Hashtbl.t = Hashtbl.create 16


(* Per constructor, per field (in declaration order): the container's type
   parameters the field HIDES, as (index, name), and the field type rendered
   for a message.  A [Param] field and an identity self-reference hide
   nothing; any other field hides every parameter its type mentions (the
   per-field view of [ctor_hidden_params]).  Filled by [register_field_sorts]
   for user variants only; a constructor absent here (the builtins) hides
   nothing.  The [ECon] arm of [Refine_check.check_elements] reads it: a field
   that hides a DEMANDED parameter (`type Wrap(k, v) = Wrap(List((k, v)))`,
   or a permuted self-reference `N(T(b, a))`) holds values of that parameter
   outside every element slot, so the construction is a recorded skip rather
   than vacuously true or checked against the wrong slots (2026-10-18
   multi-arg design, phase 0). *)
let ctor_field_params : (string, ((int * string) list * string) list) Hashtbl.t = Hashtbl.create 32

(* constructor -> per declared field, the type parameters (by index) that are
   DIRECT arguments of the field's own type application (`HEntry(k, v)` in
   `HamtMap(HEntry(k, v))`: [Some [0; 1]]); [None] for a field that is no type
   application (a tuple, an arrow, a bare variable).  Read by [entry_shaped]'s
   opaque case only (review I2). *)
let ctor_field_joint : (string, int list option list) Hashtbl.t = Hashtbl.create 32

(* Source-ish rendering of a declared field type, for [ctor_field_params]'
   messages only. *)
let rec field_ty_text (t : A.ty) : string =
  match t with
  | A.TyCon (n, []) -> n.A.txt
  | A.TyCon (n, args) -> Printf.sprintf "%s(%s)" n.A.txt (String.concat ", " (List.map field_ty_text args))
  | A.TyVar n -> n.A.txt
  | A.TyTuple ts -> Printf.sprintf "(%s)" (String.concat ", " (List.map field_ty_text ts))
  | A.TyArrow (a, b) -> Printf.sprintf "%s -> %s" (field_ty_text a) (field_ty_text b)
  | A.TyRefine (b, _, _) | A.TyLinear (_, b) | A.TyScoped b | A.TyNeeds (b, _) -> field_ty_text b
  | A.TyRecord _ -> "a record"
  | A.TyChan _ -> "a channel"
  | A.TyNat n -> string_of_int n
  | A.TyNatOp _ -> "a type-level number"

(* The ADT sort a constructor belongs to, or [None]. *)
let sort_of_ctor (ctor : string) : string option =
  Hashtbl.fold
    (fun sort ctors acc -> if acc = None && List.mem ctor ctors then Some sort else acc)
    adt_ctors None




(* declare-datatypes preamble for TDRecord types; included in every VC that
   refines over a record value.  Built after measure_preamble so sort
   deduplication (measure_preamble_sorts) works. *)
let type_preamble : string ref = ref ""

(* ADT sort names already declared in measure_preamble; populated by
   build_measure_preamble so build_type_preamble can skip them and avoid
   duplicate sort declarations in the same VC (Z3 rejects those). *)
let measure_preamble_sorts : (string, unit) Hashtbl.t = Hashtbl.create 8

(* SMT sort name for a March ADT.  z3 reserves several sort names (`List`,
   `Array`, `Seq`, `Set`, …); keeping our datatype sorts in a private `M_`
   namespace guarantees no user/builtin ADT name collides with a reserved one.
   [adt_ctors] / [SData] are keyed by this safe name; constructors are not
   renamed.

   ── Module-qualification (2026-09-15, P2) ──────────────────────────────
   A program sees the WHOLE stdlib merged into one decl list (the stdlib is
   prepended by the driver), so two `type Tree` in two different `mod … do
   end` blocks — or a user's own `type Tree` and a stdlib one — used to
   collide on the bare key "M_Tree": whichever was registered LAST silently
   clobbered the other's constructor list in [adt_ctors]/[adt_arity].

   [register_adt_names] now records, per bare name, every (module path,
   qualified key) pair it sees ([adt_decl_paths]), and stores each
   declaration under its OWN qualified key ([adt_sort_name_at]) rather than
   the bare one.  [finalize_adt_canonical], run once pass 1 completes,
   decides what the bare name CANONICALLY denotes:

     - exactly one declarant anywhere -> its data is (re-)filed under the
       plain bare key too, and [adt_sort_name] keeps returning that bare
       key — byte-for-byte what every existing non-colliding type/module got
       before this change, so the overwhelming majority of the codebase
       (every stdlib module that does not collide) is untouched.
     - two or more declarants -> each keeps its OWN qualified key
       (`M_<path>$<Name>`) and NO bare key is filed at all, so a stray
       unqualified reference cannot come back with a random mix of two
       ADTs' constructors again; [adt_sort_name] resolves the bare spelling
       to a single PREFERRED declarant (the entry/top-level one, `path =
       ""`, if there is one — the same "current module wins an ambiguous
       name" convention the compiler already uses for ambiguous
       constructors; otherwise the first one registered) for every caller
       that does not carry its own module path.

   This is deliberately not full lexical scope resolution (a reference
   written INSIDE the losing module still resolves to the preferred
   declarant, not to its own type) — see the discussion in
   specs/progress/2026-09-15-refine-sort-and-measure-names-unqualified.md.
   Misresolving a sort here can only turn a proof into a
   [Sort_conflict]/`Exit` skip elsewhere in this file, never a false
   "proved": every consumer of [adt_ctors] already treats a sort mismatch as
   a reason to give up, not to guess. *)
let adt_sort_name_at (path : string) (name : string) : string =
  if path = "" then "M_" ^ name else Printf.sprintf "M_%s$%s" path name

(* The built-in datatypes ([register_builtin_adts]) count as declarants of
   their names, under this pseudo module path, so a user type named `Option`
   (nested or top-level) makes the name ambiguous instead of replacing the
   built-in's constructors (review round 1 of 2026-11-02, C2).  A TOP-LEVEL
   user declaration of such a name is filed under the pseudo path [top_path],
   so its key differs from the built-in's bare one. *)
let builtin_path = "$builtin"

(* The pseudo module path of a type the typechecker synthesises (an actor's
   message type), counted as a declarant of its name. *)
let synth_path = "$synth"
let top_path = "$top"

(* The built-in datatypes this checker SEEDS ([register_builtin_adts]): their
   bare key is the built-in's, so a top-level user type of the name is filed
   under [top_path]. *)
let seeded_builtin_names = [ "List"; "Option"; "Result" ]

(* Every built-in type of the typechecker's base environment (review round
   2): each is a declarant of its short name, since the typechecker conflates
   two types of one short name (a user `type DownReason`, `type Array`, …
   with the built-in).  A name the stdlib itself declares is the stdlib's
   declaration of that same nominal type and is not counted twice
   ([stdlib_declared], pruned in [finalize_adt_canonical]).  A QUALIFIED
   name is kept as its last segment, the bare name the typechecker
   canonicalizes it to at every use (`csv_next_row : Int -> Csv.CsvRow`
   unifies with any `CsvRow`; review round 5): dropping it left a user
   `CsvRow` under an entry `mod Csv`, which strips the stdlib's declaration,
   with one declarant.  The `IO.*` capability names are left out: they type
   no value, and keeping them would only cost proofs on a user `Console`. *)
let builtin_type_names : string list =
  March_typecheck.Typecheck_builtins.builtin_type_names
  |> List.filter_map (fun n ->
         match String.split_on_char '.' n with
         | "IO" :: _ -> None
         | segs -> Some (List.nth segs (List.length segs - 1)))
  |> List.sort_uniq compare

(* Short type names a STDLIB file declares (filled by [register_adt_names]). *)
let stdlib_declared : (string, unit) Hashtbl.t = Hashtbl.create 32


let own_path (path : string) (name : string) : string =
  if path = "" && List.mem name seeded_builtin_names then top_path else path

(* bare "M_<name>" -> every (module path, qualified key) registered under
   that bare name, most-recently-registered first.  Populated by
   [register_adt_names]; consumed (and then made moot) by
   [finalize_adt_canonical]. *)
let adt_decl_paths : (string, (string * string) list) Hashtbl.t = Hashtbl.create 32

(* Is the short type name [short] (bare key [bare] = "M_" ^ short) shared by
   two or more declarants, so the typechecker conflates them: two module paths
   ([adt_decl_paths], the seeded built-ins included under [builtin_path]), or
   a user declaration of a typechecker built-in name that the stdlib does not
   itself declare (`type DownReason`, `type Array` in a program without the
   stdlib's own declaration of it).  The other built-ins are not entered in
   [adt_decl_paths]: their bare key carries no constructors here, and filing
   them there would make an unseeded name's preferred declarant empty. *)
let short_name_conflated ?arity (short : string) : bool =
  match Hashtbl.find_opt adt_decl_paths ("M_" ^ short) with
  | None | Some [] -> false
  | Some entries when arity <> None ->
    (* At one ARITY (todo 2026-11-03-reflect-type-name-clash-with-stdlib):
       the typechecker never unifies two types that take different numbers of
       arguments (`expected Tree but got Tree(Int, Int)`), so only the
       declarants of the same arity are conflated with each other.  A
       declarant whose arity is not recorded counts at every arity, and so
       does a built-in name the typechecker records no arity for. *)
    let n = Option.get arity in
    let at_n key = match Hashtbl.find_opt adt_arity key with Some k -> k = n | None -> true in
    let same = List.filter (fun (_, key) -> at_n key) entries in
    List.length same >= 2
    || (same <> []
        && List.mem short builtin_type_names
        && (not (List.mem short seeded_builtin_names))
        && (not (Hashtbl.mem stdlib_declared short))
        && (match List.assoc_opt short March_typecheck.Typecheck_builtins.builtin_types with
            | Some k -> k = n
            | None -> true))
  | Some entries ->
    (* ENTRIES, not distinct paths (review round 3): two declarations at one
       module path (`type Zq` twice, a reopened `mod A`, a user `mod
       Membership` beside the stdlib's) are merged by the typechecker, while
       here the last one registered would become the whole datatype. *)
    List.length entries >= 2
    || (List.mem short builtin_type_names
        && (not (List.mem short seeded_builtin_names))
        && not (Hashtbl.mem stdlib_declared short))

(** The module paths declaring the type [short] when its short name is
    conflated ([short_name_conflated]), for a diagnostic; [] otherwise. *)
let conflated_declarants (short : string) : string list =
  if not (short_name_conflated short) then []
  else
    match Hashtbl.find_opt adt_decl_paths ("M_" ^ short) with
    | Some entries -> List.sort_uniq compare (List.map fst entries)
    | None -> []

(* bare "M_<name>" -> the qualified key [adt_sort_name] should resolve it to,
   when that bare name was ambiguous.  Only holds entries for AMBIGUOUS
   names — an unambiguous name is filed under its own bare key directly (see
   [finalize_adt_canonical]), so this table is empty for every program with
   no colliding declarations, i.e. unchanged status quo. *)
let adt_canonical : (string, string) Hashtbl.t = Hashtbl.create 8

(* A MODULE-QUALIFIED spelling of a registered variant type (`Deque.Deque`
   in a user's annotation, beside the `Deque` its own module writes), as the
   bare name its declaration is filed under (Deque gap, 2026-10-24; todo
   2026-10-21-refine-qualified-container-param-entry, now in specs/progress/ as
   2026-10-24-refine-qualified-container-param-entry.md).  Only when the
   resolution is certain: exactly ONE module path declares that bare name
   anywhere ([adt_decl_paths]) and the qualifier is that path or a suffix of
   it (`Dk.Dk` written inside `PQual` for `PQual.Dk`).  Anything else — an
   ambiguous bare name, a qualifier naming another module, an unregistered
   type — is returned unchanged, i.e. stays unknown, as before. *)
let canonical_type_name (name : string) : string =
  match String.rindex_opt name '.' with
  | None -> name
  | Some i ->
    let q = String.sub name 0 i and t = String.sub name (i + 1) (String.length name - i - 1) in
    (match Hashtbl.find_opt adt_decl_paths ("M_" ^ t) with
     | Some entries ->
       (match List.sort_uniq compare (List.map fst entries) with
        | [ path ] when path = q || String.ends_with ~suffix:("." ^ q) path -> t
        | _ -> name)
     | None -> name)

(* Exact nominal identities for colliding nullary stdlib variants.
   Never resolve a bare reference, a suffix or an alias through this table. *)
let nominal_sorts : (string, string) Hashtbl.t = Hashtbl.create 16

let adt_sort_name ?arity (march_name : string) : string =
  match Hashtbl.find_opt nominal_sorts march_name with
  | Some key when arity = None || arity = Hashtbl.find_opt adt_arity key -> key
  | _ ->
    let bare = "M_" ^ canonical_type_name march_name in
    let preferred () = match Hashtbl.find_opt adt_canonical bare with Some key -> key | None -> bare in
    match arity, Hashtbl.find_opt adt_decl_paths bare with
    (* Two or more declarants of the short name: the one of this arity, when
       exactly one declares it (todo 2026-11-03-reflect-type-name-clash-with-
       stdlib).  Otherwise the preferred declarant, as before. *)
    | Some n, Some (_ :: _ :: _ as entries) -> (
      match List.filter (fun (_, key) -> Hashtbl.find_opt adt_arity key = Some n) entries with
      | [ (_, key) ] -> key
      | _ -> preferred ())
    | _ -> preferred ()

(* The name a WRITTEN type reference means here (todo
   2027-01-01-same-named-types-in-predicates).  The typechecker resolves each
   written type name once, by lexical scope, to the identity of the
   declaration it means ([Typecheck_nominal.ref_identity]: `T` inside `mod
   GCounter` is `GCounter.T`).  When that identity has a sort of its own
   ([nominal_sorts]), the reference is read as the identity, so it resolves
   to that declaration exactly; every other reference is read as written. *)
let written_type_name (n : A.name) : string =
  if Hashtbl.length nominal_sorts = 0 then n.A.txt
  else
    match March_typecheck.Typecheck_nominal.ref_identity n with
    | Some id when Hashtbl.mem nominal_sorts id -> id
    | _ -> n.A.txt

(* [t] with its head type name read by [written_type_name]. *)
let nominal_head (t : A.ty) : A.ty =
  match t with
  | A.TyCon (n, args) when Hashtbl.length nominal_sorts > 0 ->
    let txt = written_type_name n in
    if txt == n.A.txt then t else A.TyCon ({ n with A.txt = txt }, args)
  | _ -> t

(* Is the type a reference to [name] resolves to opaque?  Only when EVERY
   declaration of that bare name is ([adt_decl_paths]): the checker's bare
   resolution may pick either of two colliding declarations, so one plain
   `type` of the name withdraws the status from all of them (a lost proof,
   never a false one). *)
let is_opaque_container (name : string) : bool =
  match Hashtbl.find_opt adt_decl_paths ("M_" ^ canonical_type_name name) with
  | Some (_ :: _ as entries) -> List.for_all (fun (_, key) -> Hashtbl.mem opaque_containers key) entries
  | _ -> false

(* W4, ENTRY SHAPE (multi-arg design 2026-10-18 §1.4, §2.2): can a relation
   between the slots [s] of container [c] hold "per entry"?  An entry is one
   constructor occurrence's values for those slots, so every constructor must
   hold, for each slot of [s], the same number of [Param] fields, and that
   number 0 or 1 (`Assoc`'s `ACons(k, v, …)` and `ANil`).  `type Two(k, v) =
   K(k) | V(v)` is not entry-shaped: `V(0 - 5)` is in no entry, yet
   projecting `x > 0 && y > x` onto `v` would claim `-5 > 0`.

   - a [Within (c', m)] field holding EVERY slot of [s] (and no [Param] field
     of the constructor holding one) puts the entries in the nested container,
     which must be entry-shaped for the mapped slots in turn; a [Within] field
     holding only some of them, or beside a [Param] field holding another, is
     not an entry (leftovers phase E's rule: a [Within] field is never paired
     with a direct field position-by-position);
   - a field that HIDES one of the slots ([ctor_field_params]: inside a
     function, tuple or other type) holds values in no entry;
   - an OPAQUE container (no constructor has a [Param] or [Within] field at
     all: stdlib `Map`'s `HamtMap(HEntry(k, v))`) is entry-shaped vacuously:
     its entries are abstract, never constructed or destructed by the
     checker (its constructions are phase 0's recorded skip).

   [name_of j]: how slot [j] is named in a message (the relation's binder).
   [Error why] completes "This relation is not checked: …". *)
let rec entry_shaped ?(depth = 0) ~(name_of : int -> string) (c : string) (s : int list)
  : (unit, string) result =
  let key = adt_sort_name c in
  let quote j = "`" ^ name_of j ^ "`" in
  match Hashtbl.find_opt adt_ctors key with
  | None | Some [] -> Error (Printf.sprintf "`%s` is not a container the checker models" c)
  | Some ctors ->
    let roles k = Option.value ~default:[] (Hashtbl.find_opt ctor_param_fields k) in
    let opaque =
      List.for_all (fun k -> List.for_all (function Param _ | Within _ -> false | Self | Other -> true) (roles k)) ctors
    in
    if opaque then
      (* Vacuous only where the hidden entries are JOINT: every field that
         hides a related slot is one type application naming all of them
         directly (`HamtMap(HEntry(k, v))`).  `Two((List(k), List(v)))` hides
         its keys and values in two separate lists, so an entry pairs
         nothing (review I2, a ruling). *)
      let joint_ok (k : string) : (unit, string) result =
        let hid = Option.value ~default:[] (Hashtbl.find_opt ctor_field_params k) in
        let joint = Option.value ~default:[] (Hashtbl.find_opt ctor_field_joint k) in
        let bad =
          List.find_mapi
            (fun i (ps, fty) ->
              match List.find_opt (fun (j, _) -> List.mem j s) ps with
              | None -> None
              | Some (j, _) ->
                (match Option.join (List.nth_opt joint i) with
                 | Some ds when List.for_all (fun j' -> List.mem j' ds) s -> None
                 | _ -> Some (j, fty)))
            hid
        in
        match bad with
        | None -> Ok ()
        | Some (j, fty) ->
          Error
            (Printf.sprintf
               "`%s`'s constructor `%s` holds the value for %s inside `%s`, which is not one entry of \
                the related slots, so a relation between them has no entries to hold of"
               c k (quote j) fty)
      in
      List.fold_left (fun acc k -> match acc with Error _ -> acc | Ok () -> joint_ok k) (Ok ()) ctors
    else if depth > 8 then Error (Printf.sprintf "`%s`'s nesting is too deep to read its entries" c)
    else
      let check_ctor (k : string) : (unit, string) result =
        let rs = roles k in
        let hid = Option.value ~default:[] (Hashtbl.find_opt ctor_field_params k) in
        match List.find_opt (fun (ps, _) -> List.exists (fun (j, _) -> List.mem j s) ps) hid with
        | Some (ps, fty) ->
          let j = fst (List.find (fun (j, _) -> List.mem j s) ps) in
          Error
            (Printf.sprintf
               "`%s`'s constructor `%s` holds the value for %s inside `%s`, which is in no entry, so a \
                relation between the slots has no entries to hold of"
               c k (quote j) fty)
        | None ->
          let count j = List.length (List.filter (function Param i -> i = j | _ -> false) rs) in
          let counts = List.map (fun j -> (j, count j)) s in
          let withins =
            List.filter_map
              (function
                | Within (c', m) when List.exists (function Some j -> List.mem j s | None -> false) m ->
                  Some (c', m)
                | _ -> None)
              rs
          in
          if withins <> [] then
            if List.exists (fun (_, n) -> n > 0) counts then
              Error
                (Printf.sprintf
                   "`%s`'s constructor `%s` holds some of the related values directly and others inside \
                    a nested container, so a relation between them has no entries to hold of"
                   c k)
            else
              List.fold_left
                (fun acc (c', m) ->
                  match acc with
                  | Error _ -> acc
                  | Ok () ->
                    let at j = List.find_index (( = ) (Some j)) m in
                    if List.exists (fun j -> at j = None) s then
                      Error
                        (Printf.sprintf
                           "`%s`'s constructor `%s` holds only some of the related values inside `%s`, \
                            so a relation between them has no entries to hold of"
                           c k c')
                    else
                      let s' = List.map (fun j -> Option.get (at j)) s in
                      let name_of' k' =
                        match List.nth_opt m k' with Some (Some j) -> name_of j | _ -> string_of_int k'
                      in
                      entry_shaped ~depth:(depth + 1) ~name_of:name_of' c' s')
                (Ok ()) withins
          else
            match counts with
            | [] -> Ok ()
            | (j0, n0) :: _ ->
              (match List.find_opt (fun (_, n) -> n > 1) counts with
               | Some (j, _) ->
                 Error
                   (Printf.sprintf
                      "`%s`'s constructor `%s` holds more than one value for %s, so it is not one \
                       entry"
                      c k (quote j))
               | None ->
                 (match List.find_opt (fun (_, n) -> n <> n0) counts with
                  | Some (j, _) ->
                    let with_, without = if n0 = 1 then (j0, j) else (j, j0) in
                    Error
                      (Printf.sprintf
                         "`%s`'s constructor `%s` carries a value for %s without one for %s, so a \
                          relation between them has no entries to hold of"
                         c k (quote with_) (quote without))
                  | None -> Ok ()))
      in
      List.fold_left (fun acc k -> match acc with Error _ -> acc | Ok () -> check_ctor k) (Ok ()) ctors

(* Finalize the bare-name -> qualified-key resolution once [register_adt_names]
   (pass 1) has seen every declaration.  Must run before [register_field_sorts]
   (pass 2) and before anything else calls [adt_sort_name], since pass 2's
   cross-type field references and every later consumer read through it. *)
(* The key a declaration of [name] in module [path] is filed under once
   [finalize_adt_canonical] has run: the bare key when one module path
   declares the name, its own qualified key otherwise.  (Unlike
   [adt_sort_name], never the PREFERRED declarant's key: pass 2 registers
   each declaration's constructors with its own datatype.) *)
let decl_key (path : string) (name : string) : string =
  let bare = "M_" ^ name in
  match Hashtbl.find_opt adt_decl_paths bare with
  | Some entries when List.length (List.sort_uniq compare (List.map fst entries)) >= 2 ->
    adt_sort_name_at (own_path path name) name
  | _ -> bare

(* The constructors the built-in datatypes are seeded with
   ([register_builtin_adts]), by source name. *)
let builtin_ctor_owner : (string * string) list =
  [ ("Nil", "M_List"); ("Cons", "M_List"); ("None", "M_Option"); ("Some", "M_Option");
    ("Ok", "M_Result"); ("Err", "M_Result") ]

(* Decide every constructor's SMT name (see [ctor_smt_name]) once the
   datatype keys are final, and re-key what was registered before that: the
   constructor lists of pass 1 ([register_adt_names], source names) and the
   built-in constructors' tables ([register_builtin_adts]).  Pass 2
   ([register_field_sorts]) runs after this and registers under the final
   names directly. *)
let finalize_ctor_names () : unit =
  Hashtbl.reset ctor_decls;
  Hashtbl.reset ctor_source;
  Hashtbl.reset ambiguous_adts;
  Hashtbl.iter
    (fun bare entries ->
      let short = String.sub bare 2 (String.length bare - 2) in
      if short_name_conflated short then begin
        (* Per declarant, at its own arity: a user `type Tree` beside the
           stdlib's `Tree(k, v)` is not conflated with it, so its
           constructors stay usable; two declarants of one arity are. *)
        let ambiguous path key =
          match Hashtbl.find_opt adt_arity key with
          | Some _ when Hashtbl.find_opt nominal_sorts (path ^ "." ^ short) = Some key -> false
          | Some n -> short_name_conflated ~arity:n short
          | None -> true
        in
        List.iter (fun (path, key) -> if ambiguous path key then Hashtbl.replace ambiguous_adts key ()) entries;
        (* The bare key too, unless it IS an unambiguous declarant's key: a
           stray unqualified reference must not pick a constructor list. *)
        if not (List.exists (fun (path, key) -> key = bare && not (ambiguous path key)) entries) then
          Hashtbl.replace ambiguous_adts bare ();
        (* And the declarant an arity-less lookup prefers when no declarant
           sits at the top level ([adt_canonical], the first one registered:
           usually the stdlib's).  A caller that resolves the name without the
           reference's arity must not get that declarant's constructors for a
           value of another one's type: `Tree(a)` in a nested user module took
           `OrderedMap.Tree(k, v)`'s field roles and proved a plain `Int`
           field positive (review C1 of 2026-11-06).  The arity-aware path
           ([adt_sort_name ~arity]) is unaffected for every other declarant. *)
        match Hashtbl.find_opt adt_canonical bare with
        | Some preferred when not (List.exists (fun (p, _) -> p = "" || p = builtin_path) entries) ->
          Hashtbl.replace ambiguous_adts preferred ()
        | _ -> ()
      end)
    adt_decl_paths;
  let keys = List.sort compare (Hashtbl.fold (fun k _ acc -> k :: acc) adt_ctors []) in
  List.iter
    (fun adt ->
      List.iter
        (fun c ->
          let prev = Option.value ~default:[] (Hashtbl.find_opt ctor_decls c) in
          if not (List.mem adt prev) then Hashtbl.replace ctor_decls c (prev @ [ adt ]))
        (Hashtbl.find adt_ctors adt))
    keys;
  (* The built-in constructors' entries, seeded under their source names. *)
  let rekey (type v) (tbl : (string, v) Hashtbl.t) : unit =
    List.iter
      (fun (c, owner) ->
        match Hashtbl.find_opt tbl c with
        | None -> ()
        | Some v ->
          let s = ctor_smt_name owner c in
          if s <> c then begin
            Hashtbl.remove tbl c;
            (* Only while the built-in datatype still declares it (always,
               since a top-level user `type Option` is filed under
               [top_path]; kept as a guard). *)
            match Hashtbl.find_opt adt_ctors owner with
            | Some cs when List.mem c cs -> Hashtbl.replace tbl s v
            | _ -> ()
          end)
      builtin_ctor_owner
  in
  rekey ctor_field_sorts_poly;
  rekey ctor_field_sorts;
  rekey ctor_param_fields;
  List.iter
    (fun adt ->
      let cs = Hashtbl.find adt_ctors adt in
      let cs' = List.map (ctor_smt_name adt) cs in
      List.iter2 (fun c s -> Hashtbl.replace ctor_source s c) cs cs';
      adt_ctors_replace adt cs')
    keys

let finalize_adt_canonical () : unit =
  Hashtbl.reset adt_canonical;
  Hashtbl.reset nominal_sorts;
  let identities = March_typecheck.Typecheck_nominal.stdlib_identities () in
  Hashtbl.iter
    (fun bare entries ->
      let distinct =
        List.sort_uniq compare (List.map fst entries) (* distinct module paths *)
      in
      match distinct with
      | [] | [ _ ] -> (
        (* Unambiguous: (re-)file the sole declarant's data under the plain
           bare key too, so every existing bare-name consumer keeps working
           unchanged. *)
        match entries with
        | (_, qualified) :: _ when qualified <> bare ->
          (match Hashtbl.find_opt adt_ctors qualified with
           | Some ctors ->
             adt_ctors_replace bare ctors;
             adt_ctors_remove qualified
           | None -> ());
          (match Hashtbl.find_opt adt_arity qualified with
           | Some n ->
             Hashtbl.replace adt_arity bare n;
             Hashtbl.remove adt_arity qualified
           | None -> ())
        | _ -> ())
      | _ ->
        (* Ambiguous: every declarant keeps its own qualified key — already
           stored there by [register_adt_names], EXCEPT a [path = ""]
           declarant, whose qualified key ([adt_sort_name_at]) already IS
           the bare one: its data lives at [bare] and must stay there.  Only
           clear [bare] when no declarant sits at the top level (every
           qualified key is then genuinely distinct from it) — clearing it
           unconditionally deleted a real entry/top-level declarant's own
           correctly-registered ctors/arity out from under it, which is
           exactly the module-qualification bug this function exists to
           fix, reintroduced one level up. *)
        (* The built-in's own entry sits at the bare key like a top-level
           one (review round 1, C2). *)
        let entry_decl = List.find_opt (fun (p, _) -> p = "" || p = builtin_path) entries in
        if entry_decl = None then begin
          adt_ctors_remove bare;
          Hashtbl.remove adt_arity bare
        end;
        let preferred =
          match entry_decl with
          | Some (_, key) -> key
          | None -> snd (List.nth entries (List.length entries - 1))
        in
        (* With distinct nominal identities no declarant should become
           the default for an unqualified, ambiguous occurrence. *)
        let short = String.sub bare 2 (String.length bare - 2) in
        if List.length entries = List.length distinct &&
           List.for_all (fun (path, key) ->
             path <> ""
             && (let id = path ^ "." ^ short in
                 match List.assoc_opt id identities with
                 | Some n -> Hashtbl.find_opt adt_arity key = Some n
                 | None -> (
                   match March_typecheck.Typecheck_nominal.arity_of id with
                   | Some n -> Hashtbl.find_opt adt_arity key = Some n
                   | None -> false))) entries then
          List.iter (fun (path, key) -> Hashtbl.replace nominal_sorts (path ^ "." ^ short) key) entries
        else if preferred <> bare then Hashtbl.replace adt_canonical bare preferred)
    adt_decl_paths;
  finalize_ctor_names ()

(* The MEASURE-ONLY marker for a March ADT — see [meas_sort_prefix]. *)
let meas_sort_name (march_name : string) : string =
  meas_sort_prefix ^ adt_sort_name march_name

(* True when [t] is a bare TyCon that maps to a registered 1-constructor
   TDRecord sort — used to gate record-typed refinements on both the param
   and return sides. *)
let is_record_base (t : A.ty) : bool =
  match nominal_head t with
  | A.TyCon ({ A.txt = name; _ }, []) ->
    (match Hashtbl.find_opt adt_ctors (adt_sort_name name) with
     | Some [ ctor ] -> Hashtbl.mem ctor_field_names ctor
     | _ -> false)
  | _ -> false

(* [is_record_base] on an already-computed SMT sort name.  Records are a strict
   SUBSET of the ADT sorts, so a consumer that wants the record-specific path
   (field selectors) must test this rather than merely observing `sort = Some
   _`, which is also true of a String ([str_sort]) and of a plain variant. *)
let is_record_sort (s : string) : bool =
  s <> str_sort
  && (match Hashtbl.find_opt adt_ctors s with
      | Some [ ctor ] -> Hashtbl.mem ctor_field_names ctor
      | _ -> false)

(* True when [t] is a bare TyCon naming any registered ADT — variant or
   record, and (unlike [is_record_base]) whether or not it is applied to type
   arguments, e.g. `Option(Int)`.  The ADT-tag feature dispatches on this. *)
let is_adt_base (t : A.ty) : bool =
  match nominal_head t with
  | A.TyCon ({ A.txt = name; _ }, args) -> Hashtbl.mem adt_ctors (adt_sort_name ~arity:(List.length args) name)
  | _ -> false

(* The tuple datatype of arity [n] (reflection §3.2: tuples are datatypes):
   one constructor `$tup<n>` over the datatype's own [n] parameters, its
   selectors `$tup<n>_<i>`.  `$` cannot occur in a March name, so neither can
   collide with a user's.  Registered on first use (a reflected function's
   signature or body), so a module that never reflects a tuple declares
   nothing new. *)
let tuple_ctor (n : int) : string = Printf.sprintf "$tup%d" n

(* Is [adt] a tuple datatype ([tuple_adt])? *)
let is_tuple_adt (adt : string) : bool = String.starts_with ~prefix:"$Tup" adt

let tuple_adt (n : int) : string =
  let adt = Printf.sprintf "$Tup%d" n in
  if not (Hashtbl.mem adt_ctors adt) then begin
    let ctor = tuple_ctor n in
    adt_ctors_replace adt [ ctor ];
    Hashtbl.replace adt_arity adt n;
    set_ctor_fields adt ctor (List.init n (fun i -> Smt.SParam i));
    Hashtbl.replace ctor_param_fields ctor (List.init n (fun i -> Param i))
  end;
  adt

(* Function values in lemmas ([Fn_value]): the datatype [$Fn(a, b)] of the
   functions from [a] to [b].  Its one constructor is never written or
   matched; it is there because a datatype needs one.  [Reflect_state]'s
   [apply_sym] is the only symbol that says anything about a value of it, and
   that symbol has no definition, so what the constructor holds means
   nothing. *)
let fn_adt () : string =
  let adt = Reflect_state.fn_adt_name in
  if not (Hashtbl.mem adt_ctors adt) then begin
    let ctor = "$mkfn" in
    adt_ctors_replace adt [ ctor ];
    Hashtbl.replace adt_arity adt 2;
    set_ctor_fields adt ctor [ Smt.SInt ];
    Hashtbl.replace ctor_param_fields ctor [ Other ]
  end;
  adt

(* On where a function-typed binder has the sort above. *)
let fn_sorts : bool ref = Reflect_state.fn_sorts

(* The SMT sort a measure sees for a constructor field: Int/Bool concrete, ANY
   registered ADT (self or another — so cross-ADT measure calls are well-sorted,
   M-c) its datatype sort, everything else (type params, unmodelled types) the
   opaque `Elem`.  Requires every ADT name already registered in [adt_ctors] —
   hence the two-pass registration (names, then field sorts). *)
(* The SMT sort a DECLARED March type denotes at a datatype instance:
   `Int`, `Bool`, `Float` and `String` concrete, a registered datatype with its own
   instance arguments, and everything else (a type variable or an arrow) the
   opaque `Elem` — "not known", which [resolve_sorts] may later refine. *)
let rec instance_sort_of_ty (t : A.ty) : Smt.sort =
  match nominal_head t with
  | A.TyRefine (b, _, _) | A.TyLinear (_, b) -> instance_sort_of_ty b
  | A.TyCon ({ A.txt = "Int"; _ }, []) -> Smt.SInt
  | A.TyCon ({ A.txt = "Bool"; _ }, []) -> Smt.SBool
  (* Keep nested field sorts aligned with reflected signatures, including
     Option(Float) and List(Float) in records. *)
  | A.TyCon ({ A.txt = "Float"; _ }, []) -> Smt.SFloat
  | A.TyCon ({ A.txt = "String"; _ }, []) -> Smt.sdata str_sort
  (* A tuple is the datatype [tuple_adt n] at its components' sorts (todo
     2026-11-04-stdlib-lemma-sweep-s3): before, it was `Elem`, so a
     tuple-typed parameter in a predicate was declared Int. *)
  | A.TyTuple (_ :: _ :: _ as ts) -> Smt.SData (tuple_adt (List.length ts), List.map instance_sort_of_ty ts)
  | A.TyArrow (a, b) when !fn_sorts -> Smt.SData (fn_adt (), [ instance_sort_of_ty a; instance_sort_of_ty b ])
  | A.TyCon ({ A.txt; _ }, args) when Hashtbl.mem adt_ctors (adt_sort_name ~arity:(List.length args) txt) ->
    let adt = adt_sort_name ~arity:(List.length args) txt in
    let n = try Hashtbl.find adt_arity adt with Not_found -> 0 in
    if n = 0 then Smt.sdata adt
    else
      Smt.SData
        (adt, List.init n (fun i ->
             match List.nth_opt args i with Some a -> instance_sort_of_ty a | None -> Smt.sdata "Elem"))
  | _ -> Smt.sdata "Elem"

(* ── Caller sorts from the typechecker (design B1) ───────────────────────
   [call_type_map]: the typechecker's span -> type table, handed in by the
   driver ([Refine_check.check_module ?type_map]) and assigned (so reset) at
   the top of every [check_module]; [None] under a caller that does not
   typecheck first, where every lookup below answers [None].  Keys are
   expression spans AND binding-site spans (a parameter's name, a `let`
   pattern variable, a `match` pattern variable); the caller-sort lookup
   reads BINDING sites only — see [rctx.binds]. *)
let call_type_map : (A.span, March_typecheck.Typecheck.ty) Hashtbl.t option ref = ref None

(* The SMT sort a typechecker type denotes for a CALLER value, or [None] for
   "not known here" (which keeps the pre-existing `Int` default): `Int`,
   `Bool`, `Float`, `String` (the `Str` sort), and a registered non-record
   datatype at its instance (arguments as [instance_sort_of_ty] reads a
   declared type).  A type variable, a record (records go
   through [recenv]), a tuple, an arrow, `Char`, unit, a channel: [None]. *)
let sort_of_tc_ty (t : March_typecheck.Typecheck.ty) : Smt.sort option =
  let module T = March_typecheck.Typecheck in
  (* A qualified name resolves through [adt_sort_name]'s own qualifier rule
     ([canonical_type_name]), never by its last segment alone (review round
     4: `Counter.Msg` is not an unrelated `Msg`). *)
  let rec strip t = match T.repr t with T.TLin (_, b) -> strip b | t -> t in
  (* An instance argument, as [instance_sort_of_ty] reads one. *)
  let rec inst t =
    match strip t with
    | T.TCon ("Int", []) -> Smt.SInt
    | T.TCon ("Bool", []) -> Smt.SBool
    | T.TCon ("String", []) -> Smt.sdata str_sort
    | T.TCon ("Float", []) -> Smt.SFloat
    | T.TArrow (a, b) when !fn_sorts -> Smt.SData (fn_adt (), [ inst a; inst b ])
    | T.TTuple (_ :: _ :: _ as ts) -> Smt.SData (tuple_adt (List.length ts), List.map inst ts)
    | T.TCon (n, args)
      when Hashtbl.mem adt_ctors (adt_sort_name ~arity:(List.length args) (March_typecheck.Typecheck_nominal.refine_name n)) ->
      let n = March_typecheck.Typecheck_nominal.refine_name n in
      let adt = adt_sort_name ~arity:(List.length args) n in
      let k = try Hashtbl.find adt_arity adt with Not_found -> 0 in
      if k = 0 then Smt.sdata adt
      else
        Smt.SData (adt, List.init k (fun i ->
            match List.nth_opt args i with Some a -> inst a | None -> Smt.sdata "Elem"))
    | _ -> Smt.sdata "Elem"
  in
  match strip t with
  | T.TCon ("Int", []) -> Some Smt.SInt
  | T.TCon ("Bool", []) -> Some Smt.SBool
  | T.TCon ("Float", []) -> Some Smt.SFloat
  | T.TCon ("String", []) -> Some (Smt.sdata str_sort)
  (* A tuple value: the tuple datatype at its components' sorts. *)
  | T.TTuple (_ :: _ :: _) as ty -> Some (inst ty)
  | T.TArrow _ as ty when !fn_sorts -> Some (inst ty)
  (* No `Set(t)` -> `SSet` arm: a March `Set` VALUE is a datatype here (the
     stdlib's `type Set(a) = …`), and the SMT set sort is only ever the
     result of a set measure over it (`elts(s)`, `keys(m)`), never the sort
     of the value itself. *)
  | T.TCon (n, args) as ty ->
    let n = March_typecheck.Typecheck_nominal.refine_name n in
    let adt = adt_sort_name ~arity:(List.length args) n in
    (match Hashtbl.find_opt adt_ctors adt with
     | Some [ ctor ] when Hashtbl.mem ctor_field_names ctor -> None
     | Some _ -> Some (inst ty)
     | None -> None)
  | _ -> None

(* The caller sort recorded at a BINDING span, if the driver handed a type
   table in and the typechecker recorded a known sort there. *)
let caller_sort_at (sp : A.span) : Smt.sort option =
  match !call_type_map with
  | None -> None
  | Some tm -> Option.bind (Hashtbl.find_opt tm sp) sort_of_tc_ty

(* ── Resolving a SOURCE constructor (2026-11-02) ───────────────────────── *)

(* The datatype a typechecker type names, when it pins exactly ONE: a short
   type name two modules declare (`A.T`, `B.T`) does not ([adt_sort_name]'s
   preferred declarant would be a guess), a record is not a variant, and
   anything that is not a registered datatype is unknown. *)
let rec adt_of_type_name ?arity (n : string) : string option =
  match Hashtbl.find_opt nominal_sorts n with
  | Some key when arity = None || arity = Hashtbl.find_opt adt_arity key -> Some key
  | _ ->
    match String.rindex_opt n '.' with
    | None -> adt_of_short_type_name ?arity n
    | Some i ->
      (* A QUALIFIED name resolves EXACTLY or not at all (review round 4):
         `Counter.Msg` is not whatever `Msg` some other module declares.  As
         [canonical_type_name]: the one module path declaring the last segment
         must be the qualifier (or end with it; or the qualifier, carrying an
         enclosing module, ends with that path).  Else the actor alias
         `<Actor>.Msg` (the typechecker's own spelling rule) names the
         synthesised `<Actor>_Msg`.  Anything else is KNOWN but unresolved. *)
      let q = String.sub n 0 i and t = String.sub n (i + 1) (String.length n - i - 1) in
      let exact =
        match Hashtbl.find_opt adt_decl_paths ("M_" ^ t) with
        | Some entries -> (
          match List.sort_uniq compare (List.map fst entries) with
          | [ path ] ->
            path <> "" && (path = q || String.ends_with ~suffix:("." ^ q) path || String.ends_with ~suffix:("." ^ path) q)
          | _ -> false)
        | None -> false
      in
      if exact then adt_of_short_type_name ?arity t
      else (
        match March_typecheck.Typecheck_env.actor_msg_alias_target n with
        | Some target when Hashtbl.mem adt_decl_paths ("M_" ^ target) -> adt_of_type_name ?arity target
        | _ -> Some ambiguous_adt_sentinel)

and adt_of_short_type_name ?arity (short : string) : string option =
  (* KNOWN but conflated: a sentinel that resolves no constructor, so the
     caller declines rather than falling back to the name alone.  With the
     reference's [arity], conflated only with a declarant of that arity. *)
  if short_name_conflated ?arity short then Some ambiguous_adt_sentinel
  else
    let adt = adt_sort_name ?arity short in
    (* A KNOWN type that is not a registered variant (`Int`, `String`, a
       record, a built-in or synthesised type the checker does not model) is
       the sentinel too, never "unknown" (review round 3): no constructor of
       any variant is a value of it. *)
    (match Hashtbl.find_opt adt_ctors adt with
     | Some [ c ] when Hashtbl.mem ctor_field_names c -> Some ambiguous_adt_sentinel
     | Some _ -> Some adt
     | None -> Some ambiguous_adt_sentinel)

let adt_of_tc_ty (t : March_typecheck.Typecheck.ty) : string option =
  let module T = March_typecheck.Typecheck in
  let rec strip t = match T.repr t with T.TLin (_, b) -> strip b | t -> t in
  match strip t with
  | T.TCon (n, args) -> adt_of_type_name ~arity:(List.length args) (March_typecheck.Typecheck_nominal.refine_name n)
  (* A type variable is the one genuinely unknown type. *)
  | T.TVar _ -> None
  | _ -> Some ambiguous_adt_sentinel

(* The same for a DECLARED type (a parameter's annotation). *)
let rec adt_of_decl_ty (t : A.ty) : string option =
  match t with
  | A.TyRefine (b, _, _) | A.TyLinear (_, b) -> adt_of_decl_ty b
  | A.TyCon (n, args) -> adt_of_type_name ~arity:(List.length args) n.A.txt
  | A.TyVar _ -> None
  | _ -> Some ambiguous_adt_sentinel

(* The datatype the typechecker recorded for the expression at [sp], when it
   pins one. *)
let tc_adt_at (sp : A.span) : string option =
  match !call_type_map with
  | None -> None
  | Some tm -> Option.bind (Hashtbl.find_opt tm sp) adt_of_tc_ty

(* A source constructor [c] in a CONSTRUCTION `c(…)`, as (datatype, SMT
   constructor): by [adt], the datatype the value is known to have (then [c]
   must be one of its constructors), else by the name alone when exactly one
   datatype declares it (a construction pins its own type).  [None]
   otherwise: the caller declines, never guesses. *)
let resolve_source_ctor ?(adt : string option) (c : string) : (string * string) option =
  match adt with
  | Some a -> Option.map (fun k -> (a, k)) (ctor_of_adt a c)
  | None -> unique_ctor c

(* A source constructor [c] TESTED of a value (a pattern, an `is_c` tester, a
   tag fact): only by the datatype the value is known to have.  A value whose
   type is unknown or a type variable may be of any datatype, so the name
   alone never pins it (review round 4). *)
let resolve_tested_ctor (adt : string option) (c : string) : (string * string) option =
  match adt with
  | Some a -> resolve_source_ctor ~adt:a c
  (* No typechecker ran at all ([call_type_map] unset: a unit harness; every
     production caller passes the type map): there is no type to be sound
     against, and a name only one non-conflated datatype declares keeps the
     pre-2026-11-02 reading. *)
  | None when !call_type_map = None -> unique_ctor c
  | None -> None

(* Whether a value of no known type may still be read at datatype [adt] (a
   measure's), by the same rule as [resolve_tested_ctor]: only when no
   typechecker ran. *)
let untyped_harness () : bool = !call_type_map = None

(* The SMT tester constructor for `is_<c>(x)` where [x] has sort [srt] (when
   known). *)
let tester_ctor ?(srt : Smt.sort option) (c : string) : string option =
  let adt =
    match srt with
    | Some (Smt.SData (a, _)) when Hashtbl.mem adt_ctors a -> Some a
    | None -> None
    (* A known sort that is no registered datatype (review round 3). *)
    | Some _ -> Some ambiguous_adt_sentinel
  in
  Option.map snd (resolve_tested_ctor adt c)

(* A refinement or linearity wrapper says nothing about a value's SORT — a
   `{Int | _ > 0}` field is an Int field.  Before 2026-09-13 this fell through
   to the opaque `Elem` sort, which is harmless while nothing reads a refined
   field, and wrong the moment a stored-field contract reflects one. *)
(* A type written INSIDE a field's type (`Nd(k, v)` in `List(Nd(k, v))`, the
   pair in `List((k, v))`), with [Smt.SParam i] for the declaring datatype's
   own [i]th parameter at any depth.  Until 2026-12-31 this was
   [instance_sort_of_ty], which reads a parameter as `Elem`: the field of
   `type Nd(k, v) = B(Int, List(Nd(k, v)))` was `(M_List M_Nd)` at every
   instance, so `M_Nd$Int$Int` declared its children as a list of the `Elem`
   instance while every term put `M_Nd$Int$Int` nodes there, and z3 rejected
   each query that named such a datatype at a concrete instance (every
   lemma about a trie).  At the `Elem` instance the two readings agree. *)
let rec nested_field_sort ~(pnames : string list) (t : A.ty) : Smt.sort =
  match nominal_head t with
  | A.TyRefine (b, _, _) | A.TyLinear (_, b) -> nested_field_sort ~pnames b
  | A.TyVar v ->
    (match List.find_index (fun n -> n = v.A.txt) pnames with
     | Some i -> Smt.SParam i
     | None -> Smt.sdata "Elem")
  | A.TyTuple (_ :: _ :: _ as ts) ->
    Smt.SData (tuple_adt (List.length ts), List.map (nested_field_sort ~pnames) ts)
  | A.TyCon ({ A.txt; _ }, (_ :: _ as args))
    when Hashtbl.mem adt_ctors (adt_sort_name ~arity:(List.length args) txt)
         && (try Hashtbl.find adt_arity (adt_sort_name ~arity:(List.length args) txt) with Not_found -> 0) > 0 ->
    let adt = adt_sort_name ~arity:(List.length args) txt in
    let n = Hashtbl.find adt_arity adt in
    Smt.SData
      (adt, List.init n (fun i ->
           match List.nth_opt args i with Some a -> nested_field_sort ~pnames a | None -> Smt.sdata "Elem"))
  | _ -> instance_sort_of_ty t

let rec smt_sort_of_field ?(pnames : string list = []) (t : A.ty) : Smt.sort =
  match nominal_head t with
  | A.TyRefine (b, _, _) | A.TyLinear (_, b) -> smt_sort_of_field ~pnames b
  (* The builtin local PID is opaque. The short name can also name the
     concrete record GlobalPid.Pid, which has a different arity. *)
  | A.TyCon ({ A.txt = "Pid"; _ }, [_]) -> Smt.sdata "Elem"
  | A.TyCon ({ A.txt = "Int"; _ }, []) -> Smt.SInt
  | A.TyCon ({ A.txt = "Bool"; _ }, []) -> Smt.SBool
  (* The sorts reflection gives a String and a Float value (D9), so a
     reflected constructor application (`N(x, "v2")`) fits its fields.  Until
     2026-11-09 these were the opaque `Elem`, a sort conflict that refused
     every predicate over such a record (todo
     2026-11-08-reflect-records-with-string-fields).  A query declaring the
     datatype gets `$Str` from [Solver.check]'s string-preamble hoist. *)
  | A.TyCon ({ A.txt = "String"; _ }, []) -> Smt.sdata str_sort
  | A.TyCon ({ A.txt = "Float"; _ }, []) -> Smt.SFloat
  (* The declaring datatype's own type parameter. *)
  | A.TyVar v when List.mem v.A.txt pnames ->
    (match List.find_index (fun n -> n = v.A.txt) pnames with
     | Some i -> Smt.SParam i
     | None -> Smt.sdata "Elem")
  (* A registered datatype, at an instance whose arguments are the declaring
     datatype's parameters where the field names one, and `Elem` otherwise.
     [resolve_sorts] reconciles a field's concrete instance with the terms
     placed in it.) *)
  | A.TyCon ({ A.txt; _ }, args) when Hashtbl.mem adt_ctors (adt_sort_name ~arity:(List.length args) txt) ->
    let adt = adt_sort_name ~arity:(List.length args) txt in
    let n = try Hashtbl.find adt_arity adt with Not_found -> 0 in
    if n = 0 then Smt.sdata adt
    else
      (* A type argument is the declaring datatype's own parameter, or the
         instance sort of the concrete type written there (`List(Int)` is
         `(M_List Int)`). *)
      let arg i =
        match List.nth_opt args i with
        | Some (A.TyVar v) when List.mem v.A.txt pnames -> smt_sort_of_field ~pnames (A.TyVar v)
        | Some t -> nested_field_sort ~pnames t
        | None -> Smt.sdata "Elem"
      in
      Smt.SData (adt, List.init n arg)
  | _ -> Smt.sdata "Elem"

(* Pass 1: register every ADT's constructor list (keyed by sort name).
   [path] is the dotted module path of [decls]' immediate enclosing `mod`
   ("" at the top of the compilation unit) — see the module-qualification
   comment on [adt_sort_name]. Each declaration is filed under its OWN
   qualified key; [finalize_adt_canonical] decides afterwards whether that
   key also becomes the plain bare one. *)
(* A stdlib file checked as the user file (`march --check stdlib/set.march`,
   the coverage corpus sweep): a file in a directory named `stdlib` whose
   name a stdlib root also has.  Its types are the stdlib's own declarations
   (the prelude drops its copy of the module), so `Set`, a typechecker
   built-in name too, is not a user type conflated with the built-in, and
   `Set`'s abstraction measure axiomatises exactly as it does from the
   prelude.  2026-11-08. *)
let is_stdlib_file_copy (f : string) : bool =
  Filename.basename (Filename.dirname f) = "stdlib"
  && List.exists
       (fun root -> Sys.file_exists (Filename.concat root (Filename.basename f)))
       !March_typecheck.Typecheck_builtins.stdlib_roots

let rec register_adt_names ?(path : string = "") (decls : A.decl list) : unit =
  let record_key (nm : A.name) : string =
    let name = nm.A.txt in
    (* The caller-supplied stdlib identity ([stdlib_source_files], what a
       harness passes) or the typechecker's own root-based one. *)
    let f = nm.A.span.A.file in
    if is_stdlib_source_file f || March_typecheck.Typecheck_builtins.file_is_stdlib f
       || is_stdlib_file_copy f
    then Hashtbl.replace stdlib_declared name ();
    let bare = "M_" ^ name in
    let key = adt_sort_name_at (own_path path name) name in
    Hashtbl.replace adt_decl_paths bare
      ((path, key) :: (try Hashtbl.find adt_decl_paths bare with Not_found -> []));
    key
  in
  List.iter
    (function
      | A.DType (_, name, tparams, A.TDVariant variants, _)
      | A.DAlwaysLinearType (_, _, name, tparams, A.TDVariant variants, _) ->
        let key = record_key name in
        adt_ctors_replace key
          (List.map (fun (v : A.variant) -> ctor_smt_name key v.A.var_name.A.txt) variants);
        Hashtbl.replace adt_arity key (List.length tparams)
      | A.DType (_, name, tparams, A.TDRecord _, _)
      | A.DAlwaysLinearType (_, _, name, tparams, A.TDRecord _, _) ->
        let key = record_key name in
        adt_ctors_replace key [ ctor_smt_name key name.A.txt ];
        Hashtbl.replace adt_arity key (List.length tparams)
      (* An actor's `state { ... }` is a record in every respect the checker
         cares about — named fields, one constructor — registered under the
         actor's own name so `state.value` in a handler and `{ state with
         value: ... }` reflect through the same selectors a record does
         (plan phase 4: actor state as an inductive invariant). *)
      | A.DActor (_, name, _, _) ->
        let key = record_key name in
        adt_ctors_replace key [ ctor_smt_name key name.A.txt ];
        Hashtbl.replace adt_arity key 0;
        (* The typechecker synthesises `<Actor>_Msg` for the handlers'
           message constructors (review round 3): a declarant of that name,
           so a user type of the same name is conflated with it.  No
           constructors are modelled for it here. *)
        let msg = March_typecheck.Typecheck_env.actor_msg_type_name name.A.txt in
        let bare = "M_" ^ msg in
        Hashtbl.replace adt_decl_paths bare
          ((synth_path, adt_sort_name_at synth_path msg)
           :: (try Hashtbl.find adt_decl_paths bare with Not_found -> []))
      | A.DMod (n, _, ds, _) ->
        register_adt_names ~path:(if path = "" then n.A.txt else path ^ "." ^ n.A.txt) ds
      | _ -> ())
    decls

(* Pass 2: register each constructor's field sorts (needs all names from pass 1). *)
let rec register_field_sorts_once ?(path : string = "") (decls : A.decl list) : unit =
  List.iter
    (function
      | A.DType (vis, tname, tparams, A.TDVariant variants, _)
      | A.DAlwaysLinearType (_, vis, tname, tparams, A.TDVariant variants, _) ->
        if vis = A.Private || List.for_all (fun (v : A.variant) -> v.A.var_vis = A.Private) variants then
          Hashtbl.replace opaque_containers (adt_sort_name_at path tname.A.txt) ();
        let pnames = List.map (fun (p : A.name) -> p.A.txt) tparams in
        let rec tvars acc (t : A.ty) =
          match t with
          | A.TyVar v -> v.A.txt :: acc
          | A.TyCon (_, ts) | A.TyTuple ts -> List.fold_left tvars acc ts
          | A.TyArrow (a, b) | A.TyNatOp (_, a, b) -> tvars (tvars acc a) b
          | A.TyRecord fs -> List.fold_left (fun acc (_, t) -> tvars acc t) acc fs
          | A.TyRefine (b, _, _) | A.TyLinear (_, b) | A.TyScoped b | A.TyNeeds (b, _) -> tvars acc b
          | A.TyNat _ | A.TyChan _ -> acc
        in
        (* [Within] (phase E): [c] is a registered container ALREADY
           registered with its roles ([ctor_param_fields] for every
           constructor; [register_field_sorts] iterates to a fixpoint so a
           container declared later is seen on the next round), of the right
           arity, every argument a bare parameter of this type or free of
           them, at least one a parameter, and none of the mapped slots
           hidden in [c].  Anything else (`List(List(a))`, `List((k, v))`,
           `Result(a, List(a))`, a hiding [c]) stays [Other], i.e. hidden. *)
        let within_of (c : string) (args : A.ty list) : field_role option =
          let key = adt_sort_name c in
          let registered =
            match Hashtbl.find_opt adt_ctors key with
            | Some ctors -> ctors <> [] && List.for_all (Hashtbl.mem ctor_param_fields) ctors
            | None -> false
          in
          if not registered || Hashtbl.find_opt adt_arity key <> Some (List.length args) then None
          else
            let m =
              List.map
                (fun (a : A.ty) ->
                  match a with
                  | A.TyVar v ->
                    (match List.find_index (( = ) v.A.txt) pnames with
                     | Some j -> Some (Some j)
                     | None -> Some None)
                  | _ -> if List.exists (fun n -> List.mem n pnames) (tvars [] a) then None else Some None)
                args
            in
            if List.exists Option.is_none m then None
            else
              let m = List.map Option.get m in
              let c_hidden = Option.value ~default:[] (Hashtbl.find_opt ctor_hidden_params key) in
              if List.for_all Option.is_none m then None
              else if List.exists (fun k -> List.nth m k <> None) c_hidden then None
              else Some (Within (c, m))
        in
        let role_of (t : A.ty) : field_role =
          match t with
          | A.TyVar v ->
            (match List.find_index (fun n -> n = v.A.txt) pnames with
             | Some i -> Param i
             | None -> Other)
          | A.TyCon (c, _) when c.A.txt = tname.A.txt -> Self
          | A.TyCon (c, args) ->
            (match within_of c.A.txt args with Some r -> r | None -> Other)
          | _ -> Other
        in
        (* The type-parameter names a field holds OUTSIDE its element role:
           none for a [Param] field or an identity self-reference
           (`T(a, b)` in `type T(a, b)`); every one it mentions otherwise. *)
        let hidden_of (t : A.ty) : string list =
          match role_of t, t with
          | (Param _ | Within _), _ -> []
          | Self, A.TyCon (_, args)
            when List.length args = List.length pnames
                 && List.for_all2
                      (fun a n -> match a with A.TyVar v -> v.A.txt = n | _ -> false)
                      args pnames ->
            []
          | _ -> tvars [] t
        in
        let hidden =
          List.concat_map
            (fun (v : A.variant) -> List.concat_map hidden_of v.A.var_args)
            variants
          |> List.filter_map (fun n -> List.find_index (( = ) n) pnames)
          |> List.sort_uniq compare
        in
        Hashtbl.replace ctor_hidden_params (adt_sort_name tname.A.txt) hidden;
        (* Each constructor under its OWN datatype's SMT name ([decl_key],
           not the preferred declarant [adt_sort_name] picks for the bare
           type name). *)
        let own = decl_key path tname.A.txt in
        List.iter
          (fun (v : A.variant) ->
            let k = ctor_smt_name own v.A.var_name.A.txt in
            set_ctor_fields own k
              (List.map (smt_sort_of_field ~pnames) v.A.var_args);
            Hashtbl.replace ctor_param_fields k (List.map role_of v.A.var_args);
            Hashtbl.replace ctor_field_joint k
              (List.map
                 (fun (t : A.ty) ->
                   match t with
                   | A.TyCon (_, args) ->
                     Some
                       (List.filter_map
                          (function
                            | A.TyVar n -> List.find_index (( = ) n.A.txt) pnames
                            | _ -> None)
                          args)
                   | _ -> None)
                 v.A.var_args);
            Hashtbl.replace ctor_field_params k
              (List.map
                 (fun (t : A.ty) ->
                   let ps =
                     hidden_of t
                     |> List.filter_map (fun n ->
                            Option.map (fun i -> (i, n)) (List.find_index (( = ) n) pnames))
                     |> List.sort_uniq compare
                   in
                   (ps, field_ty_text t))
                 v.A.var_args))
          variants
      | A.DType (_, name, tparams, A.TDRecord fields, _)
      | A.DAlwaysLinearType (_, _, name, tparams, A.TDRecord fields, _) ->
        let own = decl_key path name.A.txt in
        let ctor = ctor_smt_name own name.A.txt in
        let pnames = List.map (fun (p : A.name) -> p.A.txt) tparams in
        set_ctor_fields own ctor
          (List.map (fun (f : A.field) -> smt_sort_of_field ~pnames f.A.fld_ty) fields);
        Hashtbl.replace ctor_field_names ctor
          (List.map (fun (f : A.field) -> f.A.fld_name.A.txt) fields)
      | A.DActor (_, name, ad, _) ->
        let own = decl_key path name.A.txt in
        let ctor = ctor_smt_name own name.A.txt in
        Hashtbl.replace actor_state_adts own ();
        set_ctor_fields own ctor
          (List.map (fun (f : A.field) -> smt_sort_of_field f.A.fld_ty) ad.A.actor_state);
        Hashtbl.replace ctor_field_names ctor
          (List.map (fun (f : A.field) -> f.A.fld_name.A.txt) ad.A.actor_state)
      | A.DMod (n, _, ds, _) ->
        register_field_sorts_once ~path:(if path = "" then n.A.txt else path ^ "." ^ n.A.txt) ds
      | _ -> ())
    decls

(* [register_field_sorts_once] to a fixpoint of the field roles and hidden
   lists.  A [Within] role needs the nested container already registered, so
   one pass sees only containers declared EARLIER; each further pass can only
   turn an [Other] into a [Within] (a container's hidden list never grows
   from one pass to the next: the first pass treats every unregistered
   container as hiding everything), so the iteration is monotone and every
   intermediate state is sound.  Bounded; two passes in the common case (the
   second confirms nothing moved). *)
let register_field_sorts (decls : A.decl list) : unit =
  let snapshot () =
    ( List.sort compare (Hashtbl.fold (fun k v acc -> (k, v) :: acc) ctor_param_fields [])
    , List.sort compare (Hashtbl.fold (fun k v acc -> (k, v) :: acc) ctor_hidden_params []) )
  in
  let rec go n prev =
    register_field_sorts_once decls;
    let now = snapshot () in
    if n > 1 && now <> prev then go (n - 1) now
  in
  go 16 (snapshot ())

(* The matched argument's name + its ADT, if the (first) parameter is a
   registered ADT. *)
let clause_param_adt (c : A.fn_clause) : (string * string) option =
  match c.A.fc_params with
  | A.FPNamed p :: _ -> (
      match p.A.param_ty with
      | Some (A.TyCon (adt, args)) when Hashtbl.mem adt_ctors (adt_sort_name ~arity:(List.length args) adt.A.txt) ->
        Some (p.A.param_name.A.txt, adt_sort_name ~arity:(List.length args) adt.A.txt)
      | _ -> None)
  | _ -> None

(* The (first) parameter's name, whatever its type (for the termination gate). *)
let clause_param_name (c : A.fn_clause) : string option =
  match c.A.fc_params with
  | (A.FPNamed p | A.FPDefault (p, _)) :: _ -> Some p.A.param_name.A.txt
  | _ -> None

let measure_param_adt (fd : A.fn_def) : (string * string) option =
  match fd.A.fn_clauses with c :: _ -> clause_param_adt c | [] -> None

let rec unblock = function
  | A.EBlock (es, sp) -> (match List.rev es with last :: _ -> unblock last | [] -> A.EBlock (es, sp))
  | e -> e

(* ── Constant-function folding ─────────────────────────────────────────────
   The value of a zero-argument function body built only from Int/Bool
   literals, `+ - * negate`, `&& || not`, and calls to OTHER zero-argument
   constant functions ([lookup]).  Deliberately no `/` or `%`: March's
   truncating division would have to be re-implemented here bit-for-bit, and a
   fold that disagrees with the runtime asserts a false fact — the one thing
   this subsystem must never do.  [Error] carries the reason in the words the
   vocabulary warning shows. *)
type const_val = CInt of int | CBool of bool

let term_of_const_val = function
  | CInt n -> Smt.IntLit n
  | CBool b -> Smt.BoolLit b

let rec fold_const_body (lookup : string -> (const_val, string) result) (e : A.expr)
    : (const_val, string) result =
  let go = fold_const_body lookup in
  let generic =
    Error
      "is not built only from literals, `+ - * negate`, `&& || not`, and other \
       zero-argument constant functions"
  in
  (* Reflection phase 6: `+ - *` and negation panic out of range, so a
     body whose arithmetic overflows has no value.  OCaml's wrapped result
     would be a constant the program never returns (review of phase 6:
     `max * 3` folded to `max - 2`). *)
  let overflow = Error "overflows Int, so calling it panics" in
  let checked op x y =
    match op with
    | `Add -> let r = x + y in if (x >= 0) = (y >= 0) && (r >= 0) <> (x >= 0) then None else Some r
    | `Sub -> let r = x - y in if (x >= 0) <> (y >= 0) && (r >= 0) <> (x >= 0) then None else Some r
    | `Mul ->
      let r = x * y in
      if x <> 0 && (r / x <> y || (x = -1 && y = min_int) || (y = -1 && x = min_int)) then None else Some r
  in
  let int2 op a b =
    match go a, go b with
    | Ok (CInt x), Ok (CInt y) -> (match checked op x y with Some r -> Ok (CInt r) | None -> overflow)
    | (Error _ as err), _ | _, (Error _ as err) -> err
    | _ -> generic
  in
  let bool2 f a b =
    match go a, go b with
    | Ok (CBool x), Ok (CBool y) -> Ok (CBool (f x y))
    | (Error _ as err), _ | _, (Error _ as err) -> err
    | _ -> generic
  in
  match unblock e with
  | A.ELit (A.LitInt n, _) -> Ok (CInt n)
  | A.ELit (A.LitBool b, _) -> Ok (CBool b)
  | A.EAnnot (inner, _, _) -> go inner
  | A.EApp (A.EVar { A.txt = "+"; _ }, [ a; b ], _) -> int2 `Add a b
  | A.EApp (A.EVar { A.txt = "-"; _ }, [ a; b ], _) -> int2 `Sub a b
  | A.EApp (A.EVar { A.txt = "*"; _ }, [ a; b ], _) -> int2 `Mul a b
  | A.EApp (A.EVar { A.txt = "negate"; _ }, [ a ], nsp) when !Reflect_state.negate_builtin_at nsp ->
    (match go a with
     | Ok (CInt x) when x = min_int -> overflow
     | Ok (CInt x) -> Ok (CInt (-x))
     | Error _ as err -> err
     | _ -> generic)
  | A.EApp (A.EVar { A.txt = "&&"; _ }, [ a; b ], _) -> bool2 ( && ) a b
  | A.EApp (A.EVar { A.txt = "||"; _ }, [ a; b ], _) -> bool2 ( || ) a b
  | A.EApp (A.EVar { A.txt = "not"; _ }, [ a ], _) ->
    (match go a with Ok (CBool x) -> Ok (CBool (not x)) | Error _ as err -> err | _ -> generic)
  | A.EApp (A.EVar { A.txt = f; _ }, [], _) -> lookup f
  | A.EApp (A.EVar { A.txt = f; _ }, _ :: _, _)
    when f <> "" && (match f.[0] with 'a' .. 'z' | '_' -> true | _ -> false) ->
    Error (Printf.sprintf "calls `%s`, which is not a zero-argument constant function" f)
  | _ -> generic

(* Populate [const_fns] / [const_fn_rejected] from [decls].

   A candidate is a single-clause, unguarded `fn f()` whose body folds
   ([fold_const_body]); a call to another candidate folds through it, with a
   visiting set so a (nonsensical, but writable) `fn a() do b() end`,
   `fn b() do a() end` pair is rejected rather than looped on.  Each
   candidate is registered under every spelling a predicate could use for it:
   its bare name and each suffix of its module path (`size`, `World.size`,
   `M.World.size`).  The stdlib's declarations are merged into the checked
   module, so a spelling can collide — two definitions under one spelling that
   do not fold to the same value make that spelling AMBIGUOUS and it is
   withdrawn with a reason, never resolved by guessing which one was meant. *)
let register_const_fns ~(mod_name : string) (decls : A.decl list) : unit =
  Hashtbl.reset const_fns;
  Hashtbl.reset const_fn_rejected;
  (* (module path, fn) for every zero-argument single-clause function.  The
     path starts at the checked module's own name so `Probe.size_x()` is a
     spelling too, not only the nested `World.size()`. *)
  let rec collect path decls =
    List.concat_map
      (function
        | A.DFn (fd, _) -> (
          match fd.A.fn_clauses with
          | [ { A.fc_params = []; fc_guard = None; _ } ] -> [ (path, fd) ]
          | _ -> [])
        | A.DMod (n, _, ds, _) -> collect (path @ [ n.A.txt ]) ds
        | _ -> [])
      decls
  in
  let cands = collect [ mod_name ] decls in
  (* Fold by BARE name (that is how a constant body spells a call to another
     constant); a bare name with several definitions folds only if they all
     agree, exactly as the spelling rule below. *)
  let memo : (string, (const_val, string) result) Hashtbl.t = Hashtbl.create 16 in
  let visiting = Hashtbl.create 16 in
  let recursive = Hashtbl.create 4 in
  let rec value_of_bare (f : string) : (const_val, string) result =
    match Hashtbl.find_opt memo f with
    | Some r -> r
    | None ->
      if Hashtbl.mem visiting f then begin
        Hashtbl.replace recursive f ();
        Error "is recursive"
      end
      else begin
        Hashtbl.replace visiting f ();
        let defs = List.filter (fun (_, fd) -> fd.A.fn_name.A.txt = f) cands in
        let r =
          match defs with
          | [] -> Error (Printf.sprintf "calls `%s`, which is not itself a zero-argument constant function" f)
          | _ ->
            let rs = List.map (fun (_, fd) -> fold_const_body lookup (List.hd fd.A.fn_clauses).A.fc_body) defs in
            combine f rs
        in
        Hashtbl.remove visiting f;
        Hashtbl.replace memo f r;
        r
      end
  (* A callee's own failure reason is about ITS body; the caller's reason
     names the callee instead. *)
  and lookup (f : string) : (const_val, string) result =
    match value_of_bare f with
    | Ok v -> Ok v
    | Error _ when Hashtbl.mem recursive f ->
      Error (Printf.sprintf "calls `%s`, which is recursive" f)
    | Error _ -> Error (Printf.sprintf "calls `%s`, which is not itself a zero-argument constant function" f)
  (* Several definitions under one spelling: all must fold to one value. *)
  and combine (spelling : string) (rs : (const_val, string) result list) =
    match rs with
    | [] -> assert false
    | [ r ] -> r
    | first :: rest ->
      if List.for_all (fun r -> r = first) rest then first
      else
        Error
          (Printf.sprintf
             "is defined more than once as `%s` and the definitions do not fold to the same value, so the spelling is ambiguous"
             spelling)
  in
  (* Every spelling of every candidate, then combine per spelling. *)
  let by_spelling : (string, (const_val, string) result list) Hashtbl.t = Hashtbl.create 16 in
  List.iter
    (fun (path, fd) ->
      let name = fd.A.fn_name.A.txt in
      let r = fold_const_body lookup (List.hd fd.A.fn_clauses).A.fc_body in
      let rec suffixes = function
        | [] -> [ name ]
        | _ :: tl as p -> String.concat "." (p @ [ name ]) :: suffixes tl
      in
      List.iter
        (fun sp ->
          let prev = try Hashtbl.find by_spelling sp with Not_found -> [] in
          Hashtbl.replace by_spelling sp (prev @ [ r ]))
        (suffixes path))
    cands;
  Hashtbl.iter
    (fun sp rs ->
      match combine sp rs with
      | Ok v -> Hashtbl.replace const_fns sp (term_of_const_val v)
      | Error why -> Hashtbl.replace const_fn_rejected sp why)
    by_spelling

(* ── `@[measure]` shape gate ───────────────────────────────────────────────
   [is_measure] (which decides the predicate vocabulary) and
   [build_measure_preamble] / [resolve_measure] (which decide what a measure
   application reflects to) must agree on what a measure IS, or an annotated
   name is accepted by the first and dropped by the second: the warning goes
   quiet and every call site files an unreflectable-predicate hint instead.
   That was exactly the path `@[measure] fn size_x() : Int do 128 end` took.
   The shape both sides need is "a function of exactly the one value it
   measures": [smt_of_r] reflects a measure application only as `m(arg)`, to
   the symbolic `m$x` / `(m v)` (when the parameter's type is undeclared, as
   in the P1b fixtures) or to the axiomatised `(m (Ctor …))` (when it is a
   declared ADT).  A nullary or multi-parameter measure has no reflection at
   all — the only signal would be an unreflectable-predicate hint at every
   call site — so it is rejected HERE, at the annotation, with the remedy.
   Whether the parameter's type is a DECLARED ADT is deliberately not gated:
   symbolic fallback over an undeclared type is a translation, just a weaker
   one. *)
let measure_shape_error (fd : A.fn_def) : string option =
  let name = fd.A.fn_name.A.txt in
  if List.mem name set_vocabulary then
    Some
      (Printf.sprintf
         "uses the name `%s`, which is reserved set vocabulary inside a refinement predicate \
          (`elts`, `keys`, `member`, `union`, `inter`, `diff`, `subset`, `singleton`, \
          `empty`). Rename the measure."
         name)
  else
  match fd.A.fn_clauses with
  | [] -> None
  | c :: _ -> (
    match c.A.fc_params with
    | [] ->
      Some
        (Printf.sprintf
           "takes no parameters. A measure folds over the value it measures, so it must take \
            that value (an ADT such as `Tree` or `List(a)`) as its first parameter. A \
            zero-argument constant needs no annotation: a refinement predicate can call \
            `%s()` directly, and it is checked as the literal its body folds to."
           name)
    | [ _ ] -> None
    | ps ->
      Some
        (Printf.sprintf
           "takes %d parameters. A measure is a function of the single value it measures, \
            and a predicate can only apply it to one argument, so no predicate mentioning \
            `%s` could be translated."
           (List.length ps) name))

(* Is [e] EXACTLY one of [vars] — an arm body that is a bare field read?

   Deliberately this narrow, and not "mentions one of [vars] anywhere".  The
   broader test has a real false positive: `Zleaf(n) -> 0 * n` mentions the
   erased field `n` but its value does not depend on it, so the measure still
   evaluates fine and warning about it would be wrong.  (That exact fixture is
   a LOAD-BEARING case in test_refinecheck.ml's measure-base-case-axiom group,
   and it caught this while the broader version was in tree.)  This subsystem
   treats a false positive as its cardinal sin, so the warning under-covers on
   purpose: `Node(n, m) -> n + 0` is equally inert and draws nothing.  What it
   does catch is the exact shape that motivated it — a measure that IS a field
   read, which is how a count-carrying container like `Array` writes it. *)
let body_is_bare_field_read (vars : string list) (e : A.expr) : bool =
  match unblock e with A.EVar { A.txt; _ } -> List.mem txt vars | _ -> false

(* Extract `match param do Ctor(vars) -> body … end` arms (None if not that shape). *)
let measure_arms (param : string) (body : A.expr) : (string * string list * A.expr) list option =
  match unblock body with
  | A.EMatch (A.EVar { A.txt; _ }, branches, _) when txt = param -> (
      try
        Some
          (List.map
             (fun (br : A.branch) ->
               match br.A.branch_pat with
               | A.PatCon (ctor, pats) ->
                 (* Counter is per-arm so _w1/_w2/… are unique within an arm's
                    scope; cross-arm collisions are harmless (vars are per-arm). *)
                 let wildcard_ctr = ref 0 in
                 let vars =
                   List.map
                     (function
                       | A.PatVar n -> n.A.txt
                       | A.PatWild _ ->
                         incr wildcard_ctr;
                         Printf.sprintf "_w%d" !wildcard_ctr
                       | _ -> raise Exit)
                     pats
                 in
                 (ctor.A.txt, vars, br.A.branch_body)
               | _ -> raise Exit)
             branches)
      with Exit -> None)
  | _ -> None

(* Translate a measure arm body to SMT (function-app encoding): patvars -> Const,
   a measure call m(v) -> (m v) where m is the measure itself OR another
   axiomatisable measure ([allowed]) and v MUST be a bound patvar (a structurally
   smaller value).  Requiring a structural argument on EVERY measure call (self
   or cross — M-c) keeps the whole, possibly mutually-recursive, measure system
   structurally decreasing, hence total: axiomatising it is sound.  `len` and
   non-axiomatised measures are not [allowed], so an arm calling one stays
   untranslatable (symbolic fallback).  None => untranslatable. *)
let measure_instance_name (m : string) (adt : string) (args : Smt.sort list) : string =
  m ^ "$" ^ Smt.set_elem_tag (Smt.SData (adt, args))

(* ── Built-in list measures over list STRUCTURE (plan step 2.1) ─────────────
   Call-site checking treats `len(xs)`/`elts(xs)` as per-variable constants
   (`len$xs`, `elts$xs`) and folds literal lists; nothing there walks list
   cells.  A proof by induction over a list must, so the Tier 2 check reflects
   `len`/`elts` of a list TERM to these two internal measures.  [resolve_sorts]
   types them and renames each to its list instance (`$len$M_List$Int`), and
   [query_instance_preamble] declares every instance with its recursion
   axioms.  The `$` keeps both names out of the March namespace and apart from
   the `len$x` constants. *)
let list_len_measure = "$len"
let list_elts_measure = "$elts"
let list_nth_measure = "$nth"
let list_multiset_measure = "$multiset"
let is_list_structure_measure (m : string) : bool =
  m = list_len_measure || m = list_elts_measure || m = list_nth_measure || m = list_multiset_measure
let list_adt : string = adt_sort_name "List"

(* The declarations and axioms of list measure [m] at list instance [args]. *)
let list_measure_text (name : string) (m : string) (args : Smt.sort list) : string =
  let lst = Smt.string_of_sort (Smt.SData (list_adt, args)) in
  let elem =
    Smt.string_of_sort (Smt.render_elem_sort (match args with e :: _ -> e | [] -> Smt.sdata "Elem"))
  in
  let nil = Printf.sprintf "(as Nil %s)" lst and cons = Printf.sprintf "((as Cons %s) h t)" lst in
  let recursion rhs =
    Printf.sprintf "(assert (forall ((h %s) (t %s)) (! (= (%s %s) %s) :pattern ((%s %s)))))\n"
      elem lst name cons rhs name cons
  in
  if m = list_nth_measure then
    Printf.sprintf "(declare-fun %s (%s Int) %s)\n" name lst elem
    ^ Printf.sprintf
        "(assert (forall ((h %s) (t %s) (i Int)) (! (=> (>= i 0) (= (%s %s i) (ite (= i 0) h (%s t (- i 1))))) :pattern ((%s %s i)))))\n"
        elem lst name cons name name cons
  else if m = list_len_measure then
    Printf.sprintf "(declare-fun %s (%s) Int)\n" name lst
    ^ Printf.sprintf "(assert (forall ((x %s)) (! (>= (%s x) 0) :pattern ((%s x)))))\n" lst name name
    ^ Printf.sprintf "(assert (= (%s %s) 0))\n" name nil
    ^ recursion (Printf.sprintf "(+ 1 (%s t))" name)
  else if m = list_multiset_measure then
    let bag = Printf.sprintf "(Array %s Int)" elem in
    Printf.sprintf "(declare-fun %s (%s) %s)\n" name lst bag
    ^ Printf.sprintf "(assert (= (%s %s) ((as const %s) 0)))\n" name nil bag
    ^ recursion (Smt.render (Smt.MultisetAdd (Smt.App (name, [Smt.Const "t"]), Smt.Const "h")))
  else
    let set = Printf.sprintf "(Array %s Bool)" elem in
    Printf.sprintf "(declare-fun %s (%s) %s)\n" name lst set
    ^ Printf.sprintf "(assert (= (%s %s) ((as const %s) false)))\n" name nil set
    ^ recursion (Printf.sprintf "(store (%s t) h true)" name)

(* The list instances of [list_elts_measure] arms applied (instance symbol,
   list arguments): the caller declares each with its axioms. *)
let arm_list_requests : (string * Smt.sort list) list ref = ref []

let is_list_elts_instance (m : string) : bool =
  String.starts_with ~prefix:(list_elts_measure ^ "$") m

(* [list_measure_text] split into its `declare-fun` and its axioms. *)
let list_elts_decl_and_axioms (iname : string) (args : Smt.sort list) : string * string =
  let text = list_measure_text iname list_elts_measure args in
  match String.index_opt text '\n' with
  | Some i -> (String.sub text 0 (i + 1), String.sub text (i + 1) (String.length text - i - 1))
  | None -> (text, "")

let rec smt_of_axiom_body ~self ~allowed (bound : string list) (e : A.expr) : Smt.term option =
  let r = smt_of_axiom_body ~self ~allowed bound in
  match e with
  | A.ELit (A.LitInt n, _) -> Some (Smt.IntLit n)
  | A.EVar { A.txt; _ } when List.mem txt bound -> Some (Smt.Const txt)
  | A.EApp (A.EVar { A.txt = m; _ }, [ A.EVar { A.txt = v; _ } ], _)
    when (m = self || allowed m) && List.mem v bound ->
    Some (Smt.App (m, [ Smt.Const v ]))
  | A.EApp (A.EVar { A.txt = "+"; _ }, [ a; b ], _) ->
    (match r a, r b with Some x, Some y -> Some (Smt.Add (x, y)) | _ -> None)
  | A.EApp (A.EVar { A.txt = "-"; _ }, [ a; b ], _) ->
    (match r a, r b with Some x, Some y -> Some (Smt.Sub (x, y)) | _ -> None)
  | A.EApp (A.EVar { A.txt = "*"; _ }, [ A.ELit (A.LitInt k, _); b ], _) ->
    Option.map (fun y -> Smt.MulLit (k, y)) (r b)
  (* A list field's elements (a HAMT collision bucket): the built-in list
     measure, renamed to the field's list instance by [arm_axiom]. *)
  | A.EApp (A.EVar { A.txt = "elts"; _ }, [ A.EVar { A.txt = v; _ } ], _) when List.mem v bound ->
    Some (Smt.App (list_elts_measure, [ Smt.Const v ]))
  (* The set vocabulary, for a set-valued measure body (design §4.4).  A
     bound payload variable may be an ELEMENT (`singleton(x)`); element sorts
     are pinned to the measure's declared sort by [arm_axiom]. *)
  | A.EVar { A.txt = "empty"; _ } -> Some (Smt.SetEmpty Smt.set_unknown_elem)
  | A.EApp (A.EVar { A.txt = "singleton"; _ }, [ x ], _) ->
    Option.map (fun t -> Smt.SetSng (Smt.set_unknown_elem, t)) (r x)
  | A.EApp (A.EVar { A.txt = "union"; _ }, [ a; b ], _) ->
    (match r a, r b with Some x, Some y -> Some (Smt.SetUnion (x, y)) | _ -> None)
  | A.EApp (A.EVar { A.txt = "inter"; _ }, [ a; b ], _) ->
    (match r a, r b with Some x, Some y -> Some (Smt.SetInter (x, y)) | _ -> None)
  | A.EApp (A.EVar { A.txt = "diff"; _ }, [ a; b ], _) ->
    (match r a, r b with Some x, Some y -> Some (Smt.SetDiff (x, y)) | _ -> None)
  | _ -> None

(* All ADT sorts reachable from [seeds] through constructor fields, so a single
   `declare-datatypes` covers every sort an axiom mentions (handles cross-ADT
   references and mutually-recursive datatypes). *)
let adt_closure (seeds : string list) : string list =
  let seen = Hashtbl.create 16 in
  let rec visit a =
    if not (Hashtbl.mem seen a) then begin
      Hashtbl.replace seen a ();
      List.iter
        (fun c ->
          let rec visit_sort = function
            | Smt.SData (s, args) ->
              if s <> "Elem" && Hashtbl.mem adt_ctors s then visit s;
              List.iter visit_sort args
            | Smt.SSet e | Smt.SMultiset e -> visit_sort e
            | _ -> ()
          in
          List.iter visit_sort (try Hashtbl.find ctor_field_sorts_poly c with Not_found -> []))
        (try Hashtbl.find adt_ctors a with Not_found -> [])
    end
  in
  List.iter visit seeds;
  Hashtbl.fold (fun a () acc -> a :: acc) seen []

(* ── Datatype instances as monomorphic declarations ────────────────────────
   Each instance of a datatype is its own monomorphic z3 datatype, named by
   [Smt.instance_name]: `M_Tree` (every argument `Elem`, the declaration every
   query used before instances existed) and `M_Tree$Int` side by side, with the
   same constructor and selector names.  z3 resolves an overloaded selector by
   its argument's sort; constructors render qualified and testers as an
   equality at a non-`Elem` instance (see [Smt.Ctor], [Smt.IsCtorAt]).

   Parametric `(par …)` declarations would be smaller, but z3 4.8.12 (CI)
   segfaults on a satisfiable query carrying a recursion axiom over a `par`
   datatype with two recursive fields (`Tree(a)`), at any instance, `Elem`
   included; 4.16 does not.  Monomorphic copies avoid it on both. *)

(* Instances nested deeper than this are not declared.  A non-regular datatype
   (`type T(a) = C(T(List(a)))`) reaches infinitely many; a field past the cap
   is declared at its datatype's `Elem` instance instead, and a term that
   needs the deeper instance names an undeclared sort, which z3 rejects and
   the checker skips. *)
let max_instance_depth = 3

let rec sort_depth = function
  | Smt.SData (_, args) -> 1 + List.fold_left (fun d a -> max d (sort_depth a)) 0 args
  | Smt.SSet e | Smt.SMultiset e -> sort_depth e
  | _ -> 0

(* [s] with every datatype sort nested past [max_instance_depth] replaced by
   its `Elem` instance. *)
let rec clamp_instance (depth : int) (s : Smt.sort) : Smt.sort =
  match s with
  | Smt.SData (n, (_ :: _ as args)) when Hashtbl.mem adt_ctors n ->
    if depth >= max_instance_depth then adt_sort n
    else Smt.SData (n, List.map (clamp_instance (depth + 1)) args)
  | Smt.SSet e -> Smt.SSet (clamp_instance depth e)
  | Smt.SMultiset e -> Smt.SMultiset (clamp_instance depth e)
  | _ -> s

(* Constructor [c]'s declaration at an instance's arguments. *)
let ctor_decl_at (args : Smt.sort list) (c : string) : string =
  let sorts = try Hashtbl.find ctor_field_sorts_poly c with Not_found -> [] in
  if sorts = [] then Printf.sprintf "(%s)" c
  else
    Printf.sprintf "(%s %s)" c
      (String.concat " "
         (List.mapi
            (fun i s ->
              Printf.sprintf "(%s_%d %s)" c i
                (Smt.string_of_sort (clamp_instance 0 (Smt.instantiate args s))))
            sorts))

(* Every registered datatype instance [sorts] mention, closed under the
   instances their constructors' fields mention: declared name -> (datatype,
   arguments).  The `Elem` instance of a datatype is keyed by its bare name. *)
let instance_closure (sorts : Smt.sort list) : (string, string * Smt.sort list) Hashtbl.t =
  let nodes = Hashtbl.create 16 in
  let rec visit = function
    | Smt.SData (n, args) when Hashtbl.mem adt_ctors n ->
      List.iter visit args;
      let s = clamp_instance 0 (Smt.SData (n, args)) in
      let name = Smt.string_of_sort s in
      if not (Hashtbl.mem nodes name) then begin
        let args = match s with Smt.SData (_, a) -> a | _ -> [] in
        Hashtbl.replace nodes name (n, args);
        List.iter
          (fun c ->
            List.iter
              (fun f -> visit (clamp_instance 0 (Smt.instantiate args f)))
              (try Hashtbl.find ctor_field_sorts_poly c with Not_found -> []))
          (try Hashtbl.find adt_ctors n with Not_found -> [])
      end
    | Smt.SData (_, args) -> List.iter visit args
    | Smt.SSet e | Smt.SMultiset e -> visit e
    | _ -> ()
  in
  List.iter visit sorts;
  nodes

(* The `declare-datatypes` commands for the instances in [nodes] (see
   [instance_closure]) whose names [skip] does not reject, one command per
   group of mutually recursive instances, dependencies first.  [skip] must
   reject a set closed under dependencies (another preamble's closure), or a
   kept instance could name a skipped one declared nowhere. *)
let instance_decls ?(skip : string -> bool = fun _ -> false)
    (nodes : (string, string * Smt.sort list) Hashtbl.t) : string =
  let names = Hashtbl.fold (fun k _ acc -> if skip k then acc else k :: acc) nodes [] in
  if names = [] then ""
  else
    let in_set a = Hashtbl.mem nodes a && not (skip a) in
    (* The instances [a]'s constructor fields mention, restricted to the set. *)
    let deps a =
      let n, args = Hashtbl.find nodes a in
      let acc = ref [] in
      let rec visit_sort = function
        | Smt.SData (_, sub) as srt ->
          let k = Smt.string_of_sort srt in
          if in_set k && k <> a && not (List.mem k !acc) then acc := k :: !acc;
          List.iter visit_sort sub
        | Smt.SSet e | Smt.SMultiset e -> visit_sort e
        | _ -> ()
      in
      List.iter
        (fun c ->
          List.iter
            (fun f -> visit_sort (clamp_instance 0 (Smt.instantiate args f)))
            (try Hashtbl.find ctor_field_sorts_poly c with Not_found -> []))
        (try Hashtbl.find adt_ctors n with Not_found -> []);
      List.sort compare !acc
    in
    (* Tarjan's strongly connected components; each component is emitted after
       every component it depends on. *)
    let index = Hashtbl.create 16 and low = Hashtbl.create 16 and on_stack = Hashtbl.create 16 in
    let stack = ref [] and counter = ref 0 and comps = ref [] in
    let rec strong a =
      Hashtbl.replace index a !counter;
      Hashtbl.replace low a !counter;
      incr counter;
      stack := a :: !stack;
      Hashtbl.replace on_stack a ();
      List.iter
        (fun b ->
          if not (Hashtbl.mem index b) then begin
            strong b;
            Hashtbl.replace low a (min (Hashtbl.find low a) (Hashtbl.find low b))
          end
          else if Hashtbl.mem on_stack b then
            Hashtbl.replace low a (min (Hashtbl.find low a) (Hashtbl.find index b)))
        (deps a);
      if Hashtbl.find low a = Hashtbl.find index a then begin
        let rec pop acc =
          match !stack with
          | x :: rest ->
            stack := rest;
            Hashtbl.remove on_stack x;
            if x = a then x :: acc else pop (x :: acc)
          | [] -> acc
        in
        comps := pop [] :: !comps
      end
    in
    (* Deterministic order: the VC text is a cache key. *)
    List.iter (fun a -> if not (Hashtbl.mem index a) then strong a) (List.sort compare names);
    (* Tarjan completes a component only after every component it reaches, so
       the completion order (the reverse of [!comps]) is dependencies first. *)
    let ordered = List.rev !comps in
    let one_group group =
      let group = List.sort compare group in
      let sort_decls = String.concat " " (List.map (fun a -> Printf.sprintf "(%s 0)" a) group) in
      let bodies =
        String.concat " "
          (List.map
             (fun a ->
               let n, args = Hashtbl.find nodes a in
               Printf.sprintf "(%s)"
                 (String.concat " "
                    (List.map (ctor_decl_at args) (try Hashtbl.find adt_ctors n with Not_found -> []))))
             group)
      in
      Printf.sprintf "(declare-datatypes (%s) (%s))" sort_decls bodies
    in
    String.concat "\n" (List.map one_group ordered)

(* The datatype declarations for [adts] at their `Elem` instances, plus every
   instance [extra] names, and everything those reach.  [skip] as for
   [instance_decls]. *)
let datatype_decls ?(skip : string -> bool = fun _ -> false) ?(extra : Smt.sort list = [])
    (adts : string list) : string =
  instance_decls ~skip (instance_closure (List.map adt_sort adts @ extra))

(* The instance names [datatype_decls] would declare for the same arguments. *)
let datatype_decl_names ?(extra : Smt.sort list = []) (adts : string list) : string list =
  Hashtbl.fold (fun k _ acc -> k :: acc) (instance_closure (List.map adt_sort adts @ extra)) []

(* The sort of a translated measure-arm body ([smt_of_axiom_body]'s output),
   with pattern variables at their constructor-field sorts [env]; [None] when
   the term is ill-sorted.  A measure application is taken at its declared
   result sort. *)
let rec axiom_body_sort ?(elem_of : string -> Smt.sort option = fun m -> Hashtbl.find_opt set_measure_elem m)
    (env : (string * Smt.sort) list) (t : Smt.term) : Smt.sort option =
  let go = axiom_body_sort ~elem_of env in
  let int2 a b = if go a = Some Smt.SInt && go b = Some Smt.SInt then Some Smt.SInt else None in
  let set2 a b = match go a, go b with Some (Smt.SSet e), Some (Smt.SSet e') when e = e' -> Some (Smt.SSet e) | _ -> None in
  match t with
  | Smt.IntLit _ -> Some Smt.SInt
  | Smt.Const v -> List.assoc_opt v env
  | Smt.Add (a, b) | Smt.Sub (a, b) -> int2 a b
  | Smt.MulLit (_, a) -> if go a = Some Smt.SInt then Some Smt.SInt else None
  | Smt.App (m, [ Smt.Const v ]) when is_list_elts_instance m -> (
    match List.assoc_opt v env with
    | Some (Smt.SData (_, [ e ])) -> Some (Smt.SSet e)
    | _ -> None)
  | Smt.App (m, _) ->
    (* An instance symbol `m$…` has its measure's result sort.  [elem_of]
       lets the caller answer for the SELF measure at the instance it is
       currently axiomatising (P3: a generic set measure's element at a
       concrete instance is not what [set_measure_elem] alone would say). *)
    let m = match String.index_opt m '$' with Some i -> String.sub m 0 i | None -> m in
    Some (match elem_of m with Some e -> Smt.SSet e | None -> Smt.SInt)
  | Smt.SetEmpty e -> Some (Smt.SSet e)
  | Smt.SetSng (e, x) -> if go x = Some e then Some (Smt.SSet e) else None
  | Smt.SetUnion (a, b) | Smt.SetInter (a, b) | Smt.SetDiff (a, b) -> set2 a b
  | _ -> None

(* The datatype a constructor belongs to (first match), for qualifying it. *)
let adt_of_measure_ctor (c : string) : string =
  Hashtbl.fold (fun adt ctors acc -> if acc = "" && List.mem c ctors then adt else acc) adt_ctors ""

(* A measure-application request an arm makes at an instance other than the
   callee's declared one: (instance symbol, measure, datatype, arguments). *)
let arm_instance_requests : (string * string * string * Smt.sort list) list ref = ref []

(* The recursion-equation axiom for one arm of [name] (None if untranslatable).

   [args]: the datatype instance the axiom is stated at (default: the `Elem`
   instance every field reader sees).  [self_name]: the symbol the measure has
   at that instance (default [name]).  A measure application inside the body
   is named for the instance its argument's field sort denotes; a name other
   than the callee's declared one is recorded in [arm_instance_requests] so
   the caller can declare it. *)
let arm_axiom ~allowed ?(args : Smt.sort list option) ?(self_name : string option)
    (name : string) ((ctor, vars, body) : string * string list * A.expr) : string option =
  let self_name = Option.value self_name ~default:name in
  match smt_of_axiom_body ~self:name ~allowed vars body with
  | None -> None
  | Some bsmt ->
    (* A set-valued measure's arm is a set term; an Int measure's arm must
       NOT be one (and vice versa), or the axiom is ill-sorted. *)
    let is_set = function
      | Smt.SetEmpty _ | Smt.SetSng _ | Smt.SetUnion _ | Smt.SetInter _ | Smt.SetDiff _ -> true
      | Smt.App (m, _) -> m = list_elts_measure || Hashtbl.mem set_measure_elem m
      | _ -> false
    in
    if is_set bsmt <> Hashtbl.mem set_measure_elem name then None
    else
    (* [name]'s element sort AT THIS AXIOM'S INSTANCE (P3): the declared,
       opaque `Elem` when axiomatising at the measure's own declared
       instance ([args] = [None], or an instance that does not resolve a
       concrete element), but the instance's own concrete argument at
       [set_measure_elem_param]'s recorded position when one is known — so a
       generic `fn tree_elts(t : Tree(a)) : Set(a)` axiomatised at
       `Tree(Int)` pins its arms' sets to `Set(Int)`, not the fixed `Set(Elem)`
       that always disagreed with a concrete element used elsewhere in the
       same predicate. *)
    let inst_elem =
      match args with
      | Some a -> set_measure_elem_at name a
      | None -> Hashtbl.find_opt set_measure_elem name
    in
    let bsmt =
      match inst_elem with
      | Some e -> pin_set_sorts e bsmt
      | None -> bsmt
    in
    let sorts =
      match args with
      | Some a -> List.map (Smt.instantiate a) (try Hashtbl.find ctor_field_sorts_poly ctor with Not_found -> [])
      | None -> (try Hashtbl.find ctor_field_sorts ctor with Not_found -> [])
    in
    (* Name every measure application in the body for its argument's instance. *)
    let env = if List.length vars = List.length sorts then List.combine vars sorts else [] in
    let rec rename (t : Smt.term) : Smt.term =
      match t with
      | Smt.App (m, [ Smt.Const v ]) when m = list_elts_measure -> (
        match List.assoc_opt v env with
        | Some (Smt.SData (adt, a)) when adt = list_adt ->
          let iname = measure_instance_name list_elts_measure list_adt a in
          arm_list_requests := (iname, a) :: !arm_list_requests;
          Smt.App (iname, [ Smt.Const v ])
        | _ -> t)
      | Smt.App (m, [ Smt.Const v ]) when (m = name || allowed m) && List.mem_assoc v env ->
        let decl = try Hashtbl.find measure_decl_args m with Not_found -> [] in
        (match List.assoc v env with
         | Smt.SData (adt, a) when a <> [] && a <> decl
                                   && List.exists (fun x -> x <> Smt.sdata "Elem") a ->
           let iname = m ^ "$" ^ Smt.set_elem_tag (Smt.SData (adt, a)) in
           if m = name && Some a = args then Smt.App (self_name, [ Smt.Const v ])
           else begin
             arm_instance_requests := (iname, m, adt, a) :: !arm_instance_requests;
             Smt.App (iname, [ Smt.Const v ])
           end
         | _ -> if m = name then Smt.App (self_name, [ Smt.Const v ]) else t)
      | Smt.App (f, xs) -> Smt.App (f, List.map rename xs)
      | Smt.Add (a, b) -> Smt.Add (rename a, rename b)
      | Smt.Sub (a, b) -> Smt.Sub (rename a, rename b)
      | Smt.MulLit (k, a) -> Smt.MulLit (k, rename a)
      | Smt.SetSng (e, x) -> Smt.SetSng (e, rename x)
      | Smt.SetUnion (a, b) -> Smt.SetUnion (rename a, rename b)
      | Smt.SetInter (a, b) -> Smt.SetInter (rename a, rename b)
      | Smt.SetDiff (a, b) -> Smt.SetDiff (rename a, rename b)
      | t -> t
    in
    let bsmt = rename bsmt in
    if List.length vars <> List.length sorts then None
    (* The axiom joins the module-wide measure preamble, so one ill-sorted
       equation makes EVERY measure-using query in the module a z3 error (and
       a silent solver-undecided skip).  Refuse the arm — and with it the
       measure's axiomatisation — unless the body's sort is the measure's
       declared one and every set element agrees with its set. *)
    else if axiom_body_sort
              ~elem_of:(fun m -> if m = name then inst_elem else Hashtbl.find_opt set_measure_elem m)
              (List.combine vars sorts) bsmt
            <> Some (match inst_elem with
                     | Some e -> Smt.SSet e
                     | None -> Smt.SInt)
    then None
    else
      (* A nullary constructor of a parametric datatype is qualified: with two
         instances of the datatype in one query z3 cannot tell them apart. *)
      let inst =
        match args with
        | Some a when a <> [] ->
          (* The measure's OWN datatype first: constructor names are not
             unique across datatypes (`Leaf` in a user type and in a stdlib
             tree), and the first match qualified a nullary constructor with
             the wrong sort. *)
          let own =
            match Hashtbl.find_opt axiom_measures name with
            | Some adt when (match Hashtbl.find_opt adt_ctors adt with Some cs -> List.mem ctor cs | None -> false) -> adt
            | _ -> adt_of_measure_ctor ctor
          in
          Some (Smt.SData (own, a))
        | _ -> None
      in
      let lhs =
        if vars = [] then
          (match inst with
           | Some srt -> Printf.sprintf "(%s (as %s %s))" self_name ctor (Smt.string_of_sort srt)
           | None -> Printf.sprintf "(%s %s)" self_name ctor)
        else Printf.sprintf "(%s (%s %s))" self_name ctor (String.concat " " vars)
      in
      if vars = [] then Some (Printf.sprintf "(assert (= %s %s))" lhs (Smt.render bsmt))
      else
        let bound =
          List.map2 (fun v s -> Printf.sprintf "(%s %s)" v (Smt.string_of_sort s)) vars sorts
        in
        Some
          (Printf.sprintf "(assert (forall (%s) (! (= %s %s) :pattern (%s))))"
             (String.concat " " bound) lhs (Smt.render bsmt) lhs)

(* ── Declarations for measures at non-declared instances ─────────────────
   Generated from the arm templates in [axiom_measure_arms] at the requested
   instance; closed under the further instances those arms request.  All
   `declare-fun`s come before all axioms.  An instance whose arms do not all
   translate at its sorts gets the declaration only — the application stays
   an uninterpreted symbol, which proves less and never more.  [skip]: symbols
   already declared by the caller's preamble. *)
(* Instance symbols the global measure preamble declares. *)
let global_instance_names : string list ref = ref []

(* ── Quantified measure axioms, attached per query (plan step 4.5) ─────────
   A quantified axiom stalls z3 on queries that never mention its measure:
   adding `SortedSet`'s `tree_elts` recursion equation to the module-wide
   preamble turned every stdlib `Array` bounds check from an instant answer
   into a 1.5 s `unknown`, which cost every program's cold check 20 s.  So the
   global preamble keeps datatypes, set sorts, `declare-fun`s and quantifier-
   free definitions, and each measure symbol's quantified axioms (non-
   negativity, base-case links, recursion equations) live here, keyed by the
   symbol.  [query_instance_preamble] attaches the axioms of the symbols a
   query mentions, closed under the symbols those axioms mention.  Dropping
   the axioms of a symbol a query never mentions cannot change whether it is
   satisfiable: they constrain only that symbol. *)
let measure_axioms_by_symbol : (string, Buffer.t) Hashtbl.t = Hashtbl.create 16

let add_measure_axiom (sym : string) (text : string) : unit =
  let b =
    match Hashtbl.find_opt measure_axioms_by_symbol sym with
    | Some b -> b
    | None -> let b = Buffer.create 128 in Hashtbl.replace measure_axioms_by_symbol sym b; b
  in
  Buffer.add_string b text

let instance_measure_text ?(skip : string list = []) ?(axiom_sink : (string -> string -> unit) option)
    (requests : (string * string * string * Smt.sort list) list)
    : string * string list * Smt.sort list =
  let decls = Buffer.create 128 and axioms = Buffer.create 256 in
  let done_ = Hashtbl.create 8 in
  let arg_sorts = ref [] in
  List.iter (fun n -> Hashtbl.replace done_ n ()) skip;
  let rec go = function
    | [] -> ()
    | (iname, m, adt, args) :: rest ->
      if Hashtbl.mem done_ iname then go rest
      else begin
        Hashtbl.replace done_ iname ();
        arg_sorts := Smt.SData (adt, args) :: !arg_sorts;
        let arg_sort = Smt.string_of_sort (Smt.SData (adt, args)) in
        let result =
          match set_measure_elem_at m args with
          | Some e -> Smt.string_of_sort (Smt.SSet e)
          | None -> "Int"
        in
        Buffer.add_string decls (Printf.sprintf "(declare-fun %s (%s) %s)\n" iname arg_sort result);
        let arms = try Hashtbl.find axiom_measure_arms m with Not_found -> [] in
        let allowed x = Hashtbl.mem axiom_measures x in
        arm_instance_requests := [];
        arm_list_requests := [];
        let translated = List.map (fun arm -> arm_axiom ~allowed ~args ~self_name:iname m arm) arms in
        let further = !arm_instance_requests in
        List.iter
          (fun (lname, largs) ->
            if not (Hashtbl.mem done_ lname) then begin
              Hashtbl.replace done_ lname ();
              arg_sorts := Smt.SData (list_adt, largs) :: !arg_sorts;
              Buffer.add_string decls (list_measure_text lname list_elts_measure largs)
            end)
          (List.sort_uniq compare !arm_list_requests);
        if arms <> [] && List.for_all Option.is_some translated then begin
          let emit text =
            match axiom_sink with Some sink -> sink iname text | None -> Buffer.add_string axioms text
          in
          if is_nonneg_measure m then
            emit
              (Printf.sprintf "(assert (forall ((x %s)) (! (>= (%s x) 0) :pattern ((%s x)))))\n"
                 arg_sort iname iname);
          List.iter (function Some t -> emit (t ^ "\n") | None -> ()) translated
        end;
        go (further @ rest)
      end
  in
  go requests;
  let declared = Hashtbl.fold (fun n () acc -> if List.mem n skip then acc else n :: acc) done_ [] in
  (Buffer.contents decls ^ Buffer.contents axioms, List.sort compare declared, List.rev !arg_sorts)

(* A NON-RECURSIVE measure as one quantifier-free definition, or [None].

   `@[measure] fn length(v : PVec(a)) : Int do match v do PVec(n, _, _, _) ->
   n end end` needs no quantifier at all: every arm's body is a term over the
   arm's own pattern variables, and the match is exhaustive (the shape gate),
   so the measure IS

     (define-fun length ((x M_PVec)) Int
       (let ((n (PVec_0 x)) (_w1 (PVec_1 x)) …) n))

   with an `ite` over constructor testers when there are several arms.  Found
   by the 2026-09-13 `Array` bounds-contract sweep: the recursion-equation
   encoding ([arm_axiom]) is a `forall`, and z3's model-based quantifier
   instantiation cannot close a SATISFIABLE query over it, so the negated-goal
   discharge of every unprovable `Array.get(v, i)` returned `unknown
   (incomplete quantifiers)` only when the 3 s per-query timeout fired — two
   timeouts per call site, and the stdlib's own `aho_corasick` call sites are
   checked in every program.  The same query over the definition answers in
   ~30 ms, both ways.

   A body qualifies when it translates with NO measure calls allowed and no
   self call ([smt_of_axiom_body ~self:"" ~allowed:(fun _ -> false)]); a
   recursive measure keeps the axioms, which are what makes induction over it
   possible. *)
let measure_definition (name : string) (arg : Smt.sort)
    (arms : (string * string list * A.expr) list) : string option =
  (* [arg] is the measure's declared argument sort, an instance for a measure
     declared over `Tree(Int)`.  Every instance shares constructor names, so a
     tester at a non-`Elem` instance is the equality form ([Smt.tester_at]). *)
  let args = match arg with Smt.SData (_, a) -> a | _ -> [] in
  let tester ctor n =
    if args = [] then Printf.sprintf "((_ is %s) x)" ctor else Smt.tester_at ctor arg n "x"
  in
  let arm_term (ctor, vars, body) =
    match smt_of_axiom_body ~self:"" ~allowed:(fun _ -> false) vars body with
    | None -> None
    | Some bsmt ->
      let sorts = try Hashtbl.find ctor_field_sorts_poly ctor with Not_found -> [] in
      if List.length vars <> List.length sorts then None
      else
        let body_s = Smt.render bsmt in
        let bound =
          if vars = [] then body_s
          else
            Printf.sprintf "(let (%s) %s)"
              (String.concat " " (List.mapi (fun i v -> Printf.sprintf "(%s (%s_%d x))" v ctor i) vars))
              body_s
        in
        Some ((ctor, List.length sorts), bound)
  in
  let terms = List.map arm_term arms in
  if List.exists Option.is_none terms then None
  else
    match List.rev (List.filter_map Fun.id terms) with
    | [] -> None
    | (_, last) :: earlier_rev ->
      let body =
        List.fold_left
          (fun acc ((ctor, n), t) -> Printf.sprintf "(ite %s %s %s)" (tester ctor n) t acc)
          last earlier_rev
      in
      Some (Printf.sprintf "(define-fun %s ((x %s)) Int %s)" name (Smt.string_of_sort arg) body)

(* Build the global measure-axiom preamble; populates [axiom_measures].

   A measure is axiomatised iff (a) its body is an exhaustive `match` on its ADT
   parameter (shape + totality) and (b) every arm translates — which, since a
   cross-measure call is only translatable when its callee is itself
   axiomatisable (M-c), is a mutual dependency.  We resolve it with a greatest
   fixpoint: start with every shape-OK measure as a candidate and drop any whose
   arms fail to translate against the current candidate set, until stable.  All
   `declare-fun`s are emitted before any axiom so cross-measure (incl. mutually
   recursive) references resolve. *)
(* A measure's arms ([measure_arms], source constructor names) with each
   constructor as [adt]'s SMT constructor; [None] when an arm names a
   constructor [adt] does not declare. *)
let smt_arms (adt : string) (arms : (string * string list * A.expr) list)
  : (string * string list * A.expr) list option =
  let arms' = List.map (fun (c, vs, b) -> Option.map (fun c' -> (c', vs, b)) (ctor_of_adt adt c)) arms in
  if List.for_all Option.is_some arms' then Some (List.map Option.get arms') else None

let build_measure_preamble (mdefs : (string * A.fn_def) list) : unit =
  Hashtbl.reset axiom_measures;
  (* shape-OK measures: (name, param-ADT, arms), exhaustive match on the param. *)
  let shaped =
    List.filter_map
      (fun (name, fd) ->
        match measure_param_adt fd, fd.A.fn_clauses with
        | Some (param, adt), c :: _ -> (
          match Option.bind (measure_arms param c.A.fc_body) (smt_arms adt) with
          | Some arms ->
            let covered = List.sort compare (List.map (fun (c, _, _) -> c) arms) in
            let all = List.sort compare (try Hashtbl.find adt_ctors adt with Not_found -> []) in
            if covered = all && all <> [] then Some (name, adt, arms) else None
          | None -> None)
        | _ -> None)
      mdefs
  in
  (* Each shaped measure's declared instance, fixed before validation so an
     arm is checked at the sorts its own signature gives its fields. *)
  Hashtbl.reset measure_decl_args;
  Hashtbl.reset axiom_measure_arms;
  List.iter
    (fun (name, _, _) ->
      match List.assoc_opt name mdefs with
      | Some fd ->
        (match fd.A.fn_clauses with
         | c :: _ ->
           (match c.A.fc_params with
            | A.FPNamed p :: _ ->
              (match Option.map instance_sort_of_ty p.A.param_ty with
               | Some (Smt.SData (_, args)) -> Hashtbl.replace measure_decl_args name args
               | _ -> ())
            | _ -> ())
         | [] -> ())
      | None -> ())
    shaped;
  let decl_args name = try Some (Hashtbl.find measure_decl_args name) with Not_found -> None in
  let translates allowed (name, _, arms) =
    List.for_all (fun arm -> arm_axiom ~allowed ?args:(decl_args name) name arm <> None) arms
  in
  let candidates = ref (List.map (fun (n, _, _) -> n) shaped) in
  let changed = ref true in
  while !changed do
    changed := false;
    List.iter
      (fun ((name, _, _) as s) ->
        if List.mem name !candidates && not (translates (fun m -> List.mem m !candidates) s)
        then begin
          candidates := List.filter (( <> ) name) !candidates;
          changed := true
        end)
      shaped
  done;
  let allowed m = List.mem m !candidates in
  let axiomatized = List.filter (fun (n, _, _) -> allowed n) shaped in
  List.iter
    (fun (name, adt, arms) ->
      Hashtbl.replace axiom_measures name adt;
      Hashtbl.replace axiom_measure_arms name arms)
    axiomatized;
  (* Diagnostic-only (see [measure_scalar_field_dep]): flag an axiomatised
     measure whose value reads a field that call-site reflection erases.  Runs
     over [axiomatized] only, so a measure that was never axiomatised in the
     first place keeps its existing symbolic-fallback behaviour and draws
     nothing new. *)
  Hashtbl.reset measure_scalar_field_dep;
  List.iter
    (fun (name, _, arms) ->
      let arm_reads_erased_field (ctor, vars, body) =
        let sorts = try Hashtbl.find ctor_field_sorts ctor with Not_found -> [] in
        if List.length vars <> List.length sorts then false
        else
          (* "Erased" is exactly [reflect_field]'s own condition, inverted: it
             RECURSES into a datatype field other than the opaque `Elem`, and
             mints a fresh constant for everything else. *)
          let erased =
            List.filter_map
              (fun (v, s) ->
                match s with Smt.SData (sub, _) when sub <> "Elem" -> None | _ -> Some v)
              (List.combine vars sorts)
          in
          body_is_bare_field_read erased body
      in
      if List.exists arm_reads_erased_field arms then
        Hashtbl.replace measure_scalar_field_dep name ())
    axiomatized;
  Hashtbl.reset measure_base_cases;
  List.iter
    (fun (name, _, arms) ->
      let bases =
        List.filter_map
          (fun (ctor, _vars, body) ->
            (* A base case arm has a concrete-integer body.  We do not guard on
               vars=[] because wildcard arms (e.g. Leaf(_)) now produce generated
               names (_w1, …) in vars — but an ELit body is always variable-free
               regardless of how many wildcards appear in the pattern. *)
            match body with
            | A.ELit (A.LitInt n, _) -> Some (ctor, n)
            | _ -> None)
          arms
      in
      if bases <> [] then Hashtbl.replace measure_base_cases name bases)
    axiomatized;
  global_instance_names := [];
  Hashtbl.reset measure_axioms_by_symbol;
  if axiomatized = [] then measure_preamble := ""
  else begin
    let buf = Buffer.create 256 in
    (* … the set sorts any set-valued measure needs (after `Elem` and the
       datatypes, before the declare-funs that mention them) … *)
    Hashtbl.reset measure_preamble_set_sorts;
    let set_elems =
      List.filter_map
        (fun (name, _, _) ->
          match Hashtbl.find_opt set_measure_elem name with
          | Some e -> Hashtbl.replace measure_preamble_set_sorts e (); Some e
          | None -> None)
        axiomatized
    in
    Buffer.add_string buf (Smt.set_sort_defs set_elems);
    (* Non-recursive measures become definitions ([measure_definition]); they
       get no declare-fun, no non-negativity or base-case axiom (all implied
       by the definition, and each of those is a quantifier too), and no
       recursion-equation axioms.  A definition mentions no measure, so it
       may sit anywhere after the datatypes.  Set-valued measures keep the
       axiomatised encoding: a definition's result sort is Int. *)
    let definitions =
      List.filter_map
        (fun (name, adt, arms) ->
          if is_set_measure name then None
          else
            let arg = Option.value (measure_arg_sort name) ~default:(adt_sort adt) in
            Option.map (fun d -> (name, d)) (measure_definition name arg arms))
        axiomatized
    in
    let defined name = List.mem_assoc name definitions in
    let all_axiomatized = axiomatized in
    let axiomatized_q = List.filter (fun (n, _, _) -> not (defined n)) axiomatized in
    List.iter (fun (_, d) -> Buffer.add_string buf (d ^ "\n")) definitions;
    let axiomatized = axiomatized_q in
    (* declare-funs first … *)
    List.iter
      (fun (name, adt, _) ->
        let result =
          match Hashtbl.find_opt set_measure_elem name with
          | Some e -> Smt.string_of_sort (Smt.SSet e)
          | None -> "Int"
        in
        let arg = match measure_arg_sort name with Some srt -> srt | None -> adt_sort adt in
        Buffer.add_string buf
          (Printf.sprintf "(declare-fun %s (%s) %s)\n" name (Smt.string_of_sort arg) result))
      axiomatized;
    (* … then non-negativity axioms … *)
    List.iter
      (fun (name, adt, _) ->
        if is_nonneg_measure name then
          add_measure_axiom name
            (Printf.sprintf "(assert (forall ((x %s)) (! (>= (%s x) 0) :pattern ((%s x)))))\n"
               (Smt.string_of_sort (Option.value (measure_arg_sort name) ~default:(adt_sort adt)))
               name name))
      axiomatized;
    (* … then base-case linking axioms: for a measure whose base-case arm is a
       concrete integer literal, link that constructor's tester directly to the
       measure's value.

       This closes the same gap that motivated `path_resolve_tester`'s
       `is_Nil(xs) <-> len(xs) = 0` translation (see the comment there), but
       for a general user `@[measure]` rather than the one built-in measure
       (`len` over the built-in `List`) that hack special-cases.  A match arm
       reachable only because an earlier sibling's tag was excluded carries a
       bare `((_ is Ctor) x)` fact about a FREE variable (pushed by [visit]'s
       `A.EMatch` case's arm-order-exclusion narrowing).  For a user measure
       that has no `path_resolve_tester`-style hardcoding, the ordinary
       recursion-equation axiom cannot pick that up: its trigger pattern is the
       CONSTRUCTED term `(name (Ctor v1 v2 …))`, which never E-matches against
       a tester over a free variable.  (A NULLARY base case is ALSO a ground
       fact via [arm_axiom]'s `vars = []` branch, so strictly it needs no
       axiom of its own here either — but the collection loop above does not
       filter on arity, so a nullary constructor with a literal body, e.g.
       `Nil -> 0`, gets one anyway.  That is redundant, not wrong: the two
       axioms agree, so the solver just has one extra fact to skip.  The case
       this axiom actually exists for is a base case whose constructor takes
       fields but whose body is still a plain literal, e.g. `Cons(_, _) -> 0`.)

       Confirmed empirically to be the whole fix needed for the `len`/`List`
       shape — no change to the arm-order-exclusion narrowing itself was
       required, since it already pushes the negative tag fact; the missing
       piece was only ever the axiom connecting a tester over a free variable
       to the measure's value, and for `len` specifically that connection is
       `path_resolve_tester`'s hardcoded translation, not this axiom.  This
       axiom's own effect is currently a no-op across the stdlib (a full sweep
       before/after showed a byte-identical `--refine-report` on all 112
       modules — no proof gained, no proof lost); it exists to close the
       general case for the next user-defined measure that hits this shape. *)
    List.iter
      (fun (name, adt, _) ->
        match Hashtbl.find_opt measure_base_cases name with
        | None -> ()
        | Some bases ->
          List.iter
            (fun (ctor, n) ->
              add_measure_axiom name
                (let srt = Option.value (measure_arg_sort name) ~default:(adt_sort adt) in
                 let tester =
                   match srt with
                   | Smt.SData (_, _ :: _) ->
                     let k = List.length (try Hashtbl.find ctor_field_sorts_poly ctor with Not_found -> []) in
                     Smt.tester_at ctor srt k "x"
                   | _ -> Printf.sprintf "((_ is %s) x)" ctor
                 in
                 Printf.sprintf
                   "(assert (forall ((x %s)) (! (=> %s (= (%s x) %d)) :pattern ((%s x)))))\n"
                   (Smt.string_of_sort srt) tester name n name))
            bases)
      axiomatized;
    (* … then the recursion-equation axioms. *)
    arm_instance_requests := [];
    arm_list_requests := [];
    List.iter
      (fun (name, _, arms) ->
        List.iter
          (fun arm ->
            match arm_axiom ~allowed ?args:(decl_args name) name arm with
            | Some s -> add_measure_axiom name (s ^ "\n")
            | None -> ())
          arms)
      axiomatized;
    (* A measure body applying another measure at a non-declared instance
       needs that instance declared before any axiom mentions it. *)
    let requested = !arm_instance_requests in
    let text, names, instance_sorts = instance_measure_text ~axiom_sink:add_measure_axiom requested in
    (* The list instances an arm's `elts(field)` names (a HAMT collision
       bucket), declared here with the measures; their quantified axioms are
       filed by symbol like every other measure's. *)
    let lists = List.sort_uniq compare !arm_list_requests in
    List.iter
      (fun (iname, args) ->
        let d, ax = list_elts_decl_and_axioms iname args in
        Buffer.add_string buf d;
        add_measure_axiom iname ax)
      lists;
    global_instance_names := names @ List.map fst lists;
    let instance_sorts = instance_sorts @ List.map (fun (_, a) -> Smt.SData (list_adt, a)) lists in
    Buffer.add_string buf text;
    let covered = adt_closure (List.map (fun (_, adt, _) -> adt) all_axiomatized) in
    (* The instances measures are declared at, beyond the `Elem` ones. *)
    let extra =
      List.filter_map (fun (name, _, _) -> measure_arg_sort name) all_axiomatized @ instance_sorts
    in
    let dts = datatype_decls ~extra covered in
    measure_preamble := "(declare-sort Elem 0)\n" ^ dts ^ "\n" ^ Buffer.contents buf;
    (* Datatype names AND instance names: the record preamble skips both. *)
    Hashtbl.reset measure_preamble_sorts;
    List.iter (fun s -> Hashtbl.replace measure_preamble_sorts s ()) covered;
    List.iter (fun s -> Hashtbl.replace measure_preamble_sorts s ()) (datatype_decl_names ~extra covered)
  end

(* The built-in ADTs, modelled so user measures and constructor testers over
   them work exactly like over user ADTs.  `List(a)` = `Nil | Cons(a, List(a))`
   with the element opaque (`Elem`) and the tail recursive.  `Option(a)` and
   `Result(a, e)` have no `type` declaration anywhere — not in the stdlib
   either; they are pre-registered by the typechecker (see [builtin_ctors] in
   typecheck.ml), so the refinement checker must seed them the same way or
   `is_Some` would name nothing.  Payloads are opaque (`Elem`): a constructor
   tester cares about the tag, not the contents.  Seeded before user types so a
   user-defined `List`/`Option` (unusual) still overrides. *)
let register_builtin_adts () : unit =
  let list = adt_sort_name "List" and option = adt_sort_name "Option"
  and result = adt_sort_name "Result" in
  List.iter
    (fun n ->
      let bare = "M_" ^ n in
      Hashtbl.replace adt_decl_paths bare
        ((builtin_path, bare) :: (try Hashtbl.find adt_decl_paths bare with Not_found -> [])))
    seeded_builtin_names;
  Hashtbl.reset stdlib_declared;
  adt_ctors_replace list [ "Nil"; "Cons" ];
  Hashtbl.replace adt_arity list 1;
  set_ctor_fields list "Nil" [];
  set_ctor_fields list "Cons" [ Smt.SParam 0; Smt.SData (list, [ Smt.SParam 0 ]) ];
  adt_ctors_replace option [ "None"; "Some" ];
  Hashtbl.replace adt_arity option 1;
  set_ctor_fields option "None" [];
  set_ctor_fields option "Some" [ Smt.SParam 0 ];
  adt_ctors_replace result [ "Ok"; "Err" ];
  Hashtbl.replace adt_arity result 2;
  set_ctor_fields result "Ok" [ Smt.SParam 0 ];
  set_ctor_fields result "Err" [ Smt.SParam 1 ];
  Hashtbl.replace ctor_param_fields "Nil" [];
  Hashtbl.replace ctor_param_fields "Cons" [ Param 0; Self ];
  Hashtbl.replace ctor_param_fields "None" [];
  Hashtbl.replace ctor_param_fields "Some" [ Param 0 ];
  Hashtbl.replace ctor_param_fields "Ok" [ Param 0 ];
  Hashtbl.replace ctor_param_fields "Err" [ Param 1 ]



(* =================================================================
   Sort resolution for a finished query
   (specs/plans/set-refinements-strengthening-plan.md step 1.3)
   ================================================================= *)

(* ── Every sort in a query, inferred together ─────────────────────────────
   Producers build terms before anyone knows what every sort is: a set's
   element (`empty`, `elts$xs`), a parametric datatype's instance (a constant
   declared at `(M_List Elem)` that a literal `Cons(1, Nil)` pins to `Int`),
   and the opaque payload constant a reflection mints for a field.  z3 needs
   all of them spelled out, and one symbol at two sorts is the `(error …)`
   this subsystem guards hardest against.  So once a query's declarations are
   final, this pass UNIFIES them.

   The inference sorts are HM-style: an [`Elem`] anywhere a sort is read, and
   the placeholder set element, is a fresh VARIABLE — "not known yet", which
   is all `Elem` ever meant at a leaf.  Literals, scalar declarations, `$Str`
   constants and constructor arities pin variables; equalities, set
   operators, constructor fields, selectors and measure arguments make sorts
   agree.  A variable nothing pins becomes `Elem` again, so a query whose
   sorts were already consistent renders byte-for-byte as before.  A
   contradiction is [None], recorded by the caller as a [Sort_conflict] skip;
   before this pass the same query reached z3 and was rejected.

   Node identity: a constructor term, a `SetEmpty` and a `SetSng` each get
   their sort from a slot allocated during the inference traversal; the
   rewrite replays the traversal in the same explicit left-to-right order. *)
type isort =
  | IVar of int
  | IInt
  | IBool
  | IFloat
  | INamed of string * isort list
  | ISet of isort
  | IMultiset of isort

(* An axiom-measure application resolved at a non-`Elem` instance, renamed in
   the rewritten query; the caller attaches that instance's declarations. *)
type measure_instance = { mi_name : string; mi_measure : string; mi_adt : string; mi_args : Smt.sort list }

(* Infer before rewriting. A constructor tester on a polymorphic call needs
   the operand's sort alone, without letting the tester constrain it or
   registering speculative instances in the query. *)
let infer_sorts ~formula (decls : (string * Smt.sort) list) (goal : Smt.term)
    (assumptions : Smt.term list) =
  let rec bounded_logic = function
    | Smt.Quant _ | Smt.App (("$nth" | "$multiset"), _)
    | Smt.MultisetCount _ | Smt.MultisetAdd _ | Smt.MultisetSum _ -> true
    | t -> List.exists bounded_logic (Smt.children t) in
  let logical = List.exists bounded_logic (goal :: assumptions) in
  let bind : (int, isort) Hashtbl.t = Hashtbl.create 32 in
  let next = ref 0 in
  let fresh () = let i = !next in incr next; IVar i in
  let conflict = ref false in
  let rec repr t =
    match t with
    | IVar i -> (match Hashtbl.find_opt bind i with Some u -> let r = repr u in Hashtbl.replace bind i r; r | None -> t)
    | _ -> t
  in
  let rec occurs i t =
    match repr t with
    | IVar j -> i = j
    | INamed (_, xs) -> List.exists (occurs i) xs
    | ISet e | IMultiset e -> occurs i e
    | _ -> false
  in
  let rec unify a b =
    match repr a, repr b with
    | IVar i, IVar j when i = j -> ()
    | IVar i, t | t, IVar i -> if occurs i t then conflict := true else Hashtbl.replace bind i t
    | IInt, IInt | IBool, IBool | IFloat, IFloat -> ()
    | INamed (n, xs), INamed (m, ys) when n = m && List.length xs = List.length ys ->
      List.iter2 unify xs ys
    | ISet x, ISet y | IMultiset x, IMultiset y -> unify x y
    | _ -> conflict := true
  in
  (* [params]: the inference sorts standing for a datatype's type parameters. *)
  let rec of_sort ?(params = [||]) (s : Smt.sort) : isort =
    match s with
    | Smt.SInt -> IInt
    | Smt.SBool -> IBool
    | Smt.SFloat -> IFloat
    | Smt.SData (("Elem" | "?"), []) -> fresh ()
    | Smt.SData (n, args) -> INamed (n, List.map (of_sort ~params) args)
    | Smt.SParam i -> if i < Array.length params then params.(i) else fresh ()
    | Smt.SSet e -> ISet (of_sort ~params e)
    | Smt.SMultiset e -> IMultiset (of_sort ~params e)
  in
  (* Stage 2 only: the sort an unconstrained type parameter takes (below). *)
  let default_param : Smt.sort ref = ref (Smt.sdata "Elem") in
  let rec to_sort (t : isort) : Smt.sort =
    match repr t with
    | IVar _ -> !default_param
    | IInt -> Smt.SInt
    | IBool -> Smt.SBool
    | IFloat -> Smt.SFloat
    | INamed (n, xs) -> Smt.SData (n, List.map to_sort xs)
    | ISet e -> Smt.SSet (to_sort e)
    | IMultiset e -> Smt.SMultiset (to_sort e)
  in
  (* One inference sort per declared name; a name declared twice unifies. *)
  let const_sort : (string, isort) Hashtbl.t = Hashtbl.create 16 in
  List.iter
    (fun (n, s) ->
      let t = of_sort s in
      match Hashtbl.find_opt const_sort n with
      | Some u -> unify u t
      | None -> Hashtbl.replace const_sort n t)
    decls;
  let sort_of_const c =
    match Hashtbl.find_opt const_sort c with
    | Some t -> t
    | None -> let t = fresh () in Hashtbl.replace const_sort c t; t
  in
  let fresh_instance (adt : string) : isort array * isort =
    let n = try Hashtbl.find adt_arity adt with Not_found -> 0 in
    let params = Array.init n (fun _ -> fresh ()) in
    (params, INamed (adt, Array.to_list params))
  in
  let field_sorts (ctor : string) (params : isort array) : isort list =
    List.map (of_sort ~params) (try Hashtbl.find ctor_field_sorts_poly ctor with Not_found -> [])
  in
  (* `<Ctor>_<i>`: the constructor and field index, when [f] is a selector. *)
  let selector (f : string) : (string * int) option =
    match String.rindex_opt f '_' with
    | None -> None
    | Some i ->
      let ctor = String.sub f 0 i and idx = String.sub f (i + 1) (String.length f - i - 1) in
      if idx <> "" && String.for_all (fun c -> c >= '0' && c <= '9') idx
         && Hashtbl.mem ctor_field_sorts_poly ctor
      then Option.map (fun k -> (ctor, k)) (int_of_string_opt idx)
      else None
  in
  (* Slots, in traversal order: a constructor's instance, a set node's element,
     an axiom-measure application's argument instance. *)
  let slots : isort list ref = ref [] in
  let slot t = slots := t :: !slots in
  let rec infer (t : Smt.term) : isort =
    match t with
    | Smt.Quant (_, n, sort, g, b) ->
      let old = Hashtbl.find_opt const_sort n in
      let v = of_sort sort in
      Hashtbl.replace const_sort n v;
      slot v;
      unify (infer g) IBool;
      unify (infer b) IBool;
      (match old with None -> Hashtbl.remove const_sort n | Some t -> Hashtbl.replace const_sort n t);
      IBool
    | Smt.Const c -> sort_of_const c
    | Smt.IntLit _ -> IInt
    | Smt.BoolLit _ -> IBool
    | Smt.FloatLit _ -> IFloat
    | Smt.Add (a, b) | Smt.Sub (a, b) | Smt.Mul (a, b) | Smt.Div (a, b) | Smt.Mod (a, b) ->
      let ta = infer a in
      let tb = infer b in
      unify ta IInt; unify tb IInt; IInt
    (* Traversal order c, a, b — [rewrite] below pops slots in the same order. *)
    | Smt.Ite (c, a, b) ->
      unify (infer c) IBool;
      let ta = infer a in
      let tb = infer b in
      unify ta tb; ta
    | Smt.MulLit (_, a) | Smt.DivLit (a, _) | Smt.ModLit (a, _) | Smt.Neg a ->
      unify (infer a) IInt; IInt
    | Smt.Not a -> let s = infer a in if logical then unify s IBool; IBool
    | Smt.And (a, b) | Smt.Or (a, b) | Smt.Implies (a, b) ->
      let sa = infer a in
      let sb = infer b in
      if logical then (unify sa IBool; unify sb IBool);
      IBool
    | Smt.Lt (a, b) | Smt.Le (a, b) | Smt.Gt (a, b) | Smt.Ge (a, b) ->
      let ta = infer a in
      let tb = infer b in
      unify ta tb;
      (match repr ta with IMultiset _ -> conflict := true | _ -> ());
      IBool
    | Smt.Eq (a, b) | Smt.Ne (a, b)
    | Smt.FpEq (a, b) | Smt.FpLt (a, b) | Smt.FpLe (a, b) | Smt.FpGt (a, b) | Smt.FpGe (a, b) ->
      let ta = infer a in
      let tb = infer b in
      unify ta tb; IBool
    | Smt.FpNaN a | Smt.FpInf a -> ignore (infer a); IBool
    | Smt.Ctor (c, srt, args) ->
      let inst =
        match srt with
        | Smt.SData (adt, _) ->
          let params, it = fresh_instance adt in
          unify it (of_sort srt);
          let fs = field_sorts c params in
          if List.length fs = List.length args then
            List.iter2 (fun f a -> let ta = infer a in unify f ta) fs args
          else begin List.iter (fun a -> ignore (infer a)) args; conflict := true end;
          it
        | _ -> List.iter (fun a -> ignore (infer a)) args; fresh ()
      in
      slot inst; inst
    | Smt.IsCtor (c, a) | Smt.IsCtorAt (c, _, _, a) ->
      let ta = infer a in
      (match adt_of_ctor c with
       | Some adt -> let _, it = fresh_instance adt in unify ta it; slot it
       | None -> slot (fresh ()));
      IBool
    | Smt.App (f, [ a ]) when f = strlen_fn ->
      unify (infer a) (INamed (str_sort, [])); IInt
    | Smt.App (f, args) when is_abs_sym f -> List.iter (fun a -> ignore (infer a)) args; IBool
    | Smt.App (m, [a; i]) when m = list_nth_measure ->
      let params, it = fresh_instance list_adt in
      unify (infer a) it;
      unify (infer i) IInt;
      slot it;
      if Array.length params > 0 then params.(0) else fresh ()
    | Smt.App (m, [ a ]) when is_list_structure_measure m ->
      let params, it = fresh_instance list_adt in
      unify (infer a) it;
      slot it;
      if m = list_len_measure then IInt
      else
        let elem = if Array.length params > 0 then params.(0) else fresh () in
        if m = list_multiset_measure then IMultiset elem else ISet elem
    | Smt.App (m, [ a ]) when Hashtbl.mem axiom_measures m ->
      (* The measure's declared instance: a concrete argument pins, an `Elem`
         one is open, so a generic measure applies at any instance. *)
      let it =
        match measure_arg_sort m with
        | Some srt -> of_sort srt
        | None -> snd (fresh_instance (Hashtbl.find axiom_measures m))
      in
      unify (infer a) it;
      slot it;
      (* A set measure's result is its DECLARED set sort: `Set(Elem)` names
         the opaque sort itself, not an open element, because the measure's
         `declare-fun` is fixed at it.  Reading it as a variable let a guessed
         `Int` element unify with it and produced a query z3 rejects.

         P3 exception: when [set_measure_elem_param] recorded WHICH of the
         argument ADT's own type parameters the element is (`Tree(a)`'s `a`,
         param 0), reuse THAT SAME inference variable from [it] instead of
         the fixed name — it is already unified with the argument's own
         instance above, so a `Tree(Int)` argument here makes this
         application's result `Set(Int)` by the ordinary unification the
         opaque case forgoes, not a name z3 can never resolve to one. *)
      (match Hashtbl.find_opt set_measure_elem m with
       | Some (Smt.SData ("Elem", [])) -> (
         match Hashtbl.find_opt set_measure_elem_param m, it with
         | Some i, INamed (_, params) when i < List.length params -> ISet (List.nth params i)
         | _ -> ISet (INamed ("Elem", [])))
       | Some e -> ISet (of_sort e)
       | None -> IInt)
    | Smt.App (m, args) when Hashtbl.mem set_measure_elem m ->
      List.iter (fun a -> ignore (infer a)) args;
      (match Hashtbl.find set_measure_elem m with
       | Smt.SData ("Elem", []) -> ISet (INamed ("Elem", []))
       | e -> ISet (of_sort e))
    | Smt.App (f, [ a ]) when selector f <> None ->
      let ctor, k = Option.get (selector f) in
      (match adt_of_ctor ctor with
       | Some adt ->
         let params, it = fresh_instance adt in
         unify (infer a) it;
         (match List.nth_opt (field_sorts ctor params) k with Some fs -> fs | None -> fresh ())
       | None -> ignore (infer a); fresh ())
    (* A reflected function (reflection §3.1-§3.3): its arguments unify with
       its signature at a fresh instance, one slot per type variable, after
       the arguments ([rewrite] pops them in the same order). *)
    | Smt.App (f, args) when Reflect_state.sig_of f <> None ->
      let fs = Option.get (Reflect_state.sig_of f) in
      let params = Array.init fs.Reflect_state.fs_nvars (fun _ -> fresh ()) in
      if List.length args = List.length fs.Reflect_state.fs_params then
        List.iter2 (fun p a -> let ta = infer a in unify (of_sort ~params p) ta) fs.Reflect_state.fs_params args
      else begin List.iter (fun a -> ignore (infer a)) args; conflict := true end;
      Array.iter slot params;
      of_sort ~params fs.Reflect_state.fs_ret
    | Smt.App (_, args) -> List.iter (fun a -> ignore (infer a)) args; fresh ()
    | Smt.SetEmpty e -> let v = of_sort e in slot v; ISet v
    | Smt.SetSng (e, x) ->
      let v = of_sort e in
      slot v;
      unify v (infer x);
      ISet v
    | Smt.SetMem (x, st) ->
      let ts = infer st in
      let tx = infer x in
      unify ts (ISet tx); IBool
    | Smt.SetUnion (a, b) | Smt.SetInter (a, b) | Smt.SetDiff (a, b) ->
      let ta = infer a in
      let tb = infer b in
      let v = fresh () in
      unify ta (ISet v); unify tb (ISet v); ISet v
    | Smt.SetSub (a, b) ->
      let ta = infer a in
      let tb = infer b in
      let v = fresh () in
      unify ta (ISet v); unify tb (ISet v); IBool
    (* The element slot is allocated AFTER the operand, and the rewrite pops
       it after rewriting the operand. *)
    | Smt.SetCard (_, a) ->
      let v = fresh () in
      unify (infer a) (ISet v);
      slot v;
      IInt
    | Smt.MultisetCount (bag, x) | Smt.MultisetAdd (bag, x) ->
      let tb = infer bag in
      let tx = infer x in
      let bag_sort = IMultiset tx in
      unify tb bag_sort;
      (match t with Smt.MultisetCount _ -> IInt | _ -> bag_sort)
    | Smt.MultisetSum (a, b) ->
      let ta = infer a in
      let tb = infer b in
      let bag_sort = IMultiset (fresh ()) in
      unify ta bag_sort;
      unify tb bag_sort;
      bag_sort
  in
  let goal_sort = infer goal in
  if formula && logical then unify goal_sort IBool;
  List.iter (fun a -> ignore (infer a)) assumptions;
  if !conflict then None
  else
  let rewrite_query () =
    (* Stage 2 (reflection design §4.6): a fact with no element in it, such
       as a proved `assert rev(Nil) == Nil`, leaves its instance's type
       parameter unconstrained, which would put it at `Elem` while the goal
       is at `Int`, and the two never meet.  Such a fact is parametric (no
       element operation pins its sort), so it holds at whichever sort the
       query's other instances use; when they all use `Int`, the
       unconstrained parameters take it.  Stage 1 keeps `Elem`. *)
    if !Reflect_state.arm_on then begin
      let found = ref [] in
      let note t = match repr t with IInt | IBool | IFloat as c -> if not (List.mem c !found) then found := c :: !found | _ -> () in
      List.iter
        (fun t -> match repr t with INamed (_, xs) -> List.iter note xs | t -> note t)
        !slots;
      (* Only an infinite domain: a quantifier-free fact over an
         uninterpreted sort keeps its truth at `Int`, but `Bool` has two
         values, so a goal like `x == y || y == z || x == z` would hold
         there and not in general (soundness review). *)
      match !found with
      | [ IInt ] -> default_param := Smt.SInt
      | _ -> ()
    end;
    let queue = ref (List.rev !slots) in
    let pop () = match !queue with t :: rest -> queue := rest; t | [] -> fresh () in
    let instances = ref [] in
    let rec rewrite (t : Smt.term) : Smt.term =
      match t with
      | Smt.Quant (q, n, _, g, b) ->
        let sort = to_sort (pop ()) in
        let g = rewrite g in
        Smt.Quant (q, n, sort, g, rewrite b)
      | Smt.Const _ | Smt.IntLit _ | Smt.BoolLit _ | Smt.FloatLit _ -> t
      | Smt.Add (a, b) -> let a' = rewrite a in Smt.Add (a', rewrite b)
      | Smt.Sub (a, b) -> let a' = rewrite a in Smt.Sub (a', rewrite b)
      | Smt.Mul (a, b) -> let a' = rewrite a in Smt.Mul (a', rewrite b)
      | Smt.MulLit (k, a) -> Smt.MulLit (k, rewrite a)
      | Smt.DivLit (a, k) -> Smt.DivLit (rewrite a, k)
      | Smt.ModLit (a, k) -> Smt.ModLit (rewrite a, k)
      | Smt.Div (a, b) -> let a' = rewrite a in Smt.Div (a', rewrite b)
      | Smt.Mod (a, b) -> let a' = rewrite a in Smt.Mod (a', rewrite b)
      | Smt.Ite (c, a, b) ->
        let c' = rewrite c in
        let a' = rewrite a in
        Smt.Ite (c', a', rewrite b)
      | Smt.Neg a -> Smt.Neg (rewrite a)
      | Smt.Not a -> Smt.Not (rewrite a)
      | Smt.And (a, b) -> let a' = rewrite a in Smt.And (a', rewrite b)
      | Smt.Or (a, b) -> let a' = rewrite a in Smt.Or (a', rewrite b)
      | Smt.Implies (a, b) -> let a' = rewrite a in Smt.Implies (a', rewrite b)
      | Smt.Eq (a, b) -> let a' = rewrite a in Smt.Eq (a', rewrite b)
      | Smt.Ne (a, b) -> let a' = rewrite a in Smt.Ne (a', rewrite b)
      | Smt.Lt (a, b) -> let a' = rewrite a in Smt.Lt (a', rewrite b)
      | Smt.Le (a, b) -> let a' = rewrite a in Smt.Le (a', rewrite b)
      | Smt.Gt (a, b) -> let a' = rewrite a in Smt.Gt (a', rewrite b)
      | Smt.Ge (a, b) -> let a' = rewrite a in Smt.Ge (a', rewrite b)
      | Smt.FpEq (a, b) -> let a' = rewrite a in Smt.FpEq (a', rewrite b)
      | Smt.FpLt (a, b) -> let a' = rewrite a in Smt.FpLt (a', rewrite b)
      | Smt.FpLe (a, b) -> let a' = rewrite a in Smt.FpLe (a', rewrite b)
      | Smt.FpGt (a, b) -> let a' = rewrite a in Smt.FpGt (a', rewrite b)
      | Smt.FpGe (a, b) -> let a' = rewrite a in Smt.FpGe (a', rewrite b)
      | Smt.FpNaN a -> Smt.FpNaN (rewrite a)
      | Smt.FpInf a -> Smt.FpInf (rewrite a)
      | Smt.Ctor (c, srt, args) ->
        let args' = List.map rewrite args in
        let inst = pop () in
        (match srt with
         | Smt.SData _ -> Smt.Ctor (c, to_sort inst, args')
         | _ -> Smt.Ctor (c, srt, args'))
      | Smt.IsCtor (c, a) | Smt.IsCtorAt (c, _, _, a) ->
        let a' = rewrite a in
        let inst = to_sort (pop ()) in
        (* At a parametric instance the tester needs its instance spelled out
           (see [Smt.IsCtorAt]); a monomorphic datatype keeps `(_ is C)`. *)
        (match inst with
         | Smt.SData (_, _ :: _) ->
           let n = List.length (try Hashtbl.find ctor_field_sorts_poly c with Not_found -> []) in
           Smt.IsCtorAt (c, inst, n, a')
         | _ -> Smt.IsCtor (c, a'))
      | Smt.App (f, [ a ]) when f = strlen_fn -> Smt.App (f, [ rewrite a ])
      | Smt.App (m, [a; i]) when m = list_nth_measure ->
        let a = rewrite a in
        let i = rewrite i in
        let args = match to_sort (pop ()) with Smt.SData (_, args) -> args | _ -> [] in
        let name = measure_instance_name m list_adt args in
        if not (List.exists (fun inst -> inst.mi_name = name) !instances) then
          instances := {mi_name = name; mi_measure = m; mi_adt = list_adt; mi_args = args} :: !instances;
        Smt.App (name, [a; i])
      | Smt.App (m, [ a ]) when is_list_structure_measure m ->
        let a' = rewrite a in
        let args = match to_sort (pop ()) with Smt.SData (_, args) -> args | _ -> [] in
        let name = measure_instance_name m list_adt args in
        if not (List.exists (fun i -> i.mi_name = name) !instances) then
          instances := { mi_name = name; mi_measure = m; mi_adt = list_adt; mi_args = args } :: !instances;
        Smt.App (name, [ a' ])
      | Smt.App (m, [ a ]) when Hashtbl.mem axiom_measures m ->
        let a' = rewrite a in
        let inst = to_sort (pop ()) in
        let decl = try Hashtbl.find measure_decl_args m with Not_found -> [] in
        (match inst with
         (* A set-valued measure whose element is opaque (`Set(a)` over
            `Tree(a)`) has no instance with a concrete element UNLESS
            [set_measure_elem_param] recorded which of the argument ADT's
            own parameters `a` is (P3) — in which case the branch below
            resolves it from [args] itself ([instance_measure_text] and
            [arm_axiom] read the same table for the `declare-fun` and its
            axioms), and this is exactly the ordinary "measure at a fresh
            instance" case just below.  Only genuinely UNRESOLVABLE opaque
            elements (no recorded parameter at all) still give up: the
            axioms would otherwise state `Set(Elem)` results for a
            `Tree(Int)` argument, which z3 rejects.  The query is then a
            sort conflict, a skip, rather than a z3 rejection
            (specs/todos/2026-09-15-generic-set-measure-instances.md). *)
         | Smt.SData (_, args)
           when args <> decl && List.exists (fun x -> x <> Smt.sdata "Elem") args
                && Hashtbl.find_opt set_measure_elem m = Some (Smt.sdata "Elem")
                && Hashtbl.find_opt set_measure_elem_param m = None ->
           raise Exit
         | Smt.SData (adt, args) when args <> decl && List.exists (fun x -> x <> Smt.sdata "Elem") args ->
           let name = measure_instance_name m adt args in
           if not (List.exists (fun i -> i.mi_name = name) !instances) then
             instances := { mi_name = name; mi_measure = m; mi_adt = adt; mi_args = args } :: !instances;
           Smt.App (name, [ a' ])
         | _ -> Smt.App (m, [ a' ]))
      | Smt.App (f, args) when Reflect_state.sig_of f <> None ->
        let fs = Option.get (Reflect_state.sig_of f) in
        let args' = List.map rewrite args in
        let inst = List.init fs.Reflect_state.fs_nvars (fun _ -> to_sort (pop ())) in
        let ps = List.map (Smt.instantiate inst) fs.Reflect_state.fs_params in
        let ret = Smt.instantiate inst fs.Reflect_state.fs_ret in
        (* One symbol per sort instance (§3.1); a monomorphic function keeps
           its base name.  The name is a fixed string, so the VC text is the
           same in every run. *)
        let name =
          if inst = [] then f else Reflect_state.instance_name f (String.concat "," (List.map Smt.set_elem_tag inst))
        in
        Hashtbl.replace Reflect_state.instances name (ps, ret);
        Hashtbl.replace Reflect_state.instance_base name f;
        Smt.App (name, args')
      | Smt.App (f, args) -> Smt.App (f, List.map rewrite args)
      | Smt.SetEmpty _ -> Smt.SetEmpty (to_sort (pop ()))
      | Smt.SetSng (_, x) -> let e = to_sort (pop ()) in Smt.SetSng (e, rewrite x)
      | Smt.SetMem (x, st) -> let st' = rewrite st in Smt.SetMem (rewrite x, st')
      | Smt.SetUnion (a, b) -> let a' = rewrite a in Smt.SetUnion (a', rewrite b)
      | Smt.SetInter (a, b) -> let a' = rewrite a in Smt.SetInter (a', rewrite b)
      | Smt.SetDiff (a, b) -> let a' = rewrite a in Smt.SetDiff (a', rewrite b)
      | Smt.SetSub (a, b) -> let a' = rewrite a in Smt.SetSub (a', rewrite b)
      | Smt.SetCard (_, a) -> let a' = rewrite a in Smt.SetCard (to_sort (pop ()), a')
      | Smt.MultisetCount (a, b) -> let a' = rewrite a in Smt.MultisetCount (a', rewrite b)
      | Smt.MultisetAdd (a, b) -> let a' = rewrite a in Smt.MultisetAdd (a', rewrite b)
      | Smt.MultisetSum (a, b) -> let a' = rewrite a in Smt.MultisetSum (a', rewrite b)
    in
    (* The rewrite must visit slots in exactly the order [infer] allocated
       them: children before the node for [Ctor], [SetSng] and measure
       applications; the node itself first for nothing.  [infer] allocates a
       constructor's slot AFTER its arguments and a [SetSng]'s BEFORE its
       element, and the rewrite mirrors each. *)
    match
      let goal' = rewrite goal in
      let assumptions' = List.map rewrite assumptions in
      (goal', assumptions')
    with
    | exception Exit -> None
    | goal', assumptions' ->
    let decls' = List.map (fun (n, _) -> (n, to_sort (sort_of_const n))) decls in
    (* Stage 2 may declare one name at two sorts that unified to one: emit it
       once (z3 rejects a second declaration). *)
    let decls' =
      if not !Reflect_state.arm_on then decls'
      else List.fold_left (fun acc (n, s) -> if List.mem_assoc n acc then acc else acc @ [ (n, s) ]) [] decls'
    in
    Some (decls', goal', assumptions', List.rev !instances)
  in
  Some (to_sort goal_sort, rewrite_query)

let resolve_sorts_exact decls goal assumptions =
  Option.bind (infer_sorts ~formula:true decls goal assumptions) (fun (_, rewrite) -> rewrite ())

let reflected_result_sort decls term =
  Option.map fst (infer_sorts ~formula:false decls term [])

(* Every sort a term carries explicitly: constructor and tester instances and
   set element sorts. *)
let rec term_sorts (acc : Smt.sort list) (t : Smt.term) : Smt.sort list =
  match t with
  | Smt.Quant (_, _, sort, g, b) -> term_sorts (term_sorts (sort :: acc) g) b
  | Smt.Const _ | Smt.IntLit _ | Smt.BoolLit _ | Smt.FloatLit _ -> acc
  | Smt.App (_, args) -> List.fold_left term_sorts acc args
  | Smt.Ctor (_, s, args) -> List.fold_left term_sorts (s :: acc) args
  | Smt.IsCtor (_, a) -> term_sorts acc a
  | Smt.IsCtorAt (_, s, _, a) -> term_sorts (s :: acc) a
  | Smt.SetEmpty e -> e :: acc
  | Smt.SetSng (e, a) -> term_sorts (e :: acc) a
  | Smt.MulLit (_, a) | Smt.DivLit (a, _) | Smt.ModLit (a, _) | Smt.Neg a | Smt.Not a ->
    term_sorts acc a
  | Smt.Ite (c, a, b) -> term_sorts (term_sorts (term_sorts acc c) a) b
  | Smt.Add (a, b) | Smt.Sub (a, b) | Smt.Mul (a, b) | Smt.Div (a, b) | Smt.Mod (a, b)
  | Smt.And (a, b) | Smt.Or (a, b)
  | Smt.Implies (a, b) | Smt.Eq (a, b) | Smt.Ne (a, b) | Smt.Lt (a, b) | Smt.Le (a, b)
  | Smt.Gt (a, b) | Smt.Ge (a, b) | Smt.FpEq (a, b) | Smt.FpLt (a, b) | Smt.FpLe (a, b)
  | Smt.FpGt (a, b) | Smt.FpGe (a, b) | Smt.SetMem (a, b) | Smt.SetUnion (a, b)
  | Smt.SetInter (a, b) | Smt.SetDiff (a, b) | Smt.SetSub (a, b)
  | Smt.MultisetCount (a, b) | Smt.MultisetAdd (a, b) | Smt.MultisetSum (a, b) ->
    term_sorts (term_sorts acc a) b
  | Smt.FpNaN a | Smt.FpInf a -> term_sorts acc a
  | Smt.SetCard (e, a) -> term_sorts (e :: acc) a

(* The element sorts [query_instance_preamble]'s own `mis` need `MSet$<elem>`
   DEFINED for (P3, 2026-09-15): a generic set-valued `@[measure]` instanced
   at a concrete ADT argument (`tree_elts` over `Tree(Int)`) needs
   `(define-sort MSet$Int () (Array Int Bool))` in the query preamble, but
   that need never shows up as a structural [Smt.SSet] node anywhere in the
   [Smt.vc] a caller's [set_preamble] call inspects — the instance's
   `MSet$Int`-sorted `declare-fun`/axioms are opaque SMT-LIB TEXT
   ([instance_measure_text]'s own output), not a typed [Smt.term].
   [query_instance_preamble] itself is the only caller (see its own
   [set_defs]): it emits this text BEFORE the instance text that uses it,
   since SMT-LIB has no forward declarations — appending it afterwards
   (an earlier attempt, via [set_preamble]) produced valid-looking but
   WRONGLY ORDERED text that z3 still rejected. *)
let measure_instance_set_elems (mis : measure_instance list) : Smt.sort list =
  List.filter_map
    (fun mi ->
      if is_list_structure_measure mi.mi_measure then None
      else if Hashtbl.mem set_measure_elem mi.mi_measure then
        set_measure_elem_at mi.mi_measure mi.mi_args
      else None)
    mis

(* The declarations a query finished by [resolve_sorts] needs beyond
   [declared], the preamble text it is sent with: the datatype instances it
   mentions (a parameter at `Tree(Int)` names `M_Tree$Int`, which no module
   preamble declares), then, when [measures], the measures [mis] renamed to
   instances.  An instance counts as declared when [declared] contains its
   `(Name 0)` sort declaration; every preamble declares a closed set of
   instances, so skipping them never strands a dependency. *)
let query_instance_preamble ~(declared : string) ~(measures : bool)
    (decls : (string * Smt.sort) list) (goal : Smt.term) (assumptions : Smt.term list)
    (mis : measure_instance list) : string =
  let list_mis, user_mis = List.partition (fun mi -> is_list_structure_measure mi.mi_measure) mis in
  let mtext, _, msorts =
    if measures && user_mis <> [] then
      instance_measure_text ~skip:!global_instance_names
        (List.map (fun mi -> (mi.mi_name, mi.mi_measure, mi.mi_adt, mi.mi_args)) user_mis)
    else ("", [], [])
  in
  (* The built-in list measures need no measure preamble, so they are declared
     whether or not [measures] is set. *)
  let list_mis =
    if measures then List.filter (fun mi -> not (List.mem mi.mi_name !global_instance_names)) list_mis
    else list_mis
  in
  let ltext =
    String.concat "" (List.map (fun mi -> list_measure_text mi.mi_name mi.mi_measure mi.mi_args) list_mis)
  in
  let msorts = msorts @ List.map (fun mi -> Smt.SData (list_adt, mi.mi_args)) list_mis in
  (* Reflected logic symbols the query applies (reflection §3.1): their
     argument and result sorts join the datatype closure, and each gets one
     `declare-fun` after it.  Empty for every query without one, so no other
     query's text moves. *)
  let rapps =
    let acc = ref [] in
    let rec walk (t : Smt.term) =
      (match t with
       | Smt.App (f, _) when Reflect_state.is_instance f && not (List.mem_assoc f !acc) ->
         acc := (f, Hashtbl.find Reflect_state.instances f) :: !acc
       | _ -> ());
      List.iter walk (Smt.children t)
    in
    List.iter walk (goal :: assumptions);
    List.sort compare !acc
  in
  let rsorts = List.concat_map (fun (_, (ps, r)) -> r :: ps) rapps in
  let sorts = List.fold_left term_sorts (List.map snd decls @ msorts @ rsorts) (goal :: assumptions) in
  let contains hay needle =
    let n = String.length needle and h = String.length hay in
    let rec at i = i + n <= h && (String.sub hay i n = needle || at (i + 1)) in
    at 0
  in
  let dts =
    instance_decls ~skip:(fun k -> contains declared ("(" ^ k ^ " 0)")) (instance_closure sorts)
  in
  let elem =
    if (contains dts " Elem)" || contains ltext " Elem")
       && not (contains declared "(declare-sort Elem 0)")
    then "(declare-sort Elem 0)\n"
    else ""
  in
  (* `MSet$<elem>` for every generic set-valued measure instance in [mis]
     (P3, 2026-09-15): `mtext` below uses this sort name in its
     `declare-fun`/axioms the moment a set-valued measure like `tree_elts`
     is instanced at a concrete element (`Tree(Int)`), but nothing else
     ([set_preamble], run by the caller AFTER this text) ever discovers the
     need — the instance's `MSet$Int`-sorted terms are opaque SMT-LIB TEXT
     here, not a typed [Smt.SSet] node [set_preamble]'s structural scan can
     see, and even if it could, appending its `define-sort` AFTER [mtext]
     would still leave [mtext]'s own OWN declare-fun/axioms referencing an
     undefined sort at the point z3 reads them — SMT-LIB has no forward
     declarations.  Must be emitted HERE, before [mtext]. *)
  let set_defs =
    String.concat ""
      (List.filter_map
         (fun e ->
           let d = Smt.set_sort_defs [ e ] in
           if d = "" || contains declared d then None else Some d)
         (List.sort_uniq compare (List.map Smt.render_elem_sort (measure_instance_set_elems mis))))
  in
  (* The quantified axioms of every measure symbol the query (or the
     per-query measure text) mentions, closed under what those axioms mention;
     only alongside the measure preamble that declares the symbols. *)
  let axioms =
    if not measures || Hashtbl.length measure_axioms_by_symbol = 0 then ""
    else begin
      let mentions text sym = contains text ("(" ^ sym ^ " ") in
      let symbols = Hashtbl.fold (fun k _ acc -> k :: acc) measure_axioms_by_symbol [] |> List.sort compare in
      let seen = Hashtbl.create 8 in
      let rec visit text =
        List.iter
          (fun sym ->
            if (not (Hashtbl.mem seen sym)) && mentions text sym then begin
              Hashtbl.replace seen sym ();
              visit (Buffer.contents (Hashtbl.find measure_axioms_by_symbol sym))
            end)
          symbols
      in
      visit (String.concat "\n" (mtext :: List.map Smt.render (goal :: assumptions)));
      String.concat ""
        (List.filter_map
           (fun sym -> if Hashtbl.mem seen sym then Some (Buffer.contents (Hashtbl.find measure_axioms_by_symbol sym)) else None)
           symbols)
    end
  in
  let rdecls =
    String.concat ""
      (List.map
         (fun (f, (ps, r)) ->
           match Reflect_state.float_def f with
           | Some d -> d
           | None ->
             Printf.sprintf "(declare-fun %s (%s) %s)\n" f (String.concat " " (List.map Smt.string_of_sort ps))
               (Smt.string_of_sort r))
         rapps)
  in
  let elem =
    if elem = "" && contains rdecls " Elem" && not (contains declared "(declare-sort Elem 0)") then
      "(declare-sort Elem 0)\n"
    else elem
  in
  (* A reflected symbol over the opaque `$Str` (reflection D9) in a query that
     declared no string: the sort and `$strlen` it needs. *)
  let elem =
    if contains rdecls "$Str" && not (contains declared "(declare-sort $Str 0)") then string_preamble ^ elem
    else elem
  in
  (* D17 (reflection §7.1): a stage-2 query names the logic hash of every
     reflected definition in its frontier, so the cache key states what the
     proof depends on (a body edit, a change of reflectability, a type's Eq
     derivation).  Empty for every other query. *)
  Reflect_state.d17_lines assumptions
  ^ elem ^ (if dts = "" then "" else dts ^ "\n") ^ set_defs ^ ltext ^ mtext ^ axioms ^ rdecls

(* [resolve_sorts_exact], forgiving ASSUMPTIONS.  A contradiction that only an
   assumption brings in (a guard over a program function whose name happens to
   be set vocabulary, or any fact whose sorts disagree with the goal's) used to
   skip the whole VC as a sort conflict, hiding a definite violation.  An
   assumption is only ever a hypothesis, and dropping one makes BOTH
   discharges harder — it can turn a report into a skip, never a skip into a
   report the full hypothesis set would not also give — so the assumptions
   are re-admitted one at a time, in order, keeping each one that leaves the
   sorts consistent.  Only a conflict inside the GOAL itself is still a
   [None].  The fallback runs only on a conflict, so a clean VC pays one pass. *)
let resolve_sorts (decls : (string * Smt.sort) list) (goal : Smt.term)
    (assumptions : Smt.term list)
    : ((string * Smt.sort) list * Smt.term * Smt.term list * measure_instance list) option =
  (* Stage 2 of the two-stage discharge (reflection §4.4): the guarded
     equations of every reflected call in the query, added before the sorts
     are settled so their constructor instances resolve with the rest. *)
  let decls, assumptions =
    if !Reflect_state.arm_on then !Reflect_state.unfold_hook decls goal assumptions else (decls, assumptions)
  in
  (* Stage 2: a lemma body's pattern links ([Reflect_state.links]) between
     two constants the query declares, the scrutinee at a datatype sort.  A
     link whose sorts disagree is dropped by the re-admission below, as any
     ill-sorted assumption is. *)
  let assumptions =
    if not !Reflect_state.arm_on then assumptions
    else
      assumptions
      @ List.filter_map
          (fun (b, x, k, i) ->
            match List.assoc_opt b decls, List.assoc_opt x decls with
            | Some _, Some (Smt.SData _) ->
              Some (Smt.Eq (Smt.Const b, Smt.App (Printf.sprintf "%s_%d" k i, [ Smt.Const x ])))
            | _ -> None)
          !Reflect_state.links
  in
  (* Stage 2: a list constant's memoized length `len$x` is `$len(x)`, the
     measure the unfoldings of a reflected call's length (`len(append(xs,
     ys))`) are stated in; without it `len(xs)` and `len(append(Nil, ys))`
     never meet.  It is `len`'s meaning, so it holds of every list.  It is
     added only to a query that already mentions `$len`: elsewhere it connects
     nothing, and on every stage-2 query it made each compile ~15x slower
     (z3 instantiating `$len`'s axioms for each list constant). *)
  let mentions_len () =
    let needle = "(" ^ list_len_measure ^ " " in
    let has t =
      let s = Smt.render t in
      let n = String.length needle and l = String.length s in
      let rec go i = i + n <= l && (String.sub s i n = needle || go (i + 1)) in
      go 0
    in
    has goal || List.exists has assumptions
  in
  let assumptions =
    if not !Reflect_state.arm_on || not (mentions_len ()) then assumptions
    else
      assumptions
      @ List.filter_map
          (fun (n, srt) ->
            match srt with
            | Smt.SInt when String.length n > 4 && String.sub n 0 4 = "len$" -> (
              let x = String.sub n 4 (String.length n - 4) in
              match List.assoc_opt x decls with
              | Some (Smt.SData (a, _)) when a = list_adt ->
                Some (Smt.Eq (Smt.Const n, Smt.App (list_len_measure, [ Smt.Const x ])))
              | _ -> None)
            | _ -> None)
          decls
  in
  (* A quantified goal about a pattern-bound tail needs the reverse view
     of nth's recurrence. Instantiate only for the concrete pattern links in
     this query: a global reverse axiom triggers on unrelated list terms. *)
  let rec has_quant = function
    | Smt.Quant _ -> true
    | t -> List.exists has_quant (Smt.children t) in
  let assumptions =
    if not !Reflect_state.arm_on || not (List.exists has_quant (goal :: assumptions)) then assumptions
    else assumptions @ List.filter_map (fun (tail, xs, ctor, field) ->
      match field, List.assoc_opt xs decls, List.assoc_opt tail decls with
      | 1, Some (Smt.SData (a, _)), Some (Smt.SData (b, _))
        when a = list_adt && b = list_adt
             && List.mem ctor (Option.value ~default:[] (Hashtbl.find_opt adt_ctors list_adt)) ->
        let n = "$nth_index" in
        let i = Smt.Const n in
        Some (Smt.Quant (true, n, Smt.SInt,
          Smt.And (Smt.Ge (i, Smt.IntLit 0), Smt.IsCtor (ctor, Smt.Const xs)),
          Smt.Eq (Smt.App (list_nth_measure, [Smt.Const tail; i]),
            Smt.App (list_nth_measure, [Smt.Const xs; Smt.Add (i, Smt.IntLit 1)]))))
      | _ -> None) !Reflect_state.links
  in
  match resolve_sorts_exact decls goal assumptions with
  | Some r -> Some r
  | None ->
    if resolve_sorts_exact decls goal [] = None then None
    else
      let kept =
        List.fold_left
          (fun kept a ->
            let cand = kept @ [ a ] in
            if resolve_sorts_exact decls goal cand <> None then cand else kept)
          [] assumptions
      in
      resolve_sorts_exact decls goal kept

(* ── Cardinality by ground instantiation (plan step 3.2) ───────────────────
   `card` is an uninterpreted function, so it knows nothing about sets.  For a
   query that mentions it, this adds, for every set term the query contains,
   the facts the design (§4) lists; each is a theorem of FINITE sets, and
   every March set is finite, so anything proved from them is true.  The
   scheme is incomplete by design (no quantifier, no fact about a term the
   query does not contain).  Equal sets have equal cardinality by congruence,
   which z3 applies without help.  Runs after [resolve_sorts], so every
   element sort is settled; a set term whose element sort cannot be read gets
   no facts, which only loses a proof.  A query without `card` is returned
   unchanged. *)
let card_facts (decls : (string * Smt.sort) list) (goal : Smt.term) (assumptions : Smt.term list)
    : Smt.term list =
  let rec any (p : Smt.term -> bool) (t : Smt.term) = p t || List.exists (any p) (Smt.children t) in
  if not (List.exists (any (function Smt.SetCard _ -> true | _ -> false)) (goal :: assumptions))
  then assumptions
  else begin
    let rec elem_of (t : Smt.term) : Smt.sort option =
      match t with
      | Smt.SetEmpty e | Smt.SetSng (e, _) -> Some e
      | Smt.SetUnion (a, b) | Smt.SetInter (a, b) | Smt.SetDiff (a, b) -> (
        match elem_of a with Some e -> Some e | None -> elem_of b)
      | Smt.Const c -> (match List.assoc_opt c decls with Some (Smt.SSet e) -> Some e | _ -> None)
      | _ -> None
    in
    let sets : (string, Smt.term * Smt.sort) Hashtbl.t = Hashtbl.create 8 in
    let order = ref [] in
    let add (t : Smt.term) (hint : Smt.sort option) =
      let e = match elem_of t with Some e -> Some e | None -> hint in
      match e with
      | Some e ->
        let k = Smt.render t in
        if not (Hashtbl.mem sets k) then begin
          Hashtbl.replace sets k (t, e);
          order := k :: !order
        end
      | None -> ()
    in
    let subsets = ref [] in
    let members = ref [] in
    let apps = ref [] in
    let rec collect (t : Smt.term) =
      (match t with
       | Smt.SetCard (e, a) -> add a (Some e)
       | Smt.SetMem (x, a) ->
         add a (elem_of a);
         members := (x, a) :: !members
       | Smt.SetUnion (a, b) | Smt.SetInter (a, b) | Smt.SetDiff (a, b) ->
         let h = elem_of t in
         add t h; add a h; add b h
       | Smt.SetSub (a, b) ->
         let h = match elem_of a with Some e -> Some e | None -> elem_of b in
         add a h; add b h;
         subsets := (a, b, h) :: !subsets
       | Smt.Eq (a, b) | Smt.Ne (a, b) -> (
         match elem_of a, elem_of b with
         | Some e, _ | None, Some e -> add a (Some e); add b (Some e)
         | None, None -> ())
       | Smt.App (f, [ _ ]) -> apps := (f, t) :: !apps
       | _ -> ());
      List.iter collect (Smt.children t)
    in
    List.iter collect (goal :: assumptions);
    let card e t = Smt.SetCard (e, t) in
    let one = Smt.IntLit 1 in
    let facts = ref [] in
    let fact f = facts := f :: !facts in
    List.iter
      (fun k ->
        let t, e = Hashtbl.find sets k in
        let c = card e t in
        fact (Smt.Ge (c, Smt.IntLit 0));
        (match t with
         | Smt.SetEmpty _ -> fact (Smt.Eq (c, Smt.IntLit 0))
         | Smt.SetSng _ -> fact (Smt.Eq (c, one))
         | _ -> ());
        (match t with
         | Smt.SetUnion (a, Smt.SetSng (_, x)) | Smt.SetUnion (Smt.SetSng (_, x), a) ->
           fact (Smt.Implies (Smt.SetMem (x, a), Smt.Eq (c, card e a)));
           fact (Smt.Implies (Smt.Not (Smt.SetMem (x, a)), Smt.Eq (c, Smt.Add (card e a, one))))
         | Smt.SetDiff (a, Smt.SetSng (_, x)) ->
           fact (Smt.Implies (Smt.SetMem (x, a), Smt.Eq (c, Smt.Sub (card e a, one))));
           fact (Smt.Implies (Smt.Not (Smt.SetMem (x, a)), Smt.Eq (c, card e a)))
         | _ -> ());
        (match t with
         | Smt.SetUnion (a, b) ->
           fact (Smt.Le (card e a, c));
           fact (Smt.Le (card e b, c));
           fact (Smt.Le (c, Smt.Add (card e a, card e b)));
           fact
             (Smt.Implies
                (Smt.Eq (Smt.SetInter (a, b), Smt.SetEmpty e), Smt.Eq (c, Smt.Add (card e a, card e b))))
         | Smt.SetInter (a, b) ->
           fact (Smt.Le (c, card e a));
           fact (Smt.Le (c, card e b))
         | Smt.SetDiff (a, _) -> fact (Smt.Le (c, card e a))
         | _ -> ());
        (* A list's element set has at most as many elements as the list:
           `elts$xs` beside `len$xs` at a call site, `$elts`/`$len` of one
           term inside an induction. *)
        (match t with
         | Smt.Const n when String.length n > 5 && String.sub n 0 5 = "elts$" ->
           let l = "len$" ^ String.sub n 5 (String.length n - 5) in
           if List.mem_assoc l decls then fact (Smt.Le (c, Smt.Const l))
         | Smt.App (f, [ arg ]) when String.length f > 6 && String.sub f 0 6 = "$elts$" ->
           let lf = "$len$" ^ String.sub f 6 (String.length f - 6) in
           let k' = Smt.render arg in
           if List.exists (fun (g, u) -> g = lf && (match u with Smt.App (_, [ a ]) -> Smt.render a = k' | _ -> false)) !apps
           then fact (Smt.Le (c, Smt.App (lf, [ arg ])))
         | _ -> ()))
      (List.rev !order);
    List.iter
      (fun (a, b, h) ->
        match h with
        | Some e -> fact (Smt.Implies (Smt.SetSub (a, b), Smt.Le (card e a, card e b)))
        | None -> ())
      !subsets;
    (* A set with a member is not empty. *)
    List.iter
      (fun (x, a) ->
        match Hashtbl.find_opt sets (Smt.render a) with
        | Some (_, e) -> fact (Smt.Implies (Smt.SetMem (x, a), Smt.Ge (card e a, one)))
        | None -> ())
      !members;
    assumptions @ List.rev !facts
  end

(* Build type_preamble from all registered TDRecord sorts, excluding any sorts
   already declared in measure_preamble (tracked in measure_preamble_sorts). *)
let build_type_preamble () : unit =
  let record_sorts =
    Hashtbl.fold
      (fun sort _ctors acc ->
        match Hashtbl.find_opt adt_ctors sort with
        | Some [ ctor ] when Hashtbl.mem ctor_field_names ctor -> sort :: acc
        | _ -> acc)
      adt_ctors []
  in
  if record_sorts = [] then type_preamble := ""
  else begin
    let all_sorts = adt_closure record_sorts in
    let dts = datatype_decls ~skip:(Hashtbl.mem measure_preamble_sorts) all_sorts in
    if dts = "" then type_preamble := ""
    else
      (* Only emit (declare-sort Elem 0) if measure_preamble doesn't already
         have it — the two preambles are concatenated in record_vc_preamble and
         a duplicate declaration causes a Z3 error inside the same push. *)
      let elem_decl = if !measure_preamble = "" then "(declare-sort Elem 0)\n" else "" in
      type_preamble := elem_decl ^ dts
  end

(* All sorts needed for a record VC, WITHOUT measure axioms — used when all
   measure applications were evaluated concretely at the OCaml level.  Avoids
   the quantified forall axioms that cause Z3 to return `unknown` for SAT
   queries even when the goal no longer references any measure function. *)
let type_only_preamble () : string =
  let record_sorts =
    Hashtbl.fold
      (fun sort _ctors acc ->
        match Hashtbl.find_opt adt_ctors sort with
        | Some [ ctor ] when Hashtbl.mem ctor_field_names ctor -> sort :: acc
        | _ -> acc)
      adt_ctors []
  in
  if record_sorts = [] then ""
  else
    let all_sorts = adt_closure record_sorts in
    if all_sorts = [] then ""
    else
      (* Only emit `(declare-sort Elem 0)` when a sort in the closure actually
         uses Elem-typed fields (i.e. a List ADT is reachable).  Pure record
         types with no list fields don't need Elem and emitting it is harmless
         but inconsistent with build_type_preamble's deduplication logic. *)
      let needs_elem =
        List.exists
          (fun sort ->
            List.exists
              (fun ctor ->
                List.exists sort_mentions_elem
                  (try Hashtbl.find ctor_field_sorts ctor with Not_found -> []))
              (try Hashtbl.find adt_ctors sort with Not_found -> []))
          all_sorts
      in
      (if needs_elem then "(declare-sort Elem 0)\n" else "") ^ datatype_decls all_sorts

(* Datatype declarations for [seeds] and everything reachable from them — the
   preamble a VC needs when a constructor tester ranges over those sorts.
   [skip] drops sorts already declared elsewhere in the same VC (Z3 rejects a
   duplicate sort inside one push), and [skip_elem] does the same for the
   opaque `Elem` sort. *)
let adt_vc_preamble ~(skip : string -> bool) ~(skip_elem : bool) (seeds : string list) : string =
  let all_sorts = adt_closure seeds in
  let sorts = List.filter (fun s -> not (skip s)) all_sorts in
  if sorts = [] then ""
  else
    let needs_elem =
      (not skip_elem)
      && List.exists
           (fun sort ->
             List.exists
               (fun ctor ->
                 List.exists sort_mentions_elem
                   (try Hashtbl.find ctor_field_sorts ctor with Not_found -> []))
               (try Hashtbl.find adt_ctors sort with Not_found -> []))
           sorts
    in
    (if needs_elem then "(declare-sort Elem 0)\n" else "") ^ datatype_decls ~skip all_sorts

let record_vc_preamble () : string =
  match !measure_preamble, !type_preamble with
  | "", t -> t
  | m, "" -> m
  | m, t -> m ^ "\n" ^ t

(* =================================================================
   §6  AST traversal helpers and measure gating
   ================================================================= *)

(* Does [t] carry a refinement ANYWHERE -- either position of an arrow spine
   (so both a parameter and the return), or nested inside a type argument,
   tuple, record field or linearity wrapper?  Every one of those positions is
   equally inert in an interface method signature, so the detector must not be
   narrowed to the spine.  Mirrors [warn_predicate_ty]'s traversal exactly
   (see [refine_check.ml]).

   Lives here, not in [refine_check.ml] where it originated, because
   [Refine_audit] (a separate, non-included module -- see its own top
   comment) needs to call it and cannot depend on [Refine_check] without
   creating a cycle: [Refine_check] is the last link in this file's own
   [include] chain ([refine_check.ml] includes [refine_post.ml] includes
   ... includes this file), so anything [Refine_check] can see, everything
   downstream of it in the chain can see too, but not the reverse. Moved
   here per Task 2's re-review (finding 9), which proved the cycle with a
   real build and verified this exact move compiles clean and needs no
   [.mli] change: [refine_check.mli]'s [val ty_has_refinement] keeps
   re-exporting it through the [include] chain unchanged. *)
let rec ty_has_refinement (t : A.ty) : bool =
  match t with
  | A.TyRefine _ -> true
  | A.TyCon (_, args) -> List.exists ty_has_refinement args
  | A.TyArrow (a, b) -> ty_has_refinement a || ty_has_refinement b
  | A.TyTuple ts -> List.exists ty_has_refinement ts
  | A.TyRecord fs -> List.exists (fun (_, t) -> ty_has_refinement t) fs
  | A.TyLinear (_, t) | A.TyScoped t | A.TyNeeds (t, _) -> ty_has_refinement t
  | A.TyChan _ | A.TyVar _ | A.TyNat _ | A.TyNatOp _ -> false

(* ── M-b: the @[measure] soundness gate ─────────────────────────────────────
   `@[measure]` is a promise that the function is a TOTAL, TERMINATING, PURE
   mathematical function.  The axiom encoding trusts that promise: axiomatising a
   partial / non-terminating / effectful "measure" makes the SMT context
   inconsistent, from which the solver can prove ANYTHING — silent unsoundness,
   the worst failure mode.  So breaking the promise is a HARD compile error, not
   a silent fallback: a user relying on the measure in a predicate deserves to
   know it cannot be trusted.

   The checks are conservative syntactic over-approximations.  A measure that is
   sound but merely outside the v1 axiom *encoding* fragment (multi-argument,
   element-inspecting, `let`-bodied) is NOT an error — it falls back to a sound
   symbolic reflection.  Only the three soundness properties are gated. *)

(* Immediate sub-expressions, for a structure-agnostic traversal. *)
let children : A.expr -> A.expr list = function
  | A.ELit _ | A.EVar _ | A.EHole _ | A.EResultRef _ | A.EDbg (None, _) -> []
  | A.EApp (f, args, _) -> f :: args
  | A.ECon (_, args, _) | A.EAtom (_, args, _) | A.ETuple (args, _) -> args
  | A.ELam (_, b, _) | A.ELetFn (_, _, _, b, _) -> [ b ]
  | A.EBlock (es, _) -> es
  | A.ELet (b, _) -> [ b.A.bind_expr ]
  | A.EMatch (s, brs, _) ->
    s
    :: List.concat_map
         (fun (br : A.branch) ->
           (match br.A.branch_guard with Some g -> [ g ] | None -> []) @ [ br.A.branch_body ])
         brs
  | A.ERecord (fs, _) -> List.map snd fs
  | A.ERecordUpdate (r, fs, _) -> r :: List.map snd fs
  | A.EField (r, _, _) -> [ r ]
  | A.EIf (c, t, e, _) -> [ c; t; e ]
  | A.ERestrict (es, b, _) -> es @ [ b ]
  | A.EMock (es, h, b, _) -> (es @ [ h ]) @ [ b ]
  | A.ECond (arms, _) -> List.concat_map (fun (c, b) -> [ c; b ]) arms
  | A.EPipe (a, b, _) -> [ a; b ]
  | A.EAnnot (e, _, _) | A.ESpawn (e, _) | A.EAssert (e, _) | A.ESigil (_, e, _) | A.ERefineMsg (e, _, _)
  | A.EDbg (Some e, _) -> [ e ]
  | A.EProof (p, _) -> A.proof_children p
  | A.ESend (a, b, _) -> [ a; b ]
  | A.ELetQ (_, e1, e2, _) | A.ELetStar (_, e1, e2, _) -> [ e1; e2 ]

let rec iter_all (f : A.expr -> unit) (e : A.expr) : unit =
  f e;
  List.iter (iter_all f) (children e)

(* Variables structurally smaller than [param]: bound by a constructor pattern
   when matching [param] (or an already-structural variable, so a nested
   `match l do …` contributes l's components too).  Accumulated top-down.

   TRUSTED BY NAME, SO EVERY BINDING OF THE NAME MUST BE STRUCTURAL.  The set
   is keyed by spelling over the whole body, and its consumers (Tier 2's
   induction hypothesis, the element-return hypothesis, the `@[measure]`
   termination gate) test a recursive call's argument with [Hashtbl.mem].  A
   name bound structurally in one place and non-structurally in another is
   therefore trusted at BOTH, and the second is not a component at all:

     match xs do
     Cons(h, t) ->
       match ys do
       Cons(_, t) -> Cons(h, copy(t, t))   -- this `t` is ys's tail

   proved `len(copy(xs, ys)) == len(xs)`, which is false (`copy([1], [5,6,7])`
   has length 3).  Found by probe 2026-09-21, backlog plan item 1.

   So a name stays in the set only if EVERY binder occurrence of it in the
   body is one of the structural ones, and it is not also a parameter
   ([params]).  Sibling arms of one structural match that reuse a spelling
   (`Leaf(k) -> … | Node(l, k, r) -> …`) are all structural and are kept;
   that is the case a flat "bound more than once" filter would have thrown
   away.  Iterated to a fixpoint: dropping a name must also drop the
   components of any `match` on it, which were admitted while it was still
   trusted. *)
let structural_subvars ?(params : string list = []) (param : string) (body : A.expr) :
    (string, unit) Hashtbl.t =
  let rec pat_vars = function
    | A.PatVar n -> [ n.A.txt ]
    | A.PatCon (_, ps) | A.PatAtom (_, ps, _) | A.PatTuple (ps, _) -> List.concat_map pat_vars ps
    | A.PatAs (p, n, _) -> n.A.txt :: pat_vars p
    | A.PatRecord (fs, _) -> List.concat_map (fun (_, p) -> pat_vars p) fs
    | A.PatOr (ps, _) -> List.concat_map pat_vars ps
    | A.PatWild _ | A.PatLit _ -> []
  in
  (* Every binder occurrence in the body, duplicates kept. *)
  let all_binders =
    let acc = ref [] in
    let add l = acc := l @ !acc in
    iter_all
      (fun e ->
        match e with
        | A.ELet (b, _) -> add (pat_vars b.A.bind_pat)
        | A.ELetFn (n, ps, _, _, _) ->
          add (n.A.txt :: List.map (fun (p : A.param) -> p.A.param_name.A.txt) ps)
        | A.ELam (ps, _, _) -> add (List.map (fun (p : A.param) -> p.A.param_name.A.txt) ps)
        | A.ELetQ (p, _, _, _) | A.ELetStar (p, _, _, _) -> add (pat_vars p)
        | A.EMatch (_, brs, _) ->
          List.iter (fun (br : A.branch) -> add (pat_vars br.A.branch_pat)) brs
        | _ -> ())
      body;
    !acc
  in
  let count n l = List.length (List.filter (( = ) n) l) in
  (* One pass: the structural set and the structural binder occurrences
     (duplicates kept), never admitting a name in [excluded]. *)
  (* [live]: [param] still denotes its ENTRY value here.  Every binder form
     that rebinds the name retires it for its scope — a block `let` (and a
     local `fn` of that name) for the rest of the block, an arm pattern for
     its guard and body, a lambda or local `fn` parameter for its body, a
     `let?` / `let*` pattern for its continuation — the [e_shadowed]
     discipline of [Refine_term].  Before 2026-10-27 a match on the NAME was
     structural anywhere, so `let xs = Cons(0, xs)` then `match xs ...
     Cons(_, t) -> f(t)` passed [f] its own argument as a "component" (the
     termination review's hole 2: certified, and the IH proved a false
     return of a function that diverges).  The component names need no such
     scope: the occurrence count below already distrusts any name bound
     twice. *)
  let pass (excluded : string list) =
    let set = Hashtbl.create 16 in
    let occ = ref [] in
    let is_struct ~live v = (live && v = param) || (Hashtbl.mem set v && not (List.mem v excluded)) in
    let rebinds names = List.mem param names in
    let pnames ps = List.map (fun (p : A.param) -> p.A.param_name.A.txt) ps in
    let rec go ~live (e : A.expr) =
      (match e with
       | A.EMatch (A.EVar s, brs, _) when is_struct ~live s.A.txt ->
         List.iter
           (fun (br : A.branch) ->
             match br.A.branch_pat with
             (* A tuple is a constructor too: its components are strictly
                smaller under the constructor-count size (the prelude's
                `impl Hash((a, b))` recurses into its parts this way). *)
             | A.PatCon (_, pats) | A.PatTuple (pats, _) ->
               let vs = List.concat_map pat_vars pats in
               occ := vs @ !occ;
               List.iter (fun v -> Hashtbl.replace set v ()) vs
             | _ -> ())
           brs
       (* `match (a, b) do (C(…), D(…)) -> …`: a component of the scrutinee
          tuple that is structural here contributes the variables of ITS
          constructor sub-pattern, position by position (todo
          2026-11-06-derived-eq-recursive-type-unreflected: a derived `Eq`
          recurses this way).  A variable bound by another position's
          pattern is a component of that position's value, not of this one. *)
       | A.EMatch (A.ETuple (comps, _), brs, _) ->
         List.iteri
           (fun i (c : A.expr) ->
             match c with
             | A.EVar s when is_struct ~live s.A.txt ->
               List.iter
                 (fun (br : A.branch) ->
                   match br.A.branch_pat with
                   | A.PatTuple (pats, _) when List.length pats = List.length comps -> (
                     match List.nth pats i with
                     | A.PatCon (_, sub) ->
                       let vs = List.concat_map pat_vars sub in
                       occ := vs @ !occ;
                       List.iter (fun v -> Hashtbl.replace set v ()) vs
                     | _ -> ())
                   | _ -> ())
                 brs
             | _ -> ())
           comps
       | _ -> ());
      match e with
      | A.EBlock (es, _) ->
        ignore
          (List.fold_left
             (fun live ex ->
               match ex with
               | A.ELet (b, _) ->
                 go ~live b.A.bind_expr;
                 live && not (rebinds (pat_vars b.A.bind_pat))
               | A.ELetFn (n, ps, _, fb, _) ->
                 go ~live:(live && not (rebinds (n.A.txt :: pnames ps))) fb;
                 live && n.A.txt <> param
               | ex ->
                 go ~live ex;
                 live)
             live es)
      | A.ELetFn (n, ps, _, fb, _) -> go ~live:(live && not (rebinds (n.A.txt :: pnames ps))) fb
      | A.EMatch (sc, brs, _) ->
        go ~live sc;
        List.iter
          (fun (br : A.branch) ->
            let live = live && not (rebinds (pat_vars br.A.branch_pat)) in
            Option.iter (go ~live) br.A.branch_guard;
            go ~live br.A.branch_body)
          brs
      | A.ELam (ps, lb, _) -> go ~live:(live && not (rebinds (pnames ps))) lb
      | A.ELetQ (p, r, c, _) | A.ELetStar (p, r, c, _) ->
        go ~live r;
        go ~live:(live && not (rebinds (pat_vars p))) c
      | e -> List.iter (go ~live) (children e)
    in
    go ~live:true body;
    (set, !occ)
  in
  (* Names USED somewhere no binder of them in the body is in scope: there
     the name denotes something outside the body (a top-level value, a
     function), not the component bound elsewhere in it.  Before 2026-12-20
     `ZMsg(_, k) -> f(k)` in one arm and `ZEnd -> f(k)` in the next, with a
     module-level `let k = ZEnd`, trusted the second `k` too, and certified a
     function that loops (todo 2026-12-16-structural-certificate-trusts-top-
     level-name).  Same binder forms and scopes as [pass]; a form this misses
     can only make a use look free, which drops the name: the safe side. *)
  let free_uses =
    let acc = ref [] in
    let rec go (bound : string list) (e : A.expr) =
      match e with
      | A.EVar v -> if not (List.mem v.A.txt bound) then acc := v.A.txt :: !acc
      | A.EBlock (es, _) ->
        ignore
          (List.fold_left
             (fun bound ex ->
               match ex with
               | A.ELet (b, _) ->
                 go bound b.A.bind_expr;
                 pat_vars b.A.bind_pat @ bound
               | A.ELetFn (n, ps, _, fb, _) ->
                 let bound = n.A.txt :: bound in
                 go (List.map (fun (p : A.param) -> p.A.param_name.A.txt) ps @ bound) fb;
                 bound
               | ex ->
                 go bound ex;
                 bound)
             bound es)
      | A.ELetFn (n, ps, _, fb, _) ->
        go ((n.A.txt :: List.map (fun (p : A.param) -> p.A.param_name.A.txt) ps) @ bound) fb
      | A.EMatch (sc, brs, _) ->
        go bound sc;
        List.iter
          (fun (br : A.branch) ->
            let bound = pat_vars br.A.branch_pat @ bound in
            Option.iter (go bound) br.A.branch_guard;
            go bound br.A.branch_body)
          brs
      | A.ELam (ps, lb, _) -> go (List.map (fun (p : A.param) -> p.A.param_name.A.txt) ps @ bound) lb
      | A.ELetQ (p, r, c, _) | A.ELetStar (p, r, c, _) ->
        go bound r;
        go (pat_vars p @ bound) c
      | e -> List.iter (go bound) (children e)
    in
    go [] body;
    !acc
  in
  let rec fix excluded =
    let set, occ = pass excluded in
    let untrusted =
      Hashtbl.fold
        (fun v () acc ->
          if List.mem v params || count v all_binders > count v occ || List.mem v free_uses then v :: acc
          else acc)
        set []
    in
    let excluded' = List.sort_uniq compare (excluded @ untrusted) in
    if excluded' = List.sort_uniq compare excluded then begin
      List.iter (Hashtbl.remove set) excluded';
      set
    end
    else fix excluded'
  in
  fix []

(* The scope-aware companion of [structural_subvars]: the bare-variable CALL
   ARGUMENTS in [body] (the [A.name] of each `EVar`, compared physically)
   whose referent, by lexical scoping, is a strict pattern component of
   [param]'s entry value.

   [structural_subvars] trusts a NAME, so it must distrust any name that is
   also bound non-structurally somewhere, even in another arm where the two
   bindings never meet: a `let k = pick(a, b)` in the `GChoice` arm made the
   `GMsg(_, k) -> lemma(k)` arm's `k` untrusted, and the lemma `invalid_lemma`
   (L4) (todo 2026-11-06-lemma-checker-let-quirks).  This pass tracks what
   each name denotes where it is used instead: a binder is a component when
   it is bound by a constructor sub-pattern of a `match` on [param] (while
   [param] still holds its entry value) or on another component; every other
   binder of the forms [structural_subvars] knows (`let`, local `fn`, lambda,
   `let?`/`let*`, any other pattern) rebinds its name to a non-component.
   The same binder forms as [structural_subvars], so it knows no fewer
   rebindings than that function counts.

   An argument seen as a component in one context and as anything else in
   another (a subtree the AST shares) is not returned. *)
let structural_arg_occurrences (param : string) (body : A.expr) : A.name list =
  let rec pat_vars = function
    | A.PatVar n -> [ n.A.txt ]
    | A.PatCon (_, ps) | A.PatAtom (_, ps, _) | A.PatTuple (ps, _) -> List.concat_map pat_vars ps
    | A.PatAs (p, n, _) -> n.A.txt :: pat_vars p
    | A.PatRecord (fs, _) -> List.concat_map (fun (_, p) -> pat_vars p) fs
    | A.PatOr (ps, _) -> List.concat_map pat_vars ps
    | A.PatWild _ | A.PatLit _ -> []
  in
  let yes = ref [] and no = ref [] in
  (* env: name -> is it a component (or, for [param], the entry value)?
     Innermost binding first. *)
  let bind v names env = List.map (fun n -> (n, v)) names @ env in
  let is_struct env x = List.assoc_opt x env = Some true in
  let pnames ps = List.map (fun (p : A.param) -> p.A.param_name.A.txt) ps in
  let rec go env (e : A.expr) =
    (match e with
     | A.EApp (_, args, _) ->
       List.iter
         (function
           | A.EVar v ->
             if v.A.txt <> param && is_struct env v.A.txt then yes := v :: !yes else no := v :: !no
           | _ -> ())
         args
     | _ -> ());
    match e with
    | A.EBlock (es, _) ->
      ignore
        (List.fold_left
           (fun env ex ->
             match ex with
             | A.ELet (b, _) ->
               go env b.A.bind_expr;
               bind false (pat_vars b.A.bind_pat) env
             | A.ELetFn (n, ps, _, fb, _) ->
               go (bind false (n.A.txt :: pnames ps) env) fb;
               bind false [ n.A.txt ] env
             | ex ->
               go env ex;
               env)
           env es)
    | A.ELetFn (n, ps, _, fb, _) -> go (bind false (n.A.txt :: pnames ps) env) fb
    | A.EMatch (sc, brs, _) ->
      go env sc;
      List.iter
        (fun (br : A.branch) ->
          (* The components this arm's pattern takes out of a structural
             scrutinee: the variables under a constructor (or tuple) pattern,
             for a variable scrutinee, or position by position for a tuple of
             them. *)
          let comps =
            match sc, br.A.branch_pat with
            | A.EVar s, (A.PatCon (_, pats) | A.PatTuple (pats, _)) when is_struct env s.A.txt ->
              List.concat_map pat_vars pats
            | A.ETuple (cs, _), A.PatTuple (pats, _) when List.length pats = List.length cs ->
              List.concat
                (List.map2
                   (fun (c : A.expr) (p : A.pattern) ->
                     match c, p with
                     | A.EVar s, A.PatCon (_, sub) when is_struct env s.A.txt -> List.concat_map pat_vars sub
                     | _ -> [])
                   cs pats)
            | _ -> []
          in
          let all = pat_vars br.A.branch_pat in
          (* A name the pattern binds twice (an or-pattern, or a repeated
             spelling) is a component only if it is nothing else. *)
          let others = List.filter (fun v -> not (List.mem v comps)) all in
          let count v l = List.length (List.filter (( = ) v) l) in
          let comps = List.filter (fun v -> count v all = count v comps) comps in
          let env = bind true comps (bind false (others @ all) env) in
          Option.iter (go env) br.A.branch_guard;
          go env br.A.branch_body)
        brs
    | A.ELam (ps, lb, _) -> go (bind false (pnames ps) env) lb
    | A.ELetQ (p, r, c, _) | A.ELetStar (p, r, c, _) ->
      go env r;
      go (bind false (pat_vars p) env) c
    | e -> List.iter (go env) (children e)
  in
  go [ (param, true) ] body;
  List.filter (fun n -> not (List.memq n !no)) !yes

(* Every name a function binds: its parameters, and every `let` / `let fn` /
   `let?` / `let*` / lambda / match binder anywhere in its bodies (a union
   over all clauses; over-approximation is the safe direction for
   [const_shadowed]). *)
let fn_binders (fd : A.fn_def) : string list =
  let acc = ref [] in
  let add n = acc := n :: !acc in
  let rec pat_vars = function
    | A.PatVar n -> add n.A.txt
    | A.PatAs (p, n, _) -> add n.A.txt; pat_vars p
    | A.PatCon (_, ps) | A.PatAtom (_, ps, _) | A.PatTuple (ps, _) | A.PatOr (ps, _) ->
      List.iter pat_vars ps
    | A.PatRecord (fs, _) -> List.iter (fun (_, p) -> pat_vars p) fs
    | A.PatWild _ | A.PatLit _ -> ()
  in
  let params ps = List.iter (fun (p : A.param) -> add p.A.param_name.A.txt) ps in
  List.iter
    (fun (c : A.fn_clause) ->
      List.iter
        (function
          | A.FPNamed p | A.FPDefault (p, _) -> add p.A.param_name.A.txt
          | A.FPPat p -> pat_vars p)
        c.A.fc_params;
      iter_all
        (fun e ->
          match e with
          | A.ELet (b, _) -> pat_vars b.A.bind_pat
          | A.ELetQ (p, _, _, _) | A.ELetStar (p, _, _, _) -> pat_vars p
          | A.ELetFn (n, ps, _, _, _) -> add n.A.txt; params ps
          | A.ELam (ps, _, _) -> params ps
          | A.EMatch (_, brs, _) ->
            List.iter (fun (br : A.branch) -> pat_vars br.A.branch_pat) brs
          | _ -> ())
        c.A.fc_body)
    fd.A.fn_clauses;
  !acc

(* Builtins that diverge or abort: a body calling one is not a total function. *)
let measure_partial_calls =
  [ "panic"; "panic_"; "todo"; "todo_"; "unreachable"; "unreachable_"; "exit" ]

(* Gate violations of a `@[measure]`, as human-readable predicate clauses. *)
let measure_gate_errors (fd : A.fn_def) : string list =
  let self = fd.A.fn_name.A.txt in
  let errs = ref [] in
  let add m = if not (List.mem m !errs) then errs := m :: !errs in
  List.iter
    (fun (c : A.fn_clause) ->
      let body = c.A.fc_body in
      (* (1) Purity & totality of operations. *)
      iter_all
        (fun e ->
          match e with
          | A.ESpawn _ -> add "must be pure (it spawns an actor)"
          | A.ESend _ -> add "must be pure (it sends a message)"
          | A.EDbg _ -> add "must be pure (it uses a `dbg` expression)"
          | A.EAssert _ -> add "must be total (an `assert` can abort)"
          | A.EApp (A.EVar { A.txt; _ }, _, _) when List.mem txt measure_partial_calls ->
            add (Printf.sprintf "must be total (it calls `%s`, which does not return)" txt)
          | A.EApp (A.EVar { A.txt = ("/" | "%") as op; _ }, [ _; d ], _) -> (
            match nonzero_int_literal d with
            | Some _ -> ()
            | None -> add (Printf.sprintf "must be total (`%s` can divide by zero)" op))
          | _ -> ())
        body;
      (* (2) Termination via structural recursion. *)
      (match clause_param_name c with
       | Some param ->
         let params =
           List.filter_map
             (function
               | A.FPNamed p | A.FPDefault (p, _) -> Some p.A.param_name.A.txt
               | A.FPPat _ -> None)
             c.A.fc_params
         in
         let sset = structural_subvars ~params param body in
         iter_all
           (fun e ->
             match e with
             | A.EApp (A.EVar { A.txt; _ }, args, _) when txt = self -> (
               match args with
               | [ A.EVar v ] when Hashtbl.mem sset v.A.txt -> ()
               | _ ->
                 add
                   "is not structurally recursive (every recursive call must be on a \
                    component of the matched parameter)")
             | _ -> ())
           body
       | None ->
         iter_all
           (fun e ->
             match e with
             | A.EApp (A.EVar { A.txt; _ }, _, _) when txt = self ->
               add
                 "cannot be shown to terminate (a recursive @[measure] must take an ADT \
                  parameter and recurse on its components)"
             | _ -> ())
           body);
      (* (3) Totality via an exhaustive match on the ADT parameter. *)
      match clause_param_adt c with
      | Some (param, adt) -> (
        match measure_arms param body with
        | Some arms ->
          (* Compared by SOURCE name, the parameter's datatype supplying the
             SMT ones (a colliding name is qualified there). *)
          let covered = List.map (fun (ctor, _, _) -> ctor) arms in
          let all = List.map ctor_display (try Hashtbl.find adt_ctors adt with Not_found -> []) in
          let missing = List.filter (fun ctor -> not (List.mem ctor covered)) all in
          if all <> [] && missing <> [] then
            add
              (Printf.sprintf "must be total (its `match` does not cover %s)"
                 (String.concat ", " missing))
        | None -> ())
      | None -> ())
    fd.A.fn_clauses;
  List.rev !errs

