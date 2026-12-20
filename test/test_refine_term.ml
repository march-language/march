(* Termination checking (specs/2026-10-26-termination-checking-design.md).

   Phase 0 ([report_suite], group `termination-report`): the §3.2 call graph
   (direct, lambda and reference edges) and the COUNT classifier, read only by
   `--termination-report`.  Every row is the design's §0.1 table; each asserts
   the (shape, class) pair, never an exit code.

   None of these needs z3: phase 0 and the structural certificate are
   syntactic.  They parse and desugar exactly as the driver does, so a call
   inside a nested module carries its qualified spelling. *)

module RT = March_refinecheck.Refine_term

let parse src =
  let lexbuf = Lexing.from_string src in
  March_parser.Parse.module_of_lexbuf lexbuf

let desugar src = March_desugar.Desugar.desugar_module (parse src)

let analyze src =
  let m = desugar src in
  RT.analyze ~file_mod:m.March_ast.Ast.mod_name.March_ast.Ast.txt m.March_ast.Ast.mod_decls

let row_of t name = List.find_opt (fun (r : RT.row) -> r.RT.r_name = name) (RT.rows t)

let contains (hay : string) (needle : string) : bool =
  let n = String.length needle and h = String.length hay in
  let rec go i = i + n <= h && (String.sub hay i n = needle || go (i + 1)) in
  go 0

let m body = "mod M do\n" ^ body ^ "\nend\n"

(* (shape, class, mutual) of [name], or a sentinel the assertion prints. *)
let shape_class src name =
  match row_of (analyze (m src)) name with
  | Some r -> (r.RT.r_shape, r.RT.r_class, r.RT.r_mutual)
  | None -> ("<no row>", "", false)

let check_row name src ~shape ~cls ?(mutual = false) () =
  Alcotest.(check (triple string string bool))
    (name ^ " (shape, class, mutual)") (shape, cls, mutual) (shape_class src name)

let no_row src name =
  Alcotest.(check bool) (name ^ " has no row") true (row_of (analyze (m src)) name = None)

