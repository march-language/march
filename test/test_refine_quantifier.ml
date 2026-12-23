module U = Test_refine_unfold

let lemma predicate =
  "mod Q do\n  @[lemma]\n  fn law() : {Unit | " ^ predicate ^ "} do () end\nend\n"

let proved name predicate = U.gated name (fun () ->
  let out = U.run ~args:"--check --refine-report-sites=all" (lemma predicate) in
  if U.contains out "[syntax_error]" || U.contains out "[lemma_unproved]"
     || U.contains out "[refinement_unchecked]" || U.contains out "[invalid_lemma]"
     || not (U.contains out "proved\tuser\t") then
    Alcotest.failf "expected proved bounded predicate:\n%s" out)

let unproved name predicate = U.gated name (fun () ->
  let out = U.run ~args:"--check" (lemma predicate) in
  if not (U.contains out "[lemma_unproved]") then
    Alcotest.failf "expected unproved bounded predicate:\n%s" out)

let prepend = {|mod Q do
  @[lemma]
  fn prepend(h : Int, t : {List(Int) | (forall i in 0..len(_) - 1, nth(_, i) <= nth(_, i + 1)) && (forall i in 0..len(_), h <= nth(_, i))}) : {Unit | forall i in 0..len(Cons(h, t)) - 1, nth(Cons(h, t), i) <= nth(Cons(h, t), i + 1)} do
    ()
  end
end
|}

