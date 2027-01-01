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

let tests =
  [ gated "a comparator called in two steps: lengths, order and the assumption that it is total" (fun () ->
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
        List.iter (lemma_refused out) [ "mixed_up"; "injective"; "all_equal"; "symmetric"; "named_value" ]);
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