let case name f = Alcotest.test_case name `Quick f

let t1 = {|
  fn spin(n : Int) : Int do spin(n) end
|}

let t2 = {|
  fn up(n : Int) : Int do if n == 100 do 0 else up(n + 1) end end
|}

let t3 = {|
  fn ev(n : Int) : Bool do if n == 0 do true else od(n - 1) end end
  fn od(n : Int) : Bool do if n == 0 do false else ev(n - 1) end end
|}

let t4 = {|
  fn down(n : Int) : Int do if n == 0 do 0 else down(n - 1) end end
|}

let t5 = {|
  fn fib(n : Int) : Int do if n < 2 do n else fib(n - 1) + fib(n - 2) end end
|}

let t7 = {|
  fn len2(xs : List(Int)) : Int do
    match xs do
      Nil -> 0
      Cons(_, t) -> 1 + len2(t)
    end
  end
|}

let t8 = {|
  fn ack(m : Int, n : Int) : Int do
    if m == 0 do n + 1
    else if n == 0 do ack(m - 1, 1)
    else ack(m - 1, ack(m, n - 1)) end end
  end
|}

let t9 = {|
  fn bits(n : Int) : Int do if n <= 0 do 0 else 1 + bits(n / 2) end end
|}

let t9b = {|
  fn bits1(n : Int) : Int do if n <= 0 do 0 else 1 + bits1(n / 1) end end
  fn same(n : Int) : Int do if n <= 0 do 0 else 1 + same(n - 0) end end
  fn grow(n : Int) : Int do if n <= 0 do 0 else 1 + grow(n - (0 - 1)) end end
|}

let t10b = {|
  fn h(i : Int) : Int do
    fn go3(i : Int) : Int do 1 + go3(i + 1) end
    go3(i)
  end
|}

let t11 = {|
  fn apply2(g : Int -> Int, x : Int) : Int do g(x) end
  fn h(x : Int) : Int do apply2(h, x) end
|}

(* [List.fold_left] stands in for the stdlib's (the unit tests prepend no
   stdlib): an undeclared name is UNRESOLVED, which would certify nothing
   for a different reason than the one under test. *)
let t11b = {|
  mod List do
    fn fold_left(xs, acc, f) do
      match xs do
        Nil -> acc
        Cons(h, t) -> fold_left(t, f(acc, h), f)
      end
    end
  end
  fn viafold(n : Int) : Int do List.fold_left([n], 0, fn (acc, x) -> acc + viafold(x)) end
|}

(* Prelude's `length` uses a local `fn go`; a user's own top-level `go` must
   not pick up its call (typecheck_tailcall.ml's scoping note).  Without the
   scope, `length -> go(top) -> length` is a forged two-member SCC. *)
let shadowing = {|
  fn length(xs : List(Int)) : Int do
    fn go(ys : List(Int), acc : Int) : Int do
      match ys do
        Nil -> acc
        Cons(_, t) -> go(t, acc + 1)
      end
    end
    go(xs, 0)
  end
  fn go(n : Int) : Int do length(Cons(n, Nil)) end
|}

let nested = {|
  mod Inner do
    fn boom(n : Int) : Int do if n <= 0 do 0 else 1 + boom(n - 1) end end
  end
|}

(* The driver prepends the stdlib with BARE intra-module calls inside its
   [DMod]s (List's own `fold_left(t, ..)`).  Parsed, not desugared, to keep
   the call bare, as it reaches the checker.  A top-level-first lookup tied
   `L.fold_left` to the entry's own `fold_left` (a forged SCC). *)
let lexical = {|
  mod L do
    fn fold_left(xs : List(Int), acc : Int) : Int do
      match xs do
        Nil -> acc
        Cons(h, t) -> fold_left(t, acc + h)
      end
    end
  end
  fn fold_left(d : List(Int), acc : Int) : Int do L.fold_left(d, acc) end
|}

let analyze_raw src =
  let m = parse src in
  RT.analyze ~file_mod:m.March_ast.Ast.mod_name.March_ast.Ast.txt m.March_ast.Ast.mod_decls

(* The stack pass's own verdict on [src]: its warnings, by message. *)
let tail_warnings src =
  let d = desugar (m src) in
  let errs, _ = March_typecheck.Typecheck.check_module d in
  List.filter_map
    (fun (x : March_errors.Errors.diagnostic) ->
      if x.March_errors.Errors.code = March_errors.Errors.Code.non_tail_recursion
      then Some x.March_errors.Errors.message else None)
    errs.March_errors.Errors.diagnostics

let report_suite =
  [ case "t1 spin: the argument is the parameter, no metric" (fun () ->
        check_row "spin" t1 ~shape:"none" ~cls:"?" ());
    case "t2 up: ascending, `== 100` bounds nothing" (fun () ->
        check_row "up" t2 ~shape:"int-asc" ~cls:"C" ());
    case "t3 ev/od: descending, mutual, `== 0` bounds nothing" (fun () ->
        check_row "ev" t3 ~shape:"int-dec" ~cls:"C" ~mutual:true ();
        check_row "od" t3 ~shape:"int-dec" ~cls:"C" ~mutual:true ());
    case "t4 down: descending, unbounded" (fun () ->
        check_row "down" t4 ~shape:"int-dec" ~cls:"C" ());
    case "t5 fib: descending, `n < 2` bounds it" (fun () ->
        check_row "fib" t5 ~shape:"int-dec" ~cls:"B" ());
    case "t7 len2: structural" (fun () ->
        check_row "len2" t7 ~shape:"structural" ~cls:"A" ());
    case "t8 ack: lexicographic only" (fun () ->
        check_row "ack" t8 ~shape:"lex" ~cls:"D" ());
    case "t9 bits: `n / 2` with `n <= 0` exit" (fun () ->
        check_row "bits" t9 ~shape:"int-dec" ~cls:"B" ());
    case "t9b: `n / 1`, `n - 0`, `n - (0 - 1)` are no metric" (fun () ->
        check_row "bits1" t9b ~shape:"none" ~cls:"?" ();
        check_row "same" t9b ~shape:"none" ~cls:"?" ();
        check_row "grow" t9b ~shape:"none" ~cls:"?" ());
    case "t9b: grow is `none` though the stack pass calls it structural (§3.1)" (fun () ->
        check_row "grow" t9b ~shape:"none" ~cls:"?" ();
        let ws = tail_warnings t9b in
        Alcotest.(check bool) "stack pass: grow is \"structurally recursive\"" true
          (List.exists
             (fun w ->
               contains w "`grow`"
               && contains w "structurally recursive")
             ws));
    case "t10b: a local fn in a non-recursive fn is a unit" (fun () ->
        check_row "h/go3" t10b ~shape:"int-asc" ~cls:"C" ();
        no_row t10b "h");
    case "t11: a function passing itself is a reference edge" (fun () ->
        check_row "h" t11 ~shape:"ref" ~cls:"F" ();
        no_row t11 "apply2");
    case "t11b: recursion inside a lambda is a lambda edge" (fun () ->
        check_row "viafold" t11b ~shape:"lambda" ~cls:"F" ());
    case "shadowing: a local `go` forges no edge to a top-level `go`" (fun () ->
        check_row "length/go" shadowing ~shape:"structural" ~cls:"A" ();
        no_row shadowing "length";
        no_row shadowing "go");
    case "nested mod: a recursive fn one `mod` deeper is found" (fun () ->
        check_row "Inner.boom" nested ~shape:"int-dec" ~cls:"B" ());
    case "nested mod: a bare call inside a module resolves to that module first" (fun () ->
        let t = analyze_raw (m lexical) in
        (match row_of t "L.fold_left" with
         | Some r ->
           Alcotest.(check (pair string int)) "L.fold_left (shape, scc size)" ("structural", 1)
             (r.RT.r_shape, r.RT.r_scc)
         | None ->
           Alcotest.fail
             ("L.fold_left has no row; rows: "
             ^ String.concat ";" (List.map (fun (r : RT.row) -> r.RT.r_name) (RT.rows t))));
        Alcotest.(check bool) "top-level fold_left has no row" true (row_of t "fold_left" = None));
    case "report: one line per recursive unit, plus a class summary" (fun () ->
        let lines = RT.report_lines (analyze (m (t1 ^ t7)) ) in
        let has s = List.exists (fun l -> contains l s) lines in
        Alcotest.(check bool) "header" true (has "termination report: 2 recursive units");
        Alcotest.(check bool) "spin row" true (has "term\t?\tnone\t");
        Alcotest.(check bool) "len2 row" true (has "term\tA\tstructural\t");
        Alcotest.(check bool) "summary" true (has "by class: ?=1 A=1"));
  ]

(* ── Phase 1 (group `termination-structural`) ─────────────────────────────

   The structural certificate of §3.3 and strict positivity (§3.6).  Each
   certificate rule has a REJECT control: a program the rule alone keeps
   from being certified.  Fixtures are typechecked first, exactly as the
   driver does, so a merged multi-head function's [__argN] has its type in
   the [type_map] and a function value's static type is known. *)

let analyze_typed src =
  let d = desugar src in
  let _errs, type_map = March_typecheck.Typecheck.check_module d in
  RT.analyze ~type_map ~file_mod:d.March_ast.Ast.mod_name.March_ast.Ast.txt
    d.March_ast.Ast.mod_decls

let cert_of src name =
  match row_of (analyze_typed (m src)) name with
  | Some r -> r.RT.r_cert
  | None -> "<no row>"

let check_cert name src want =
  Alcotest.(check string) (name ^ " certificate") want (cert_of src name)

let nil_not_smaller = {|
  fn f(xs : List(Int)) : Int do
    match xs do
      Nil -> 0
      Cons(_, t) -> 1 + f(Nil)
    end
  end
|}

(* A genuine divergence that trust-by-name would certify: position 0 receives
   `t`, which here is ys's tail (bound by the inner match), and the sizes
   cycle (|xs|, |ys|) -> (|ys| - 1, |xs| + 1) -> (|xs|, |ys|).  `copy([1],
   [1, 2])` never returns.  `t` is ALSO xs's component (outer match), so a
   by-name set without [structural_subvars]' fixpoint trusts it. *)
let copy_shadow = {|
  fn copy(xs : List(Int), ys : List(Int)) : Int do
    match xs do
      Nil -> 0
      Cons(h, t) ->
        match ys do
          Nil -> h
          Cons(_, t) -> 1 + copy(t, Cons(0, xs))
        end
    end
  end
|}

(* The by-name set trusted `k` in the `ZEnd` arm too, where no local `k` is in
   scope and the name is the module's `let k = ZEnd`: `f(ZEnd)` calls
   `f(ZEnd)` for ever (todo 2026-12-16-structural-certificate-trusts-top-
   level-name).  The control binds `k` in both arms, structurally. *)
let toplevel_name = {|
  type G = ZMsg(Int, G) | ZEnd
  let k = ZEnd
  fn f(g : G) : Int do
    match g do
      ZMsg(_, k) -> f(k)
      ZEnd -> f(k)
    end
  end
|}

let toplevel_name_control = {|
  type G = ZMsg(Int, G) | ZEnd | ZOne(G)
  let k = ZEnd
  fn f(g : G) : Int do
    match g do
      ZMsg(_, k) -> f(k)
      ZOne(k) -> f(k)
      ZEnd -> 0
    end
  end
|}

let toplevel_name_measure = {|
  type G = ZMsg(Int, G) | ZEnd
  let k = ZEnd
  @[measure]
  fn msz(g : G) : Int do
    match g do
      ZMsg(_, k) -> 1 + msz(k)
      ZEnd -> msz(k)
    end
  end
|}

let mutual_nat = {|
  type Nat = Z | S(Nat)
  fn even(n : Nat) : Bool do
    match n do
      Z -> true
      S(m) -> odd(m)
    end
  end
  fn odd(n : Nat) : Bool do
    match n do
      Z -> false
      S(m) -> even(m)
    end
  end
|}

(* The multi-head spelling: desugar merges the heads into one clause whose
   parameter is an unannotated [__arg0]; its ADT comes from the type_map. *)
let mutual_nat_heads = {|
  type Nat = Z | S(Nat)
  fn even(Z) do true end
  fn even(S(m)) do odd(m) end
  fn odd(Z) do false end
  fn odd(S(m)) do even(m) end
|}

(* Members matching on types of DIFFERENT families: a tree through a
   `List(Tree)` of children (the stdlib's `Map.node_fold` shape).  `Tree`
   mentions `List`, but `List`'s definition never mentions `Tree`, so they are
   not one mutually-defined family.  This terminates, but the phase-1 rule asks
   for one type family across the SCC (§3.3), so it stays unproved: the
   conservative direction. *)
let mutual_two_adts = {|
  type Tree = Node(Int, List(Tree))
  fn tsize(t : Tree) : Int do
    match t do
      Node(_, cs) -> 1 + csize(cs)
    end
  end
  fn csize(cs : List(Tree)) : Int do
    match cs do
      Nil -> 0
      Cons(t, rest) -> tsize(t) + csize(rest)
    end
  end
|}

(* REJECT controls for the cross-type rule: the same Tree / List(Tree) pair,
   but one edge passes no strict component.  [mutual_cross_param] passes the
   matched parameter itself (`csize(Cons(t, Nil))` would loop through
   `tsize(t)` forever); [mutual_cross_built] passes a value it builds. *)
let mutual_cross_param = {|
  type Tree = Node(Int, List(Tree))
  fn tsize(t : Tree) : Int do
    match t do
      Node(_, cs) -> 1 + csize(cs)
    end
  end
  fn csize(cs : List(Tree)) : Int do
    match cs do
      Nil -> 0
      Cons(t, rest) -> tsize(t) + csize(cs)
    end
  end
|}

let mutual_cross_built = {|
  type Tree = Node(Int, List(Tree))
  fn tsize(t : Tree) : Int do
    match t do
      Node(_, cs) -> 1 + csize(Cons(t, cs))
    end
  end
  fn csize(cs : List(Tree)) : Int do
    match cs do
      Nil -> 0
      Cons(t, rest) -> tsize(t) + csize(rest)
    end
  end
|}

(* One mutually-defined family (each type mentions the other): certified.
   The measure group `mutual-mc` relies on exactly this shape. *)
let mutual_family = {|
  type RTree = RNode(Int, RForest)
  type RForest = FEmpty | FCons(RTree, RForest)
  fn tsize(t : RTree) : Int do
    match t do
      RNode(_, f) -> 1 + fsize(f)
    end
  end
  fn fsize(f : RForest) : Int do
    match f do
      FEmpty -> 0
      FCons(t, rest) -> tsize(t) + fsize(rest)
    end
  end
|}

(* A mutual SCC whose edge passes a NULLARY constructor, never a component. *)
let mutual_nullary = {|
  type Nat = Z | S(Nat)
  fn pa(n : Nat) : Int do
    match n do
      Z -> pb(Z)
      S(m) -> pa(m)
    end
  end
  fn pb(n : Nat) : Int do
    match n do
      Z -> pa(Z)
      S(m) -> pb(m)
    end
  end
|}

(* Lambda edge, diverging: walk([1]) -> apply1([1], λ) -> walk([1]) -> …  Without
   lambda edges `walk` has no recursion at all, so it would be "terminating". *)
let lambda_diverges = {|
  fn apply1(x : List(Int), f : List(Int) -> Int) : Int do f(x) end
  fn walk(xs : List(Int)) : Int do
    match xs do
      Nil -> 0
      Cons(_, t) ->
        let k = fn y -> walk(y)
        apply1(xs, k)
    end
  end
|}

(* The control: the same lambda edge on a component is checked like any other. *)
let lambda_structural = {|
  fn apply1(x : List(Int), f : List(Int) -> Int) : Int do f(x) end
  fn walk(xs : List(Int)) : Int do
    match xs do
      Nil -> 0
      Cons(_, t) ->
        let k = fn y -> walk(t)
        apply1(t, k)
    end
  end
|}

(* t11c: no syntactic recursion anywhere, yet `omega()` never returns. *)
let omega = {|
  type Fix = Fix(Fix -> Int)
  fn w(f : Fix) : Int do
    match f do
      Fix(g) -> g(f)
    end
  end
  fn omega() : Int do w(Fix(w)) end
|}

let positive = {|
  type T = T(Int -> Int)
  fn u(t : T) : Int do
    match t do
      T(g) -> g(1)
    end
  end
|}

(* Non-positivity through a mutual pair of types and through a generic type's
   negative parameter: the same omega, one indirection away. *)
let nonpos_mutual = {|
  type A = MkA(B -> Int)
  type B = MkB(A)
  fn w2(b : B) : Int do
    match b do
      MkB(a) ->
        match a do
          MkA(g) -> g(b)
        end
    end
  end
|}

let nonpos_generic = {|
  type Box(a) = Box(a -> Int)
  type F = F(Box(F))
  fn w3(f : F) : Int do
    match f do
      F(bx) ->
        match bx do
          Box(g) -> g(f)
        end
    end
  end
|}

(* A structural SCC that also calls a function value of a non-positive type
   is not certified: positivity is part of the certificate. *)
let structural_nonpos = {|
  type Fix = Fix(Fix -> Int)
  fn r(xs : List(Fix)) : Int do
    match xs do
      Nil -> 0
      Cons(h, t) ->
        match h do
          Fix(g) -> g(h) + r(t)
        end
    end
  end
|}

let nonpos_names src =
  let d = desugar (m src) in
  RT.nonpositive_types d.March_ast.Ast.mod_decls |> List.sort compare

(* c4 (§0.3): a mutual measure cycle `ma(Z) -> mb(Z) -> ma(Z) + 1`.  The
   `@[measure]` gate looked at self-calls only (F5). *)
let c4 = {|
  type Nat = Z | S(Nat)
  @[measure]
  fn ma(n : Nat) : Int do
    match n do
      Z -> mb(Z)
      S(k) -> 1 + ma(k)
    end
  end
  @[measure]
  @[no_warn_recursion]
  fn mb(n : Nat) : Int do
    match n do
      Z -> ma(Z) + 1
      S(k) -> mb(k)
    end
  end
|}

let c4_control = {|
  type Nat = Z | S(Nat)
  @[measure]
  fn ma(n : Nat) : Int do
    match n do
      Z -> 0
      S(k) -> 1 + mb(k)
    end
  end
  @[measure]
  fn mb(n : Nat) : Int do
    match n do
      Z -> 0
      S(k) -> 1 + ma(k)
    end
  end
|}

(* c5 = the gate's m1/m3 row: a measure recursing on its own parameter. *)
let c5 = {|
  type Nat = Z | S(Nat)
  @[measure]
  fn bad(n : Nat) : Int do
    match n do
      Z -> 0
      S(k) -> 1 + bad(n)
    end
  end
|}

let measure_errors src =
  let ctx = March_errors.Errors.create () in
  March_refinecheck.Refine_check.check_module ctx (desugar (m src));
  List.filter_map
    (fun (d : March_errors.Errors.diagnostic) ->
      if d.March_errors.Errors.severity = March_errors.Errors.Error
         && d.March_errors.Errors.code = March_errors.Errors.Code.invalid_measure
      then Some d.March_errors.Errors.message
      else None)
    ctx.March_errors.Errors.diagnostics
  |> List.sort compare

let structural_suite =
  [ case "t7 len2: certified structural" (fun () -> check_cert "len2" t7 "structural");
    case "nil_not_smaller: f(Nil) is not a component" (fun () ->
        check_cert "f" nil_not_smaller "unproved:no-structural-arg";
        (* The stack pass accepts it (F2: a nullary constructor is
           "structurally minimal"); termination must not. *)
        Alcotest.(check bool) "stack pass: a warning, not an error" true
          (List.exists (fun w -> contains w "`f`") (tail_warnings nil_not_smaller)));
    case "copy_shadow: a component name rebound by an inner match is not trusted" (fun () ->
        check_cert "copy" copy_shadow "unproved:no-structural-arg");
    case "toplevel_name: a module-level value spelled like a component is not trusted" (fun () ->
        check_cert "f" toplevel_name "unproved:no-structural-arg";
        check_cert "f" toplevel_name_control "structural");
    case "mutual_nat: even/odd on Nat certified as one SCC" (fun () ->
        check_cert "even" mutual_nat "structural";
        check_cert "odd" mutual_nat "structural");
    case "mutual_nat: the multi-head spelling (unannotated __arg0)" (fun () ->
        check_cert "even" mutual_nat_heads "structural";
        check_cert "odd" mutual_nat_heads "structural");
    case "mutual_two_adts: a cycle through a List of children (Tree / List(Tree)) is certified" (fun () ->
        check_cert "tsize" mutual_two_adts "structural";
        check_cert "csize" mutual_two_adts "structural");
    case "mutual_cross_param: a cross-type edge passing the parameter itself is not certified" (fun () ->
        check_cert "tsize" mutual_cross_param "unproved:no-structural-arg";
        check_cert "csize" mutual_cross_param "unproved:no-structural-arg");
    case "mutual_cross_built: a cross-type edge passing a built value is not certified" (fun () ->
        check_cert "tsize" mutual_cross_built "unproved:no-structural-arg");
    case "mutual_family: one mutually-defined family (RTree/RForest) is certified" (fun () ->
        check_cert "tsize" mutual_family "structural";
        check_cert "fsize" mutual_family "structural");
    case "mutual_nullary: an edge passing a nullary constructor is not certified" (fun () ->
        check_cert "pa" mutual_nullary "unproved:no-structural-arg");
    case "t11: a reference edge is not certified" (fun () ->
        check_cert "h" t11 "unproved:reference");
    case "t11b: a lambda edge with an unrelated argument is not certified" (fun () ->
        check_cert "viafold" t11b "unproved:no-structural-arg");
    case "lambda edge: a diverging recursion through a callback is not certified" (fun () ->
        check_cert "walk" lambda_diverges "unproved:no-structural-arg");
    case "lambda edge: on a component it is certified (control)" (fun () ->
        check_cert "walk" lambda_structural "structural");
    case "t9b: grow is not certified, though the stack pass calls it structural" (fun () ->
        check_cert "grow" t9b "unproved:no-structural-arg");
    case "t1 spin / t4 down: no structural certificate for Int recursion" (fun () ->
        check_cert "spin" t1 "unproved:no-structural-arg";
        check_cert "down" t4 "unproved:no-structural-arg");
    case "t11c omega: `w` calls a value of the non-positive `Fix`" (fun () ->
        Alcotest.(check (list string)) "non-positive types" [ "Fix" ] (nonpos_names omega);
        check_cert "w" omega "unproved:non-positive");
    case "positivity control: `T(Int -> Int)` is positive and blocks nothing" (fun () ->
        Alcotest.(check (list string)) "non-positive types" [] (nonpos_names positive);
        Alcotest.(check bool) "u has no row" true (row_of (analyze_typed (m positive)) "u" = None));
    case "non-positive through a mutual pair of types" (fun () ->
        Alcotest.(check (list string)) "non-positive types" [ "A"; "B" ] (nonpos_names nonpos_mutual);
        check_cert "w2" nonpos_mutual "unproved:non-positive");
    case "non-positive through a generic type's negative parameter" (fun () ->
        Alcotest.(check (list string)) "non-positive types" [ "F" ] (nonpos_names nonpos_generic);
        check_cert "w3" nonpos_generic "unproved:non-positive");
    case "a structural SCC calling a non-positive function value is not certified" (fun () ->
        check_cert "r" structural_nonpos "unproved:non-positive");
    case "c4: a mutual measure cycle is invalid_measure" (fun () ->
        let errs = measure_errors c4 in
        Alcotest.(check int) "two invalid_measure errors" 2 (List.length errs);
        Alcotest.(check bool) "ma named, structural wording" true
          (List.exists (fun e -> contains e "`ma`" && contains e "is not structurally recursive") errs);
        Alcotest.(check bool) "mb named, structural wording" true
          (List.exists (fun e -> contains e "`mb`" && contains e "is not structurally recursive") errs));
    case "toplevel_name: the @[measure] gate distrusts it too" (fun () ->
        Alcotest.(check bool) "msz is not structurally recursive" true
          (List.exists
             (fun e -> contains e "`msz`" && contains e "is not structurally recursive")
             (measure_errors toplevel_name_measure)));
    case "c4 control: a structural mutual measure pair passes the gate" (fun () ->
        Alcotest.(check (list string)) "no invalid_measure" [] (measure_errors c4_control));
    case "c5: a measure recursing on its own parameter is unchanged" (fun () ->
        Alcotest.(check (list string)) "one error, today's wording"
          [ "@[measure] `bad` is not structurally recursive (every recursive call must be on a \
             component of the matched parameter)" ]
          (measure_errors c5));
    case "report: the certificate column and its summary" (fun () ->
        let lines = RT.report_lines (analyze_typed (m (t1 ^ t7))) in
        let has s = List.exists (fun l -> contains l s) lines in
        Alcotest.(check bool) "spin unproved" true (has "\tspin\ttop\tscc=1\tcert=unproved:no-structural-arg");
        Alcotest.(check bool) "len2 certified" true (has "\tlen2\ttop\tscc=1\tcert=structural");
        Alcotest.(check bool) "summary" true (has "certificate: 1 structural, 0 metric, 0 trusted, 1 unproved"));
  ]

(* ── Phase 2: metrics, `@[decreases]`, SMT obligations (group
   `termination-metric`) ────────────────────────────────────────────────

   Each fixture is desugared and typechecked, then checked by
   [Refine_check.check_module] exactly as the driver does; the verdicts are
   read back as the certificate [Refine_term.last_certs] holds for a unit,
   the [Termination] ledger entries, and the diagnostics.  [~all] is
   `--termination-report`'s demand-everything mode; without it only an
   `@[decreases]` SCC is checked (decision D2).  These need z3. *)

module Ob = March_refinecheck.Obligation
module E = March_errors.Errors

let z3_available () =
  match March_refine.Solver.create () with
  | None -> false
  | Some s ->
    March_refine.Solver.close s;
    true

let zcase name f = Alcotest.test_case name `Quick (fun () -> if z3_available () then f () else Alcotest.skip ())

type run = {
  certs : (string * string) list;  (** unit name -> phase-2 certificate *)
  terms : Ob.t list;  (** the Termination obligations *)
  diags : E.diagnostic list;
}

(* The real `stdlib/list.march`, as the sibling [DMod] the driver prepends,
   for a fixture that calls `List.length`: the unit tests prepend no stdlib,
   and an undeclared callee is UNRESOLVED (review fixes), which certifies
   nothing. *)
let stdlib_list : (March_ast.Ast.decl * string) Lazy.t =
  lazy
    (let path =
       List.find Sys.file_exists [ "stdlib/list.march"; "../../../stdlib/list.march"; "../../stdlib/list.march" ]
     in
     let ic = open_in_bin path in
     let src = really_input_string ic (in_channel_length ic) in
     close_in ic;
     let lexbuf = Lexing.from_string src in
     lexbuf.Lexing.lex_curr_p <- { lexbuf.Lexing.lex_curr_p with Lexing.pos_fname = path };
     let lm = March_desugar.Desugar.desugar_module (March_parser.Parse.module_of_lexbuf lexbuf) in
     ( March_ast.Ast.DMod
         (lm.March_ast.Ast.mod_name, March_ast.Ast.Public, lm.March_ast.Ast.mod_decls, March_ast.Ast.dummy_span),
       path ))