let scoped_forall_tests =
  [ U.gated "scoped forall uses a lemma at an arbitrary member and exports the quantified fact" (fun () ->
      let out = U.run {|mod Scoped do
  cap verified
  fn check(xs : List(Int), x : {Int | member(_, elts(xs))}) : Unit do
    assert (forall v in elts(xs), List.occurrences(List.sort(xs), v) == List.occurrences(xs, v)) by do
      List.sort_preserves_occurrences(xs, v)
    end
    assert List.occurrences(List.sort(xs), x) == List.occurrences(xs, x) by do () end
  end
end
|} in
      U.expect out ~line:4 ~callee:"assert" "proved";
      U.expect out ~line:7 ~callee:"assert" "proved";
      if U.has_code out "lemma_unproved" || U.has_code out "refinement_unverified" then
        Alcotest.failf "the quantified fact must reach the caller:\n%s" out);
    U.gated "a scoped forall proves contracts with nested qualified calls" (fun () ->
      let out = U.run {|mod ScopedContracts do
  cap verified
  fn check_counts(xs : List(Int)) : {Unit | forall v in elts(xs), List.occurrences(List.sort(xs), v) == List.occurrences(xs, v)} do
    assert (forall v in elts(xs), List.occurrences(List.sort(xs), v) == List.occurrences(xs, v)) by do
      List.sort_preserves_occurrences(xs, v)
    end
  end
  @[lemma]
  fn sort_counts(xs : List(Int)) : {Unit | forall v in elts(xs), List.occurrences(List.sort(xs), v) == List.occurrences(xs, v)} do
    assert (forall v in elts(xs), List.occurrences(List.sort(xs), v) == List.occurrences(xs, v)) by do
      List.sort_preserves_occurrences(xs, v)
    end
  end
  fn need_counts(xs : List(Int), _u : {Int | forall v in elts(xs), List.occurrences(List.sort(xs), v) == List.occurrences(xs, v)}) : Unit do () end
  fn client(xs : List(Int)) : Unit do
    sort_counts(xs)
    need_counts(xs, 0)
  end
  fn run_check(xs : List(Int)) : Unit do
    check_counts(xs)
    need_counts(xs, 0)
  end
end
|} in
      U.expect out ~line:3 ~callee:"check_counts" "proved";
      U.expect out ~line:10 ~callee:"sort_counts" "proved";
      U.expect out ~line:17 ~callee:"need_counts" "proved";
      U.expect out ~line:21 ~callee:"need_counts" "proved";
      if U.has_code out "lemma_unproved" || U.has_code out "refinement_unverified"
         || U.has_code out "invalid_lemma" then
        Alcotest.failf "the quantified contracts must be checked:\n%s" out);
    U.gated "ordinary calls provide checked quantified facts about their inputs" (fun () ->
      let out = U.run {|mod ScopedCaller do
  cap verified
  fn checked(xs : List(Int), _seed : {Int | _ == 0}) : {Int | forall v in elts(xs), List.occurrences(List.sort(xs), v) == List.occurrences(xs, v)} do
    assert (forall v in elts(xs), List.occurrences(List.sort(xs), v) == List.occurrences(xs, v)) by do
      List.sort_preserves_occurrences(xs, v)
    end
    0
  end
  fn need_counts(xs : List(Int), _n : {Int | forall v in elts(xs), List.occurrences(List.sort(xs), v) == List.occurrences(xs, v)}) : Unit do () end
  fn direct(values : List(Int)) : Unit do
    need_counts(values, checked(values, 0))
  end
  fn named(values : List(Int)) : Unit do
    let n = checked(values, 0)
    need_counts(values, n)
  end
  fn unchecked(values : List(Int), seed : Int) : Unit do
    need_counts(values, checked(values, seed))
  end
  fn rebound(values : List(Int), other : List(Int)) : Unit do
    let n = checked(values, 0)
    let values = other
    need_counts(values, n)
  end
end
|} in
      U.expect out ~line:3 ~callee:"checked" "proved";
      List.iter (fun line -> U.expect out ~line ~callee:"need_counts" "proved") [11; 15];
      U.not_proved out ~line:18 ~callee:"checked";
      U.not_proved out ~line:18 ~callee:"need_counts";
      U.not_proved out ~line:23 ~callee:"need_counts");
    U.gated "the sort proof does not establish a contract with an extra occurrence" (fun () ->
      let out = U.run {|mod ScopedContracts do
  cap verified
  fn extra_occurrence(xs : {List(Int) | len(_) > 0}) : {Unit | forall v in elts(xs), List.occurrences(List.sort(xs), v) == List.occurrences(xs, v) + 1} do
    assert (forall v in elts(xs), List.occurrences(List.sort(xs), v) == List.occurrences(xs, v)) by do
      List.sort_preserves_occurrences(xs, v)
    end
  end
end
|} in
      U.expect out ~line:4 ~callee:"assert" "proved";
      U.not_proved out ~line:3 ~callee:"extra_occurrence";
      if not (U.has_code out "refinement_unverified" || U.has_code out "return_refinement_violated") then
        Alcotest.failf "the extra occurrence must be rejected in strict mode:\n%s" out);
    U.gated "scoped forall supports shadowing, typed set elements, and nested proofs" (fun () ->
      let out = U.run {|mod Scoped do
  cap verified
  fn nested(i : {Int | _ > 0}) : Unit do
    assert (forall i in i..i+1, i > 0) by do
      assert (forall i in i..i+1, i > 0) by do
        let k : {Int | _ >= i} = i
        assert k > 0
      end
      assert i > 0
    end
    assert i > 0 by do () end
  end
  fn typed(m : Map(Bool, Int)) : Unit do
    assert (forall b in keys(m), b || !b) by do
      if b do assert b else assert !b end
    end
  end
end
|} in
      List.iter (fun line -> U.expect out ~line ~callee:"assert" "proved") [4; 5; 11; 14];
      if U.has_code out "lemma_unproved" || U.has_code out "refinement_unverified"
         || U.has_code out "invalid_lemma" then
        Alcotest.failf "a scoped proof failed:\n%s" out);
    U.gated "a chosen witness, an undefined bound, and leaked domain facts cannot prove a forall" (fun () ->
      let out = U.run {|mod ScopedReject do
  cap verified
  fn witness(i : {Int | _ == 0}) : Unit do
    assert (forall i in 0..2, i == 0) by do
      let i = 0
      assert i == 0
    end
  end
  fn undefined_bound(d : Int) : Unit do
    assert (forall i in 0..10/d, i >= 0) by do () end
  end
  fn empty_domain() : Unit do
    assert (forall i in 2..2, false) by do assert false end
    assert false by do () end
  end
  fn without_proof(xs : List(Int), x : {Int | member(_, elts(xs))}) : Unit do
    assert List.occurrences(List.sort(xs), x) == List.occurrences(xs, x) by do () end
  end
  fn indices(xs : List(Int)) : Unit do
    assert (forall j in 0..List.length(xs), nth(xs, j) == nth(xs, j)) by do
      assert j >= 0
    end
    assert (forall j in 0..3, nth([1, 2], j) > 0) by do
      assert j >= 0
    end
  end
end
|} in
      U.not_proved out ~line:4 ~callee:"assert";
      U.not_proved out ~line:10 ~callee:"forall domain";
      U.expect out ~line:13 ~callee:"assert" "proved";
      U.not_proved out ~line:14 ~callee:"assert";
      U.not_proved out ~line:17 ~callee:"assert";
      U.expect out ~line:20 ~callee:"forall domain" "proved";
      U.expect out ~line:20 ~callee:"assert" "proved";
      U.not_proved out ~line:23 ~callee:"assert";
      if not (U.has_code out "lemma_unproved") then
        Alcotest.failf "invalid universal proofs must be rejected in strict mode:\n%s" out);
    U.gated "the arbitrary binder is unavailable outside the proof block" (fun () ->
      let out = U.run {|mod Scoped do
  fn escape() : Int do
    assert (forall i in 0..2, i >= 0) by do assert i >= 0 end
    i
  end
end
|} in
      if not (U.has_code out "unbound_variable") then
        Alcotest.failf "the proof binder escaped its scope:\n%s" out) ]

