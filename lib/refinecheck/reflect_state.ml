(** Refinement reflection, phase 1a (specs/2026-10-29-refinement-reflection-design.md
    §3, §4.4): the state the encoder reads.

    This module sits BELOW the encoder ([Refine_encode], [Refine_scope]) so the
    predicate translator and [resolve_sorts] can consult it, and below
    [Refine_reflect], which fills it once per module ([Refine_check.check_module])
    from the §2.1 fixpoint.  It holds no logic beyond lookups: the body
    translator and the unfolding generator live in [Refine_reflect] and reach
    the encoder through [unfold_hook].

    {1 The two stages (§4.4)}

    [arm_on] is false during stage 1, which is today's query byte for byte: the
    predicate translator's reflected-call arm only NOTES that it met a reflected
    function ([frontier_seen]) and fails as it always did.  Stage 2 re-runs the
    same obligation with [arm_on] set: the arm translates the call to the logic
    symbol, and [resolve_sorts] calls [unfold_hook] to add the guarded
    equations.  [Reflect_stage.two_stage] decides which stage's verdicts stand. *)

module Smt = March_refine.Smt

(** One reflected function's logic symbol (§3.1) and polymorphic signature:
    type variables are [Smt.SParam i], [0 <= i < fs_nvars]. *)
type fsig = {
  fs_sym : string;  (** the quoted base symbol, [|r:<origin>:<path>.<name>|] *)
  fs_name : string;  (** display name, [List.append] / [f/go] *)
  fs_params : Smt.sort list;
  fs_ret : Smt.sort;
  fs_nvars : int;
}

(** Reflection is on for the module being checked. *)
let active = ref false

(** Stage 2 is running: the reflected-call arm translates, and
    [resolve_sorts] unfolds. *)
let arm_on = ref false

(** Stage 1 met a call of a reflected function that stage 2 could translate:
    a stage-2 run is worth trying. *)
let frontier_seen = ref false

(** The witness interpreter confirmed a stage-1 violation (I7). *)
let confirmed = ref false

(** By base symbol. *)
let syms : (string, fsig) Hashtbl.t = Hashtbl.create 64

(** Call SITE -> the reflected base symbol it denotes (phase 1a review,
    C-1/C-2).  Keyed by the span of the application node: a call in program
    code is resolved by the termination graph's lexical walk (locals,
    parameters and lambda binders shadow; nested modules resolve innermost
    first; a name that two declarations, or an [alias]/[use] and a module,
    could supply is UNRESOLVED: [Refine_term.graph.ambiguous], and a function
    whose BODY calls such a name is not reflected at all, R6), and a call
    inside a signature's
    refinement predicate is resolved by the same walk in the scope where the
    predicate is written ([Refine_term.graph.pred_sites]).  A site that is not
    here (a local value, a parameter, an unresolved name, a predicate the walk
    never saw) is never unfolded: skip, never guess.  The ONE resolution rule
    of every channel: predicates, path conditions, `let` facts, subjects. *)
let call_sym : (March_ast.Ast.span, string) Hashtbl.t = Hashtbl.create 256

(** The walk is in a lemma that takes a function, or the definition of a
    function is being built "for any function": a function-typed value is a
    term, and stands for a pure function.  Off everywhere else: in program
    code a function value may print or read a clock, and a variable that
    holds one has no sort. *)
let fn_sorts : bool ref = ref false

(** The call sites, in the body of a program function, of a function defined
    for any function.  They have a meaning only while [fn_sorts] is on, for
    the body's own definition.  The check of the body itself is about the
    program that runs, where two such calls need not agree. *)
let definition_only : (March_ast.Ast.span, unit) Hashtbl.t = Hashtbl.create 16

(** `reveal f` (todo 2026-11-06-proof-reveal-and-local-fuel): the call sites
    of an [@[opaque]] function that would otherwise be reflected, with its
    symbol and display name.  Filled only when the program has a `reveal`
    statement; a site here resolves only while its function is revealed. *)
let hidden_call_sym : (March_ast.Ast.span, string * string) Hashtbl.t = Hashtbl.create 16

(** The functions a `reveal` statement in scope has revealed, as spelled. *)
let revealed : string list ref = ref []

(** `with fuel(f, N)` in scope: [f] as spelled, and its fuel. *)
let fuel_override : (string * int) list ref = ref []

(** Does a spelling (`f`, `Inner.f`) name the function displayed [display]
    (`f`, `Inner.f`, `M.Inner.f`)? *)