let run ?(all = false) ?(with_list = false) src : run =
  let d = desugar src in
  let d, stdlib_files =
    if with_list then
      let lm, path = Lazy.force stdlib_list in
      ({ d with March_ast.Ast.mod_decls = lm :: d.March_ast.Ast.mod_decls }, [ path ])
    else (d, [])
  in
  let _errs, type_map = March_typecheck.Typecheck.check_module d in
  let ctx = E.create () in
  Ob.reset ();
  RT.check_all := all;
  Fun.protect
    ~finally:(fun () -> RT.check_all := false)
    (fun () -> March_refinecheck.Refine_check.check_module ~stdlib_files ~type_map ctx d);
  let t = RT.analyze ~type_map ~file_mod:d.March_ast.Ast.mod_name.March_ast.Ast.txt d.March_ast.Ast.mod_decls in
  let certs =
    Array.to_list t.RT.graph.RT.units
    |> List.filter_map (fun (u : RT.unit_) ->
           Option.map (fun c -> (u.RT.u_name, c)) (Hashtbl.find_opt RT.last_certs u.RT.u_span))
  in
  { certs; terms = List.filter (fun (o : Ob.t) -> o.Ob.kind = Ob.Termination) (Ob.all ());
    diags = ctx.E.diagnostics }

let mcert r name = Option.value ~default:"<none>" (List.assoc_opt name r.certs)

let check_mcert r name want = Alcotest.(check string) (name ^ " certificate") want (mcert r name)

let diags_with code r = List.filter (fun (d : E.diagnostic) -> d.E.code = code) r.diags

let n_with code r = List.length (diags_with code r)

let verdicts r = List.map (fun (o : Ob.t) -> Ob.verdict_name o.Ob.verdict) r.terms

let fib = t5

let down_le = {|
  fn down_le(n : Int) : Int do if n <= 0 do 0 else down_le(n - 1) end end
|}

let down_ann = {|
  @[decreases(n)]
  fn down(n : Int) : Int do if n == 0 do 0 else down(n - 1) end end
|}

let evod_refined = {|
  fn ev(n : {Int | _ >= 0}) : Bool do if n == 0 do true else od(n - 1) end end
  fn od(n : {Int | _ >= 0}) : Bool do if n == 0 do false else ev(n - 1) end end
|}

let ack_le = {|
  @[decreases(m, n)]
  fn ack(m : Int, n : Int) : Int do
    if m <= 0 do n + 1
    else if n <= 0 do ack(m - 1, 1)
    else ack(m - 1, ack(m, n - 1)) end end
  end
|}

let ack_eq = {|
  @[decreases(m, n)]
  fn ack(m : Int, n : Int) : Int do
    if m == 0 do n + 1
    else if n == 0 do ack(m - 1, 1)
    else ack(m - 1, ack(m, n - 1)) end end
  end
|}