let scoped_exists_tests =
  [ U.gated "bounded exists accepts a checked range or collection witness" (fun () ->
      let out = U.run {|mod Witnesses do
  cap verified
  @[lemma]
  fn has_square() : {Unit | exists i in 0..3, i * i == 4} do
    assert (exists i in 0..3, i * i == 4) by witness = 2
  end
  fn member(b : Bool) : Unit do
    assert (exists v in elts([b]), v == b) by witness = b
  end
  fn dynamic(n : {Int | _ > 0}) : Unit do
    assert (exists n in 0..n, n >= 0) by witness = n - 1
  end
end
|} in
      List.iter (fun line -> U.expect out ~line ~callee:"exists witness" "proved") [5; 8; 11];
      U.expect out ~line:5 ~callee:"has_square" "proved";
      if U.has_code out "lemma_unproved" || U.has_code out "refinement_unverified" then
        Alcotest.failf "the explicit witnesses must verify:\n%s" out);
    U.gated "bounded exists rejects an out-of-domain witness even when another witness works" (fun () ->
      let out = U.run {|mod Witnesses do
  cap verified
  fn below_range() : Unit do
    assert (exists i in 0..3, i * i == 4) by witness = -2
  end
  fn upper_bound() : Unit do
    assert (exists i in 0..3, i >= 0) by witness = 3
  end
  fn missing_member() : Unit do
    assert (exists i in elts([1, 2]), i > 0) by witness = 3
  end
  fn wrong_claim() : Unit do
    assert (exists i in 0..3, i * i == 4) by witness = 1
  end
  fn undefined_claim() : Unit do
    assert (exists i in 0..2, nth([7], i) == 7) by witness = 0
  end
end
|} in
      List.iter (fun line -> U.not_proved out ~line ~callee:"exists witness") [4; 7; 10; 13; 16];
      Alcotest.(check int) "one strict rejection per invalid witness" 5 (U.count_code out "lemma_unproved")) ]