let names_fn ~(display : string) (spelled : string) : bool =
  let own d = d = spelled || String.ends_with ~suffix:("." ^ spelled) d in
  (* A local `fn` (`M.f/go`) has no name a hint can spell: the function it
     is written in stands for it, so `with fuel(f, n)` covers f's helpers. *)
  own display || (match String.index_opt display '/' with Some i -> own (String.sub display 0 i) | None -> false)

(** The fuel of the function displayed [display], under any `with fuel`
    in scope, else [default]. *)
let fuel_for ~(display : string) (default : int) : int =
  match List.find_opt (fun (f, _) -> names_fn ~display f) !fuel_override with
  | Some (_, n) -> n
  | None -> default

(** Phase 5 (D10): a specialised call site -> the expressions its logic symbol
    is applied to.  A call [g(xs, fn x -> x > k)] specialised as [g$k] passes
    [xs] and the lambda's capture [k], not the lambda: the call's own
    arguments are not the symbol's. Filled by [Refine_reflect.install]. *)
let site_args : (March_ast.Ast.span, March_ast.Ast.expr list) Hashtbl.t = Hashtbl.create 16

(** A specialised site -> how to rebuild its symbol's arguments from the
    call's arguments AS THEY ARE NOW.  The post checker renames a tail's inner
    binders apart (`Some(n) -> ap(1, fn z -> n)` reads `n$in`), but
    [site_args] was recorded from the source, so its capture `n` named the
    PARAMETER `n`, and a false `{Int | _ > 0}` proved (2026-12-14).  [None]
    when the call no longer has the recorded shape: then nothing is applied. *)
let site_args_of :
    (March_ast.Ast.span, March_ast.Ast.expr list -> March_ast.Ast.expr list option) Hashtbl.t =
  Hashtbl.create 16

(** The arguments the symbol at [sp] is applied to: [args], the call's own,
    unless the site is specialised.  A specialised call whose arguments no
    longer have the recorded shape gets NO arguments: a symbol never has zero parameters, so every caller's arity
    check declines it. *)
let args_at (sp : March_ast.Ast.span) (args : March_ast.Ast.expr list) : March_ast.Ast.expr list =
  match Hashtbl.find_opt site_args_of sp with
  | Some f -> (match f args with Some a -> a | None -> [])
  | None -> (match Hashtbl.find_opt site_args sp with Some a -> a | None -> args)

let resolve_site ?args (sp : March_ast.Ast.span) : string option =
  match args with
  | Some args when Hashtbl.mem site_args sp && args_at sp args = [] -> None
  | _ when Hashtbl.mem definition_only sp && not !fn_sorts -> None
  | _ ->
    match Hashtbl.find_opt call_sym sp with
    | Some s -> Some s
    | None -> (
      match Hashtbl.find_opt hidden_call_sym sp with
      | Some (s, display) when List.exists (names_fn ~display) !revealed -> Some s
      | _ -> None)

(** Instance symbol -> (argument sorts, result sort), filled by
    [resolve_sorts] when it renames a base symbol to an instance; read by the
    declaration preamble. *)
let instances : (string, Smt.sort list * Smt.sort) Hashtbl.t = Hashtbl.create 64

(** The opaque program-equality symbol of §3.5 ([eq$T]): one per sort
    instance, Bool-valued, uninterpreted.  Registered like a reflected symbol
    with signature [(T0, T0) -> Bool]. *)
let eq_sym = "|r:eq|"

(** `hash(x)` (2026-12-31): one uninterpreted symbol, at each argument sort
    an instance, Int-valued.  A proof gets congruence (the same value has the
    same hash) and nothing else: no range, no relation between the hashes of
    two values, none between a hash and `==` of a hand-written `Eq`.

    Why "the same value, the same hash" is true of the program.  The logic's
    values are the program's values up to structure, and in each runtime
    `hash` is a function of that structure alone:
    - the interpreter's `hash` builtin is [Eval_builtins.hash_value], a walk
      of the value (splitmix64 of an Int, FNV-1a of a String's bytes,
      `acc * 31 + h` over the parts of a container), with no state;
    - a compiled program calls `march_hash_int` / `march_hash_float` /
      `march_hash_string` (runtime/march_runtime.c), the same functions bit
      for bit, and the prelude's or a derived `impl Hash` for a container or
      a declared type, which combine the hashes of the parts and read nothing
      else;
    - `--target js` (runtime/march_runtime.mjs) computes the same and folds
      the result into the JS Int range: another function than the native
      one, and still a function of the value.  The logic never compares the
      hashes of two engines.
    A hand-written `impl Hash` cannot read a clock, a random source or any
    other state: the `Hash` interface is bounded by `needs ()`, and an impl
    whose `hash` reaches a capability is the error `cap_bound`
    (test: `reflect-fn-lemma`, "a Hash impl with an effect is rejected").
    An impl that panics or does not return gives no second value either.
    Nothing is assumed of what an impl computes: `hash(P(n))` stays unknown
    even when the program's `impl Hash(P)` is in sight. *)
let hash_sym = "|r:hash|"

(** Function values in lemmas ([Fn_value]): the datatype of a function and the
    symbol that applies one.  [apply(f, x)] is uninterpreted: a proof gets
    congruence and nothing else. *)
let fn_adt_name = "$Fn"

let apply_sym = "|r:apply|"

(** A named function as a value in a lemma (2027-01-01).  `Map.str_cmp`
    written where a lemma's callee takes a function is a CONSTANT of the
    function's sort.  The logic learns what it is one application at a time:
    [apply(apply(c, a), b) = f(a, b)], where [f] is the reflected function
    the name stands for, so the equation is [f]'s own definition and nothing
    else ([Refine_reflect.unfold]).  Constant symbol -> ([f]'s symbol, its
    arity, the constant's sort). *)
let fn_consts : (string, string * int * Smt.sort) Hashtbl.t = Hashtbl.create 8

(** A function's name written as a value in a lemma's declaration that got no
    constant, by the name's span: the function whose reflection was needed
    (the one a curried wrapper calls, or the named one itself).  For the
    "not reflected" warning only. *)
let fn_value_refused : (March_ast.Ast.span, string) Hashtbl.t = Hashtbl.create 8

(** The constant a function name written at [span] is, when a lemma may
    name it there.  Set by [Refine_reflect.install]; both translators (a
    lemma's body, a predicate) ask here. *)
let fn_value_term : (March_ast.Ast.span -> Smt.term option) ref = ref (fun _ -> None)

let fn_const_sym (flat : string) : string =
  let inner = if String.length flat >= 2 && flat.[0] = '|' then String.sub flat 1 (String.length flat - 2) else flat in
  "|fnval:" ^ inner ^ "|"

(** Is [k] (as written, or as z3 prints it) such a constant?  A model's
    value for one is the solver's own numbering of functions, which a
    counterexample never shows. *)
let is_fn_const_name (k : string) : bool =
  String.starts_with ~prefix:"|fnval:" k || String.starts_with ~prefix:"fnval:" k

(** §2.3 (D9): one logic symbol per Float operator in a reflected body.

    Until 2026-11-15 each was declared opaque (`declare-fun`), so a proof got
    only congruence and no Float law could be proved.  Each is now DEFINED
    (`define-fun`, [float_def]) by the IEEE-754 operation the program runs:
    binary64 with round-to-nearest-even, comparisons false on NaN (`fcmp olt`
    and friends in the compiled code, OCaml's float compare in the
    interpreter, JavaScript's on the JS target).  The emitted code uses no
    fast-math flag on these operators, so no contraction or reassociation can
    make the running program differ from the definition.  A body's `==` at
    Float is still the opaque program equality ([eq_sym], §3.5). *)
let float_ops : (string * (Smt.sort list * Smt.sort)) list =
  let f = Smt.SFloat in
  [ ("fadd", ([ f; f ], f)); ("fsub", ([ f; f ], f)); ("fmul", ([ f; f ], f)); ("fdiv", ([ f; f ], f));
    ("fneg", ([ f ], f)); ("flt", ([ f; f ], Smt.SBool)); ("fle", ([ f; f ], Smt.SBool));
    ("fgt", ([ f; f ], Smt.SBool)); ("fge", ([ f; f ], Smt.SBool)); ("fabs", ([ f ], f)); ("fsqrt", ([ f ], f)) ]

let float_sym (op : string) : string = "|r:float:" ^ op ^ "|"

(* By symbol, built once: [sig_of] asks for every base symbol it meets, and
   spelling all eleven symbols per question was a string per operator. *)
let float_sigs : (string, Smt.sort list * Smt.sort) Hashtbl.t =
  let t = Hashtbl.create 16 in
  List.iter (fun (op, s) -> Hashtbl.replace t (float_sym op) s) float_ops;
  t

let float_sig (f : string) : (Smt.sort list * Smt.sort) option = Hashtbl.find_opt float_sigs f

(** The IEEE body of a Float operator's symbol: the SMT-LIB expression over
    the parameters [a] (and [b]). *)
let float_body (op : string) : string option =
  match op with
  | "fadd" -> Some "(fp.add RNE a b)"
  | "fsub" -> Some "(fp.sub RNE a b)"
  | "fmul" -> Some "(fp.mul RNE a b)"
  | "fdiv" -> Some "(fp.div RNE a b)"
  | "fneg" -> Some "(fp.neg a)"
  | "flt" -> Some "(fp.lt a b)"
  | "fle" -> Some "(fp.leq a b)"
  | "fgt" -> Some "(fp.gt a b)"
  | "fge" -> Some "(fp.geq a b)"
  (* `float_abs` is fabs/Math.abs/abs_float on every backend (the WASM
     runtime's since 2026-11-15); `math_sqrt` is the correctly rounded IEEE
     square root on every backend. *)
  | "fabs" -> Some "(fp.abs a)"
  | "fsqrt" -> Some "(fp.sqrt RNE a)"
  | _ -> None

(** The `define-fun` of a Float operator's symbol [f], or [None] when [f] is
    not one. *)
let float_def (f : string) : string option =
  List.find_map
    (fun (op, (ps, r)) ->
      if float_sym op <> f then None
      else
        Option.map
          (fun body ->
            let params = List.mapi (fun i s -> Printf.sprintf "(%s %s)" (if i = 0 then "a" else "b") (Smt.string_of_sort s)) ps in
            Printf.sprintf "(define-fun %s (%s) %s %s)\n" f (String.concat " " params) (Smt.string_of_sort r) body)
          (float_body op))
    float_ops

(** §2.3 (D9): a string literal in a reflected body is a constant of the
    opaque [$Str] sort named by its content, so every body and every
    predicate that spells the same literal names the same value.  A query
    that mentions one states its byte length and that it differs from every
    other literal it mentions ([Refine_reflect.unfold]). *)
let str_lits : (string, string) Hashtbl.t = Hashtbl.create 16

let str_sort = Smt.sdata "$Str"
let concat_sym = "$strcat"

(* String order (2026-12-24).  `<`, `<=`, `>`, `>=` at String compare the
   Int keys [key_sym] gives the two strings.  The key is uninterpreted.  Any
   finite set of strings embeds in Int by its order, so every fact the
   solver derives from key comparisons is true of byte-wise string order.
   The order itself is transitive and irreflexive for free; the facts
   [Refine_reflect.unfold] adds make it total (different strings have
   different keys) and pin the order of the literals in the query. *)
let key_sym = "$strkey"

(* `string_starts_with(s, p)` (2026-12-31) is an uninterpreted relation on
   strings.  [Refine_reflect.unfold] adds, for the ground applications of a
   query, four facts.  Each holds of every runtime:

   - native (`march_string_starts_with`, runtime/march_runtime.c):
     `s.len >= p.len` and the first `p.len` bytes are equal (memcmp);
   - the interpreter (lib/eval/eval_builtins.ml): the same test on OCaml
     strings, which are bytes;
   - JavaScript (runtime/march_runtime.mjs): `s.startsWith(p)` on UTF-16
     code units.  Byte length there is the length of the encoding
     (`march_encode_bytes`), which a code-unit prefix never exceeds: a unit
     encodes to 1..3 bytes, a surrogate pair to 4, and a pair cut in two
     leaves a lone surrogate of 3.

   The facts: a string starts with itself; with the empty string;
   `starts(a, b)` and `starts(b, c)` give `starts(a, c)`; and `starts(a, b)`
   gives `len(b) <= len(a)`.  Nothing else is assumed: in particular not
   that two strings are equal, nor anything about a literal's content. *)
let prefix_sym = "$strpre"
(* A byte of a string (2026-12-31).  `string_byte_at(s, i)` is the
   uninterpreted [byte_sym] of the string and the index: a builtin that reads
   an immutable value, so equal arguments give equal results, and that is all
   the symbol says.  [Refine_reflect.unfold] adds, for each application in a
   query, what every runtime guarantees (C, the interpreter, JS): the result
   is in -1..255, and it is -1 exactly when the index is outside the
   string. *)
let byte_sym = "$strbyte"

(* Pure string builtins as unknown functions (2027-01-01).  Each builtin
   below is one uninterpreted symbol of its arguments: equal arguments give
   equal results, and NOTHING else is stated, not a length, not that a split
   joins back, not that a slice is inside its string.  That is sound exactly
   when the builtin is a function of its arguments alone, in every runtime
   (native `runtime/march_runtime.c`, the interpreter
   `lib/eval/eval_builtins.ml`, JavaScript `runtime/march_runtime.mjs`).
   Each reads immutable strings (and Ints, and a list of strings) and no
   other state: no locale, no environment, no clock, no allocation address.

   - `string_split`: native and the interpreter cut at each occurrence of
     the separator's bytes (an empty separator cuts at UTF-8 code points,
     by the fixed rule `march_utf8_piece_len`); JS `s.split(sep)` /
     `Array.from(s)`.
   - `string_join`: concatenation in list order in all three.
   - `string_slice`: the byte range, clamped to the string (JS through the
     string's byte view, which is computed from the string alone).
   - `string_index_of`, `string_last_index_of`: the first / last byte
     offset of the needle (`memmem` / a loop; JS `indexOf` / `lastIndexOf`
     turned into a byte offset).
   - `string_contains`, `string_ends_with`: `memmem` / `memcmp` on the
     bytes; JS `includes` / `endsWith`.
   - `string_to_lowercase`: native and the interpreter map the 26 ASCII
     letters byte by byte (`march_ascii_lower`, `String.lowercase_ascii`;
     neither reads the C locale).  JS `toLowerCase()` is the Unicode
     default case mapping, which ECMAScript defines without the locale
     (`toLocaleLowerCase` is the locale one, and is not used).  The three
     are not one function (JS also lowers non-ASCII letters); each is a
     function, and the logic never compares two runtimes.
   - `string_reverse`: the bytes in reverse order natively and in the
     interpreter; JS reverses the code points.  Each reads the string only.
   - `string_to_int`: a decimal parse of the bytes with a fixed range.
   A builtin that stops the program for some argument gives no second value
   either.  The sorts are the built-in `List` and `Option` datatypes'
   ([Refine_encode.adt_sort_name], checked where the encoder is in scope:
   [Refine_reflect.str_fn_sorts_ok]). *)
let list_adt = "M_List"
let option_adt = "M_Option"

let str_fn_ops : (string * (Smt.sort list * Smt.sort)) list =
  let s = str_sort and i = Smt.SInt in
  let strs = Smt.SData (list_adt, [ s ]) and opt_int = Smt.SData (option_adt, [ i ]) in
  [ ("string_split", ([ s; s ], strs));
    ("string_join", ([ strs; s ], s));
    ("string_slice", ([ s; i; i ], s));
    ("string_index_of", ([ s; s ], opt_int));
    ("string_last_index_of", ([ s; s ], opt_int));
    ("string_contains", ([ s; s ], Smt.SBool));
    ("string_ends_with", ([ s; s ], Smt.SBool));
    ("string_to_lowercase", ([ s ], s));
    ("string_reverse", ([ s ], s));
    ("string_to_int", ([ s ], opt_int)) ]

let str_fn_sym (op : string) : string = "|r:str:" ^ op ^ "|"

let str_fn_sigs : (string, string * (Smt.sort list * Smt.sort)) Hashtbl.t =
  let t = Hashtbl.create 16 in
  List.iter (fun (op, sg) -> Hashtbl.replace t (str_fn_sym op) (op, sg)) str_fn_ops;
  t

(* Int bit operations (2026-12-24).  `int_and` at two non-literal operands,
   a shift by a non-literal amount and `int_popcount` are uninterpreted Int
   functions.  [Refine_reflect.unfold] adds the bounds that hold of the
   63-bit two's-complement operation for each ground application in a
   query.  Everything else about bits is arithmetic and is translated
   exactly ([Refine_reflect.builtin]). *)
let and_sym = "$intand"
let shl_sym = "$intshl"
let shr_sym = "$intshr"
let pop_sym = "$intpop"
let bit_syms = [ and_sym, 2; shl_sym, 2; shr_sym, 2; pop_sym, 1 ]

(** The Int builtins with an arithmetic meaning, and their arity. *)
let int_ops =
  [ "int_abs", 1; "int_not", 1; "int_and", 2; "int_or", 2; "int_xor", 2; "int_shl", 2; "int_shr", 2; "int_popcount", 1 ]

(** The name a DIRECT call of an Int builtin in a predicate carries until
    its arguments are translated ([Refine_scope]): never sent to the solver. *)
let int_sym (op : string) : string = "|r:int:" ^ op ^ "|"

(** [int_ops] and the two that are division ([Refine_reflect.div_ops] in a
    body): in a predicate they are read with a constant non-zero divisor. *)
let int_pred_ops = int_ops @ [ "int_div", 2; "int_mod", 2 ]

let int_op_of_sym (f : string) : string option =
  List.find_map (fun (op, _) -> if int_sym op = f then Some op else None) int_pred_ops

(* `a & b`.  Two literals fold.  A literal mask `2^k - 1` keeps the low `k`
   bits, which is `a mod 2^k` (SMT `mod` is never negative), for a negative
   `a` too.  Anything else is the uninterpreted [and_sym], whose bounds
   [Refine_reflect.unfold] adds. *)
let rec const (t : Smt.term) : int option =
  (* A constant spelled as arithmetic (`65536 * 65536 - 1`), when no step
     leaves 63 bits. *)
  let add a b = let r = a + b in if (a >= 0) = (b >= 0) && (r >= 0) <> (a >= 0) then None else Some r in
  let mul a b =
    if a = 0 || b = 0 then Some 0
    else if a = min_int || b = min_int then None
    else let r = a * b in if r / b = a && r <> min_int then Some r else None
  in
  let neg a = if a = min_int then None else Some (-a) in
  let bin f a b = match const a, const b with Some x, Some y -> f x y | _ -> None in
  match t with
  | Smt.IntLit n -> Some n
  | Smt.Add (a, b) -> bin add a b
  | Smt.Sub (a, b) -> bin (fun x y -> Option.bind (neg y) (add x)) a b
  | Smt.Mul (a, b) -> bin mul a b
  | Smt.MulLit (k, a) -> Option.bind (const a) (mul k)
  | Smt.Neg a -> Option.bind (const a) neg
  | _ -> None

let bit_and (x : Smt.term) (y : Smt.term) : Smt.term =
  let lit t = match const t with Some n -> Smt.IntLit n | None -> t in
  let x = lit x and y = lit y in
  let mask m = m >= 0 && m < max_int && m land (m + 1) = 0 in
  match x, y with
  | Smt.IntLit a, Smt.IntLit b -> Smt.IntLit (a land b)
  | t, Smt.IntLit m | Smt.IntLit m, t when mask m -> if m = 0 then Smt.IntLit 0 else Smt.ModLit (t, m + 1)
  | Smt.IntLit _, t -> Smt.App (and_sym, [ t; x ])
  | _ -> Smt.App (and_sym, [ x; y ])

(** The term of Int builtin [op] at translated arguments.  Int is 63 bits
    in two's complement; `+`, `-`, `*` stop the program on overflow, and the
    operations here cannot overflow except `int_shl`. *)
let int_term (op : string) (args : Smt.term list) : Smt.term option =
  match op, args with
  | "int_abs", [ x ] ->
    (* `int_abs` wraps at the smallest Int and returns it. *)
    Some (Smt.Ite (Smt.Lt (x, Smt.IntLit 0), Smt.Ite (Smt.Eq (x, Smt.IntLit min_int), x, Smt.Neg x), x))
  | "int_not", [ x ] -> Some (Smt.Sub (Smt.Neg x, Smt.IntLit 1))
  | "int_and", [ x; y ] -> Some (bit_and x y)
  (* For two's-complement integers of any width, `a + b == (a | b) + (a & b)`
     and `a ^ b == (a | b) - (a & b)`. *)
  | "int_or", [ x; y ] -> Some (Smt.Sub (Smt.Add (x, y), bit_and x y))
  | "int_xor", [ x; y ] -> Some (Smt.Sub (Smt.Add (x, y), Smt.MulLit (2, bit_and x y)))
  (* An arithmetic shift rounds down: SMT `div` by a positive literal. *)
  | "int_shr", [ x; n ] when (match const n with Some n -> n >= 0 && n <= 61 | None -> false) ->
    Some (Smt.DivLit (x, 1 lsl Option.get (const n)))
  | "int_shr", [ x; n ] -> Some (Smt.App (shr_sym, [ x; n ]))
  | "int_shl", [ x; nt ] when (match const nt with Some n -> n >= 0 && n <= 61 | None -> false) ->
    let n = Option.get (const nt) in
    (* `a * 2^n` when that fits in 63 bits.  When it does not, the result is
       whatever the backend gives (a stop or a wrapped value): unknown here. *)
    let p = Smt.MulLit (1 lsl n, x) in
    Some (Smt.Ite (Smt.And (Smt.Ge (p, Smt.IntLit min_int), Smt.Le (p, Smt.IntLit max_int)), p, Smt.App (shl_sym, [ x; nt ])))
  | "int_shl", [ x; n ] -> Some (Smt.App (shl_sym, [ x; n ]))
  | "int_popcount", [ x ] -> Some (Smt.App (pop_sym, [ x ]))
  | _ -> None

let str_lit_sym (s : string) : string =
  let f = "|r:str:" ^ Digest.to_hex (Digest.string s) ^ "|" in
  Hashtbl.replace str_lits f s;
  f

(** Per stage-2 run: the unfolding budget was hit (§3.9), a depth-1 call was
    left unfolded, and the assumption literals naming each unfolding with the
    display name of the function it defines (the [uses:] note, §2.4). *)
let budget_hit = ref false

let fuel_pending = ref false

let literal_owner : (string, string) Hashtbl.t = Hashtbl.create 32

(** Debug counters ([MARCH_REFLECT_DEBUG=1] prints them, bin/main.ml). *)
let stage2_runs = ref 0

let stage2_queries = ref 0

let stage2_neg_hits = ref 0

(** Pattern links in a lemma body (§4.3): inside `Cons(_, t) ->` on `xs`,
    [(t, xs, "Cons", 1)] says `t = Cons_1(xs)`, which an induction step needs
    to meet its hypothesis about `t` with the unfolding of `f(xs)`.  Set per
    obligation from the path's `$link:` facts ([Refine_call]); stage 2 states
    each one whose two names the query declares. *)
let links : (string * string * string * int) list ref = ref []

let link_prefix = "$link:"

(** Filled by [Refine_reflect]: the stage-2 augmentation of a query, given
    its declarations, goal and assumptions BEFORE sort resolution. *)
let unfold_hook :
    ((string * Smt.sort) list -> Smt.term -> Smt.term list -> (string * Smt.sort) list * Smt.term list) ref =
  ref (fun d _ a -> (d, a))

(** Instance symbol -> its base symbol ([|r:x@Int|] -> [|r:x|]), filled
    with [instances]. *)
let instance_base : (string, string) Hashtbl.t = Hashtbl.create 64

(** The D17 hash of each reflected function (§7.1, I8), by base symbol: BLAKE3
    over its source text, its R-status and definition, and the [==] reading
    of every type its body compares at.  Filled by [Refine_reflect.install]. *)
let logic_hash : (string, string) Hashtbl.t = Hashtbl.create 64

(** The same, by display name ([inc], [List.length], [Inner.dbl]) and source
    file, for [--dump-impl-hashes] (whose rows are TIR names) and the LSP
    dependency key.  Two functions of one display name ([f/go] twice) keep
    both, sorted. *)
let logic_by_name : (string, (string * string) list) Hashtbl.t = Hashtbl.create 64

(** The display name and declaring file of each reflected base symbol. *)
let sym_origin : (string, string * string) Hashtbl.t = Hashtbl.create 64

(** The reflected base symbols of `ghost fn`s.  A ghost function is erased
    before the program runs, so the parity net ([Reflect_parity]) reads its
    interpreter running out of fuel as "not compared", not as a failure. *)
let ghost_syms : (string, unit) Hashtbl.t = Hashtbl.create 16

(** Every reflected function in the frontier of ANY stage-2 query the
    current check ran (§7.2, I8): the frontier, not the unsat core, so a
    definition a cold run needed and a warm run did not still keys the
    dependents.  Base symbol -> unit; read by [--reflect-deps]. *)
let check_frontier : (string, unit) Hashtbl.t = Hashtbl.create 64

(** The CONTRACT hash of every function of the program (review round 1 of
    phase 1b): BLAKE3 over its attributes, its head's source text (from its
    name to the start of its last clause's body: parameter and return
    refinements included, position-free) and whether it is reflected.  A
    caller's proof relies on a callee's contract and reflectability even
    when no body of the callee is in any frontier, so the LSP keys a file on
    the contract of every cross-file function it calls ([contract_edges])
    as well as on its frontier.  (file, display name, hash), by unit id of
    the termination graph. *)
let contract_defs : (string * string * string) array Lazy.t ref = ref (lazy [||])

(** The call and reference edges of the termination graph, (source unit,
    destination unit): a callee's reflectability rests on its own callees,
    so a caller's key covers every function it reaches. *)
let contract_edges : (int * int) list Lazy.t ref = ref (lazy [])

(** The units reachable from any unit declared in [file] (itself excluded:
    the file's own functions are its definitions, not its dependencies). *)
let contract_reach (file : string) : (string * string * string) list =
  let defs = Lazy.force !contract_defs in
  let n = Array.length defs in
  let succ = Array.make n [] in
  List.iter (fun (a, b) -> if a < n && b < n then succ.(a) <- b :: succ.(a)) (Lazy.force !contract_edges);
  let seen = Array.make n false in
  let rec go v = if not seen.(v) then begin seen.(v) <- true; List.iter go succ.(v) end in
  Array.iteri (fun i (f, _, _) -> if f = file then go i) defs;
  List.filter_map (fun i -> let (f, _, _) as d = defs.(i) in if seen.(i) && f <> file then Some d else None)
    (List.init n Fun.id)

(** The base symbol of a reflected application's head (base or instance). *)
let base_of (f : string) : string option =
  if Hashtbl.mem logic_hash f then Some f
  else match Hashtbl.find_opt instance_base f with Some b -> Some b | None -> None

(** The D17 comment lines of a stage-2 query (§7.1): one per reflected
    definition in its frontier, read off the unfolding facts
    ([lit => equations], the left-hand side of each equation naming the
    function), sorted.  [""] for a query with no unfolding, so no other
    query's text moves. *)
let d17_lines (assumptions : Smt.term list) : string =
  let acc = ref [] in
  let rec lhs (t : Smt.term) =
    match t with
    | Smt.And (a, b) -> lhs a; lhs b
    | Smt.Implies (_, e) -> lhs e
    | Smt.Eq (Smt.App (f, _), _) -> (
      match base_of f with
      | Some b when not (List.mem b !acc) -> acc := b :: !acc
      | _ -> ())
    | _ -> ()
  in
  List.iter
    (function
      | Smt.Implies (Smt.Const lit, body) when String.length lit > 5 && String.sub lit 0 5 = "|$ru_" -> lhs body
      | _ -> ())
    assumptions;
  String.concat ""
    (List.map
       (fun b -> Printf.sprintf "; reflect %s blake3=%s\n" b (Option.value ~default:"-" (Hashtbl.find_opt logic_hash b)))
       (List.sort compare !acc))

(** The logic hash a post-TIR function named [tir_name] carries in
    [--dump-impl-hashes] (§7.2, I9): its reflected function's D17 hash, or
    [None] ([-]) for an unreflected one.  The entry module's functions are
    unprefixed in TIR exactly as their display names are; a specialisation
    of a polymorphic reflected function ([f$Int]) carries [f]'s hash.  Two
    functions of one display name give the hash of both (the conservative
    side: either body's edit changes it). *)
let logic_hash_of_name (tir_name : string) : string option =
  let of_entries = function
    | [] -> None
    | [ (_, h) ] -> Some h
    | es -> Some (March_cas.Blake3.hash_string (String.concat "\000" (List.map snd es)))
  in
  match Hashtbl.find_opt logic_by_name tir_name with
  | Some es -> of_entries es
  | None -> (
    match String.index_opt tir_name '$' with
    | Some i when i > 0 -> (
      let base = String.sub tir_name 0 i in
      let poly =
        Hashtbl.fold
          (fun sym (n, _) acc -> acc || (n = base && match Hashtbl.find_opt syms sym with Some fs -> fs.fs_nvars > 0 | None -> false))
          sym_origin false
      in
      if poly then of_entries (Option.value ~default:[] (Hashtbl.find_opt logic_by_name base)) else None)
    | _ -> None)

(** The logic hash that enters a function's hot-reload slot hash (§7.2, I9,
    narrowed): [logic_hash_of_name] restricted to the reflected definitions
    some stage-2 query of this build unfolded ([check_frontier], the frontier,
    so the safe superset of the unsat cores).  A reflected function no proof
    used carries no logic hash in its slot, so a hot patch may change its body:
    the patch build re-checks the whole program, and no running proof rests on
    the old body.  [None] when no proof used it. *)
let used_logic_hash_of_name (tir_name : string) : string option =
  let used (name, file) =
    Hashtbl.fold
      (fun sym () acc ->
        acc
        || (match base_of sym with
            | Some b -> Hashtbl.find_opt sym_origin b = Some (name, file)
            | None -> false))
      check_frontier false
  in
  let of_name name =
    match Hashtbl.find_opt logic_by_name name with
    | None -> None
    | Some es -> (
      match List.filter (fun (file, _) -> used (name, file)) es with
      | [] -> None
      | [ (_, h) ] -> Some h
      | es -> Some (March_cas.Blake3.hash_string (String.concat "\000" (List.map snd es))))
  in
  match Hashtbl.find_opt logic_by_name tir_name with
  | Some _ -> of_name tir_name
  | None -> (
    (* A specialisation [f$T] of a polymorphic reflected [f]: [f]'s entries,
       exactly when [logic_hash_of_name] gives it [f]'s hash. *)
    match String.index_opt tir_name '$' with
    | Some i when i > 0 && logic_hash_of_name tir_name <> None -> of_name (String.sub tir_name 0 i)
    | _ -> None)

let reset () =
  active := false;
  Hashtbl.reset instance_base;
  Hashtbl.reset logic_hash;
  Hashtbl.reset logic_by_name;
  Hashtbl.reset sym_origin;
  Hashtbl.reset ghost_syms;
  Hashtbl.reset check_frontier;
  contract_defs := lazy [||];
  contract_edges := lazy [];
  arm_on := false;
  frontier_seen := false;
  confirmed := false;
  Hashtbl.reset syms;
  Hashtbl.reset call_sym;
  Hashtbl.reset hidden_call_sym;
  Hashtbl.reset definition_only;
  Hashtbl.reset site_args;
  Hashtbl.reset site_args_of;
  Hashtbl.reset instances;
  Hashtbl.reset literal_owner;
  ()

let is_sym (f : string) = Hashtbl.mem syms f || f = concat_sym || f = key_sym || f = prefix_sym || f = byte_sym || List.mem_assoc f bit_syms || int_op_of_sym f <> None || f = eq_sym || f = hash_sym || f = apply_sym || float_sig f <> None || Hashtbl.mem str_fn_sigs f || Hashtbl.mem str_lits f || Hashtbl.mem fn_consts f

(** The instance symbol of base [base] at [tag]: [|r:x|] -> [|r:x@tag|]. *)
let instance_name (base : string) (tag : string) : string =
  let n = String.length base in
  if n >= 2 && base.[n - 1] = '|' then String.sub base 0 (n - 1) ^ "@" ^ tag ^ "|" else base ^ "@" ^ tag

let is_instance (f : string) = Hashtbl.mem instances f

(** The signature of a base symbol, [eq_sym] included. *)
let sig_of (f : string) : fsig option =
  if f = concat_sym then
    Some { fs_sym = f; fs_name = "string_concat"; fs_params = [ str_sort; str_sort ]; fs_ret = str_sort; fs_nvars = 0 }
  else if f = key_sym then
    Some { fs_sym = f; fs_name = "string order key"; fs_params = [ str_sort ]; fs_ret = Smt.SInt; fs_nvars = 0 }
  else if f = prefix_sym then
    Some { fs_sym = f; fs_name = "string_starts_with"; fs_params = [ str_sort; str_sort ]; fs_ret = Smt.SBool; fs_nvars = 0 }
  else if f = byte_sym then
    Some { fs_sym = f; fs_name = "string_byte_at"; fs_params = [ str_sort; Smt.SInt ]; fs_ret = Smt.SInt; fs_nvars = 0 }
  else if int_op_of_sym f <> None then
    let n = List.assoc (Option.get (int_op_of_sym f)) int_pred_ops in
    Some { fs_sym = f; fs_name = f; fs_params = List.init n (fun _ -> Smt.SInt); fs_ret = Smt.SInt; fs_nvars = 0 }
  else if List.mem_assoc f bit_syms then
    Some { fs_sym = f; fs_name = f; fs_params = List.init (List.assoc f bit_syms) (fun _ -> Smt.SInt); fs_ret = Smt.SInt; fs_nvars = 0 }
  else if f = eq_sym then
    Some { fs_sym = eq_sym; fs_name = "=="; fs_params = [ Smt.SParam 0; Smt.SParam 0 ]; fs_ret = Smt.SBool; fs_nvars = 1 }
  else if f = hash_sym then
    Some { fs_sym = hash_sym; fs_name = "hash"; fs_params = [ Smt.SParam 0 ]; fs_ret = Smt.SInt; fs_nvars = 1 }
  else if f = apply_sym then
    Some
      { fs_sym = f; fs_name = "a function"; fs_params = [ Smt.SData (fn_adt_name, [ Smt.SParam 0; Smt.SParam 1 ]); Smt.SParam 0 ];
        fs_ret = Smt.SParam 1; fs_nvars = 2 }
  else
    match Hashtbl.find_opt str_fn_sigs f with
    | Some (op, (ps, r)) -> Some { fs_sym = f; fs_name = op; fs_params = ps; fs_ret = r; fs_nvars = 0 }
    | None ->
    match float_sig f with
    | Some (ps, r) -> Some { fs_sym = f; fs_name = f; fs_params = ps; fs_ret = r; fs_nvars = 0 }
    | None when Hashtbl.mem str_lits f -> Some { fs_sym = f; fs_name = f; fs_params = []; fs_ret = str_sort; fs_nvars = 0 }
    | None when Hashtbl.mem fn_consts f ->
      let _, _, sort = Hashtbl.find fn_consts f in
      Some { fs_sym = f; fs_name = f; fs_params = []; fs_ret = sort; fs_nvars = 0 }
    | None -> Hashtbl.find_opt syms f

(** A Bool-valued logic application (base or instance): a formula. *)
let returns_bool (f : string) : bool =
  match sig_of f with
  | Some s -> s.fs_ret = Smt.SBool
  | None -> ( match Hashtbl.find_opt instances f with Some (_, r) -> r = Smt.SBool | None -> false)

(** The prefix of a stage-2 assumption literal: [|$ru_<k>:<function>|]. *)
let literal_prefix = "$ru_"

(** The function of the first call left unfolded in this stage-2 run. *)
let fuel_fn = ref ""

(** Register a reflected function's symbol. *)
let register (fs : fsig) : unit = Hashtbl.replace syms fs.fs_sym fs

(** The function a stage-2 literal (as z3 prints it, unquoted) names. *)
let literal_function (lit : string) : string option =
  if String.starts_with ~prefix:literal_prefix lit then
    match String.index_opt lit ':' with
    | Some i -> Some (String.sub lit (i + 1) (String.length lit - i - 1))
    | None -> None
  else None

(** Why a function that exists is not reflected, by display name (its first
    blocker, §2.4): the text of the predicate warning. *)
let blocked_by_name : (string, string * March_ast.Ast.span) Hashtbl.t = Hashtbl.create 64

(** At the call site [sp], in a position stage 2 translates: does it denote a
    reflected function AND is this stage 2?  In stage 1 such a site only
    records that stage 2 has a frontier. *)
let stage2_call_at ~args (sp : March_ast.Ast.span) : bool =
  !active
  && resolve_site ~args sp <> None
  &&
  if !arm_on then true
  else begin
    frontier_seen := true;
    false
  end

(** Is the `negate` applied at [sp] the builtin (phase 1a review C-3)?  A
    literal `-2` is `negate(2)`, which a user `fn negate` captures.  Set per
    module from the termination graph's resolution of that site; the default
    (no module set up) is the builtin. *)
let negate_builtin_at : (March_ast.Ast.span -> bool) ref = ref (fun _ -> true)

(** Type names (bare) with a hand-written [impl Eq] (§3.5): the
    [predicate_eq_structural] warning reads it. *)
let hand_eq : (string, unit) Hashtbl.t = Hashtbl.create 16
