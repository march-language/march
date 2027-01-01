(* Lemmas over functions (lib/refinecheck/fn_value.ml,
   specs/progress/2026-12-30-lemmas-over-functions.md).

   Group `reflect-fn-lemma`.  A lemma's function parameter stands for any
   total, pure function; the logic knows only that equal arguments give equal
   results.  Half of the cases are the proofs that must not go through. *)

module U = Test_refine_unfold

let gated = U.gated
let run = U.run

let lemma_ok out name =
  if List.exists
       (fun l -> U.contains l ("`" ^ name ^ "`") && (U.contains l "is not proved" || U.contains l "is false" || U.contains l "is not a valid lemma"))
       (U.lines out)
     || not (List.exists (fun l -> String.starts_with ~prefix:"proved\t" l && U.contains l ("\tpostcondition\t" ^ name ^ "\t")) (U.lines out))
  then Alcotest.failf "expected the lemma `%s` to prove:\n%s" name out

let lemma_refused out name =
  if not
       (List.exists
          (fun l -> U.contains l ("`" ^ name ^ "`") && (U.contains l "is not proved" || U.contains l "is not a valid lemma"))
          (U.lines out))
  then Alcotest.failf "expected the lemma `%s` to be refused:\n%s" name out

(* Not admitted, whichever way: left unproved, or refuted by running it. *)
let lemma_not_admitted out name =
  if not
       (List.exists
          (fun l ->
            U.contains l ("`" ^ name ^ "`")
            && (U.contains l "is not proved" || U.contains l "is not a valid lemma" || U.contains l "is false"))
          (U.lines out))
  then Alcotest.failf "expected the lemma `%s` not to be admitted:\n%s" name out

let sorting =
  {|mod S do
  fn insert_by(x : a, xs : List(a), cmp : a -> a -> Bool) : List(a) do
    match xs do
    Nil -> Cons(x, Nil)
    Cons(h, t) ->
      let f = cmp(x)
      if f(h) do Cons(x, xs) else Cons(h, insert_by(x, t, cmp)) end
    end
  end
  fn sort_by(xs : List(a), cmp : a -> a -> Bool) : List(a) do
    match xs do
    Nil -> Nil
    Cons(h, t) -> insert_by(h, sort_by(t, cmp), cmp)
    end
  end
  ghost fn sorted_by(xs : List(a), cmp : a -> a -> Bool) : Bool do
    match xs do
    Nil -> true
    Cons(h, t) ->
      match t do
      Nil -> true
      Cons(h2, _) -> cmp(h, h2) && sorted_by(t, cmp)
      end
    end
  end
  ghost fn total_with(x : a, xs : List(a), cmp : a -> a -> Bool) : Bool do
    match xs do
    Nil -> true
    Cons(h, t) -> (cmp(x, h) || cmp(h, x)) && total_with(x, t, cmp)
    end
  end
  ghost fn total_on(xs : List(a), cmp : a -> a -> Bool) : Bool do
    match xs do
    Nil -> true
    Cons(h, t) -> total_with(h, t, cmp) && total_on(t, cmp)
    end
  end
  @[lemma]
  fn insert_len(x : a, xs : List(a), cmp : a -> a -> Bool) : {Unit | len(insert_by(x, xs, cmp)) == len(xs) + 1} do
    match xs do
    Nil -> ()
    Cons(_, t) -> insert_len(x, t, cmp)
    end
  end
  @[lemma]
  fn insert_sorted(x : a, xs : List(a), cmp : a -> a -> Bool)
    : {Unit | if sorted_by(xs, cmp) && total_with(x, xs, cmp) do sorted_by(insert_by(x, xs, cmp), cmp) else true end} do
    match xs do
    Nil -> ()
    Cons(_, t) ->
      insert_sorted(x, t, cmp)
      match t do
      Nil -> ()
      Cons(_, _) -> ()
      end
    end
  end
  @[lemma]
  fn total_insert(y : a, x : a, xs : List(a), cmp : a -> a -> Bool)
    : {Unit | if total_with(y, xs, cmp) && (cmp(y, x) || cmp(x, y)) do total_with(y, insert_by(x, xs, cmp), cmp) else true end} do
    match xs do
    Nil -> ()
    Cons(_, t) -> total_insert(y, x, t, cmp)
    end
  end
  @[lemma]
  fn total_sort(y : a, xs : List(a), cmp : a -> a -> Bool)
    : {Unit | if total_with(y, xs, cmp) do total_with(y, sort_by(xs, cmp), cmp) else true end} do
    match xs do
    Nil -> ()
    Cons(h, t) ->
      total_sort(y, t, cmp)
      total_insert(y, h, sort_by(t, cmp), cmp)
    end
  end
  @[lemma]
  fn sort_sorts(xs : List(a), cmp : a -> a -> Bool)
    : {Unit | if total_on(xs, cmp) do sorted_by(sort_by(xs, cmp), cmp) else true end} do
    match xs do
    Nil -> ()
    Cons(h, t) ->
      sort_sorts(t, cmp)
      total_sort(h, t, cmp)
      insert_sorted(h, sort_by(t, cmp), cmp)
    end
  end
  -- false: a comparator that answers no both ways breaks it
  @[lemma]
  fn no_assumption(x : a, xs : List(a), cmp : a -> a -> Bool)
    : {Unit | if sorted_by(xs, cmp) do sorted_by(insert_by(x, xs, cmp), cmp) else true end} do
    match xs do
    Nil -> ()
    Cons(_, t) ->
      no_assumption(x, t, cmp)
      match t do
      Nil -> ()
      Cons(_, _) -> ()
      end
    end
  end
  @[lemma]
  fn wrong_len(x : a, xs : List(a), cmp : a -> a -> Bool) : {Unit | len(insert_by(x, xs, cmp)) == len(xs)} do
    match xs do
    Nil -> ()
    Cons(_, t) -> wrong_len(x, t, cmp)
    end
  end
end
|}

