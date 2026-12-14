(* The stdlib lemma sweep, phase S1 (specs/2026-11-04-stdlib-lemma-sweep-design.md):
   the `List` laws over `append` that a caller cannot get by unfolding, and the
   refined result types of `Math.min_int`, `max_int` and `clamp_int`.

   Group `reflect-stdlib-sweep`.  Each lemma case checks the call proves a
   precondition that does not prove without it.  Every case drives the REAL
   compiler through [Test_refine_unfold]'s helpers. *)

module U = Test_refine_unfold

let gated = U.gated
let run = U.run
let expect = U.expect
let contains = U.contains
let lines = U.lines

let needs =
  {|  fn need_leq(a : List(Int), b : {List(Int) | _ == a}) : Int do 0 end
  fn need_oeq(a : Option(Int), b : {Option(Int) | _ == a}) : Int do 0 end
  fn need_ge(lo : Int, v : {Int | _ >= lo}) : Int do 0 end
|}

(* Phase S2's programs: [needs] plus two more, so lines 1-6 and a test's first
   function starts at 7. *)
let prog2 body =
  "mod U do\n" ^ needs ^ "  fn need_ieq(a : Int, b : {Int | _ == a}) : Int do 0 end\n"
  ^ "  fn need_len(a : List(Int), n : {Int | _ == len(a)}) : Int do 0 end\n" ^ body ^ "end\n"

let with_and_without2 ~line ~callee ~lemma body =
  let out = run (prog2 (body ("    " ^ lemma ^ "\n"))) in
  expect out ~line:(line + 1) ~callee "proved";
  let out = run (prog2 (body "")) in
  U.not_proved out ~line ~callee

(* `mod U do` + [needs] is lines 1-4; a test's first function starts at 5. *)
let prog body = "mod U do\n" ^ needs ^ body ^ "end\n"

(* [call] is a lemma call on its own line, or "" for the control. *)
let with_and_without ~line ~callee ~lemma body =
  let out = run (prog (body ("    " ^ lemma ^ "\n"))) in
  expect out ~line:(line + 1) ~callee "proved";
  let out = run (prog (body "")) in
  U.not_proved out ~line ~callee

(* (verdict, fn) of each postcondition row in stdlib/<file>. *)
let stdlib_post_rows file out =
  List.filter_map
    (fun l ->
      match String.split_on_char '\t' l with
      | v :: "stdlib" :: loc :: rest when contains loc file -> (
        match v, rest with
        | "skip", _ :: "postcondition" :: c :: _ -> Some ("skip", c)
        | _, "postcondition" :: c :: _ -> Some (v, c)
        | _ -> None)
      | _ -> None)
    (lines out)

(* Compare parsed structure independently of the printer, ignoring source spans. *)
let rec predicate_tree expr =
  let open March_ast.Ast in
  match expr with
  | EVar n -> "var:" ^ n.txt
  | ELit (LitInt n, _) -> "int:" ^ string_of_int n
  | EApp (f, args, _) ->
    "app(" ^ predicate_tree f ^ "," ^ String.concat "," (List.map predicate_tree args) ^ ")"
  | EField (recv, n, _) -> "field(" ^ predicate_tree recv ^ "," ^ n.txt ^ ")"
  | _ -> Alcotest.fail "unexpected predicate fixture node"

let predicate_roundtrip source expected () =
  let parse s = March_parser.Parse.expr_of_lexbuf (Lexing.from_string s) in
  let original = parse source in
  let builtin = March_refinecheck.Reflect_state.negate_builtin_at in
  let saved = !builtin in
  let printed =
    Fun.protect ~finally:(fun () -> builtin := saved) (fun () ->
        builtin := (fun _ -> true);
        March_refinecheck.Refine_scope.pred_str original)
  in
  Alcotest.(check string) "rendered predicate" expected printed;
  Alcotest.(check string) "same parsed tree" (predicate_tree original) (predicate_tree (parse printed))

let predicate_tests =
  List.map
    (fun (source, expected) ->
      Alcotest.test_case ("predicate grouping: " ^ source) `Quick (predicate_roundtrip source expected))
    [ "_ <= a && _ <= b && (_ == a || _ == b)", "_ <= a && _ <= b && (_ == a || _ == b)";
      "high < low || (_ >= low && _ <= high)", "high < low || _ >= low && _ <= high";
      "(a + b) * c", "(a + b) * c";
      "a - (b - c)", "a - (b - c)";
      "a / (b * c)", "a / (b * c)";
      "a + (b + c)", "a + (b + c)";
      "a && (b && c)", "a && (b && c)";
      "(a == b) == c", "(a == b) == c";
      "a == (b == c)", "a == (b == c)";
      "!(a || b)", "!(a || b)";
      "!(a +. b)", "!(a +. b)";
      "-(a + b)", "-(a + b)";
      "-(-a)", "-(-a)";
      "(a + b).value", "(a + b).value";
      "(-a).value", "(-a).value";
      "(f(a)).value", "(f(a)).value";
      "a /. (b *. c)", "a /. (b *. c)";
      "a + b * c - d", "a + b * c - d" ]

let tests =
  predicate_tests @ [ gated "List.drop_append: drop(append(xs, ys), len(xs)) == ys (without it: a fuel skip)" (fun () ->
        with_and_without ~line:6 ~callee:"need_leq" ~lemma:"List.drop_append(xs, ys)" (fun call ->
            "  fn a(xs : List(Int), ys : List(Int)) : Int do\n" ^ call
            ^ "    need_leq(ys, List.drop(List.append(xs, ys), List.length(xs)))\n  end\n"));
    gated "List.take_append: take(append(xs, ys), len(xs)) == xs" (fun () ->
        with_and_without ~line:6 ~callee:"need_leq" ~lemma:"List.take_append(xs, ys)" (fun call ->
            "  fn a(xs : List(Int), ys : List(Int)) : Int do\n" ^ call
            ^ "    need_leq(xs, List.take(List.append(xs, ys), List.length(xs)))\n  end\n"));
    gated "List.nth_opt_append: an index inside xs reads the same from append(xs, ys)" (fun () ->
        let body call =
          "  fn a(xs : List(Int), ys : List(Int), i : {Int | _ >= 0 && _ < len(xs)}) : Int do\n" ^ call
          ^ "    need_oeq(List.nth_opt(xs, i), List.nth_opt(List.append(xs, ys), i))\n  end\n"
        in
        with_and_without ~line:6 ~callee:"need_oeq" ~lemma:"List.nth_opt_append(xs, ys, i)" body);
    gated "REJECT control: List.nth_opt_append with an index not known to be inside xs gives no fact" (fun () ->
        let out =
          run
            (prog
               "  fn a(xs : List(Int), ys : List(Int), i : {Int | _ >= 0}) : Int do\n    List.nth_opt_append(xs, ys, i)\n    need_oeq(List.nth_opt(xs, i), List.nth_opt(List.append(xs, ys), i))\n  end\n")
        in
        if not (List.exists (fun l -> contains l "[lemma_unproved_call]") (lines out)) then
          Alcotest.failf "expected lemma_unproved_call:\n%s" out;
        U.not_proved out ~line:7 ~callee:"need_oeq");
    gated "stdlib: the three List lemmas are admitted from the manifest" (fun () ->
        let out = run "mod U do\n  fn f(n : Int) : Int do n end\nend\n" in
        let rows = stdlib_post_rows "list.march" out in
        List.iter
          (fun l ->
            if not (List.mem ("trusted", l) rows) then Alcotest.failf "%s is not admitted from the manifest:\n%s" l out)
          [ "take_onto_append"; "take_append"; "drop_append"; "nth_opt_append" ]);
    gated "Math: min_int, max_int and clamp_int prove their result types" (fun () ->
        let out = run "mod U do\n  fn f(n : Int) : Int do n end\nend\n" in
        let min_rows =
          List.filter (fun row -> contains row "\tpostcondition\tmin_int\t") (lines out)
        in
        if min_rows = [] then Alcotest.failf "missing min_int report row:\n%s" out;
        List.iter
          (fun row ->
            if not (contains row "_ <= a && _ <= b && (_ == a || _ == b)") then
              Alcotest.failf "min_int report lost predicate grouping:\n%s" row)
          min_rows;
        let rows = stdlib_post_rows "math.march" out in
        List.iter
          (fun f ->
            if not (List.mem ("proved", f) rows) then Alcotest.failf "%s's result type is not proved:\n%s" f out;
            if List.exists (fun (v, c) -> c = f && v <> "proved") rows then
              Alcotest.failf "%s has a row that is not proved:\n%s" f out)
          [ "min_int"; "max_int"; "clamp_int" ]);
    gated "Math.clamp_int: a caller with low <= high gets the range" (fun () ->
        let out =
          run (prog "  fn a(x : Int, lo : Int, hi : {Int | _ >= lo}) : Int do\n    need_ge(lo, Math.clamp_int(x, lo, hi))\n  end\n")
        in
        expect out ~line:6 ~callee:"need_ge" "proved");
    gated "REJECT control: Math.clamp_int with high below low gives no range" (fun () ->
        let out = run (prog "  fn a(x : Int, lo : Int, hi : Int) : Int do\n    need_ge(lo, Math.clamp_int(x, lo, hi))\n  end\n") in
        U.not_proved out ~line:6 ~callee:"need_ge") ]

(* Phase S2: the accumulator loops of `length`, `sum_int` and `product_int`
   lifted to `pfn`s, so their laws can be stated and proved. *)
let s2 =
  let law ~lemma ~lhs ~rhs =
    with_and_without2 ~line:8 ~callee:"need_ieq" ~lemma (fun call ->
        "  fn a(xs : List(Int), ys : List(Int)) : Int do\n" ^ call ^ "    need_ieq(" ^ lhs ^ ", " ^ rhs ^ ")\n  end\n")
  in
  [ gated "List.length's result type: a caller learns List.length(xs) == len(xs)" (fun () ->
        let out =
          run (prog2 "  fn a(xs : List(Int)) : Int do\n    need_len(xs, List.length(xs))\n  end\n")
        in
        expect out ~line:8 ~callee:"need_len" "proved");
    gated "List.sum_int_append: sum_int(append(xs, ys)) == sum_int(xs) + sum_int(ys)" (fun () ->
        law ~lemma:"List.sum_int_append(xs, ys)" ~lhs:"List.sum_int(xs) + List.sum_int(ys)"
          ~rhs:"List.sum_int(List.append(xs, ys))");
    gated "List.sum_int_reverse: sum_int(reverse(xs)) == sum_int(xs)" (fun () ->
        law ~lemma:"List.sum_int_reverse(xs)" ~lhs:"List.sum_int(xs)" ~rhs:"List.sum_int(List.reverse(xs))");
    gated "List.product_int_append: product_int(append(xs, ys)) == product_int(xs) * product_int(ys)" (fun () ->
        law ~lemma:"List.product_int_append(xs, ys)" ~lhs:"List.product_int(xs) * List.product_int(ys)"
          ~rhs:"List.product_int(List.append(xs, ys))");
    gated "List.product_int_reverse: product_int(reverse(xs)) == product_int(xs)" (fun () ->
        law ~lemma:"List.product_int_reverse(xs)" ~lhs:"List.product_int(xs)"
          ~rhs:"List.product_int(List.reverse(xs))");
    gated "REJECT control: List.sum_int_append does not give a false sum" (fun () ->
        let out =
          run
            (prog2
               "  fn a(xs : List(Int), ys : List(Int)) : Int do\n    List.sum_int_append(xs, ys)\n    need_ieq(List.sum_int(xs), List.sum_int(List.append(xs, ys)))\n  end\n")
        in
        U.not_proved out ~line:9 ~callee:"need_ieq");
    gated "stdlib: the S2 List lemmas are admitted from the manifest" (fun () ->
        let out = run "mod U do\n  fn f(n : Int) : Int do n end\nend\n" in
        let rows = stdlib_post_rows "list.march" out in
        List.iter
          (fun l ->
            if not (List.mem ("trusted", l) rows) then Alcotest.failf "%s is not admitted from the manifest:\n%s" l out)
          [ "len_length_onto"; "sum_onto_shift"; "sum_onto_append"; "sum_int_append"; "sum_onto_reverse_onto";
            "sum_int_reverse"; "product_onto_shift"; "product_onto_append"; "product_int_append";
            "product_onto_reverse_onto"; "product_int_reverse" ]) ]

(* Phase S3, tuples (todo 2026-11-04-stdlib-lemma-sweep-s3; encoder-gaps item
   "a tuple-typed variable in a predicate"): a tuple-refined parameter was
   dropped before any check ran (no row at all), and a tuple-typed variable
   in a predicate was declared `Int`, a sort conflict.  Each accept case has a
   REJECT control on the same shape. *)
let s3 =
  let need_eq = "  fn need_eq(a : (Int, Int), _b : {(Int, Int) | _ == a}) : Int do 0 end\n" in
  let m name body = "mod " ^ name ^ " do\n" ^ body ^ "end\n" in
  [ gated "tuple precondition: _ == a over (Int, Int) is checked, not dropped" (fun () ->
        let out =
          run
            (m "T1"
               (need_eq
               ^ "  fn ok1(p : (Int, Int)) : Int do need_eq(p, p) end\n\
                 \  fn ok2(p : (Int, Int)) : Int do need_eq(p, Tuple.swap(Tuple.swap(p))) end\n\
                 \  fn bad1() : Int do need_eq((1, 2), (2, 1)) end\n\
                 \  fn bad2() : Int do need_eq((1, 2), Tuple.swap((1, 2))) end\n"))
        in
        expect out ~line:3 ~callee:"need_eq" "proved";
        expect out ~line:4 ~callee:"need_eq" "proved";
        expect out ~line:5 ~callee:"need_eq" "violated";
        expect out ~line:6 ~callee:"need_eq" "violated");
    gated "tuple precondition from a path fact: p == q proves, p != q does not" (fun () ->
        let out =
          run
            (m "T4"
               (need_eq
               ^ "  fn ok(p : (Int, Int), q : (Int, Int)) : Int do if p == q do need_eq(p, q) else 0 end end\n\
                 \  fn bad(p : (Int, Int), q : (Int, Int)) : Int do if p != q do need_eq(p, q) else 0 end end\n"))
        in
        expect out ~line:3 ~callee:"need_eq" "proved";
        U.not_proved out ~line:4 ~callee:"need_eq");
    gated "a tuple literal in a predicate: _ == (1, 2)" (fun () ->
        let out =
          run
            (m "T5"
               "  fn need12(t : {(Int, Int) | _ == (1, 2)}) : Int do 0 end\n\
               \  fn ok() : Int do need12((1, 2)) end\n\
               \  fn bad() : Int do need12((2, 1)) end\n")
        in
        expect out ~line:3 ~callee:"need12" "proved";
        expect out ~line:4 ~callee:"need12" "violated";
        if contains out "<predicate>" then Alcotest.failf "a tuple literal printed as <predicate>:\n%s" out);
    gated "tuple lemmas over a tuple parameter prove, and a false one does not" (fun () ->
        let out =
          run
            (m "T3"
               "  @[lemma]\n\
               \  fn swap_swap_int(p : (Int, Int)) : {Unit | Tuple.swap(Tuple.swap(p)) == p} do () end\n\
               \  @[lemma]\n\
               \  fn swap_swap(p : (a, b)) : {Unit | Tuple.swap(Tuple.swap(p)) == p} do () end\n\
               \  @[lemma]\n\
               \  fn swap_id_bad(p : (Int, Int)) : {Unit | Tuple.swap(p) == p} do () end\n")
        in
        expect out ~line:3 ~callee:"swap_swap_int" "proved";
        expect out ~line:5 ~callee:"swap_swap" "proved";
        U.not_proved out ~line:7 ~callee:"swap_id_bad") ]

(* Reflection encoder gaps (todo 2026-10-31-reflection-encoder-gaps): a tuple
   RETURN refinement was `unreflectable-subject`, a tuple literal naming a
   variable did not reflect as an argument, and a call in a record field's
   refinement (`Tuple.first(_)`) was never resolved to its logic symbol.  Each
   accept case has a reject control on the same shape. *)
let encoder_gaps =
  let m name body = "mod " ^ name ^ " do\n" ^ body ^ "end\n" in
  [ gated "a tuple return refinement is proved, and a false one is violated" (fun () ->
        let out =
          run
            (m "G1"
               "  fn mk(x : Int) : {(Int, Int) | Tuple.first(_) == x} do (x, 0) end\n\
               \  fn bad(x : Int) : {(Int, Int) | Tuple.first(_) == x} do (x + 1, 0) end\n\
               \  fn opq(x : Int) : Int do string_byte_length(int_to_string(x)) end\n\
               \  fn mk2(x : Int) : {(Int, Int) | Tuple.first(_) == x} do (x, opq(x)) end\n")
        in
        expect out ~line:2 ~callee:"mk" "proved";
        expect out ~line:3 ~callee:"bad" "violated";
        expect out ~line:5 ~callee:"mk2" "proved";
        if not (contains out "return_refinement_violated") then
          Alcotest.failf "no return_refinement_violated diagnostic for `bad`:\n%s" out);
    gated "a tuple literal argument reaches a reflected call in the predicate" (fun () ->
        let out =
          run
            (m "G2"
               "  fn fst(t : (Int, Int)) : Int do\n\
               \    match t do\n\
               \      (a, _) -> a\n\
               \    end\n\
               \  end\n\
               \  fn need(x : Int, _p : {(Int, Int) | fst(_) == x}) : Int do x end\n\
               \  fn ok(x : Int) : Int do need(x, (x, 0)) end\n\
               \  fn bad(x : Int) : Int do need(x, (x + 1, 0)) end\n")
        in
        expect out ~line:8 ~callee:"need" "proved";
        expect out ~line:9 ~callee:"need" "violated");
    gated "a proved tuple return is a fact at its callers" (fun () ->
        let out =
          run
            (m "G3"
               "  fn opq(x : Int) : Int do string_byte_length(int_to_string(x)) end\n\
               \  fn mk(x : Int) : {(Int, Int) | Tuple.first(_) == x} do (x, opq(x)) end\n\
               \  fn need(x : Int, _p : {(Int, Int) | Tuple.first(_) == x}) : Int do x end\n\
               \  fn ok(y : Int) : Int do need(y, mk(y)) end\n\
               \  fn bad(y : Int) : Int do need(y + 1, mk(y)) end\n\
               \  fn first_is(y : Int) : {Int | _ == y} do Tuple.first(mk(y)) end\n")
        in
        expect out ~line:3 ~callee:"mk" "proved";
        expect out ~line:5 ~callee:"need" "proved";
        expect out ~line:6 ~callee:"need" "violated";
        expect out ~line:7 ~callee:"first_is" "proved");
    gated "a reflected call in a tuple-typed record field's refinement" (fun () ->
        let out =
          run
            (m "G4"
               "  type Box = { v : {(Int, Int) | Tuple.first(_) > 0} }\n\
               \  fn ok() : Box do { v: (1, 0) } end\n\
               \  fn bad() : Box do { v: (0, 0) } end\n\
               \  fn okx(x : {Int | _ > 0}) : Box do { v: (x, 0) } end\n")
        in
        expect out ~line:3 ~callee:"Box" "proved";
        expect out ~line:4 ~callee:"Box" "violated";
        expect out ~line:5 ~callee:"Box" "proved");
    gated "a let-bound tuple or record literal is checked as the literal" (fun () ->
        let out =
          run
            (m "G5"
               "  fn fst(t : (Int, Int)) : Int do\n\
               \    match t do\n\
               \      (a, _) -> a\n\
               \    end\n\
               \  end\n\
               \  fn need(x : Int, _p : {(Int, Int) | fst(_) == x}) : Int do x end\n\
               \  fn ok(x : Int) : Int do\n\
               \    let q = (x, 0)\n\
               \    need(x, q)\n\
               \  end\n\
               \  fn bad(x : Int) : Int do\n\
               \    let q = (x + 1, 0)\n\
               \    need(x, q)\n\
               \  end\n\
               \  fn need2(x : Int, _p : {(Int, Int) | _ == (x, 0)}) : Int do x end\n\
               \  fn ok2(x : Int) : Int do\n\
               \    let q = (x, 0)\n\
               \    need2(x, q)\n\
               \  end\n\
               \  type P = { a : Int, b : Int }\n\
               \  fn geta(p : P) : Int do p.a end\n\
               \  fn needr(x : Int, _p : {P | geta(_) == x}) : Int do x end\n\
               \  fn okr(x : Int) : Int do\n\
               \    let r = { a: x, b: 0 }\n\
               \    needr(x, r)\n\
               \  end\n\
               \  fn badr(x : Int) : Int do\n\
               \    let r = { a: x + 1, b: 0 }\n\
               \    needr(x, r)\n\
               \  end\n\
               \  fn shadowed(x : Int) : Int do\n\
               \    let q = (x, 0)\n\
               \    let x = x + 1\n\
               \    need(x, q)\n\
               \  end\n\
               \  fn in_lambda(x : Int) : Int do\n\
               \    let q = (x, 0)\n\
               \    let f = fn x -> need(x, q)\n\
               \    f(x + 1)\n\
               \  end\n\
               \  fn rebound(x : Int) : Int do\n\
               \    let q = (x, 0)\n\
               \    let q = (x + 1, 0)\n\
               \    need(x, q)\n\
               \  end\n")
        in
        expect out ~line:10 ~callee:"need" "proved";
        expect out ~line:14 ~callee:"need" "violated";
        expect out ~line:19 ~callee:"need2" "proved";
        expect out ~line:26 ~callee:"needr" "proved";
        expect out ~line:30 ~callee:"needr" "violated";
        (* A name inside the literal rebound before the call: the entry is
           retired, so nothing is proved from the old value. *)
        U.not_proved out ~line:35 ~callee:"need";
        U.not_proved out ~line:39 ~callee:"need";
        expect out ~line:45 ~callee:"need" "violated") ]

(* `cap verified` stdlib modules (2026-11-07 pass): every module that declares it
   must check clean as its own entry, the way its `cap verified` claim was
   measured; nothing else enforced a stdlib module's claim (stdlib diagnostics are
   filtered from user builds).  List is not among them yet: checked as its own
   entry, its `reverse` collides with `Prelude.reverse` (todo
   2026-11-07-stdlib-list-cap-verified). *)
let cap_verified =
  let stdlib = Filename.concat (Filename.dirname Sys.executable_name) "../stdlib" in
  let declares f =
    let src = In_channel.with_open_bin (Filename.concat stdlib f) In_channel.input_all in
    List.exists (fun l -> String.trim l = "cap verified") (String.split_on_char '\n' src)
  in
  let verified () =
    Sys.readdir stdlib |> Array.to_list
    |> List.filter (fun f -> Filename.check_suffix f ".march" && declares f)
    |> List.sort compare
  in
  [ Alcotest.test_case "the cap verified stdlib modules are the ones expected" `Quick (fun () ->
        let got = verified () in
        List.iter
          (fun f -> if not (List.mem f got) then Alcotest.failf "%s does not declare `cap verified` (got %s)" f (String.concat ", " got))
          [ "math.march"; "option.march"; "result.march"; "udp.march" ]);
    gated "every cap verified stdlib module checks clean as its own entry" (fun () ->
        let dir = Filename.concat (Filename.dirname Sys.executable_name) ".." in
        List.iter
          (fun f ->
            let out = U.run_in ~dir "--check --stdlib-source --refine-report" ("stdlib/" ^ f) in
            (* The module's own obligations: none violated, none skipped. *)
            let summary =
              List.find_opt (fun l -> U.contains l "refinement obligations (user code):") (lines out)
            in
            let clean =
              match summary with
              | Some l -> U.contains l " 0 violated" && U.contains l " 0 skipped"
              | None -> false
            in
            let bad_code =
              List.exists (fun c -> U.contains out ("[" ^ c ^ "]"))
                [ "refinement_violated"; "return_refinement_violated"; "refinement_unverified"; "lemma_unproved";
                  "invalid_lemma"; "termination_unproved" ]
            in
            if (not clean) || bad_code then
              Alcotest.failf "stdlib/%s declares `cap verified` but does not check clean:\n%s" f out)
          (verified ())) ]

(* Calls the subject translator used to refuse (todo
   2026-11-04-stdlib-call-subjects-unreflectable): a direct call whose
   argument is a constructor (`Option.unwrap_or(Some(x), d)`), a Bool
   argument built with `!`/`&&`/`||`, and a constructor argument at a
   datatype parameter.  Each proves by unfolding alone, so no lemma is
   needed; the false variants must not prove. *)
let subjects =
  let prog body =
    "mod U do\n"
    ^ "  fn need_eq(a : Int, b : {Int | _ == a}) : Int do 0 end\n"
    ^ "  fn need_b(a : Bool, b : {Bool | _ == a}) : Int do 0 end\n"
    ^ "  fn need_oeq(a : Option(Int), b : {Option(Int) | _ == a}) : Int do 0 end\n"
    ^ body ^ "end\n"
  in
  [ gated "subject: `Option.unwrap_or(Some(x), d)` as a direct argument" (fun () ->
        let out = run (prog "  fn t(x : Int, d : Int) : Int do\n    need_eq(x, Option.unwrap_or(Some(x), d))\n  end\n") in
        expect out ~line:6 ~callee:"need_eq" "proved" ~uses:"Option.unwrap_or");
    gated "subject: `!b` over `Option.is_some` / `is_none`" (fun () ->
        let out =
          run (prog "  fn t(o : Option(Int)) : Int do\n    let a = Option.is_some(o)\n    let b = Option.is_none(o)\n    need_b(a, !b)\n  end\n")
        in
        expect out ~line:8 ~callee:"need_b" "proved" ~uses:"Option.is_none");
    gated "subject: `!Result.is_err(r)` as a direct argument" (fun () ->
        let out =
          run (prog "  fn t(r : Result(Int, String)) : Int do\n    need_b(Result.is_ok(r), !Result.is_err(r))\n  end\n")
        in
        expect out ~line:6 ~callee:"need_b" "proved" ~uses:"Result.is_err");
    gated "subject: `!b` over plain Bool parameters under a guard" (fun () ->
        let out = run (prog "  fn t(a : Bool, b : Bool) : Int do\n    if a == !b do need_b(a, !b) else 0 end\n  end\n") in
        expect out ~line:6 ~callee:"need_b" "proved");
    gated "subject: `List.head_opt(Cons(x, xs))` meets `Some(x)`" (fun () ->
        let out =
          run (prog "  fn t(x : Int, xs : List(Int)) : Int do\n    let h = List.head_opt(Cons(x, xs))\n    need_oeq(Some(x), h)\n  end\n")
        in
        expect out ~line:7 ~callee:"need_oeq" "proved" ~uses:"List.head_opt");
    gated "subject: the false variants do not prove" (fun () ->
        let out =
          run
            (prog
               "  fn t1(o : Option(Int)) : Int do\n    let a = Option.is_some(o)\n    let b = Option.is_none(o)\n    need_b(a, b)\n  end\n\
               \  fn t2(x : Int, xs : List(Int)) : Int do\n    let h = List.head_opt(Cons(x, xs))\n    need_oeq(Some(x + 1), h)\n  end\n\
               \  fn t3(a : Bool, b : Bool) : Int do\n    need_b(a, a && b)\n  end\n")
        in
        expect out ~line:8 ~callee:"need_b" "violated";
        expect out ~line:12 ~callee:"need_oeq" "violated";
        U.not_proved out ~line:15 ~callee:"need_b") ]

(* A constructor passed to a call whose contract is relational in it, with an
   `Int` field the induction path cannot translate (an inlined `let bm =
   mix(0, h1)`): the callee's contract used to be dropped as a whole, so
   `pair` was solver-undecided while the same field as a parameter proved
   (todo 2026-11-08-refine-let-opaque-int-in-ctor-argument; `Set`'s
   `wrap_pair` was the workaround).  [pair_bad] drops `n2` and must not
   prove. *)
let ctor_args =
  [ gated "a constructor argument with an opaque `Int` field keeps the callee's contract" (fun () ->
        let out = run {|mod TNode do
  type Node(a) = NEmpty | NLeaf(Int, a) | NBranch(Int, List(Node(a)))

  @[measure]
  ghost pfn node_elts(n : Node(a)) : Set(a) do
    match n do
    NEmpty -> empty
    NLeaf(_, x) -> singleton(x)
    NBranch(_, cs) -> nodes_elts(cs)
    end
  end

  @[measure]
  ghost pfn nodes_elts(cs : List(Node(a))) : Set(a) do
    match cs do
    Nil -> empty
    Cons(c, rest) -> union(node_elts(c), nodes_elts(rest))
    end
  end

  pfn mix(a, b) do int_or(a, int_shl(1, b)) end

  pfn wrap(nd : Node(a), slots : List(Int)) : {Node(a) | node_elts(_) == node_elts(nd)} do
    match slots do
    Nil -> nd
    Cons(s, rest) -> wrap(NBranch(mix(0, s), Cons(nd, Nil)), rest)
    end
  end

  pfn pair(h1 : Int, n1 : Node(a), n2 : Node(a), acc : List(Int)) : {Node(a) | node_elts(_) == union(node_elts(n1), node_elts(n2))} do
    let bm = mix(0, h1)
    wrap(NBranch(bm, Cons(n1, Cons(n2, Nil))), acc)
  end

  pfn pair_bad(h1 : Int, n1 : Node(a), n2 : Node(a), acc : List(Int)) : {Node(a) | node_elts(_) == union(node_elts(n1), node_elts(n2))} do
    let bm = mix(0, h1)
    wrap(NBranch(bm, Cons(n1, Nil)), acc)
  end

  fn main() : Unit do
    let _ = pair(1, NLeaf(1, 1), NLeaf(2, 2), Nil)
    let _ = pair_bad(1, NLeaf(1, 1), NLeaf(2, 2), Nil)
    ()
  end
end
|} in
        expect out ~line:30 ~callee:"pair" "proved";
        U.not_proved out ~line:35 ~callee:"pair_bad") ]

(* A scalar return over a list `match` (todo
   2026-10-18-refine-scalar-accumulator-recursion): the arm's pattern now
   states `len` as well as `elts` (`Nil`: `len(xs) == 0`; `Cons(_, t)`:
   `len(xs) == len(t) + 1`), so the self-call's induction hypothesis
   `cnt(t) == len(t)` meets the goal.  `sum_nn`, the todo's first example,
   already proved through the termination-certified hypothesis; it is pinned
   here too.  [bad] must stay a violation. *)
let acc_recursion =
  [ gated "scalar self-call: `1 + cnt(t)` proves `_ == len(lst)`, an accumulator proves `len(lst) + acc`" (fun () ->
        let out =
          run
            {|mod Acc do
  fn sum_nn(xs : List({Int | _ >= 0}), acc : {Int | _ >= 0}) : {Int | _ >= 0} do
    match xs do
      Nil -> acc
      Cons(h, t) -> sum_nn(t, acc + h)
    end
  end

  fn cnt(lst : List(Int)) : {Int | _ == len(lst)} do
    match lst do
      Nil -> 0
      Cons(_, t) -> 1 + cnt(t)
    end
  end

  fn length_onto(lst : List(Int), acc : Int) : {Int | _ == len(lst) + acc} do
    match lst do
      Nil -> acc
      Cons(_, t) -> length_onto(t, acc + 1)
    end
  end

  fn bad(lst : List(Int)) : {Int | _ == len(lst)} do
    match lst do
      Nil -> 0
      Cons(_, t) -> 2 + bad(t)
    end
  end

  fn main() : Unit do
    let _ = sum_nn(Nil, 0)
    let _ = cnt(Nil)
    let _ = length_onto(Nil, 0)
    let _ = bad(Nil)
    ()
  end
end
|}
        in
        expect out ~line:2 ~callee:"sum_nn" "proved";
        expect out ~line:9 ~callee:"cnt" "proved";
        expect out ~line:16 ~callee:"length_onto" "proved";
        expect out ~line:23 ~callee:"bad" "violated";
        if not (U.has_code out "return_refinement_violated") then
          Alcotest.failf "`bad` must be reported:\n%s" out) ]

(* A tuple or record literal bound by `let`, then passed (todo
   2026-10-31-reflection-encoder-gaps, third bullet): checked as the literal,
   as the direct spelling always was.  A rebinding of a name the literal
   reads retires it, so [s] must not prove. *)
let let_literals =
  [ gated "a `let`-bound tuple or record literal passed to a refined parameter" (fun () ->
        let out =
          run
            {|mod L do
  type Pt = { px : Int, py : Int }
  fn need(x : Int, q : {(Int, Int) | _ == (x, 0)}) : Int do 0 end
  fn needp(x : Int, p : {Pt | _.px == x}) : Int do 0 end
  fn a(x : Int) : Int do
    let q = (x, 0)
    need(x, q)
  end
  fn r(x : Int) : Int do
    let p = { px: x, py: 2 }
    needp(x, p)
  end
  fn c(x : Int) : Int do
    let q = (x + 1, 0)
    need(x, q)
  end
  fn s(x : Int) : Int do
    let q = (x, 0)
    let x = x + 1
    need(x, q)
  end
  fn main() : Unit do
    let _ = a(1)
    let _ = r(1)
    let _ = s(1)
    ()
  end
end
|}
        in
        expect out ~line:7 ~callee:"need" "proved";
        expect out ~line:11 ~callee:"needp" "proved";
        expect out ~line:15 ~callee:"need" "violated";
        U.not_proved out ~line:20 ~callee:"need") ]