(* `f(2, 2) -> f(3, 1) -> f(2, 2)`: diverges.  The second component falls at
   the first edge only while the first RISES, which is no lexicographic
   decrease; the REJECT control of the lex formula's `x1 == y1` guard. *)
let lex_diverging = {|
  @[decreases(m, n)]
  fn f(m : Int, n : Int) : Int do
    if m <= 0 || n <= 0 do 0 else f(m + 1, n - 1) + f(m - 1, n + 1) end
  end
|}

(* A recursive call in a match-arm guard: the refinement walk never visits
   a guard, so the obligation is never discharged.  A site that is never
   reached is unproved, never proved by default. *)
let guard_call = {|
  @[decreases(n)]
  fn q(n : Int) : Int do
    match n do
      k when k > 0 && q(k - 1) > 0 -> 1
      _ -> 0
    end
  end
|}

let up_ge = {|
  @[decreases(100 - n)]
  fn up(n : Int) : Int do if n >= 100 do 0 else up(n + 1) end end
|}

let up_eq = {|
  @[decreases(100 - n)]
  fn up(n : Int) : Int do if n == 100 do 0 else up(n + 1) end end
|}

(* A recursion whose metric parameter is rebound before the call: the call
   passes the entry `n` plus 4, so `f` never stops, though `n - 1 < n` holds
   of the INNER `n`.  The REJECT control of the shadowing rule. *)
let shadowed = {|
  @[decreases(n)]
  fn f(n : Int) : Int do
    if n <= 0 do 0
    else
      let n = n + 5
      f(n - 1)
    end
  end
|}

(* The nested call's result is the argument at the decreasing position: an
   arbitrary value, so nothing is proved (the REJECT control of the opaque
   nested-call argument). *)
let nested_arg = {|
  @[decreases(n)]
  fn h(n : Int) : Int do if n <= 0 do 0 else h(h(n - 1)) end end
|}

let positive_metric = {|
  type T = T(Int -> Int)
  fn u(t : T, n : Int) : Int do
    if n <= 0 do 0
    else
      match t do
        T(g) -> g(n) + u(t, n - 1)
      end
    end
  end
|}

let verified_annotated = {|
  cap verified
  @[decreases(n)]
  fn down(n : Int) : Int do if n == 0 do 0 else down(n - 1) end end
|}

let verified_unannotated = {|
  cap verified
  fn down(n : Int) : Int do if n == 0 do 0 else down(n - 1) end end
|}

let invalid_local = {|
  @[decreases(k)]
  fn f(n : Int) : Int do
    let k = n
    if n <= 0 do 0 else f(n - 1) end
  end
|}

let invalid_float = {|
  @[decreases(x)]
  fn f(x : Float, n : Int) : Int do if n <= 0 do 0 else f(x, n - 1) end end
|}

let invalid_adt = {|
  @[decreases(xs)]
  fn f(xs : List(Int)) : Int do
    match xs do
      Nil -> 0
      Cons(_, t) -> 1 + f(t)
    end
  end
|}

let len_metric = {|
  @[decreases(len(xs) - i)]
  fn scan(xs : List(Int), i : {Int | _ >= 0}, acc : Int) : Int do
    if i >= List.length(xs) do acc else scan(xs, i + 1, acc + 1) end
  end
|}

let lengths_differ = {|
  @[decreases(n, 0)]
  fn ev(n : Int) : Bool do if n <= 0 do true else od(n - 1) end end
  @[decreases(n)]
  fn od(n : Int) : Bool do if n <= 0 do false else ev(n - 1) end end
|}

let non_recursive = {|
  @[decreases(n)]
  fn f(n : Int) : Int do n + 1 end
|}

let typo = {|
  @[decrease(n)]
  fn f(n : Int) : Int do if n <= 0 do 0 else f(n - 1) end end
  @[trusted]
  @[no_alloc(warn)]
  fn g(n : Int) : Int do n end
|}

let cache_src metric = Printf.sprintf {|
  @[decreases(%s)]
  fn d(n : Int) : Int do if n <= 0 do 0 else d(n - 1) end end
|} metric

let parse_attrs src =
  match (parse (m src)).March_ast.Ast.mod_decls with
  | [ March_ast.Ast.DMod (_, _, [ March_ast.Ast.DFn (fd, _) ], _) ] | [ March_ast.Ast.DFn (fd, _) ] ->
    (fd.March_ast.Ast.fn_attrs, List.map (fun (n, es) -> (n, List.length es)) fd.March_ast.Ast.fn_attr_args)
  | _ -> ([ "<shape>" ], [])

let parse_error src =
  match parse (m src) with
  | _ -> "<parsed>"
  | exception E.ParseError (msg, _, _) -> msg

let metric_suite =
  [ zcase "t5 fib: certified by the default metric `n`, 2 termination obligations proved" (fun () ->
        let r = run ~all:true (m fib) in
        check_mcert r "fib" "metric";
        Alcotest.(check (list string)) "two proved" [ "proved"; "proved" ] (verdicts r));
    zcase "t4 down: unproved, the ledger skip names the model n = -1" (fun () ->
        let r = run ~all:true (m t4) in
        check_mcert r "down" "unproved:not-decreasing";
        match r.terms with
        | [ o ] ->
          Alcotest.(check string) "callee" "down" o.Ob.callee;
          (match o.Ob.verdict with
           | Ob.Skipped (Ob.Not_decreasing cx) ->
             Alcotest.(check bool) ("model " ^ cx) true (contains cx "n = -1")
           | v -> Alcotest.failf "expected a not-decreasing skip, got %s" (Ob.verdict_name v))
        | os -> Alcotest.failf "expected one termination obligation, got %d" (List.length os));
    zcase "t4 down, unannotated: no termination_unproved (D2)" (fun () ->
        let r = run ~all:true (m t4) in
        Alcotest.(check int) "no warning" 0 (n_with E.Code.termination_unproved r));
    zcase "t4 down, annotated: termination_unproved warning with the witness" (fun () ->
        let r = run (m down_ann) in
        match diags_with E.Code.termination_unproved r with
        | [ d ] ->
          Alcotest.(check bool) "a warning" true (d.E.severity = E.Warning);
          Alcotest.(check bool) d.E.message true
            (contains d.E.message "`down(n - 1)` is not shown to decrease `n`: e.g. n = -1")
        | ds -> Alcotest.failf "expected one termination_unproved, got %d" (List.length ds));
    zcase "down_le: a `<= 0` exit is certified" (fun () ->
        check_mcert (run ~all:true (m down_le)) "down_le" "metric");
    zcase "t3 ev/od: refined `{Int | _ >= 0}` certified as one SCC; unrefined unproved" (fun () ->
        let r = run ~all:true (m evod_refined) in
        check_mcert r "ev" "metric";
        check_mcert r "od" "metric";
        Alcotest.(check (list string)) "both edges obliged" [ "proved"; "proved" ] (verdicts r);
        let r = run ~all:true (m t3) in
        check_mcert r "ev" "unproved:not-decreasing";
        check_mcert r "od" "unproved:not-decreasing");
    zcase "t8 ack: `@[decreases(m, n)]` with `<= 0` exits certified; with `== 0` exits unproved" (fun () ->
        check_mcert (run (m ack_le)) "ack" "metric";
        check_mcert (run (m ack_eq)) "ack" "unproved:not-decreasing");
    zcase "lex: a later component falling while an earlier one rises is no decrease" (fun () ->
        check_mcert (run (m lex_diverging)) "f" "unproved:not-decreasing");
    zcase "t9 / t9b: bits certified; bits1, same, grow refuted" (fun () ->
        check_mcert (run ~all:true (m t9)) "bits" "metric";
        let r = run ~all:true (m t9b) in
        List.iter (fun n -> check_mcert r n "unproved:not-decreasing") [ "bits1"; "same"; "grow" ];
        List.iter
          (fun (o : Ob.t) ->
            match o.Ob.verdict with
            | Ob.Skipped (Ob.Not_decreasing cx) ->
              Alcotest.(check bool) (o.Ob.callee ^ " refuted with a model: " ^ cx) true (contains cx "n = ")
            | v -> Alcotest.failf "%s: expected not-decreasing, got %s" o.Ob.callee (Ob.verdict_name v))
          r.terms);
    zcase "t2 up: `@[decreases(100 - n)]` certified with guard `n >= 100`, unproved with `== 100`" (fun () ->
        check_mcert (run (m up_ge)) "up" "metric";
        check_mcert (run (m up_eq)) "up" "unproved:not-decreasing");
    zcase "a `len` metric over a list and an index" (fun () ->
        check_mcert (run ~with_list:true (m len_metric)) "scan" "metric");
    zcase "shadowing: a metric parameter rebound before the call is not trusted" (fun () ->
        let r = run (m shadowed) in
        check_mcert r "f" "unproved:shadowed";
        Alcotest.(check int) "warned" 1 (n_with E.Code.termination_unproved r));
    zcase "a call the walk never reaches (a match-arm guard) is unproved" (fun () ->
        let r = run (m guard_call) in
        check_mcert r "q" "unproved:not-decreasing";
        match diags_with E.Code.termination_unproved r with
        | [ d ] ->
          Alcotest.(check bool) d.E.message true (contains d.E.message "the checker did not reach this call")
        | ds -> Alcotest.failf "expected one termination_unproved, got %d" (List.length ds));
    zcase "a nested recursive call's result is an arbitrary value" (fun () ->
        check_mcert (run (m nested_arg)) "h" "unproved:not-decreasing");
    case "parser: p18 parses, `@[no_alloc(warn)]` unchanged, `@[foo(1 + 2)]` names `foo`" (fun () ->
        Alcotest.(check (pair (list string) (list (pair string int))))
          "decreases(m, n)" ([ "decreases" ], [ ("decreases", 2) ])
          (parse_attrs "@[decreases(m, n)]\nfn ack(m : Int, n : Int) : Int do 0 end");
        Alcotest.(check (pair (list string) (list (pair string int))))
          "decreases(len(xs) - i)" ([ "decreases" ], [ ("decreases", 1) ])
          (parse_attrs "@[decreases(len(xs) - i)]\nfn s(xs : List(Int), i : Int) : Int do 0 end");
        Alcotest.(check (pair (list string) (list (pair string int))))
          "no_alloc(warn)" ([ "no_alloc:warn" ], [])
          (parse_attrs "@[no_alloc(warn)]\nfn f(n : Int) : Int do n end");
        Alcotest.(check (pair (list string) (list (pair string int))))
          "no_alloc(transient)" ([ "no_alloc:transient" ], [])
          (parse_attrs "@[no_alloc(transient)]\nfn f(n : Int) : Int do n end");
        let msg = parse_error "@[foo(1 + 2)]\nfn f(n : Int) : Int do n end" in
        Alcotest.(check bool) ("names foo: " ^ msg) true (contains msg "`@[foo(...)]`"));
    zcase "invalid_decreases: a local, a Float, a bare ADT parameter, one error each" (fun () ->
        List.iter
          (fun (label, src, frag) ->
            let ds = diags_with E.Code.invalid_decreases (run (m src)) in
            Alcotest.(check int) (label ^ ": one error") 1 (List.length ds);
            Alcotest.(check bool) (label ^ ": " ^ (List.hd ds).E.message) true
              (contains (List.hd ds).E.message frag))
          [ ("local", invalid_local, "`k` is not a parameter of `f`");
            ("float", invalid_float, "`x` is a Float");
            ("adt", invalid_adt, "`xs` is a `List`, not an Int") ]);
    zcase "invalid_decreases: metrics of different lengths in one cycle" (fun () ->
        let r = run (m lengths_differ) in
        Alcotest.(check int) "one per annotated member" 2 (n_with E.Code.invalid_decreases r);
        check_mcert r "ev" "unproved:invalid-decreases";
        Alcotest.(check int) "no termination_unproved on top" 0 (n_with E.Code.termination_unproved r));
    zcase "`@[decreases]` on a non-recursive function has no effect" (fun () ->
        let r = run (m non_recursive) in
        Alcotest.(check int) "attribute_no_effect" 1 (n_with E.Code.attribute_no_effect r);
        (* final review: a string literal broken across lines without `\`
           put a run of ~17 spaces into the message. *)
        List.iter
          (fun (d : E.diagnostic) ->
            Alcotest.(check bool) ("no run of spaces in: " ^ d.E.message) false (contains d.E.message "  "))
          (diags_with E.Code.attribute_no_effect r));
    zcase "t11c omega: `w` unproved; a positive `T(Int -> Int)` does not block a metric" (fun () ->
        check_cert "w" omega "unproved:non-positive";
        check_mcert (run ~all:true (m positive_metric)) "u" "metric");
    zcase "cap_verified_annotated: annotated + unproved is an error; unannotated is silent" (fun () ->
        let r = run (m verified_annotated) in
        (match diags_with E.Code.termination_unproved r with
         | [ d ] -> Alcotest.(check bool) "an error" true (d.E.severity = E.Error)
         | ds -> Alcotest.failf "expected one termination_unproved, got %d" (List.length ds));
        let r = run (m verified_unannotated) in
        Alcotest.(check int) "unannotated: nothing" 0 (n_with E.Code.termination_unproved r);
        Alcotest.(check int) "unannotated: no obligation" 0 (List.length r.terms));
    zcase "kind_counted: `by kind:` prints the termination count, and only when there is one" (fun () ->
        let r = run ~all:true (m fib) in
        Alcotest.(check string) "with" "  by kind: 0 precondition, 0 postcondition, 0 division, 2 termination"
          (Ob.by_kind_line r.terms);
        Alcotest.(check string) "without" "  by kind: 0 precondition, 0 postcondition, 0 division"
          (Ob.by_kind_line []));
    zcase "cache: `@[decreases(n)]` and `@[decreases(n - 2)]` keep independent verdicts" (fun () ->
        for _ = 1 to 2 do
          check_mcert (run (m (cache_src "n"))) "d" "metric";
          check_mcert (run (m (cache_src "n - 2"))) "d" "unproved:not-decreasing"
        done);
    zcase "default off (D2): an unannotated module files no termination obligation" (fun () ->
        let r = run (m (fib ^ t4)) in
        Alcotest.(check int) "no obligation" 0 (List.length r.terms);
        Alcotest.(check (list (pair string string))) "no certificate" [] r.certs);
    zcase "D6: an unknown attribute warns with a did-you-mean; known ones do not" (fun () ->
        match diags_with E.Code.unknown_attribute (run (m typo)) with
        | [ d ] -> Alcotest.(check bool) d.E.message true (contains d.E.message "did you mean `@[decreases]`?")
        | ds -> Alcotest.failf "expected one unknown_attribute, got %d" (List.length ds));
    zcase "report: metric certificates and the trusted builtin callees" (fun () ->
        let src =
          m
            ("extern \"rt\" : Cap(Ffi) do\n    fn ext_tick(n : Int) : Int = \"ffi_tick\"\n  end\n"
           ^ "  fn ticks(n : Int) : Int do if n <= 0 do 0 else ext_tick(n) + string_length(int_to_string(n)) + ticks(n - 1) end end\n"
           ^ fib ^ t4)
        in
        ignore (run ~all:true src);
        let d = desugar src in
        let t = RT.analyze ~file_mod:d.March_ast.Ast.mod_name.March_ast.Ast.txt d.March_ast.Ast.mod_decls in
        let lines = RT.report_lines t in
        let has s = List.exists (fun l -> contains l s) lines in
        Alcotest.(check bool) "fib metric" true (has "\tfib\ttop\tscc=1\tcert=metric");
        Alcotest.(check bool) "down unproved" true (has "\tdown\ttop\tscc=1\tcert=unproved:not-decreasing");
        Alcotest.(check bool) ("summary: " ^ String.concat " | " lines) true
          (has "certificate: 0 structural, 2 metric, 0 trusted, 1 unproved");
        Alcotest.(check bool) ("trusted: " ^ String.concat " | " lines) true
          (has "trusted: 3 builtin or extern callees: ext_tick, int_to_string, string_length"));
  ]

(* Phase 3 ([ih_suite], group `termination-ih`): the induction hypothesis,
   granted only behind a termination certificate (decision D1, §4.2).  Every
   row asserts (kind, callee) -> verdict triples from the obligation ledger,
   never an exit code.  The payoff rows (r1-r4, the widened element and local
   hypotheses) were skips on the phase-2 compiler; the soundness rows (c1-c3,
   pre_fails, scc_atomic, diverges_in_scc) must stay unproved, and each goes
   RED under the perturbation named in the progress note. *)

(* Every ledger verdict for obligations of [kind] whose callee is [callee]. *)
let ledger ?(all = false) src : Ob.t list =
  ignore (run ~all src);
  Ob.all ()

let vs kind callee (obs : Ob.t list) =
  List.filter_map
    (fun (o : Ob.t) ->
      if o.Ob.kind = kind && o.Ob.callee = callee then Some (Ob.verdict_name o.Ob.verdict) else None)
    obs

let post = Ob.Postcondition

let pre = Ob.Precondition

let check_all_proved label kind callee obs =
  let v = vs kind callee obs in
  Alcotest.(check bool) (label ^ ": has obligations") true (v <> []);
  Alcotest.(check (list string)) label (List.map (fun _ -> "proved") v) v

(* Not proved, and never violated: the skip of today.  A postcondition is
   recorded per tail, so a base tail (`0`) may prove; some tail must skip. *)
let check_skip label kind callee obs =
  let v = vs kind callee obs in
  Alcotest.(check bool) (label ^ ": has obligations") true (v <> []);
  Alcotest.(check bool) (label ^ ": some tail skipped, none violated; got " ^ String.concat "," v) true
    (List.mem "skipped" v && not (List.mem "violated" v))

let not_all_proved label kind callee obs =
  let v = vs kind callee obs in
  Alcotest.(check bool) (label ^ ": has obligations") true (v <> []);
  Alcotest.(check bool) (label ^ ": not every tail proved; got " ^ String.concat "," v) false
    (List.for_all (( = ) "proved") v)

let r1 = {|
  fn sum_to(n : {Int | _ >= 0}) : {Int | _ >= 0} do
    if n == 0 do 0 else
      let r = sum_to(n - 1)
      n + r
    end
  end
  fn need_nn(x : {Int | _ >= 0}) : Int do x end
  fn caller(k : {Int | _ >= 0}) : Int do need_nn(sum_to(k)) end
|}

let r2 = {|
  fn sum_to(n : {Int | _ >= 0}) : {Int | _ >= 0} do
    if n == 0 do 0 else n + sum_to(n - 1) end
  end
  fn need_nn(x : {Int | _ >= 0}) : Int do x end
  fn caller(k : {Int | _ >= 0}) : Int do need_nn(sum_to(k)) end
|}

let r3 = {|
  fn sum_to(n : {Int | _ >= 0}) : {Int | _ >= n} do
    if n == 0 do 0 else
      let r = sum_to(n - 1)
      n + r
    end
  end
  fn need_ge(x : {Int | _ >= 10}) : Int do x end
  fn caller() : Int do need_ge(sum_to(10)) end
|}

let r4 = {|
  fn len2(xs : List(Int)) : {Int | _ >= 0} do
    match xs do
      Nil -> 0
      Cons(_, t) -> 1 + len2(t)
    end
  end
  fn need_nn(x : {Int | _ >= 0}) : Int do x end
  fn caller(xs : List(Int)) : Int do need_nn(len2(xs)) end
|}

let c1 = {|
  fn loopy(x : Int) : {Int | _ < 0} do loopy(x) end
  fn need_pos(x : {Int | _ > 0}) : Int do x end
  fn caller(k : Int) : Int do need_pos(loopy(k)) end
|}

(* c1's nested twin: rule (b) must not reflect an uncertified call either. *)
let c1_nested = {|
  fn loopy(x : Int) : {Int | _ < 0} do 0 + loopy(x) end
  fn need_pos(x : {Int | _ > 0}) : Int do x end
  fn caller(k : Int) : Int do need_pos(loopy(k)) end
|}

let c2 = {|
  fn down(n : Int) : {Int | _ == 0} do if n == 0 do 0 else down(n - 1) end end
  fn need_nn(x : {Int | _ >= 0}) : Int do x end
  fn caller() : Int do need_nn(down(0 - 1) - 1) end
|}

let c3 = {|
  fn loopy(x : Int) : {Int | _ > 0 && _ < 0} do loopy(x) end
  fn need_neg(x : {Int | _ < 0}) : Int do x end
  fn caller(k : Int) : Int do need_neg(loopy(k)) end
|}

let pre_fails = {|
  fn f(n : {Int | _ >= 0}) : {Int | _ >= 0} do
    if n == 0 do 0 else
      let r = f(n - 2)
      r + 1
    end
  end
|}

(* Rule (a)'s precondition half on its own: `f(n - 1, k - 1)` DECREASES
   (`n`, the default metric), but breaks `k`'s precondition at k = 1, and
   `f(1, 1)` really returns 0.  The hypothesis there would "prove" `_ > 0`. *)
let pre_fails_k = {|
  fn f(n : {Int | _ >= 0}, k : {Int | _ > 0}) : {Int | _ > 0} do
    if n == 0 do k else
      let r = f(n - 1, k - 1)
      r
    end
  end
  fn need_pos(x : {Int | _ > 0}) : Int do x end
  fn caller() : Int do need_pos(f(1, 1)) end
|}

(* `od`'s contract is false (`od(0) = 1`), and under `od`'s hypothesis `ev`'s
   would prove: admitting `ev` alone would lend `ev(1) >= 0` to the caller,
   and `ev(1) = -1`. *)
let atomic_false = {|
  fn ev(n : {Int | _ >= 0}) : {Int | _ >= 0} do if n == 0 do 0 else 0 - od(n - 1) end end
  fn od(n : {Int | _ >= 0}) : {Int | _ < 0} do if n == 0 do 1 else ev(n - 1) + 1 end end
  fn need_nn(x : {Int | _ >= 0}) : Int do x end
  fn caller() : Int do need_nn(ev(1)) end
|}

let atomic_true = {|
  fn ev(n : {Int | _ >= 0}) : {Int | _ >= 0} do if n == 0 do 0 else od(n - 1) end end
  fn od(n : {Int | _ >= 0}) : {Int | _ > 0} do if n == 0 do 1 else ev(n - 1) + 1 end end
|}

let elem_widened = {|
  @[decreases(n)]
  fn replicate(x : {Int | _ > 0}, n : {Int | _ >= 0}) : List({Int | _ > 0}) do
    if n == 0 do Nil else Cons(x, replicate(x, n - 1)) end
  end
  fn keep(xs : List({Int | _ > 0})) : List({Int | _ > 0}) do
    match xs do
      Nil -> Nil
      Cons(h, t) -> Cons(h, keep(t))
    end
  end
|}

(* The same shape whose metric does NOT decrease: `x` is the default metric
   and is passed unchanged, so no certificate and no hypothesis. *)
let elem_unwidened = {|
  fn replicate(x : {Int | _ > 0}, n : {Int | _ >= 0}) : List({Int | _ > 0}) do
    if n == 0 do Nil else Cons(x, replicate(x, n - 1)) end
  end
|}

let local_src next = Printf.sprintf {|
  fn need_nn(k : {Int | _ >= 0}) : Int do k end
  fn last_hit(n : {Int | _ >= 0}, pred : Int -> Bool) : Option({Int | _ >= 0}) do
    fn go(i : {Int | _ >= 0}) : Option({Int | _ >= 0}) do
      if i == 0 do None else if pred(i) do Some(i) else %s end end
    end
    go(n)
  end
  fn user(n : {Int | _ >= 0}) : Int do
    match last_hit(n, fn y -> y > 3) do
      Some(i) -> need_nn(i)
      None -> 0
    end
  end
|} next

let diverges_in_scc = {|
  fn spin(n : Int) : Int do spin(n) end
  fn f(n : {Int | _ >= 0}) : {Int | _ >= 0} do
    if n == 0 do 0 else
      let s = spin(n)
      let r = f(n - 1)
      r + 1
    end
  end
|}

(* Tier 2 (a datatype return, `len(_) == n`): the self-call `rep(n - 1)` is
   not structural; the certified metric `n` widens [ih_arg].  `rep_bad`'s
   `n` is unbounded (`rep_bad(-1)` diverges): no certificate, no hypothesis. *)
let tier2_widened = {|
  fn rep(n : {Int | _ >= 0}) : {List(Int) | len(_) == n} do
    if n == 0 do Nil else Cons(0, rep(n - 1)) end
  end
  fn rep_bad(n : Int) : {List(Int) | len(_) == n} do
    if n == 0 do Nil else Cons(0, rep_bad(n - 1)) end
  end
|}

let ih_suite =
  [ zcase "r2 / §4.3: nested `n + sum_to(n - 1)` proves, and so does its caller" (fun () ->
        let obs = ledger (m r2) in
        check_all_proved "sum_to post" post "sum_to" obs;
        check_all_proved "sum_to pre" pre "sum_to" obs;
        check_all_proved "need_nn" pre "need_nn" obs);
    zcase "r1 / r3: the let form, `_ >= 0` and `_ >= n` with `need_ge(sum_to(10))`" (fun () ->
        let obs = ledger (m r1) in
        check_all_proved "r1 sum_to" post "sum_to" obs;
        check_all_proved "r1 need_nn" pre "need_nn" obs;
        let obs = ledger (m r3) in
        check_all_proved "r3 sum_to" post "sum_to" obs;
        check_all_proved "r3 need_ge" pre "need_ge" obs);
    zcase "r4: structural `1 + len2(t)` (rule (b)) and its caller" (fun () ->
        let obs = ledger (m r4) in
        check_all_proved "len2" post "len2" obs;
        check_all_proved "need_nn" pre "need_nn" obs);
    zcase "c1 / c2 / c3: diverging functions get no hypothesis, nothing proved or violated" (fun () ->
        List.iter
          (fun (label, src, fn_, callee) ->
            let obs = ledger (m src) in
            check_skip (label ^ " post") post fn_ obs;
            check_skip (label ^ " caller") pre callee obs)
          [ ("c1", c1, "loopy", "need_pos"); ("c1 nested", c1_nested, "loopy", "need_pos");
            ("c2", c2, "down", "need_nn"); ("c3", c3, "loopy", "need_neg") ]);
    zcase "pre_fails: `f(n - 2)` breaks its precondition at n = 1, so no hypothesis" (fun () ->
        let obs = ledger (m pre_fails) in
        check_skip "f post" post "f" obs;
        (* The call decreases, so only the precondition withholds the IH. *)
        let obs = ledger (m pre_fails_k) in
        not_all_proved "f(n, k) post" post "f" obs;
        Alcotest.(check bool) "need_pos(f(1, 1)) not proved" false
          (List.mem "proved" (vs pre "need_pos" obs)));
    zcase "scc_atomic: one false member sinks both; both true admits both" (fun () ->
        let obs = ledger (m atomic_false) in
        not_all_proved "ev" post "ev" obs;
        not_all_proved "od" post "od" obs;
        check_skip "caller need_nn(ev(1))" pre "need_nn" obs;
        let obs = ledger (m atomic_true) in
        check_all_proved "ev" post "ev" obs;
        check_all_proved "od" post "od" obs);
    zcase "elem_widened: `Cons(x, replicate(x, n - 1))` proves; a structural one still does" (fun () ->
        let obs = ledger (m elem_widened) in
        check_all_proved "return of replicate" pre "return of replicate" obs;
        check_all_proved "return of keep" pre "return of keep" obs;
        let obs = ledger (m elem_unwidened) in
        Alcotest.(check bool) "uncertified: not all proved" false
          (List.for_all (( = ) "proved") (vs pre "return of replicate" obs)));
    zcase "local_widened: a local `go(i - 1)` proves; an ascending `go(i + 1)` still skips" (fun () ->
        let obs = ledger (m (local_src "go(i - 1)")) in
        check_all_proved "return of go" pre "return of go" obs;
        check_all_proved "need_nn" pre "need_nn" obs;
        let obs = ledger (m (local_src "go(i + 1)")) in
        Alcotest.(check bool) "ascending: return of go skips" true
          (List.mem "skipped" (vs pre "return of go" obs));
        Alcotest.(check bool) "ascending: need_nn not proved" false
          (List.mem "proved" (vs pre "need_nn" obs)));
    zcase "tier2_widened: `Cons(0, rep(n - 1))` proves `len(_) == n`; unbounded `n` still skips" (fun () ->
        let obs = ledger (m tier2_widened) in
        check_all_proved "rep" post "rep" obs;
        check_skip "rep_bad" post "rep_bad" obs);
    zcase "diverges_in_scc: calling an uncertified recursive function withholds the hypothesis" (fun () ->
        let obs = ledger (m diverges_in_scc) in
        check_skip "f post" post "f" obs);
    zcase "the IH files no termination obligation in the ledger (D2: report-only)" (fun () ->
        let r = run (m r2) in
        Alcotest.(check int) "no termination obligation" 0 (List.length r.terms));
  ]

(* ── Review fixes (group `termination-review`) ────────────────────────────
   Two soundness holes a fresh review found in phases 1-3
   (specs/progress/2026-10-27-termination-phase3.md, "Review fixes"), each
   confirmed to diverge at runtime while the branch proved its false
   `_ < 0` return:

   - hole 1: the call graph trusted every name it could not resolve as a
     builtin, so a call through `alias` / `use` / `import`, an interface
     method (an `impl` body was never a unit) or a top-level `let` lambda
     dropped its edge, and the diverging callee fooled both the SCC
     certificate and the "every reachable recursive SCC is certified" rule;
   - hole 2: [structural_subvars] read a `match` on the parameter's NAME as
     structural after the name had been rebound (`let xs = Cons(0, xs)`).

   Every REJECT row asserts the certificate is not one that licenses the
   induction hypothesis AND that the false refinement is not proved; every
   control asserts the terminating twin still certifies and still proves. *)

(* [f] calls [call] once per step, a value it then cancels, so [f]'s `_ < 0`
   return is true exactly when [f] terminates. *)
let rv_f ?(pre = "") ?(arg = "Cons(1, Nil)") (call : string) =
  pre ^ {|
  @[no_warn_recursion]
  fn f(xs : List(Int)) : {Int | _ < 0} do
    match xs do
      Nil -> 0 - 1
      Cons(_, t) ->
        let k = |} ^ call ^ {|
        f(t) + k - k
    end
  end
  fn need_neg(x : {Int | _ < 0}) : Int do x end
  fn caller() : Int do need_neg(f(|} ^ arg ^ {|)) end
|}

let other_div = {|
  mod Other do
    fn g(xs : List(Int)) : Int do g(xs) end
  end
|}

let other_ok = {|
  mod Other do
    fn g(xs : List(Int)) : Int do
      match xs do
        Nil -> 0
        Cons(_, t) -> g(t)
      end
    end
  end
|}

let impl_div = {|
  type W = W(List(Int))
  impl Show(W) do
    fn show(w) do match w do W(ys) -> int_to_string(f(ys)) end end
  end
|}

let impl_ok = {|
  type W = W(List(Int))
  impl Show(W) do
    fn show(w) do match w do W(_) -> "w" end end
  end
|}

(* Final review: builtins that run a Show / Eq / Ord impl at run time.  The
   [W] impls of each interface call [f], or do not. *)
let impl_eq_div = {|
  type W = W(List(Int))
  impl Eq(W) do
    fn eq(a, b) do match a do W(ys) -> f(ys) == 0 end end
  end
|}

let impl_ord_div = {|
  type W = W(List(Int))
  impl Ord(W) do
    fn compare(a, b) do match a do W(ys) -> f(ys) end end
  end
|}

(* The certificates that license the hypothesis ([ih_prepare]). *)
let licensing = [ "structural"; "metric" ]

(* [uncert]: the unit whose certificate must not license the hypothesis.
   [f] itself when the diverging callee joins [f]'s SCC (an impl, a let);
   the callee when it is an SCC of its own that [f] reaches (a cross-module
   `g`): [f]'s own recursion `f(t)` IS structural, and what must fail is the
   "every reachable SCC is certified" rule that the dropped edge fooled. *)
let check_reject ?(uncert = "f") label src =
  let r = run ~all:true (m src) in
  let obs = Ob.all () in
  let c = mcert r uncert in
  Alcotest.(check bool) (label ^ ": " ^ uncert ^ " not certified (got " ^ c ^ ")") false
    (List.mem c licensing);
  not_all_proved (label ^ ": f's `_ < 0`") post "f" obs;
  Alcotest.(check bool) (label ^ ": need_neg(f(..)) not proved") false
    (List.mem "proved" (vs pre "need_neg" obs))

let check_control label ?(cert = "structural") src =
  let r = run ~all:true (m src) in
  let obs = Ob.all () in
  check_mcert r "f" cert;
  check_all_proved (label ^ ": f's `_ < 0`") post "f" obs;
  check_all_proved (label ^ ": need_neg(f(..))") pre "need_neg" obs

(* Hole 2's let and arm rebinds: [f] matches a list one longer than its
   parameter, so `f(t)` is `f` of the parameter itself. *)
let rebind_let = {|
  @[no_warn_recursion]
  fn f(xs : List(Int)) : {Int | _ < 0} do
    let xs = Cons(0, xs)
    match xs do
      Nil -> 0 - 1
      Cons(_, t) -> f(t)
    end
  end
  fn need_neg(x : {Int | _ < 0}) : Int do x end
  fn caller() : Int do need_neg(f(Nil)) end
|}

let rebind_arm = {|
  @[no_warn_recursion]
  fn f(xs : List(Int)) : {Int | _ < 0} do
    match Cons(0, xs) do
      xs ->
        match xs do
          Nil -> 0 - 1
          Cons(_, t) -> f(t)
        end
    end
  end
  fn need_neg(x : {Int | _ < 0}) : Int do x end
  fn caller() : Int do need_neg(f(Nil)) end
|}

(* The control: a rebind AFTER the structural match leaves `t` a component. *)
let rebind_after = {|
  @[no_warn_recursion]
  fn f(xs : List(Int)) : {Int | _ < 0} do
    match xs do
      Nil -> 0 - 1
      Cons(_, t) ->
        let xs = t
        f(t)
    end
  end
  fn need_neg(x : {Int | _ < 0}) : Int do x end
  fn caller() : Int do need_neg(f(Nil)) end
|}

let rebind_measure = {|
  @[measure]
  fn sz2(xs : List(Int)) : Int do
    let xs = Cons(0, xs)
    match xs do
      Nil -> 0
      Cons(_, t) -> 1 + sz2(t)
    end
  end
|}

(* [structural_subvars] of [f]'s first parameter over its first clause. *)
let subvars src =
  let d = desugar (m src) in
  let fd =
    List.find_map
      (function
        | March_ast.Ast.DFn (fd, _) when fd.March_ast.Ast.fn_name.March_ast.Ast.txt = "f" -> Some fd
        | _ -> None)
      d.March_ast.Ast.mod_decls
    |> Option.get
  in
  let c = List.hd fd.March_ast.Ast.fn_clauses in
  let set = March_refinecheck.Refine_encode.structural_subvars ~params:[ "xs" ] "xs" c.March_ast.Ast.fc_body in
  List.sort compare (Hashtbl.fold (fun k () acc -> k :: acc) set [])

(* One body per binder form, each rebinding `xs` before matching it. *)
let binder_forms =
  let arms = {|
         Nil -> 0
         Cons(_, t) -> f(t)
       end|} in
  [ ("let", {|fn f(xs : List(Int)) : Int do
       let xs = Cons(0, xs)
       match xs do|} ^ arms ^ {|
     end|});
    ("arm", {|fn f(xs : List(Int)) : Int do
       match Cons(0, xs) do
         xs ->
           match xs do|} ^ arms ^ {|
       end
     end|});
    ("lambda", {|fn f(xs : List(Int)) : Int do
       let h = fn xs ->
         match xs do|} ^ arms ^ {|
       h(Cons(0, xs))
     end|});
    ("local fn param", {|fn f(xs : List(Int)) : Int do
       fn go(xs : List(Int)) : Int do
         match xs do|} ^ arms ^ {|
       end
       go(Cons(0, xs))
     end|});
    ("let?", {|fn f(xs : List(Int)) : Result(Int, Int) do
       let? xs = Ok(Cons(0, xs))
       match xs do
         Nil -> Ok(0)
         Cons(_, t) -> f(t)
       end
     end|}) ]

(* Final review 1: the builtins that run a user [impl] at run time.  Every
   interpreter builtin of the typechecker's table is called with a value
   whose type has an [impl] of each interface the interpreter dispatches
   through ([impl_tbl], read by [show_dispatch], the comparison operators,
   `eq` / `compare` / `hash`, the Json codecs and `own`), in every argument
   position; a builtin that runs one must be listed as reaching it
   ([Refine_term.builtin_dispatch]: its scheme's constraints plus
   [runtime_dispatch]), or the termination graph trusts it and hides the
   impl.  The interpreter is the reference here: the compiled backend's
   redirects (lib/tir/lower_expr.ml's `to_string` -> `show`, the derived
   Json and Drop impls) are the same names, as [runtime_dispatch]'s comment
   records.  It cannot see a builtin that dispatches only on a value of
   another shape (a [VPid] first, as `own` takes); those stay listed by
   hand. *)
let probe_dispatching_builtins () =
  let module V = March_eval.Eval_types in
  let module R = March_eval.Eval_runtime in
  let module TT = March_typecheck.Typecheck_types in
  let module TB = March_typecheck.Typecheck_builtins in
  (* Linking [Eval] installs the apply hooks [show_dispatch] and the
     comparison operators call an impl through. *)
  ignore (Hashtbl.length March_eval.Eval.impl_tbl);
  let ifaces = [ "Show"; "Eq"; "Ord"; "Hash"; "JsonTo"; "JsonFrom"; "JsonFromEvents"; "Drop" ] in
  let fired = ref [] in
  let result = function
    | "Show" -> V.VString "probe"
    | "Eq" -> V.VBool true
    | "Ord" | "Hash" -> V.VInt 0
    | _ -> V.VUnit
  in
  let saved_impls = Hashtbl.copy R.impl_tbl and saved_ctors = Hashtbl.copy R.ctor_type_tbl in
  Fun.protect
    ~finally:(fun () ->
      Hashtbl.reset R.impl_tbl;
      Hashtbl.iter (Hashtbl.replace R.impl_tbl) saved_impls;
      Hashtbl.reset R.ctor_type_tbl;
      Hashtbl.iter (Hashtbl.replace R.ctor_type_tbl) saved_ctors)
    (fun () ->
      Hashtbl.replace R.ctor_type_tbl "TermProbe" "TermProbe";
      List.iter
        (fun i ->
          Hashtbl.replace R.impl_tbl (i, "TermProbe")
            (V.VBuiltin ("probe_" ^ i, fun _ -> fired := i :: !fired; result i)))
        ifaces;
      let probe = V.VCon ("TermProbe", []) in
      let rec arity (t : TT.ty) = match t with TT.TArrow (_, b) -> 1 + arity b | _ -> 0 in
      let arity_of n =
        match List.assoc_opt n (TB.builtin_bindings @ TB.builtin_interface_bindings) with
        | Some (TT.Mono t) | Some (TT.Poly (_, _, t)) -> Some (arity t)
        | None -> None
      in
      let missing = ref [] and seen = ref 0 in
      List.iter
        (fun (name, v) ->
          match (v, arity_of name) with
          | V.VBuiltin (_, f), Some k when k >= 1 ->
            incr seen;
            fired := [];
            (try ignore (f (List.init k (fun _ -> probe))) with _ -> ());
            let got = List.sort_uniq compare !fired in
            let listed = Option.value ~default:[] (RT.builtin_dispatch name) in
            List.iter
              (fun i -> if not (List.mem i listed) then missing := Printf.sprintf "%s -> %s" name i :: !missing)
              got
          | _ -> ())
        March_eval.Eval_builtins.base_env;
      Alcotest.(check bool) (Printf.sprintf "probed builtins (%d)" !seen) true (!seen > 100);
      Alcotest.(check (list string)) "builtins that run an impl but are not listed as reaching it" []
        (List.sort_uniq compare !missing);
      (* The listed ones this probe can reach do fire: the probe is live. *)
      List.iter
        (fun (name, want) ->
          fired := [];
          (match List.assoc_opt name March_eval.Eval_builtins.base_env with
           | Some (V.VBuiltin (_, f)) -> (try ignore (f [ probe ]) with _ -> ())
           | _ -> Alcotest.fail ("no interpreter builtin " ^ name));
          Alcotest.(check bool) (name ^ " runs an impl " ^ want) true (List.mem want !fired))
        [ ("to_string", "Show"); ("println", "Show"); ("show", "Show"); ("hash", "Hash"); ("to_json", "JsonTo") ])

let review_suite =
  let reject ?uncert name src = zcase name (fun () -> check_reject ?uncert name src) in
  let control name ?cert src = zcase name (fun () -> check_control name ?cert src) in
  [ reject ~uncert:"Other.g" "1a alias: `Z.g(xs)` through `alias Other as Z`, g diverging"
      (rv_f ~pre:(other_div ^ "alias Other as Z") "Z.g(xs)");
    reject ~uncert:"Other.g" "1a use: `g(xs)` through `use Other.{g}`" (rv_f ~pre:(other_div ^ "use Other.{g}") "g(xs)");
    reject ~uncert:"Other.g" "1a use-star: `g(xs)` through `use Other.*`" (rv_f ~pre:(other_div ^ "use Other.*") "g(xs)");
    reject ~uncert:"Other.g" "1a import: `g(xs)` through `import Other`" (rv_f ~pre:(other_div ^ "import Other") "g(xs)");
    reject "1b impl: `show(W(xs))` dispatches to an impl that calls f"
      (rv_f ~pre:impl_div "string_byte_length(show(W(xs)))");
    reject "final 1 interpolation: `\"${W(xs)}\"` runs an impl Show that calls f"
      (rv_f ~pre:impl_div "string_byte_length(\"v=${W(xs)}\")");
    reject "final 1 to_string: `to_string(W(xs))` runs an impl Show that calls f"
      (rv_f ~pre:impl_div "string_byte_length(to_string(W(xs)))");
    reject "final 1 println: `println(W(xs))` runs an impl Show that calls f"
      (rv_f ~pre:impl_div "match println(W(xs)) do _ -> 0 end");
    reject "final 1 to_string as a value: `apply1(to_string, W(xs))`"
      (rv_f ~pre:(impl_div ^ "fn apply1(g, x) do g(x) end") "string_byte_length(apply1(to_string, W(xs)))");
    reject "final 1 ==: `W(xs) == W(xs)` runs an impl Eq that calls f"
      (rv_f ~pre:impl_eq_div "if W(xs) == W(xs) do 0 else 0 end");
    reject "final 1 <: `W(xs) < W(xs)` runs an impl Ord that calls f"
      (rv_f ~pre:impl_ord_div "if W(xs) < W(xs) do 0 else 0 end");
    control "final 1 interpolation control: a terminating impl Show still certifies"
      (rv_f ~pre:impl_ok "string_byte_length(\"v=${W(xs)}\")");
    control "final 1 to_string control" (rv_f ~pre:impl_ok "string_byte_length(to_string(W(xs)))");
    case "final 1 every interpreter builtin that runs an impl is listed as reaching it"
      probe_dispatching_builtins;
    reject "1c top-level let: `hook(xs)` with `let hook = fn ys -> f(ys)`"
      (rv_f ~pre:"let hook = fn ys -> f(ys)" "hook(xs)");
    reject "1 unresolved: a callee no declaration or builtin names" (rv_f "nowhere_g(xs)");
    control "1a alias control: a terminating `Z.g` still certifies"
      (rv_f ~pre:(other_ok ^ "alias Other as Z") "Z.g(xs)");
    control "1a use control" (rv_f ~pre:(other_ok ^ "use Other.{g}") "g(xs)");
    control "1a use-star control" (rv_f ~pre:(other_ok ^ "use Other.*") "g(xs)");
    control "1a import control" (rv_f ~pre:(other_ok ^ "import Other") "g(xs)");
    control "1b impl control: a non-recursive impl still certifies"
      (rv_f ~pre:impl_ok "string_byte_length(show(W(xs)))");
    control "1c let control: a non-recursive top-level let still certifies"
      (rv_f ~pre:"let hook = fn ys -> 0" "hook(xs)");
    reject "2 let rebind: `let xs = Cons(0, xs)` before `match xs`" rebind_let;
    reject "2 arm rebind: `match Cons(0, xs) do xs -> match xs ...`" rebind_arm;
    control "2 control: a rebind after the structural match" rebind_after;
    case "2 measure: a measure matching a rebound parameter fails the gate" (fun () ->
        let errs = measure_errors rebind_measure in
        Alcotest.(check bool) "invalid_measure, structural wording" true
          (List.exists (fun e -> contains e "`sz2`" && contains e "is not structurally recursive") errs));
    case "2 every binder form retires the parameter for structural_subvars" (fun () ->
        List.iter
          (fun (form, src) -> Alcotest.(check (list string)) (form ^ ": no component") [] (subvars src))
          binder_forms;
        Alcotest.(check (list string)) "control: an unrebound match" [ "t" ]
          (subvars ({|fn f(xs : List(Int)) : Int do
       match xs do|} ^ {|
         Nil -> 0
         Cons(_, t) -> f(t)
       end
     end|})));
  ]

(* Phase 4 ([diverges_suite], group `termination-diverges`): `@[diverges]`
   (§2.2), actor handlers (§3.7), `cap total` (D2) and the class-E ratchet
   over the standard library and test/native (§7).  Each rule has a REJECT
   row (the thing the rule refuses) and an accepting control; the
   perturbation that turns each REJECT row RED is named in
   specs/progress/2026-10-27-termination-phase4.md. *)

let div_t1 = {|
  @[diverges]
  fn spin(n : Int) : Int do spin(n) end
|}

(* A NON-recursive `@[diverges]` callee: certified `f` reaches it, so the
   induction hypothesis is withheld (D4: "may diverge" is inferred upward). *)
let div_ih marked = Printf.sprintf {|
  %s
  fn wait_for(n : Int) : Int do n end
  fn f(n : {Int | _ >= 0}) : {Int | _ >= 0} do
    if n == 0 do 0 else
      let s = wait_for(n)
      let r = f(n - 1)
      r + 1
    end
  end
|} (if marked then "@[diverges]" else "")

let conflict_measure = {|
  type Nat = Z | S(Nat)
  @[diverges]
  @[measure]
  fn depth(n : Nat) : Int do
    match n do
      Z -> 0
      S(m) -> 1 + depth(m)
    end
  end
|}

let conflict_decreases = {|
  @[diverges]
  @[decreases(n)]
  fn down(n : Int) : Int do if n <= 0 do 0 else down(n - 1) end end
|}

let measure_calls marked = Printf.sprintf {|
  type Nat = Z | S(Nat)
  %s
  fn base(n : Int) : Int do n end
  @[measure]
  fn depth(n : Nat) : Int do
    match n do
      Z -> base(0)
      S(m) -> 1 + depth(m)
    end
  end
|} (if marked then "@[diverges]" else "")

(* t12: `Spin` calls an uncertified recursion; `Go` a certified one (a
   `<= 0` exit); `Again` re-sends to itself, which is the mailbox, not a
   call. *)
let handlers = {|
  fn spin(n : Int) : Int do spin(n) end
  fn countdown(n : Int) : Int do if n <= 0 do 0 else countdown(n - 1) end end
  actor Counter do
    state { value : Int }
    init { value: 0 }
    on Spin(n) do { state with value: spin(n) } end
    on Go(n) do { state with value: countdown(n) } end
    on Again(k) do
      send(self(), Again(k + 1))
      state
    end
  end
|}

let total_src ?(cap = "cap total") () = cap ^ {|
  fn countdown(n : Int) : Int do if n <= 0 do 0 else countdown(n - 1) end end
  fn down(n : Int) : Int do if n == 0 do 0 else down(n - 1) end end
  @[diverges]
  fn serve(n : Int) : Int do serve(n + 1) end
  fn run(n : Int) : Int do serve(n) end
  fn uses(n : Int) : Int do countdown(n) + 1 end
  @[diverges]
  fn pump(n : Int) : Int do
    fn go(k : Int) : Int do go(k + 1) end
    go(n)
  end
  actor Box do
    state { value : Int }
    init { value: 0 }
    on Tick(n) do { state with value: run(n) } end
    on Calm(n) do { state with value: uses(n) } end
  end
  fn main() do
    let _ = serve(0)
    main()
  end
|}

(* `g`'s `show(x)` dispatches on a type variable, so it reaches every
   `impl Show`, the diverging one included: `g` terminates modulo the
   dictionary (§3.6); the impl is judged as its own unit. *)
let total_dispatch = {|
  cap total
  type Loop = Loop(Int)
  fn spin(n : Int) : Int do spin(n) end
  impl Show(Loop) do
    fn show(l) do match l do Loop(n) -> int_to_string(spin(n)) end end
  end
  fn g(x) do show(x) end
|}

(* Final review 1: `"${Box(n)}"` names `impl Show(Box)` where it is written
   (a known type, not a dictionary), so a diverging impl reaches [f].  The
   impl lives in a nested module without the cap, so only [f] is checked. *)
let total_interp ?(show_body = "int_to_string(spin(n))") () = {|
  cap total
  mod Lib do
    type Box = Box(Int)
    fn spin(n : Int) : Int do spin(n) end
    impl Show(Box) do
      fn show(b) do match b do Box(n) -> |} ^ show_body ^ {| end end
    end
  end
  fn f(n : Int) : Int do string_byte_length("v=${Lib.Box(n)}") end
|}

(* Final review 2: one mark in a cycle covers it outside `cap total`, not
   under it. *)
let total_cycle ?(cap = "cap total") ?(mark_a = false) () = cap ^ {|
  |} ^ (if mark_a then "@[diverges]" else "") ^ {|
  fn cyc_a(n : Int) : Int do if n <= 0 do 0 else cyc_b(n - 1) end end
  @[diverges]
  fn cyc_b(n : Int) : Int do cyc_a(n + 1) end
|}

let report_of ?(all = true) src =
  ignore (run ~all src);
  let d = desugar src in
  RT.report_lines (RT.analyze ~file_mod:d.March_ast.Ast.mod_name.March_ast.Ast.txt d.March_ast.Ast.mod_decls)

let error_names code r =
  List.sort compare
    (List.filter_map
       (fun (d : E.diagnostic) ->
         if d.E.code = code && d.E.severity = E.Error then
           (* the name in the message's first backquotes *)
           match String.index_opt d.E.message '`' with
           | Some i -> (
             match String.index_from_opt d.E.message (i + 1) '`' with
             | Some j -> Some (String.sub d.E.message (i + 1) (j - i - 1))
             | None -> None)
           | None -> None
         else None)
       r.diags)

(* ── The class-E ratchet (§7, §8 phase 4) ────────────────────────────────
   Every recursive unit with no metric that reaches an external-event
   builtin ([Refine_term.event_builtins]) is class E.  Over the whole
   standard library (and, separately, test/native), each must be covered by
   `@[diverges]` — itself, a member of its cycle, or the function enclosing
   a local — or be on these lists, which name the units judged to
   TERMINATE (or that cannot carry the attribute) and why.  The lists only
   shrink: a new event loop without `@[diverges]` is RED, and so is an entry
   that stops being class E (delete it). *)
let stdlib_e_allowed = [
  ("control.march", "await_state", "time-bounded poll: `left_ms` falls by `poll_ms` each round");
  ("file.march", "with_lines/do_lines", "reads to EOF in a local fn (no attribute syntax); the enclosing function hands the lazy Seq on");
  ("file.march", "with_chunks/do_chunks", "as with_lines/do_lines");
  ("seq.march", "from_file_lines/do_lines", "as File.with_lines/do_lines; from_file_lines returns the Seq unrun");
  ("seq.march", "from_file_chunks/do_chunks", "as from_file_lines/do_lines");
  ("http_client.march", "reconnect_backoff", "bounded retry: `retries_left` falls every round trip");
  ("http_client.march", "keepalive_backoff", "the other half of reconnect_backoff's cycle");
  ("http_transport.march", "stream_fixed_body", "bounded by `remaining`, which every non-empty chunk lowers");
  ("http_transport.march", "tls_recv_all", "bounded by `remaining`, which every non-empty chunk lowers");
  ("net_kernel.march", "recv_frame_plain", "recurses only while fewer than 4 header bytes are buffered, adding one or more");
  ("net_kernel.march", "recv_frame_plain_bytes", "recurses at most once: it reads exactly the missing header bytes, after which the length is known");
  ("net_kernel.march", "recv_exact_until", "bounded by `need` and by a deadline");
  ("node_queue.march", "admit_waiting", "drains a finite deque, one entry per round");
  ("node_queue.march", "drain", "drains a finite deque, one entry per round");
  ("session_node.march", "accept_all", "each round removes the accepted role from `expected`");
  ("session_node.march", "await_answer", "bounded by the `budget` Vault, lowered every poll");
  ("session_node.march", "fill_roles", "retries bounded by the `budget` Vault; otherwise recurses on the rest of `roles`");
  ("tls.march", "read_to_close", "bounded by `remaining`, which every non-empty chunk lowers (as tls_recv_all)");
  ("topology.march", "drain_wait", "bounded by the `hard_ms` deadline, which exits the process");
  ("topology.march", "watchdog", "bounded by the `limit` deadline");
]

let native_e_allowed = [
  ("actor_call_late_reply.march", "spin_until", "deadline on the clock");
  ("timer_leak_probe.march", "spin_until", "deadline on the clock");
  ("supervisor_concurrent_child_crash.march", "await_dequeued", "deadline on the clock");
  ("supervisor_concurrent_child_crash.march", "await_restart", "deadline on the clock");
  ("supervisor_respawn_names_before_activation.march", "resolve", "deadline on the clock");
]

let find_dir cands probe = List.find (fun d -> Sys.file_exists (Filename.concat d probe)) cands

let parse_file path =
  let ic = open_in_bin path in
  let src = really_input_string ic (in_channel_length ic) in
  close_in ic;
  let lexbuf = Lexing.from_string src in
  lexbuf.Lexing.lex_curr_p <- { lexbuf.Lexing.lex_curr_p with Lexing.pos_fname = path };
  March_desugar.Desugar.desugar_module (March_parser.Parse.module_of_lexbuf lexbuf)

let march_files dir =
  Sys.readdir dir |> Array.to_list |> List.filter (fun f -> Filename.check_suffix f ".march")
  |> List.sort compare |> List.map (Filename.concat dir)

let as_mod ?wrap (lm : March_ast.Ast.module_) =
  let module A = March_ast.Ast in
  let d = A.DMod (lm.A.mod_name, A.Public, lm.A.mod_decls, A.dummy_span) in
  match wrap with
  | None -> d
  | Some w -> A.DMod ({ A.txt = w; A.span = A.dummy_span }, A.Public, [ d ], A.dummy_span)

let stdlib_mods = lazy (
  let dir = find_dir [ "stdlib"; "../../../stdlib"; "../../stdlib" ] "list.march" in
  List.map (fun p -> as_mod (parse_file p)) (march_files dir))

(* The unannotated class-E units (file basename, unit name) of [files],
   analysed with the whole standard library in scope (an event builtin is
   usually reached through a stdlib wrapper: `Socket.recv`). *)
let unannotated_e ?(native = false) () =
  let module A = March_ast.Ast in
  let extra, keep =
    if native then begin
      let dir = find_dir [ "test/native"; "../../../test/native"; "../../test/native"; "native" ] "timer_leak_probe.march" in
      ( List.mapi (fun i p -> as_mod ~wrap:(Printf.sprintf "Native%d" i) (parse_file p)) (march_files dir),
        fun f -> Filename.basename (Filename.dirname f) = "native" )
    end
    else ([], fun f -> Filename.basename (Filename.dirname f) = "stdlib")
  in
  let decls = Lazy.force stdlib_mods @ extra in
  let t = RT.analyze ~file_mod:"Ratchet" decls in
  List.filter_map
    (fun (r : RT.row) ->
      if r.RT.r_class = "E?" && keep r.RT.r_span.A.file then
        (* `File.with_lines/do_lines` -> `with_lines/do_lines`: the rows
           carry the module path the wrapping gave them. *)
        let n = r.RT.r_name in
        let head, tail =
          match String.index_opt n '/' with
          | Some i -> (String.sub n 0 i, String.sub n i (String.length n - i))
          | None -> (n, "")
        in
        let head = match String.rindex_opt head '.' with Some i -> String.sub head (i + 1) (String.length head - i - 1) | None -> head in
        Some (Filename.basename r.RT.r_span.A.file, head ^ tail)
      else None)
    (RT.rows t)
  |> List.sort_uniq compare

let check_ratchet label got allowed =
  let allowed = List.sort_uniq compare (List.map (fun (f, n, _) -> (f, n)) allowed) in
  let show l = String.concat ", " (List.map (fun (f, n) -> f ^ ":" ^ n) l) in
  let missing = List.filter (fun x -> not (List.mem x allowed)) got in
  let stale = List.filter (fun x -> not (List.mem x got)) allowed in
  Alcotest.(check string) (label ^ ": class-E units without @[diverges] (annotate, or allow with a reason)") "" (show missing);
  Alcotest.(check string) (label ^ ": allowed entries no longer class E (delete them)") "" (show stale)

let diverges_suite =
  [ zcase "t1: `@[diverges]` is listed `diverges`, files no obligation, and is a known attribute" (fun () ->
        let r = run ~all:true (m div_t1) in
        check_mcert r "spin" "diverges";
        Alcotest.(check (list string)) "no termination obligation" [] (verdicts r);
        Alcotest.(check int) "no unknown_attribute" 0 (n_with "unknown_attribute" r);
        Alcotest.(check int) "no termination_unproved" 0 (n_with "termination_unproved" r);
        let lines = report_of (m div_t1) in
        Alcotest.(check bool) ("report row: " ^ String.concat " | " lines) true
          (List.exists (fun l -> contains l "term\tE\tdiverges\t" && contains l "\tspin\ttop\tscc=1\tcert=diverges") lines);
        Alcotest.(check bool) "certificate line counts it" true
          (List.exists (fun l -> contains l "0 unproved, 1 diverges") lines));
    zcase "t1: a non-recursive `@[diverges]` is listed too" (fun () ->
        let lines = report_of (m (div_ih true)) in
        Alcotest.(check bool) ("report: " ^ String.concat " | " lines) true
          (List.exists (fun l -> contains l "\twait_for\ttop\tscc=1\tcert=diverges") lines
           && List.exists (fun l -> contains l "1 more marked @[diverges]") lines
           && List.exists (fun l -> contains l "may diverge through @[diverges]: 1 unit: f") lines));
    zcase "IH: an SCC reaching a `@[diverges]` function gets no hypothesis; unmarked, it does" (fun () ->
        check_skip "marked: f post" post "f" (ledger (m (div_ih true)));
        check_all_proved "control: f post" post "f" (ledger (m (div_ih false))));
    zcase "conflict: `@[diverges]` with `@[measure]`" (fun () ->
        let r = run (m conflict_measure) in
        Alcotest.(check int) "one diverges_conflict" 1 (n_with "diverges_conflict" r);
        Alcotest.(check bool) "names both" true
          (List.exists (fun (d : E.diagnostic) -> contains d.E.message "`@[measure]`") (diags_with "diverges_conflict" r));
        Alcotest.(check int) "no structural-wording invalid_measure besides" 0 (n_with "invalid_measure" r));
    zcase "conflict: `@[diverges]` with `@[decreases]`: no metric checked, nothing else said" (fun () ->
        let r = run (m conflict_decreases) in
        Alcotest.(check int) "one diverges_conflict" 1 (n_with "diverges_conflict" r);
        Alcotest.(check bool) "names decreases" true
          (List.exists (fun (d : E.diagnostic) -> contains d.E.message "`@[decreases]`") (diags_with "diverges_conflict" r));
        List.iter
          (fun c -> Alcotest.(check int) ("no " ^ c) 0 (n_with c r))
          [ "invalid_decreases"; "termination_unproved"; "attribute_no_effect" ];
        Alcotest.(check (list string)) "no obligation" [] (verdicts r);
        check_mcert r "down" "diverges");
    zcase "conflict: a measure calling a `@[diverges]` function; unmarked, none" (fun () ->
        let r = run (m (measure_calls true)) in
        Alcotest.(check int) "one diverges_conflict" 1 (n_with "diverges_conflict" r);
        Alcotest.(check bool) "names the callee" true
          (List.exists (fun (d : E.diagnostic) -> contains d.E.message "`depth` calls `base`") (diags_with "diverges_conflict" r));
        Alcotest.(check int) "control: none" 0 (n_with "diverges_conflict" (run (m (measure_calls false)))));
    zcase "t12 handlers: `Spin` may not return; `Go` and `Again` are clean; never a diagnostic" (fun () ->
        let lines = report_of (m handlers) in
        let hl = List.filter (fun l -> contains l "handler\t") lines in
        Alcotest.(check int) ("one handler line: " ^ String.concat " | " hl) 1 (List.length hl);
        Alcotest.(check bool) "Spin may not return" true
          (List.exists
             (fun l -> contains l "\tCounter.Spin\tmay not return: it reaches `spin`, whose recursion is not shown to terminate")
             hl);
        let r = run ~all:true (m handlers) in
        Alcotest.(check int) "no termination_unproved" 0 (n_with "termination_unproved" r));
    zcase "cap_total: unproved units are errors; `main`, `@[diverges]` and certified units are not" (fun () ->
        let r = run (m (total_src ())) in
        Alcotest.(check (list string)) "the errors"
          [ "Box.Tick"; "down"; "run" ] (error_names "termination_unproved" r);
        Alcotest.(check bool) "handler wording" true
          (List.exists (fun (d : E.diagnostic) -> contains d.E.message "handler `Box.Tick` may not return: it reaches `serve`, which is marked `@[diverges]`")
             r.diags));
    zcase "cap_total control: without the cap, nothing (D2)" (fun () ->
        let r = run (m (total_src ~cap:"" ())) in
        Alcotest.(check int) "no termination_unproved" 0 (n_with "termination_unproved" r));
    zcase "cap_total: a nested `mod` without the cap does not inherit it" (fun () ->
        let r = run (m ("cap total\n  fn ok(n : Int) : Int do n end\n  mod Inner do\n    fn spin(n : Int) : Int do spin(n) end\n  end")) in
        Alcotest.(check (list string)) "no error" [] (error_names "termination_unproved" r));
    zcase "cap_total: an `impl` method is a unit; a dispatch to it does not carry its divergence" (fun () ->
        let r = run (m total_dispatch) in
        Alcotest.(check (list string)) "the impl and its callee, not `g`"
          [ "impl Show.show"; "spin" ] (error_names "termination_unproved" r));
    zcase "final cap_total: interpolating a known type whose impl Show diverges is an error" (fun () ->
        let r = run (m (total_interp ())) in
        Alcotest.(check (list string)) "f" [ "f" ] (error_names "termination_unproved" r));
    zcase "final cap_total control: a terminating impl Show, no error" (fun () ->
        let r = run (m (total_interp ~show_body:"int_to_string(n)" ())) in
        Alcotest.(check (list string)) "none" [] (error_names "termination_unproved" r));
    zcase "final cap_total: an unmarked member of a cycle with a `@[diverges]` member is an error" (fun () ->
        let r = run (m (total_cycle ())) in
        Alcotest.(check (list string)) "cyc_a" [ "cyc_a" ] (error_names "termination_unproved" r);
        Alcotest.(check bool) "wording" true
          (List.exists
             (fun (d : E.diagnostic) ->
               contains d.E.message "`cyc_a` may not terminate: it is in a recursive cycle with `cyc_b`")
             r.diags));
    zcase "final cap_total controls: both marked, or no cap, no error" (fun () ->
        Alcotest.(check (list string)) "both marked" []
          (error_names "termination_unproved" (run (m (total_cycle ~mark_a:true ()))));
        Alcotest.(check (list string)) "no cap" []
          (error_names "termination_unproved" (run (m (total_cycle ~cap:"" ())))));
    case "ratchet: the standard library has no class-E unit without `@[diverges]`" (fun () ->
        check_ratchet "stdlib" (unannotated_e ()) stdlib_e_allowed);
    case "ratchet: neither has test/native" (fun () ->
        check_ratchet "test/native" (unannotated_e ~native:true ()) native_e_allowed);
  ]

(* ── Phase 5 ([infer_suite], group `termination-infer`): metric inference
   (§3.5).  An SCC the plan leaves uncertified is searched for a metric
   among at most 8 candidates (each Int parameter; `b - i` for a guarded
   counter; `len(x)`; 2-tuples), each checked through every phase-2
   obligation exactly as a written `@[decreases]` would be.  Inference runs
   only with [Refine_term.infer] set (the driver sets it under
   `--refine-infer` and `--termination-report`); [infer_run] sets it and
   reads [Refine_term.last_inferred] back by unit name.  The REJECT
   controls: a diverging function never gets a metric, and a candidate that
   does not decrease is never proposed. *)

module RI = March_refinecheck.Refine_infer

let infer_run ?(all = true) ?demand ?(extra : (March_ast.Ast.decl * string) list = []) src =
  RT.infer := true;
  RT.infer_demand := demand;
  Fun.protect
    ~finally:(fun () ->
      RT.infer := false;
      RT.infer_demand := None)
    (fun () ->
      let d = desugar src in
      let d = { d with March_ast.Ast.mod_decls = List.map fst extra @ d.March_ast.Ast.mod_decls } in
      let _errs, type_map = March_typecheck.Typecheck.check_module d in
      let ctx = E.create () in
      Ob.reset ();
      RT.check_all := all;
      Fun.protect
        ~finally:(fun () -> RT.check_all := false)
        (fun () ->
          March_refinecheck.Refine_check.check_module ~stdlib_files:(List.map snd extra) ~type_map ctx d);
      let t = RT.analyze ~type_map ~file_mod:d.March_ast.Ast.mod_name.March_ast.Ast.txt d.March_ast.Ast.mod_decls in
      let inferred =
        Array.to_list t.RT.graph.RT.units
        |> List.filter_map (fun (u : RT.unit_) ->
               Option.map (fun i -> (u.RT.u_name, i)) (Hashtbl.find_opt RT.last_inferred u.RT.u_span))
      in
      (inferred, ctx.E.diagnostics, RT.report_lines t))

(* The metric inferred for [name]: its components joined by ", ", "none"
   when the search found nothing, "<not searched>" when it never ran. *)
let inferred_of (inferred, _, _) name =
  match List.assoc_opt name inferred with
  | Some { RT.inf_metric = Some es; _ } -> String.concat ", " es
  | Some { RT.inf_metric = None; _ } -> "none"
  | None -> "<not searched>"

let check_inferred r name want = Alcotest.(check string) (name ^ " inferred") want (inferred_of r name)

let checked_of (inferred, _, _) name =
  match List.assoc_opt name inferred with
  | Some i -> (i.RT.inf_checked, i.RT.inf_total)
  | None -> (-1, -1)

(* t2, guarded: an ascending counter with a `>=` exit. *)
let inf_up = {|
  fn up(n : Int) : Int do if n >= 100 do 0 else up(n + 1) end end
|}

(* t2 as in §0.1: an `== 100` exit diverges from 101 up.  No inequality
   guard, so no `b - i` candidate; nothing may be proposed. *)
let inf_up_eq = {|
  fn up(n : Int) : Int do if n == 100 do 0 else up(n + 1) end end
|}

(* A guarded counter that ALSO steps back: `100 - n` is generated (n is
   passed as n + 2, compared with 100) and must fail (`up2(n - 1)` raises
   it); `up2(99)` reaches `up2(98)`, `up2(97)`, ... for ever. *)
let inf_up_back = {|
  fn up2(n : Int) : Int do if n >= 100 do 0 else up2(n + 2) - up2(n - 1) end end
|}

(* A bound passed unchanged: `hi - i` over two parameters. *)
let inf_scan = {|
  fn count_to(i : Int, hi : Int) : Int do if i >= hi do 0 else 1 + count_to(i + 1, hi) end end
|}

(* t8, `<= 0` exits: neither parameter alone falls, the pair (m, n) does. *)
let inf_ack = {|
  fn ack(m : Int, n : Int) : Int do
    if m <= 0 do n + 1
    else if n <= 0 do ack(m - 1, 1)
    else ack(m - 1, ack(m, n - 1)) end end
  end
|}

(* A mutual counter: one shape, instantiated for both members. *)
let inf_mutual = {|
  fn ping(n : Int) : Int do if n >= 10 do 0 else pong(n + 1) end end
  fn pong(k : Int) : Int do if k >= 10 do 1 else ping(k + 1) end end
|}

(* `List.chunks`' `go` (class G): a local loop whose list falls only
   through the helper's proved post.  (The stdlib's own `go` destructures
   `split_at`'s TUPLE, and no component of a tuple return carries a measure
   fact through `let (chunk, rest) = ...` today: filed in
   specs/todos/2026-10-28-termination-infer-gaps.md.) *)
let inf_chunks = {|
  fn pop_front(xs : {List(Int) | len(_) > 0}) : {List(Int) | len(_) < len(xs)} do
    match xs do
      Cons(_, t) -> t
      Nil -> xs
    end
  end
  fn chunks(xs : List(Int), size : {Int | _ > 0}) : List(List(Int)) do
    fn go(lst : List(Int), acc : List(List(Int))) : List(List(Int)) do
      match lst do
        Nil -> acc
        Cons(h, _) ->
          let rest = pop_front(lst)
          go(rest, Cons(Cons(h, Nil), acc))
      end
    end
    go(xs, Nil)
  end
|}

(* The same helper as a single-list post, and a top-level loop over it:
   applicable, so `--refine-infer` writes it. *)
let inf_pop = {|
  fn pop_front(xs : {List(Int) | len(_) > 0}) : {List(Int) | len(_) < len(xs)} do
    match xs do
      Cons(_, t) -> t
      Nil -> xs
    end
  end
  fn walk(lst : List(Int), acc : Int) : Int do
    match lst do
      Nil -> acc
      Cons(_, _) -> walk(pop_front(lst), acc + 1)
    end
  end
|}

(* `Json.skip_ws`' shape: the exit compares a BYTE, not `i`, with anything,
   and nothing says `string_byte_at(s, i) == 32` implies `i` is in range. *)
let inf_skip_ws = {|
  fn skip_ws(s : String, i : Int) : Int do
    let c = string_byte_at(s, i)
    if c == 32 || c == 9 || c == 10 || c == 13 do skip_ws(s, i + 1)
    else i end
  end
|}

(* The same scanner over a reader WITH a contract (assumed, as a builtin's
   would be): a non-negative item means `i` is inside `s`, so the scanner
   candidate `len(s) - i` proves.  Over a byte LIST: a String's `len` in a
   callee's return refinement does not meet the String length the metric
   reads (filed in specs/todos/2026-10-28-termination-infer-gaps.md). *)
let inf_skip_ws_contract = {|
  @[assume]
  fn byte_at(s : List(Int), i : Int) : {Int | _ < 0 || (i >= 0 && i < len(s))} do 0 - 1 end
  fn skip_ws(s : List(Int), i : Int) : Int do
    let c = byte_at(s, i)
    if c == 32 || c == 9 || c == 10 || c == 13 do skip_ws(s, i + 1)
    else i end
  end
|}

(* A refined return that only the induction hypothesis proves, and only
   once the cycle is certified: the metric closes the return and the
   caller's precondition, so `--refine-infer-apply`'s prediction must
   count the hypothesis (a ledger without it would predict two skips). *)
let inf_ih = {|
  @[no_warn_recursion]
  fn up_sum(n : Int) : {Int | _ >= 0} do if n >= 100 do 0 else 1 + up_sum(n + 1) end end
  fn need_nn(x : {Int | _ >= 0}) : Int do x end
  fn main() : Int do need_nn(up_sum(3)) end
|}

(* Ten Int parameters, only the LAST falls: its candidate is the ninth
   (the first parameter, the default, is not tried again), past the cap.
   Nine parameters: the eighth, inside it. *)
let inf_cap n =
  let ps = List.init n (fun i -> Printf.sprintf "p%d" i) in
  let last = List.nth ps (n - 1) in
  Printf.sprintf "  fn f(%s) : Int do if %s <= 0 do 0 else f(%s) end end"
    (String.concat ", " (List.map (fun p -> p ^ " : Int") ps))
    last
    (String.concat ", " (List.map (fun p -> if p = last then p ^ " - 1" else p) ps))

(* The stdlib JSON module, for `json.skip_ws` itself. *)
let stdlib_file name : March_ast.Ast.decl * string =
  let path =
    List.find Sys.file_exists [ "stdlib/" ^ name; "../../../stdlib/" ^ name; "../../stdlib/" ^ name ]
  in
  let lm = parse_file path in
  (March_ast.Ast.DMod (lm.March_ast.Ast.mod_name, March_ast.Ast.Public, lm.March_ast.Ast.mod_decls, March_ast.Ast.dummy_span), path)

(* `--refine-infer` on [src] as the driver runs it: check the module, then
   [Refine_infer.run] with only the metric kind; returns the result. *)
let refine_infer src =
  RT.infer := true;
  Fun.protect
    ~finally:(fun () -> RT.infer := false)
    (fun () ->
      let d = desugar src in
      let _errs, type_map = March_typecheck.Typecheck.check_module d in
      Ob.reset ();
      March_refinecheck.Refine_check.check_module ~type_map (E.create ()) d;
      RI.run ~kinds:[] ~is_user:(fun _ -> true) d)

(* Write every applicable proposal of [r] into [src] (the driver's edit),
   then check the result as `--check` does. *)
let apply_decreases src (r : RI.result) =
  let src' =
    List.fold_left
      (fun s (d : RI.dproposal) ->
        if d.RI.d_apply <> None then s
        else
          let sp = d.RI.d_span in
          match
            March_refactor.Refine_edit.insert_fn_attribute ~src:s ~line:sp.March_ast.Ast.start_line
              ~col:sp.March_ast.Ast.start_col ~fn:d.RI.d_fn ~attr:(RI.attr_text d)
          with
          | Some (a, b, t) -> String.sub s 0 a ^ t ^ String.sub s b (String.length s - b)
          | None -> Alcotest.fail ("no edit for " ^ d.RI.d_fn))
      src
      (* right to left, so an earlier edit never moves a later one *)
      (List.sort (fun (a : RI.dproposal) b -> compare b.RI.d_span a.RI.d_span) r.RI.decreases)
  in
  (src', run src')

let infer_suite =
  [ zcase "t2 guarded: `100 - n` inferred for `n >= 100` / `up(n + 1)`" (fun () ->
        let r = infer_run (m inf_up) in
        check_inferred r "up" "100 - n";
        Alcotest.(check (pair int int)) "1 of 1 candidate" (1, 1) (checked_of r "up"));
    zcase "guard over parameters: `hi - i`, `hi` passed unchanged" (fun () ->
        check_inferred (infer_run (m inf_scan)) "count_to" "hi - i");
    zcase "t8 ack: the 2-tuple `(m, n)`" (fun () -> check_inferred (infer_run (m inf_ack)) "ack" "m, n");
    zcase "mutual: one shape for both members" (fun () ->
        let r = infer_run (m inf_mutual) in
        check_inferred r "ping" "10 - n";
        check_inferred r "pong" "10 - k");
    zcase "chunks: `List.chunks`' `go` (class G) gets `len(lst)` through `split_at`'s post" (fun () ->
        check_inferred (infer_run (m inf_chunks)) "chunks/go" "len(lst)");
    zcase "chunks: a top-level loop through `pop_front`'s post gets `len(lst)`" (fun () ->
        check_inferred (infer_run (m inf_pop)) "walk" "len(lst)");
    zcase "scanner: `json.skip_ws(s, i + 1)` has no builtin contract: unproved, named" (fun () ->
        let ((_, _, lines) as r) = infer_run (m inf_skip_ws) in
        check_inferred r "skip_ws" "none";
        Alcotest.(check (pair int int)) "the scanner candidate was checked" (1, 1) (checked_of r "skip_ws");
        Alcotest.(check bool) ("named in the report: " ^ String.concat " | " lines) true
          (List.exists (fun l -> contains l "\tskip_ws\tnone\t1 of 1 candidate checked") lines));
    zcase "scanner: with a contract on the byte reader, `len(s) - i` is inferred" (fun () ->
        check_inferred (infer_run (m inf_skip_ws_contract)) "skip_ws" "len(s) - i");
    zcase "scanner: the stdlib's own `Json.skip_ws`" (fun () ->
        let ((json_decl, path) as json) = stdlib_file "json.march" in
        ignore json_decl;
        let r = infer_run ~all:false ~demand:(fun sp -> sp.March_ast.Ast.file = path) ~extra:[ json ] (m "") in
        check_inferred r "Json.skip_ws" "none");
    zcase "cap: past 8 candidates the search stops, unproved, and says so" (fun () ->
        let ((_, _, lines) as r) = infer_run (m (inf_cap 10)) in
        check_inferred r "f" "none";
        Alcotest.(check int) "8 checked" 8 (fst (checked_of r "f"));
        Alcotest.(check bool) "more than 8 generated" true (snd (checked_of r "f") > 8);
        Alcotest.(check bool) ("named: " ^ String.concat " | " lines) true
          (List.exists (fun l -> contains l "\tf\tnone\t8 of " && contains l "the cap of 8 was reached") lines));
    zcase "cap control: the eighth candidate is checked" (fun () ->
        let r = infer_run (m (inf_cap 9)) in
        check_inferred r "f" "p8";
        Alcotest.(check int) "8 checked" 8 (fst (checked_of r "f")));
    zcase "REJECT: a diverging function never gets a metric" (fun () ->
        List.iter
          (fun (src, name) -> check_inferred (infer_run (m src)) name "none")
          [ (t1, "spin"); (inf_up_eq, "up"); (t4, "down"); (t9b, "grow"); (lex_diverging, "f") ]);
    zcase "REJECT: a candidate that does not decrease is not proposed" (fun () ->
        let r = infer_run (m inf_up_back) in
        check_inferred r "up2" "none";
        Alcotest.(check (pair int int)) "the guard candidate was checked" (1, 1) (checked_of r "up2"));
    zcase "proposal_checked REJECT: `--refine-infer` proposes nothing for a function that can loop" (fun () ->
        List.iter
          (fun (label, src) ->
            let r = refine_infer (m src) in
            Alcotest.(check (list string)) (label ^ ": no proposal") []
              (List.map (fun (d : RI.dproposal) -> d.RI.d_fn ^ " " ^ RI.attr_text d) r.RI.decreases);
            Alcotest.(check bool) (label ^ ": listed as not inferred") true (r.RI.decreases_none <> []))
          [ ("up back", inf_up_back); ("spin", t1); ("up ==", inf_up_eq); ("down", t4) ]);
    zcase "proposal_checked: every proposal proves when written, and only those are made" (fun () ->
        List.iter
          (fun (label, src, want) ->
            let r = refine_infer (m src) in
            let got =
              List.sort compare
                (List.map (fun (d : RI.dproposal) -> d.RI.d_fn ^ " " ^ RI.attr_text d) r.RI.decreases)
            in
            Alcotest.(check (list string)) (label ^ ": proposals") want got;
            List.iter
              (fun (d : RI.dproposal) ->
                Alcotest.(check (option string)) (label ^ ": " ^ d.RI.d_fn ^ " applicable") None d.RI.d_apply)
              r.RI.decreases;
            if r.RI.decreases <> [] then begin
              let src', run' = apply_decreases (m src) r in
              List.iter
                (fun (d : RI.dproposal) -> check_mcert run' d.RI.d_fn "metric")
                r.RI.decreases;
              Alcotest.(check bool) (label ^ ": every obligation proved\n" ^ src') true
                (verdicts run' <> [] && List.for_all (fun v -> v = "proved") (verdicts run'));
              Alcotest.(check int) (label ^ ": no termination_unproved") 0 (n_with "termination_unproved" run')
            end)
          [ ("up", inf_up, [ "up @[decreases(100 - n)]" ]);
            ("ack", inf_ack, [ "ack @[decreases(m, n)]" ]);
            ("mutual", inf_mutual, [ "ping @[decreases(10 - n)]"; "pong @[decreases(10 - k)]" ]);
            ("pop", inf_pop, [ "walk @[decreases(len(lst))]" ]);
            ("spin", t1, []);
            ("up ==", inf_up_eq, []);
            ("up back", inf_up_back, []);
            ("down", t4, []) ]);
    zcase "proposal_checked: a metric that licenses the induction hypothesis is in the prediction" (fun () ->
        let r = refine_infer (m inf_ih) in
        Alcotest.(check (list string)) "the proposal" [ "up_sum @[decreases(100 - n)]" ]
          (List.map (fun (d : RI.dproposal) -> d.RI.d_fn ^ " " ^ RI.attr_text d) r.RI.decreases);
        Alcotest.(check (pair int int)) "predicted (skipped, violated) once written" (0, 0) r.RI.after_counts;
        let src', _ = apply_decreases (m inf_ih) r in
        let skipped =
          List.length (List.filter (fun (o : Ob.t) -> match o.Ob.verdict with Ob.Skipped _ -> true | _ -> false) (Ob.all ()))
        in
        Alcotest.(check int) ("the written program has no skip\n" ^ src') 0 skipped);
    zcase "proposal_checked: a local `fn`'s metric is shown, never written" (fun () ->
        let r = refine_infer (m inf_chunks) in
        match List.find_opt (fun (d : RI.dproposal) -> d.RI.d_fn = "chunks/go") r.RI.decreases with
        | Some d -> Alcotest.(check (option string)) "not applied" (Some "local") d.RI.d_apply
        | None -> Alcotest.fail "no proposal for chunks/go");
    zcase "report: `infer` lines and the count" (fun () ->
        let _, _, lines = infer_run (m (inf_up ^ inf_skip_ws)) in
        Alcotest.(check bool) ("lines: " ^ String.concat " | " lines) true
          (List.exists (fun l -> contains l "\tup\t@[decreases(100 - n)]\t1 of 1 candidate checked") lines
           && List.exists (fun l -> contains l "inferred: 1 of 2 uncertified units") lines));
    zcase "default off: without the infer flag nothing is searched (D2, §9)" (fun () ->
        ignore (run ~all:true (m inf_up));
        Alcotest.(check int) "nothing recorded" 0 (Hashtbl.length RT.last_inferred);
        ignore (run (m inf_up));
        Alcotest.(check int) "nothing recorded, no report" 0 (Hashtbl.length RT.last_inferred));
    zcase "note: an annotated `@[decreases]` that fails names the metric found" (fun () ->
        let _, diags, _ = infer_run ~all:false (m ("  @[decreases(n)]\n" ^ inf_up)) in
        Alcotest.(check bool) "the note" true
          (List.exists
             (fun (d : E.diagnostic) ->
               d.E.code = "termination_unproved" && contains d.E.message "note: try `@[decreases(100 - n)]`.")
             diags);
        let r = run (m ("  @[decreases(n)]\n" ^ inf_up)) in
        Alcotest.(check bool) "no note without the flag" false
          (List.exists (fun (d : E.diagnostic) -> contains d.E.message "note: try") r.diags));
  ]

(* A prepended stdlib module never sees the entry file's declarations (todo
   2026-10-28-termination-diverges-gaps).  The graph resolved a stdlib body's
   bare name out to the top level, where an entry file's functions sit, so
   `List`'s `impl Show`, calling `show(h)` on an element, got an edge to the
   user's top-level `fn show`, and `show` came out a recursive unit
   (`cert=unproved:no-int-parameter`).  Run through the driver: the unit
   tests prepend no stdlib. *)
let stdlib_scope_suite =
  [ case "a stdlib body's bare name does not reach the entry file's top level" (fun () ->
        let out =
          Test_refine_unfold.run ~args:"--check --termination-report"
            "mod Main do\n  fn show(s : Set(Int)) : String do to_string(Set.to_list(s)) end\n\n  fn main() : Int do\n    let s = Set.insert(Set.empty(), 1)\n    string_byte_length(show(s))\n  end\nend\n"
        in
        let user_rows =
          List.filter
            (fun l -> String.starts_with ~prefix:"term\t" l && contains l "m.march:")
            (String.split_on_char '\n' out)
        in
        if not (contains out "termination report:") then Alcotest.failf "no termination report:\n%s" out;
        if user_rows <> [] then
          Alcotest.failf "`show` is not recursive, but the report has:\n%s" (String.concat "\n" user_rows)) ]