let map_update_test =
  U.gated "Map.insert key-set contract suffices for an arbitrary probe" (fun () ->
    let out = U.run {|mod MapUpdateProof do
  cap verified
  @[lemma]
  fn key_after_insert(before : Map(Int, Int), key : Int, after : {Map(Int, Int) | keys(_) == union(keys(before), singleton(key))}, probe : Int)
    : {Unit | member(probe, keys(after)) == (probe == key || member(probe, keys(before)))} do
    ()
  end
  @[lemma]
  fn all_old_keys(before : Map(Int, Int), key : Int, after : {Map(Int, Int) | keys(_) == union(keys(before), singleton(key))})
    : {Unit | forall probe in keys(before), member(probe, keys(after))} do
    ()
  end
  fn need_present(m : Map(Int, Int), _probe : {Int | member(_, keys(m))}) : Unit do () end
  fn preserve(pre : Map(Int, Int), key : Int, probe : {Int | member(_, keys(pre))}) : Unit do
    let post = Map.insert(pre, key, 1, fn a -> fn b -> a < b)
    key_after_insert(pre, key, post, probe)
    all_old_keys(pre, key, post)
    need_present(post, probe)
  end
end
|} in
    List.iter (fun (line, callee) -> U.expect out ~line ~callee "proved")
      [6, "key_after_insert"; 11, "all_old_keys"; 16, "key_after_insert";
       17, "all_old_keys"; 18, "need_present"];
    if U.has_code out "lemma_unproved" || U.has_code out "refinement_unverified" then
      Alcotest.failf "the caller must establish the key membership law:\n%s" out)