let soundness =
  {|mod N do
  fn ap1(x : Int, f : Int -> Int) : Int do f(x) end
  fn need_eq(a : Int, b : {Int | _ == a}) : Int do b end
  fn twice(x : Int, f : Int -> Int) : Int do
    let a = ap1(x, f)
    let b = ap1(x, f)
    need_eq(a, b)
  end
  @[lemma]
  fn ap1_same(x : Int, y : Int, f : Int -> Int) : {Unit | if x == y do ap1(x, f) == ap1(y, f) else true end} do () end
  fn lemma_then_need(x : Int, y : Int, f : Int -> Int) : Int do
    if x == y do
      ap1_same(x, y, f)
      let a = ap1(x, f)
      let b = ap1(y, f)
      need_eq(a, b)
    else 0 end
  end
  mod P do
    fn h(n : Int) : Int do n + 1 end
  end
  mod Q do
    fn h(n : Int) : Int do n + 2 end
  end
  fn h(n : Int) : Int do n end
  @[lemma]
  fn mixed_up(x : Int) : {Unit | ap1(x, P.h) == ap1(x, Q.h)} do () end
  @[lemma]
  fn injective(x : Int, y : Int, f : Int -> Int) : {Unit | if ap1(x, f) == ap1(y, f) do x == y else true end} do () end
  @[lemma]
  fn all_equal(f : Int -> Int, g : Int -> Int) : {Unit | f(1) == g(1)} do () end
  @[lemma]
  fn symmetric(x : a, y : a, cmp : a -> a -> Bool) : {Unit | cmp(x, y) == cmp(y, x)} do () end
  @[lemma]
  fn named_value(x : Int) : {Unit | true} do
    ap1_same(x, x, h)
    ()
  end
end
|}

let soundness_out = lazy (run soundness)

(* 2027-01-01: a named function as a value. *)
let named =
  {|mod V do
  fn lt(a : Int, b : Int) : Bool do a < b end
  fn gt(a : Int, b : Int) : Bool do a > b end
  fn icmp(a : Int) : Int -> Bool do fn b -> lt(a, b) end
  fn gcmp(a : Int) : Int -> Bool do fn b -> gt(a, b) end
  fn inc(n : Int) : Int do n + 1 end
  fn dec(n : Int) : Int do n - 1 end
  fn noisy(a : Int, b : Int) : Bool do
    println("cmp")
    a < b
  end
  fn ncmp(a : Int) : Int -> Bool do fn b -> noisy(a, b) end
  fn loud(n : Int) : Int do
    println("called")
    n + 1
  end
  fn spin(a : Int, b : Int) : Bool do if a == b do false else spin(b, a) end end
  fn scmp(a : Int) : Int -> Bool do fn b -> spin(a, b) end
  @[opaque]
  fn hidden(a : Int, b : Int) : Bool do a < b end
  fn hcmp(a : Int) : Int -> Bool do fn b -> hidden(a, b) end
  @[opaque]
  fn oinc(n : Int) : Int do n + 1 end
  @[assume]
  fn assumed(a : Int, b : Int) : {Bool | _ == (a < b)} do a < b end
  fn acmp(a : Int) : Int -> Bool do fn b -> assumed(a, b) end
  fn swapped(a : Int) : Int -> Bool do fn b -> lt(b, a) end
  fn shifted(a : Int) : Int -> Bool do fn b -> lt(a, b + 1) end
  fn twice(f : Int -> Int, x : Int) : Int do f(f(x)) end
  fn app2(f : Int -> Int -> Bool, a : Int, b : Int) : Bool do
    let l = f(a)
    l(b)
  end
  ghost fn irreflexive_at(f : Int -> Int -> Bool, a : Int) : Bool do !app2(f, a, a) end
  @[lemma]
  fn ok_curried(a : Int, b : Int) : {Unit | app2(icmp, a, b) == (a < b)} do () end
  @[lemma]
  fn ok_one(x : Int) : {Unit | twice(inc, x) == x + 2} do () end
  @[lemma]
  fn any_fn(f : Int -> Int -> Bool, a : Int, b : Int) : {Unit | app2(f, a, b) == f(a, b)} do () end
  @[lemma]
  fn in_body(a : Int, b : Int) : {Unit | app2(icmp, a, b) == lt(a, b)} do any_fn(icmp, a, b) end
  -- an induction for every comparator, applied to one; without the call it needs the induction
  fn insert_by(x : a, xs : List(a), cmp : a -> a -> Bool) : List(a) do
    match xs do
    Nil -> Cons(x, Nil)
    Cons(h, t) ->
      let f = cmp(x)
      if f(h) do Cons(x, xs) else Cons(h, insert_by(x, t, cmp)) end
    end
  end
  @[lemma]
  fn insert_len(x : a, xs : List(a), cmp : a -> a -> Bool) : {Unit | len(insert_by(x, xs, cmp)) == len(xs) + 1} do
    match xs do
    Nil -> ()
    Cons(_, t) -> insert_len(x, t, cmp)
    end
  end
  @[lemma]
  fn insert_len_lt(x : Int, xs : List(Int)) : {Unit | len(insert_by(x, xs, icmp)) == len(xs) + 1} do
    insert_len(x, xs, icmp)
  end
  @[lemma]
  fn insert_len_no_call(x : Int, xs : List(Int)) : {Unit | len(insert_by(x, xs, icmp)) == len(xs) + 1} do () end
  -- false, or not known: a law about one function is not a law about another
  @[lemma]
  fn other_one(x : Int) : {Unit | twice(dec, x) == x + 2} do ok_one(x) end
  @[lemma]
  fn other_fn(a : Int, b : Int) : {Unit | app2(gcmp, a, b) == (a < b)} do ok_curried(a, b) end
  @[lemma]
  fn cross(a : Int, b : Int) : {Unit | app2(gcmp, a, b) == lt(a, b)} do any_fn(icmp, a, b) end
  @[lemma]
  fn two_names(a : Int, b : Int) : {Unit | app2(icmp, a, b) == app2(gcmp, a, b)} do () end
  @[lemma]
  fn not_all(a : Int) : {Unit | irreflexive_at(gcmp, a) && app2(gcmp, a, a + 1)} do () end
  -- true of the code, but the function may not be called in a predicate
  @[lemma]
  fn with_effect(a : Int, b : Int) : {Unit | app2(ncmp, a, b) == (a < b)} do () end
  @[lemma]
  fn no_certificate(a : Int, b : Int) : {Unit | app2(scmp, a, a) == false} do () end
  @[lemma]
  fn opaque_fn(a : Int, b : Int) : {Unit | app2(hcmp, a, b) == (a < b)} do () end
  @[lemma]
  fn opaque_one(x : Int) : {Unit | twice(oinc, x) == x + 2} do () end
  @[lemma]
  fn assumed_fn(a : Int, b : Int) : {Unit | app2(acmp, a, b) == (a < b)} do () end
  -- true, but not a function that only curries another: a lambda that computes
  @[lemma]
  fn swapped_args(a : Int, b : Int) : {Unit | app2(swapped, a, b) == (b < a)} do () end
  @[lemma]
  fn not_a_wrapper(a : Int, b : Int) : {Unit | app2(shifted, a, b) == (a < b + 1)} do () end
  @[lemma]
  fn capture(a : Int, b : Int, c : Int) : {Unit | app2(fn x -> fn y -> x < y + c, a, b) == (a < b + c)} do () end
  @[lemma]
  fn plain_lambda(a : Int, b : Int) : {Unit | app2(fn x -> fn y -> x < y, a, b) == (a < b)} do () end
  @[lemma]
  fn body_effect(x : Int) : {Unit | twice(inc, x) == x + 2} do
    ok_one(twice(loud, x))
  end
end
|}