let tests = [
  U.gated "quantified insertion sort proves order and preserves occurrence counts" (fun () ->
    let file = Filename.concat (Filename.dirname Sys.executable_name) "refine/quantifiers/insertion_sort.march" in
    let file = if Sys.file_exists file then file else "test/refine/quantifiers/insertion_sort.march" in
    let out = U.run (In_channel.with_open_bin file In_channel.input_all) in
    let rows = String.split_on_char '\n' out |> List.filter (fun l -> U.contains l "\tuser\t") in
    if List.length rows <> 18 || List.exists (fun l -> not (String.starts_with ~prefix:"proved\t" l)) rows
      || U.contains out "[refinement_unverified]" || U.contains out "[lemma_unproved]" then
      Alcotest.failf "expected all insertion-sort contracts proved:\n%s" out);
  U.gated "Boolean map keys retain their sort" (fun () ->
    let out = U.run "mod Q do @[lemma] fn law(m : Map(Bool, Int)) : {Unit | forall k in keys(m), k || !k} do () end end" in
    if U.contains out "[lemma_unproved]" || not (U.contains out "proved\tuser\t") then
      Alcotest.failf "expected Boolean key domain:\n%s" out);
  U.gated "Boolean keys cannot become integers" (fun () ->
    let out = U.run "mod Q do @[lemma] fn law(m : Map(Bool, Int)) : {Unit | forall k in keys(m), k + 0 == k} do () end end" in
    if not (U.contains out "[lemma_unproved]") then Alcotest.failf "ill-sorted quantified keys proved:\n%s" out);
  U.gated "unsupported Float list cannot become integer" (fun () ->
    let out = U.run "mod Q do @[lemma] fn law(xs : List(Float)) : {Unit | forall x in elts(xs), x == x} do () end end" in
    if not (U.contains out "[lemma_unproved]") then Alcotest.failf "Float reflexivity must not prove for NaN:\n%s" out);
  U.gated "witness named inside proof hints" (fun () ->
    let out = U.run "mod Q do fn law() do assert (exists i in -3..3, i * i == 4) by do let k = 2 assert k >= -3 && k < 3 assert k * k == 4 end end end" in
    if U.contains out "[proof_unproved]" || U.contains out "[syntax_error]" || not (U.contains out "proved\tuser\t") then
      Alcotest.failf "expected checked explicit witness:\n%s" out);
  proved "Boolean indexed value" "forall i in 0..1, nth([true], i)";
  (* A measure over a call whose argument is the binder must not collapse
     every instance into one constant (contradictory -> vacuous proof). *)
  U.gated "binder-dependent call cannot become one constant" (fun () ->
    let out = U.run ~args:"--check --refine-report-sites=all" {|mod Q do
  fn mk(x : Int) : {List(Int) | elts(_) == elts([x])} do [x] end
  fn g(u : {Int | forall k in 0..3, member(k, elts(mk(k)))}) : {Int | _ == 99} do u end
  fn h(u : {Int | forall k in 0..3, len(mk(k)) == k}) : {Int | _ == 99} do u end
end
|} in
    let rows = String.split_on_char '\n' out
      |> List.filter (fun l -> U.contains l "\tuser\t" && U.contains l "_ == 99") in
    if List.length rows <> 2 || List.exists (fun l -> String.starts_with ~prefix:"proved\t" l) rows then
      Alcotest.failf "binder-dependent call must not prove a false postcondition:\n%s" out);

  Alcotest.test_case "synthetic binder spans cannot capture" `Quick (fun () ->
    let module A = March_ast.Ast in
    let module B = March_ast.Bounded_pred in
    let module S = March_refine.Smt in
    let sp = A.dummy_span in
    let name txt = {A.txt; span = sp} in
    let v txt = A.EVar (name txt) in
    let q binder body = B.make {kind = B.Forall; binder = name binder;
      domain = B.Range (A.ELit (A.LitInt 0, sp), A.ELit (A.LitInt 2, sp)); body; span = sp} in
    let expr = q "i" (q "j" (A.EApp (v "==", [v "i"; v "j"], sp))) in
    match March_refinecheck.Refine_scope.smt_of ~resolve_var:(fun _ -> None)
      ~resolve_measure:(fun _ _ -> None) expr with
    | Some (S.Quant (_, outer, _, _, S.Quant (_, inner, _, _, S.Eq (S.Const a, S.Const b))))
      when outer <> inner && a = outer && b = inner -> ()
    | _ -> Alcotest.fail "nested synthetic binders captured one another");

  U.gated "sorted prepend from quantified assumptions" (fun () ->
    let out = U.run prepend in
    if not (U.contains out "proved\tuser\t") || U.contains out "[lemma_unproved]" then
      Alcotest.failf "expected sorted prepend proof:\n%s" out);

  proved "boolean membership binder" "forall x in elts([true]), x";
  unproved "false boolean membership binder" "forall x in elts([true, false]), x";
  proved "short circuit guards indexing" "forall i in -1..3, i < 0 || i >= 2 || nth([1, 2], i) > 0";
  unproved "short circuit cannot guard earlier indexing" "forall i in -1..3, nth([1, 2], i) > 0 || i < 0";
  proved "negated empty existential" "not (exists i in 0..0, true)";
  unproved "existential hidden in equality needs witness" "(exists i in -3..3, i * i == 4) == true";

  unproved "existential needs a candidate witness" "exists i in -3..3, i * i == 4";
  U.gated "runtime quantifier rejected clearly" (fun () ->
    let out = U.run ~args:"--check" "mod Q do fn bad() do forall i in 0..2, i >= 0 end end" in
    if not (U.contains out "predicate-only") then Alcotest.failf "expected logical-only diagnostic:\n%s" out);
  U.gated "quantified proof assertion" (fun () ->
    let out = U.run ~args:"--check" {|mod Q do
      fn law() do assert (forall i in 0..3, i >= 0) by do () end end
    end|} in
    if U.contains out "[" then Alcotest.failf "expected clean proof assertion:\n%s" out);

  proved "indexed literal" "forall i in 0..2, nth([1, 2], i) >= 1";
  unproved "invalid indexed universal" "forall i in 0..3, nth([1, 2], i) >= 1";
  unproved "invalid indexed existential" "exists i in 0..2, nth([7], i) == 7";
  unproved "negation cannot hide invalid indexing" "not (nth([7], 1) == 0)";
  proved "literal membership" "forall x in elts([1, 2]), x >= 1";
  unproved "false literal membership" "forall x in elts([1, 2]), x > 1";

  proved "bounded range proves arithmetic" "forall i in 0..4, i >= 0";
  unproved "false universal is not proved" "forall i in 0..4, i > 0";
  proved "empty universal" "forall i in 0..0, false";
  proved "reversed universal" "forall i in 4..0, false";
  proved "negative bounds" "forall i in -3..0, i < 0";
  proved "nested shadowing" "forall i in 0..2, (forall i in i..2, i >= 0)";
  proved "existential concrete witness" "exists i in 0..4, i == 2";
  unproved "empty existential" "exists i in 0..0, true";
  unproved "false existential" "exists i in 0..4, i == 5";
] @ scoped_forall_tests @ scoped_exists_tests @ [map_update_test]