let named_out = lazy (run named)

(* 2027-01-01: a String at a type-variable parameter. *)
let at_string =
  {|mod G do
  fn slt(a : String, b : String) : Bool do a < b end
  fn scmp(a : String) : String -> Bool do fn b -> slt(a, b) end
  fn pick(x : k, y : k) : k do x end
  fn pick_s(x : String, y : String) : String do pick(x, y) end
  fn second(x : a, y : b) : b do y end
  fn appk(f : k -> k -> Bool, a : k, b : k) : Bool do
    let l = f(a)
    l(b)
  end
  fn count(x : k, n : Int) : Int do
    if n <= 0 do 0 else 1 + count(x, n - 1) end
  end
  fn count_s(s : String, n : Int) : Int do count(s, n) end
  @[lemma]
  fn count_is(x : k, n : Int) : {Unit | n < 0 || count(x, n) == n} do
    if n <= 0 do () else count_is(x, n - 1) end
  end
  @[lemma]
  fn gen(a : String, b : String) : {Unit | pick(a, b) == a} do () end
  @[lemma]
  fn same_as_body(a : String, b : String) : {Unit | pick(a, b) == pick_s(a, b)} do () end
  @[lemma]
  fn mixed(a : String, n : Int) : {Unit | second(a, n) == n && second(n, a) == a} do () end
  @[lemma]
  fn onek(a : String, b : String) : {Unit | appk(scmp, a, b) == slt(a, b)} do () end
  @[lemma]
  fn irr(a : String) : {Unit | !appk(scmp, a, a)} do () end
  @[lemma]
  fn with_call(s : String, n : Int) : {Unit | n < 0 || count_s(s, n) == n} do count_is(s, n) end
  @[lemma]
  fn direct(s : String, n : Int) : {Unit | n < 0 || count(s, n) == n} do count_is(s, n) end
  -- a String inside a constructor: an Option, and a list of pairs
  fn first_key(ps : List((k, v))) : Option(k) do
    match ps do
    Nil -> None
    Cons(pair, _) -> do
      let (a, _) = pair
      Some(a)
    end
    end
  end
  ghost fn key_of(pair : (String, v)) : String do
    let (a, _) = pair
    a
  end
  @[lemma]
  fn in_option(s : String, n : Int, rest : List((String, Int))) : {Unit | first_key(Cons((s, n), rest)) == Some(s)} do () end
  @[lemma]
  fn projected(pair : (String, Int), rest : List((String, Int)))
    : {Unit | first_key(Cons(pair, rest)) == Some(key_of(pair))} do () end
  @[lemma]
  fn wrong_option(s : String, n : Int, rest : List((String, Int))) : {Unit | first_key(Cons((s, n), rest)) == None} do () end
  @[lemma]
  fn wrong_key(s : String, t : String, n : Int) : {Unit | first_key(Cons((s, n), Nil)) == Some(t)} do () end
  -- the same theorem without the lemma: an induction the checker does not do
  @[lemma]
  fn without_call(s : String, n : Int) : {Unit | n < 0 || count_s(s, n) == n} do () end
  -- false
  @[lemma]
  fn wrong_pick(a : String, b : String) : {Unit | pick(a, b) == b} do () end
  @[lemma]
  fn wrong_second(a : String, b : String) : {Unit | second(a, b) == a} do () end
  @[lemma]
  fn refl(a : String) : {Unit | appk(scmp, a, a)} do () end
end
|}

(* The sort guard itself, on terms a program cannot write (the typechecker
   refuses them first): the guard is the last thing between such a term and
   z3, so it is tested on its own. *)
let gate_tests =
  let module S = March_refine.Smt in
  let module RS = March_refinecheck.Reflect_state in
  let module RE = March_refinecheck.Refine_encode in
  let with_sigs f =
    let sigs =
      [ ("|t:pick|", [ S.SParam 0; S.SParam 0 ], S.SParam 0, 1);
        ("|t:two|", [ S.SParam 0; S.SParam 1 ], S.SParam 0, 2);
        ("|t:add|", [ S.SInt; S.SInt ], S.SInt, 0);
        ("|t:of_t|", [ S.sdata "T" ], S.SInt, 0);
        ("|t:len|", [ S.SParam 0 ], S.SInt, 1);
        ("|t:opt|", [ S.SParam 0 ], S.SData ("Option", [ S.SParam 0 ]), 1) ]
    in
    List.iter
      (fun (n, ps, r, k) -> RS.register { RS.fs_sym = n; fs_name = n; fs_params = ps; fs_ret = r; fs_nvars = k })
      sigs;
    Fun.protect ~finally:(fun () -> List.iter (fun (n, _, _, _) -> Hashtbl.remove RS.syms n) sigs) f
  in
  let is_str x = x = "s" || x = "t" in
  let s = S.Const "s" and t = S.Const "t" and n = S.Const "n" and m = S.Const "m" in
  let app f args = S.App (f, args) in
  let check name want term =
    Alcotest.(check bool) name want (RE.wellsorted is_str term)
  in
  [ Alcotest.test_case "the sort guard: a String at a type variable, when every use of the variable agrees" `Quick (fun () ->
        with_sigs (fun () ->
            check "pick(s, t) == s" true (S.Eq (app "|t:pick|" [ s; t ], s));
            check "pick(pick(s, t), t) == s" true (S.Eq (app "|t:pick|" [ app "|t:pick|" [ s; t ]; t ], s));
            check "pick(n, m) == n" true (S.Eq (app "|t:pick|" [ n; m ], n));
            check "two(s, n) == s" true (S.Eq (app "|t:two|" [ s; n ], s));
            check "two(n, s) == n" true (S.Eq (app "|t:two|" [ n; s ], n));
            check "len(s) == n" true (S.Eq (app "|t:len|" [ s ], n));
            (* a constructor term holding a String is a datatype value *)
            let some x = S.Ctor ("Some", S.SData ("Option", [ S.SParam 0 ]), [ x ]) in
            check "opt(s) == Some(s)" true (S.Eq (app "|t:opt|" [ s ], some s));
            check "opt(s) == Some(pick(s, t))" true (S.Eq (app "|t:opt|" [ s ], some (app "|t:pick|" [ s; t ])));
            check "len(Some(s)) == n" true (S.Eq (app "|t:len|" [ some s ], n))));
    Alcotest.test_case "the sort guard refuses: Int and String at one variable, String at a concrete sort, variables swapped" `Quick
      (fun () ->
        with_sigs (fun () ->
            (* one variable, two sorts *)
            check "pick(s, n) == s" false (S.Eq (app "|t:pick|" [ s; n ], s));
            check "pick(n, s) == n" false (S.Eq (app "|t:pick|" [ n; s ], n));
            check "len(pick(s, n)) == n" false (S.Eq (app "|t:len|" [ app "|t:pick|" [ s; n ] ], n));
            (* a concrete parameter sort *)
            check "add(s, n) == n" false (S.Eq (app "|t:add|" [ s; n ], n));
            check "of_t(s) == n" false (S.Eq (app "|t:of_t|" [ s ], n));
            (* the result is the FIRST variable's sort *)
            check "two(s, n) == n" false (S.Eq (app "|t:two|" [ s; n ], n));
            check "two(n, s) == s" false (S.Eq (app "|t:two|" [ n; s ], s));
            (* a String result is not an Int *)
            check "pick(s, t) == n" false (S.Eq (app "|t:pick|" [ s; t ], n));
            check "pick(s, t) + 1 == n" false (S.Eq (S.Add (app "|t:pick|" [ s; t ], S.IntLit 1), n));
            check "add(pick(s, t), n) == n" false (S.Eq (app "|t:add|" [ app "|t:pick|" [ s; t ]; n ], n));
            (* a constructor term is not an Int, not a String, and its fields are still checked *)
            let some x = S.Ctor ("Some", S.SData ("Option", [ S.SParam 0 ]), [ x ]) in
            check "add(Some(s), n) == n" false (S.Eq (app "|t:add|" [ some s; n ], n));
            check "Some(s) == t" false (S.Eq (some s, t));
            check "opt(s) == Some(pick(s, n))" false (S.Eq (app "|t:opt|" [ s ], some (app "|t:pick|" [ s; n ])))))
  ]

(* 2027-01-01: what a lemma that names a function gives its callers, and a
   lemma that takes one function and names another. *)
let naming_callers =
  {|mod N do
  fn slt(a : String, b : String) : Bool do a < b end
  fn scmp(a : String) : String -> Bool do fn b -> slt(a, b) end
  fn lt(a : Int, b : Int) : Bool do a < b end
  fn icmp(a : Int) : Int -> Bool do fn b -> lt(a, b) end
  ghost fn eqc(cmp : k -> k -> Bool, a : k, b : k) : Bool do
    let l = cmp(a)
    let r = cmp(b)
    if l(b) do false else if r(a) do false else true end end
  end
  ghost fn key_of(pair : (String, v)) : String do
    let (a, _) = pair
    a
  end
  ghost fn val_of(pair : (k, v)) : v do
    let (_, b) = pair
    b
  end
  @[lemma]
  fn parts(pair : (String, v)) : {Unit | pair == (key_of(pair), val_of(pair))} do () end
  -- no entry is equal to both `a` and `b`
  ghost fn nb(ps : List((k, v)), a : k, b : k, cmp : k -> k -> Bool) : Bool do
    match ps do
    Nil -> true
    Cons(pair, rest) -> do
      let (k1, _) = pair
      !(eqc(cmp, k1, a) && eqc(cmp, k1, b)) && nb(rest, a, b, cmp)
    end
    end
  end
  @[lemma]
  fn nb_cons(k1 : k, v1 : v, rest : List((k, v)), a : k, b : k, cmp : k -> k -> Bool)
    : {Unit | nb(Cons((k1, v1), rest), a, b, cmp) == (!(eqc(cmp, k1, a) && eqc(cmp, k1, b)) && nb(rest, a, b, cmp))} do () end
  @[lemma]
  fn eq_same(a : String, b : String) : {Unit | !eqc(scmp, a, b) || a == b} do () end
  @[lemma]
  fn step(k1 : String, v1 : v, rest : List((String, v)), a : String, b : String)
    : {Unit | a == b || !nb(rest, a, b, scmp) || nb(Cons((k1, v1), rest), a, b, scmp)} do
    nb_cons(k1, v1, rest, a, b, scmp)
    eq_same(k1, a)
    eq_same(k1, b)
  end
  -- an induction whose every step is the fact of a lemma that names `scmp`
  @[lemma]
  fn all_apart(ps : List((String, v)), a : String, b : String) : {Unit | a == b || nb(ps, a, b, scmp)} do
    match ps do
    Nil -> ()
    Cons(pair, rest) ->
      parts(pair)
      step(key_of(pair), val_of(pair), rest, a, b)
      all_apart(rest, a, b)
    end
  end
  @[lemma]
  fn no_step(ps : List((String, v)), a : String, b : String) : {Unit | a == b || nb(ps, a, b, scmp)} do
    match ps do
    Nil -> ()
    Cons(pair, rest) ->
      parts(pair)
      no_step(rest, a, b)
    end
  end
  -- false: two equal strings are bridged by an entry with that key
  @[lemma]
  fn not_apart(ps : List((String, v)), a : String) : {Unit | nb(ps, a, a, scmp)} do
    match ps do
    Nil -> ()
    Cons(pair, rest) ->
      parts(pair)
      step(key_of(pair), val_of(pair), rest, a, a)
      not_apart(rest, a)
    end
  end
  fn pick2(f : Int -> Int, cmp : Int -> Int -> Bool, a : Int, b : Int) : Int do
    let l = cmp(a)
    if l(b) do f(a) else f(b) end
  end
  @[lemma]
  fn takes_and_names(f : Int -> Int, a : Int, b : Int) : {Unit | !lt(a, b) || pick2(f, icmp, a, b) == f(a)} do () end
  @[lemma]
  fn takes_and_names_wrong(f : Int -> Int, a : Int, b : Int) : {Unit | !lt(a, b) || pick2(f, icmp, a, b) == f(b)} do () end
end
|}

let naming_caller_tests =
  [ gated "a lemma that names a function gives its fact to a caller; a lemma may take one function and name another"
      (fun () ->
        let out = run naming_callers in
        List.iter (lemma_ok out) [ "eq_same"; "step"; "all_apart"; "takes_and_names" ];
        List.iter (lemma_not_admitted out) [ "no_step"; "not_apart"; "takes_and_names_wrong" ])
  ]

(* 2027-01-01: a function that passes named functions on. *)
let passes_on =
  {|mod B do
  fn slt(a : String, b : String) : Bool do a < b end
  fn scmp(a : String) : String -> Bool do fn b -> slt(a, b) end
  fn lt(a : Int, b : Int) : Bool do a < b end
  fn gt(a : Int, b : Int) : Bool do a > b end
  fn icmp(a : Int) : Int -> Bool do fn b -> lt(a, b) end
  fn gcmp(a : Int) : Int -> Bool do fn b -> gt(a, b) end
  fn noisy(a : Int, b : Int) : Bool do
    println("cmp")
    a < b
  end
  fn ncmp(a : Int) : Int -> Bool do fn b -> noisy(a, b) end
  fn poly(a : k, b : k) : Bool do true end
  fn pcmp(a : Int) : Int -> Bool do fn b -> poly(a, b) end
  fn appk(f : k -> k -> Bool, a : k, b : k) : Bool do
    let l = f(a)
    l(b)
  end
  fn less_s(a : String, b : String) : Bool do appk(scmp, a, b) end
  fn less_i(a : Int, b : Int) : Bool do appk(icmp, a, b) end
  fn more_i(a : Int, b : Int) : Bool do appk(gcmp, a, b) end
  fn caller(a : Int) : Bool do less_i(a, a + 1) end
  fn app_outer(f : k -> k -> Bool, a : k, b : k) : Bool do appk(f, a, b) end
  fn less_o(a : Int, b : Int) : Bool do app_outer(icmp, a, b) end
  fn less_n(a : Int, b : Int) : Bool do appk(ncmp, a, b) end
  fn less_p(a : Int, b : Int) : Bool do appk(pcmp, a, b) end
  fn less_lam(a : Int, b : Int) : Bool do appk(fn x -> fn y -> x < y, a, b) end
  fn chosen(flag : Bool, a : Int, b : Int) : Bool do
    let c = if flag do icmp else gcmp end
    appk(c, a, b)
  end
  fn twice(f : Int -> Int, x : Int) : Int do f(x) end
  fn rec_h(n : Int) : Int do if n <= 0 do 0 else twice(rec_h, n - 1) end end
  fn need_true(b : {Bool | _ == true}) : Int do 1 end
  fn program(a : String, b : String) : Int do
    if slt(a, b) do need_true(less_s(a, b)) else 0 end
  end
  fn program_bad(a : String, b : String) : Int do
    if slt(a, b) do need_true(less_s(b, a)) else 0 end
  end
  @[lemma]
  fn l_s(a : String, b : String) : {Unit | less_s(a, b) == slt(a, b)} do () end
  @[lemma]
  fn l_i(a : Int, b : Int) : {Unit | less_i(a, b) == lt(a, b)} do () end
  @[lemma]
  fn l_caller(a : Int) : {Unit | caller(a) == less_i(a, a + 1)} do () end
  -- a callee that hands the function on (it is not specialised per call)
  @[lemma]
  fn l_o(a : Int, b : Int) : {Unit | less_o(a, b) == appk(icmp, a, b)} do () end
  -- false
  @[lemma]
  fn l_wrong(a : Int, b : Int) : {Unit | less_i(a, b) == gt(a, b)} do () end
  @[lemma]
  fn l_other(a : Int, b : Int) : {Unit | less_i(a, b) == more_i(a, b)} do () end
  -- the function is not reflected, so nothing is known of it
  @[lemma]
  fn l_n(a : Int, b : Int) : {Unit | less_n(a, b) == less_n(a, b)} do () end
  @[lemma]
  fn l_lam(a : Int, b : Int) : {Unit | less_lam(a, b) == (a < b)} do () end
  @[lemma]
  fn l_chosen(a : Int, b : Int) : {Unit | chosen(true, a, b) == lt(a, b)} do () end
end
|}

let passes_on_tests =
  [ gated "a function that passes named, reflected functions on is reflected; any other function value still blocks it"
      (fun () ->
        let out = run ~args:"--check --refine-report-sites=all --reflect-report" passes_on in
        let module R = Test_refine_reflect in
        List.iter (R.reflected out) [ "less_s"; "less_i"; "more_i"; "caller"; "less_o"; "program" ];
        (* The rules of the enclosing function are the old ones. *)
        R.blocked out "less_n" "R6:calls ncmp, which is not reflected";
        R.blocked out "less_p" "R6:calls pcmp, which is not reflected";
        R.blocked out "less_lam" "R7:passes appk a function value that is not a lambda or a function's name";
        R.blocked out "chosen" "R7:";
        (* Naming is calling: a function that names itself is recursive, with
           no certificate. *)
        R.blocked out "rec_h" "R2:";
        List.iter (lemma_ok out) [ "l_s"; "l_i"; "l_caller"; "l_o" ];
        List.iter (lemma_not_admitted out) [ "l_wrong"; "l_other"; "l_n"; "l_lam"; "l_chosen" ];
        (* In a program: the call has the meaning of its definition, and no more. *)
        U.expect out ~line:36 ~callee:"need_true" "proved";
        U.not_proved out ~line:39 ~callee:"need_true")
  ]

let tests =
  gate_tests
  @ naming_caller_tests
  @ passes_on_tests
  @ [ gated "a polymorphic function at String, in a theorem and in a lemma's call" (fun () ->
        let out = run at_string in
        List.iter (lemma_ok out)
          [ "count_is"; "gen"; "same_as_body"; "mixed"; "onek"; "irr"; "with_call"; "direct"; "in_option"; "projected" ];
        (* The fact of a lemma called with a String used to be dropped without
           a word; the theorem it proves still needs that call. *)
        lemma_refused out "without_call";
        List.iter (lemma_not_admitted out) [ "wrong_pick"; "wrong_second"; "refl"; "wrong_option"; "wrong_key" ]);
    gated "a comparator called in two steps: lengths, order and the assumption that it is total" (fun () ->
        let out = run sorting in
        List.iter (lemma_ok out) [ "insert_len"; "insert_sorted"; "total_insert"; "total_sort"; "sort_sorts" ];
        List.iter (lemma_refused out) [ "no_assumption"; "wrong_len" ]);
    gated "two calls of an unknown program function are not equal: it may be impure" (fun () ->
        let out = Lazy.force soundness_out in
        U.not_proved out ~line:7 ~callee:"need_eq";
        (* Not even after a lemma that says so of pure functions. *)
        U.not_proved out ~line:16 ~callee:"need_eq");
    gated "a program function that takes a function: its own calls have no meaning (RED: fn-definition-sites)"
      (fun () ->
        (* `len_map` and `ap` are defined "for any function".  The functions
           below them are too, and their bodies are read twice: once as a
           definition, where a call has a meaning, and once as the program
           that runs, where `f` may print or count and two calls differ. *)
        let src =
          {|mod T do
  fn len_map(xs : List(Int), f : Int -> Int) : Int do List.length(List.map(xs, f)) end
  fn ap(f : Int -> Int, x : Int) : Int do f(x) end
  fn twice(f : Int -> Int, x : Int) : Int do ap(f, x) + ap(f, x) end
  fn need0(x : {Int | _ == 0}) : Int do x end
  fn need_same(x : Int, y : {Int | _ == x}) : Int do x end
  fn r1(xs : List(Int), f : Int -> Int) : Int do need0(len_map(xs, f) - len_map(xs, f)) end
  fn r2(f : Int -> Int) : Int do need_same(ap(f, 1), ap(f, 1)) end
  fn r3(f : Int -> Int) : Int do if ap(f, 1) == 0 do need0(ap(f, 1)) else 0 end end
  fn r4(f : Int -> Int) : Int do
    let a = ap(f, 1)
    let b = ap(f, 1)
    need_same(a, b)
  end
  fn r5(f : Int -> Int) : Int do
    fn inner(n : Int) : Int do need_same(ap(f, n), ap(f, n)) end
    inner(1)
  end
  fn r6(f : Int -> Int) : Int do need_same(twice(f, 1), twice(f, 1)) end
end
|}
        in
        let lines_of = [ (7, "need0"); (8, "need_same"); (9, "need0"); (13, "need_same"); (16, "need_same"); (19, "need_same") ] in
        let out = run src in
        List.iter (fun (line, callee) -> U.not_proved out ~line ~callee) lines_of;
        let red = run ~env:"MARCH_REFLECT_PERTURB=fn-definition-sites" src in
        U.expect red ~line:7 ~callee:"need0" "proved";
        U.expect red ~line:8 ~callee:"need_same" "proved");
    gated "nothing but congruence is known of a function parameter" (fun () ->
        let out = Lazy.force soundness_out in
        lemma_ok out "ap1_same";
        List.iter (lemma_refused out) [ "mixed_up"; "injective"; "all_equal"; "symmetric" ];
        (* 2027-01-01: `h` is a reflected function, so its name may stand for
           it (the cases below).  Until then this lemma was refused. *)
        lemma_ok out "named_value");
    gated "a call `cmp(x, y)` and the two steps `cmp(x)`, then `(y)` are the same application" (fun () ->
        let out =
          run
            {|mod T do
  fn at_once(x : Int, y : Int, cmp : Int -> Int -> Int) : Int do cmp(x, y) end
  @[lemma]
  fn same(x : Int, y : Int, cmp : Int -> Int -> Int) : {Unit | at_once(x, y, cmp) == cmp(x, y)} do () end
  @[lemma]
  fn swapped(x : Int, y : Int, cmp : Int -> Int -> Int) : {Unit | at_once(x, y, cmp) == cmp(y, x)} do () end
end
|}
        in
        lemma_ok out "same";
        lemma_refused out "swapped");
    (* 2027-01-01: a function's name as a value in a lemma.  The name is a
       constant whose applications are the function's own calls; nothing else
       is known of it.  `icmp` only curries `lt`, so it stands for `lt`. *)
    gated "a reflected function's name stands for the function in a lemma" (fun () ->
        let out = Lazy.force named_out in
        List.iter (lemma_ok out) [ "ok_curried"; "ok_one"; "any_fn"; "in_body"; "insert_len"; "insert_len_lt" ];
        (* The fact came from the law that was called, not from the name. *)
        lemma_refused out "insert_len_no_call";
        (* A law about one function says nothing about another of its type,
           whether the other is named in the theorem or the law is called. *)
        List.iter (lemma_not_admitted out) [ "other_one"; "other_fn"; "cross"; "two_names"; "not_all" ];
        (* The solver's numbering of functions is not part of a counterexample. *)
        if U.contains out "fnval" || U.contains out "$mkfn" then
          Alcotest.failf "a counterexample shows the function constant:\n%s" out);
    gated "a name that may not be called may not be named: effect, no certificate, @[opaque], @[assume], a lambda" (fun () ->
        let out = Lazy.force named_out in
        List.iter (lemma_refused out)
          [ "with_effect"; "no_certificate"; "opaque_fn"; "opaque_one"; "assumed_fn"; "swapped_args"; "not_a_wrapper";
            "capture"; "plain_lambda" ];
        (* In a lemma's body the name is a call site like any other (L3). *)
        if not (List.exists (fun l -> U.contains l "`body_effect` is not a valid lemma") (U.lines out)) then
          Alcotest.failf "expected `body_effect` to be an invalid lemma:\n%s" out;
        (* Each refusal names the function that is not reflected, and why. *)
        List.iter
          (fun (f, why) ->
            let want = Printf.sprintf "`%s` is not reflected, so this refinement is not checked: it %s" f why in
            if not (U.contains out want) then Alcotest.failf "missing the reason %S:\n%s" want out)
          [ ("noisy", "calls println"); ("hidden", "@[opaque]"); ("oinc", "@[opaque]"); ("assumed", "@[assume]");
            ("swapped", "contains a lambda"); ("shifted", "contains a lambda") ];
        if not (U.contains out "`spin` is not reflected, so this refinement is not checked") then
          Alcotest.failf "missing the reason for `spin`:\n%s" out);
    (* 2026-12-31: a datatype that holds a list of itself (a trie node), at a
       concrete instance.  The instance's list field was declared at the
       `Elem` instance, z3 rejected every query that named it, and no lemma
       about such a walk could prove, not even `find(E, ..) == None`. *)
    gated "a node type that holds a list of itself: a walk by depth proves its steps" (fun () ->
        let out =
          run
            {|mod T do
  type Nd(k, v) = E | L(Int, k, v) | B(Int, List(Nd(k, v))) | Bucket(Int, List((k, v)))
  fn child(cs : List(Nd(k, v)), n : Int) : Nd(k, v) do
    match cs do
    Nil -> E
    Cons(h, t) -> if n == 0 do h else child(t, n - 1) end
    end
  end
  @[decreases(7 - level)]
  fn find(node : Nd(Int, v), key : Int, h : Int, level : Int) : Option(v) do
    match node do
    E -> None
    L(lh, lk, lv) -> if lh == h && lk == key do Some(lv) else None end
    Bucket(_, _) -> None
    B(bm, cs) -> if level >= 7 do None else find(child(cs, bm), key, h, level + 1) end
    end
  end
  @[lemma]
  fn empty_node(key : Int, h : Int, level : Int) : {Unit | find(E, key, h, level) == None} do () end
  @[lemma]
  fn one_child(n : Nd(Int, v), key : Int, h : Int, level : Int)
    : {Unit | level < 0 || level >= 7 || find(B(0, Cons(n, Nil)), key, h, level) == find(n, key, h, level + 1)} do () end
  @[lemma]
  fn a_leaf(key : Int, val : v, h : Int, level : Int)
    : {Unit | find(L(h, key, val), key, h, level) == Some(val)} do () end
  -- false: the walk goes on into the child
  @[lemma]
  fn stops_early(n : Nd(Int, v), key : Int, h : Int, level : Int)
    : {Unit | level < 0 || level >= 7 || find(B(0, Cons(n, Nil)), key, h, level) == None} do () end
end
|}
        in
        List.iter (lemma_ok out) [ "empty_node"; "one_child"; "a_leaf" ];
        lemma_refused out "stops_early");
    (* 2026-12-31: `hash` in the logic.  Congruence and nothing else; and a
       `when Hash(a)` clause is not code (it kept `h` out of the logic). *)
    gated "hash is a function of its argument and nothing more (RED: MARCH_REFLECT_HASH=0)" (fun () ->
        let src =
          {|mod T do
  fn h(x : a) : Int when Hash(a) do hash(x) end
  fn h30(x : a) : Int when Hash(a) do int_and(hash(x), 1073741823) end
  fn hs(x : String) : Int do hash(x) end
  @[lemma]
  fn same(x : a, y : a) : {Unit | x != y || h(x) == h(y)} do () end
  @[lemma]
  fn same_int(x : Int, y : Int) : {Unit | x != y || h(x) == h(y)} do () end
  @[lemma]
  fn same_string(x : String, y : String) : {Unit | x != y || hs(x) == hs(y)} do () end
  @[lemma]
  fn same_list(x : List(Int), y : List(Int)) : {Unit | x != y || h30(x) == h30(y)} do () end
  @[lemma]
  fn same_pair(x : Int, y : Int) : {Unit | h30((x, y)) == h30((x, y))} do () end
  @[lemma]
  fn injective(x : Int, y : Int) : {Unit | h(x) != h(y) || x == y} do () end
  @[lemma]
  fn not_negative(x : Int) : {Unit | h(x) >= 0} do () end
  @[lemma]
  fn apart(x : Int, y : Int) : {Unit | x == y || h(x) != h(y)} do () end
  @[lemma]
  fn across_types(x : Int, s : String) : {Unit | h(x) == hs(s)} do () end
  @[lemma]
  fn of_its_parts(x : Int, y : Int) : {Unit | h((x, y)) == h(x) * 31 + h(y)} do () end
end
|}
        in
        let out = run src in
        List.iter (lemma_ok out) [ "same"; "same_int"; "same_string"; "same_list"; "same_pair" ];
        List.iter (lemma_not_admitted out) [ "injective"; "not_negative"; "apart"; "across_types"; "of_its_parts" ];
        let red = run ~env:"MARCH_REFLECT_HASH=0" src in
        List.iter (lemma_refused red) [ "same"; "same_int"; "same_string"; "same_list" ]);
    gated "a claim about the value of a hash is refuted by running it" (fun () ->
        let out =
          run
            {|mod T do
  fn h(x : Int) : Int do hash(x) end
  @[lemma]
  fn fixed(x : Int) : {Unit | h(x) == x} do () end
end
|}
        in
        if not (List.exists (fun l -> U.contains l "`fixed`" && U.contains l "is false") (U.lines out)) then
          Alcotest.failf "expected the lemma `fixed` to be refuted with a value:
%s" out);
    gated "a hand-written Hash impl: the same value has the same hash, and its body stays unknown" (fun () ->
        let out =
          run
            {|mod T do
  type P = P(Int)
  impl Hash(P) do
    fn hash(p) do
      match p do P(n) -> n + 1 end
    end
  end
  fn h(x : a) : Int when Hash(a) do hash(x) end
  @[lemma]
  fn same(x : P, y : P) : {Unit | x != y || h(x) == h(y)} do () end
  @[lemma]
  fn known(n : Int) : {Unit | h(P(n)) == n + 1} do () end
end
|}
        in
        lemma_ok out "same";
        lemma_refused out "known");
    (* What "hash is a function" rests on for a program's own impl: the
       compiler refuses one that has an effect. *)
    gated "a Hash impl with an effect is rejected" (fun () ->
        let out =
          run
            {|mod T do
  needs IO.Console
  type P = P(Int)
  impl Hash(P) do
    fn hash(p) do
      println("hashing")
      match p do P(n) -> n end
    end
  end
  fn main() : Unit do
    println(int_to_string(hash(P(1))))
  end
end
|}
        in
        if not (U.has_code out "cap_bound") then
          Alcotest.failf "expected `cap_bound` for a Hash impl that prints:
%s" out);
    (* 2027-01-01: `Map`'s invariant laws are for a caller too
       (specs/progress/2027-01-01-map-remove-entries-merge.md).  A lemma
       outside the module chains "insert keeps the invariant" and "get after
       remove"; without the first step the second has no well-formed map to
       start from, and the same theorem is not proved. *)
    gated "a caller's lemma chains Map's invariant laws: insert, remove, then the key is gone" (fun () ->
        let out =
          run
            {|mod T do
  @[lemma]
  fn inserted_then_removed(m : Map(k, v), key : k, val : v, cmp : k -> k -> Bool)
    : {Unit | !Map.well_formed(m, cmp) || !Map.one_match(m, key, cmp)
              || !Map.one_match(Map.raw_insert(m, key, val, cmp), key, cmp)
              || Map.raw_get(Map.raw_remove(Map.raw_insert(m, key, val, cmp), key, cmp), key, cmp) == None} when Hash(k) do
    Map.insert_keeps_well_formed(m, key, val, cmp)
    Map.get_after_remove(Map.raw_insert(m, key, val, cmp), key, cmp)
  end
  @[lemma]
  fn missing_step(m : Map(k, v), key : k, val : v, cmp : k -> k -> Bool)
    : {Unit | !Map.well_formed(m, cmp) || !Map.one_match(m, key, cmp)
              || !Map.one_match(Map.raw_insert(m, key, val, cmp), key, cmp)
              || Map.raw_get(Map.raw_remove(Map.raw_insert(m, key, val, cmp), key, cmp), key, cmp) == None} when Hash(k) do
    Map.get_after_remove(Map.raw_insert(m, key, val, cmp), key, cmp)
  end
end
|}
        in
        lemma_ok out "inserted_then_removed";
        lemma_refused out "missing_step") ]
