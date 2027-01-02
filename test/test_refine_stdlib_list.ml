(* Refinement reflection, phase 3: the stdlib `List` set
   (specs/2026-10-29-refinement-reflection-design.md §10 "Phase 3", D18).

   Group `reflect-stdlib-list`: user code calling the lemmas shipped in
   stdlib/list.march, the `filter` length contract, and the stdlib lemma
   manifest (stdlib/lemmas.verified).  Every case drives the REAL compiler
   through [Test_refine_unfold]'s helpers. *)

module U = Test_refine_unfold

let gated = U.gated
let run = U.run
let expect = U.expect
let contains = U.contains
let lines = U.lines

let needs =
  {|  fn need3(xs : {List(Int) | len(_) == 3}) : Int do 0 end
  fn need_eq(a : List(Int), b : {List(Int) | _ == a}) : Int do 0 end
  fn need_n(n : Int, ys : {List(Int) | len(_) == n}) : Int do 0 end
  fn need_le(xs : List(Int), ys : {List(Int) | len(_) <= len(xs)}) : Int do 0 end
|}

(* `mod U do` + [needs] is lines 1-5; a test's first function starts at 6. *)
let prog body = "mod U do\n" ^ needs ^ body ^ "end\n"

(* The stdlib lemma rows of a check: (verdict, lemma) for each postcondition
   row in stdlib/list.march. *)
let stdlib_lemma_rows ?(file = "list.march") out =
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

(* The 2026-11-15 laws pass: List accessors, Option, Result and Math.  A
   second header with its own needs, lines 1-6, so a test's first function
   starts at 7.  Each case checks the caller gets the fact with the lemma call
   and does not without it, so the lemma is what proves it. *)
let needs2 =
  {|  fn need3(xs : {List(Int) | len(_) == 3}) : Int do 0 end
  fn need_eq(a : List(Int), b : {List(Int) | _ == a}) : Int do 0 end
  fn need_eqi(a : Int, b : {Int | _ == a}) : Int do 0 end
  fn need_le1(xs : {List(Int) | len(_) <= 1}) : Int do 0 end
  fn need_some(o : {Option((Int, Int)) | is_Some(_)}) : Int do 0 end
|}

let prog2 body = "mod U do\n" ^ needs2 ^ body ^ "end\n"

(* [fn_head] at line 7, [setup] lines next, then the optional lemma call, then
   the need.  Returns the need's line with and without the lemma call. *)
let with_and_without ?(setup = []) ~fn_head ~lemma ~need ~callee () =
  let src calls = prog2 (String.concat "\n    " ((fn_head :: calls) @ setup @ [ need ]) ^ "\n  end\n") in
  let need_line with_lemma = 7 + (if with_lemma then 1 else 0) + List.length setup + 1 in
  let out = run (src [ lemma ]) in
  expect out ~line:(need_line true) ~callee "proved";
  let out = run (src []) in
  U.not_proved out ~line:(need_line false) ~callee

let laws_pass_tests =
  [ gated "std_drop_last_snoc: drop_last(append(xs, [x])) == xs" (fun () ->
        with_and_without ~fn_head:"  fn a(xs : List(Int), x : Int) : Int do"
          ~setup:[ "let ys = List.append(xs, Cons(x, Nil))" ]
          ~lemma:"List.drop_last_snoc(xs, x)" ~need:"need_eq(xs, List.drop_last(ys))" ~callee:"need_eq" ());
    gated "std_len_drop_last: drop_last of a non-empty list is one shorter" (fun () ->
        with_and_without ~fn_head:"  fn b(xs : {List(Int) | len(_) == 4}) : Int do"
          ~lemma:"List.len_drop_last(xs)" ~need:"need3(List.drop_last(xs))" ~callee:"need3" ());
    gated "std_option_zip_is_some: zip of two Somes is Some" (fun () ->
        with_and_without
          ~fn_head:"  fn c(oa : {Option(Int) | is_Some(_)}, ob : {Option(Int) | is_Some(_)}) : Int do"
          ~lemma:"Option.zip_is_some(oa, ob)" ~need:"need_some(Option.zip(oa, ob))" ~callee:"need_some" ());
    (* The next two hold by unfolding alone at a caller; the lemma states them as
       laws (forge doc, --law-coverage) and its call must still be accepted. *)
    gated "std_option_len_to_list: to_list has at most one element" (fun () ->
        let out =
          run (prog2 "  fn d(o : Option(Int)) : Int do\n    Option.len_to_list(o)\n    need_le1(Option.to_list(o))\n  end\n")
        in
        expect out ~line:9 ~callee:"need_le1" "proved");
    gated "std_math_clamp_int_idem: clamping twice is clamping once" (fun () ->
        let out =
          run
            (prog2
               "  fn e(x : Int, lo : Int, hi : {Int | _ >= lo}) : Int do\n    Math.clamp_int_idem(x, lo, hi)\n    need_eqi(Math.clamp_int(x, lo, hi), Math.clamp_int(Math.clamp_int(x, lo, hi), lo, hi))\n  end\n")
        in
        expect out ~line:8 ~callee:"Math.clamp_int_idem" "proved";
        expect out ~line:9 ~callee:"need_eqi" "proved");
    (* The 2026-12-24 inductive laws: take/drop composition and sort. *)
    gated "std_drop_drop: dropping twice drops the sum" (fun () ->
        with_and_without ~fn_head:"  fn f(xs : List(Int), m : {Int | _ >= 0}, n : {Int | _ >= 0}) : Int do"
          ~setup:[ "let ys = List.drop(xs, m)" ]
          ~lemma:"List.drop_drop(xs, m, n)" ~need:"need_eq(List.drop(xs, m + n), List.drop(ys, n))" ~callee:"need_eq" ());
    gated "std_take_take: a second, shorter take is that take" (fun () ->
        with_and_without ~fn_head:"  fn g(xs : List(Int), m : {Int | _ >= 0}, n : {Int | _ >= 0 && _ <= m}) : Int do"
          ~setup:[ "let ys = List.take(xs, m)" ]
          ~lemma:"List.take_take(xs, m, n)" ~need:"need_eq(List.take(xs, n), List.take(ys, n))" ~callee:"need_eq" ());
    gated "std_take_beyond: taking past the end returns the list" (fun () ->
        with_and_without ~fn_head:"  fn h(xs : List(Int), n : {Int | _ >= len(xs)}) : Int do"
          ~lemma:"List.take_beyond(xs, n)" ~need:"need_eq(xs, List.take(xs, n))" ~callee:"need_eq" ());
    gated "std_sort_idempotent: sorting a sorted result changes nothing" (fun () ->
        with_and_without ~fn_head:"  fn i(xs : List(Int)) : Int do"
          ~setup:[ "let ys = List.sort(xs)" ]
          ~lemma:"List.sort_idempotent(xs)" ~need:"need_eq(ys, List.sort(ys))" ~callee:"need_eq" ());
    gated "std_sort_reverse: sort does not see the input's order" (fun () ->
        with_and_without ~fn_head:"  fn j(xs : List(Int)) : Int do"
          ~setup:[ "let ys = List.reverse(xs)" ]
          ~lemma:"List.sort_reverse(xs)" ~need:"need_eq(List.sort(xs), List.sort(ys))" ~callee:"need_eq" ());
    gated "std_sort_append_comm: sort of a concatenation ignores the order of the halves" (fun () ->
        with_and_without ~fn_head:"  fn k(xs : List(Int), zs : List(Int)) : Int do"
          ~setup:[ "let ab = List.append(xs, zs)"; "let ba = List.append(zs, xs)" ]
          ~lemma:"List.sort_append_comm(xs, zs)" ~need:"need_eq(List.sort(ab), List.sort(ba))" ~callee:"need_eq" ());
    gated "std_sum_int_sort: sorting keeps the sum" (fun () ->
        with_and_without ~fn_head:"  fn l(xs : List(Int)) : Int do"
          ~setup:[ "let ys = List.sort(xs)" ]
          ~lemma:"List.sum_int_sort(xs)" ~need:"need_eqi(List.sum_int(xs), List.sum_int(ys))" ~callee:"need_eqi" ());
    gated "std_len_sort: sorting keeps the length" (fun () ->
        with_and_without ~fn_head:"  fn m(xs : {List(Int) | len(_) == 3}) : Int do"
          ~lemma:"List.len_sort(xs)" ~need:"need3(List.sort(xs))" ~callee:"need3" ()) ]

(* The Math Float contracts and laws (2026-11-15), as a caller sees them.
   Header lines 1-4, so a test's first function starts at 5. *)
let float_needs =
  {|  fn need_nonneg(x : {Float | _ >= 0.0}) : Int do 0 end
  fn need_unit(x : {Float | _ >= 0.0 && _ <= 1.0}) : Int do 0 end
  fn need_nan(x : {Float | is_nan(_)}) : Int do 0 end
|}

let fprog body = "mod U do\n" ^ float_needs ^ body ^ "end\n"

let float_laws_tests =
  [ gated "builtin Float returns use IEEE semantics and respect shadowing" (fun () ->
        let out = run {|mod BuiltinReturns do
  cap verified
  fn magnitude(x : Float) : {Float | is_nan(x) || _ >= 0.0} do float_abs(x) end
  fn root(x : {Float | _ >= 0.0}) : {Float | _ >= 0.0} do math_sqrt(x) end
  fn negative(x : {Float | _ < 0.0}) : {Float | is_nan(_)} do math_sqrt(x) end
  fn wrong(x : Float) : {Float | _ < 0.0} do float_abs(x) end
  fn unguarded(x : Float) : {Float | _ >= 0.0} do math_sqrt(x) end
  fn missing_nan(x : Float) : {Float | _ >= 0.0} do float_abs(x) end
  fn shadow(float_abs : (Float) -> Float, x : Float) : {Float | is_nan(x) || _ >= 0.0} do float_abs(x) end
  fn safe_root(x : Float) : {Float | is_nan(_) || _ >= 0.0} do math_sqrt(x) end
  fn composed(x : Float) : {Float | is_nan(x) || _ >= 0.0} do math_sqrt(float_abs(x)) end
end
|} in
        expect out ~line:3 ~callee:"magnitude" "proved";
        expect out ~line:4 ~callee:"root" "proved";
        expect out ~line:5 ~callee:"negative" "proved";
        expect out ~line:6 ~callee:"wrong" "violated";
        expect out ~line:7 ~callee:"unguarded" "violated";
        U.not_proved out ~line:8 ~callee:"missing_nan";
        U.not_proved out ~line:9 ~callee:"shadow";
        expect out ~line:10 ~callee:"safe_root" "proved";
        expect out ~line:11 ~callee:"composed" "proved");
    gated "std_min_float_contract: min of two non-negatives is non-negative, from the return type" (fun () ->
        let out =
          run (fprog "  fn a(x : {Float | _ >= 0.0}, y : {Float | _ >= 0.0}) : Int do need_nonneg(Math.min_float(x, y)) end\n")
        in
        expect out ~line:5 ~callee:"need_nonneg" "proved");
    gated "std_clamp_float_contract: clamping a non-NaN into [0, 1] lands in [0, 1]" (fun () ->
        let out = run (fprog "  fn b(x : {Float | !is_nan(_)}) : Int do need_unit(Math.clamp_float(x, 0.0, 1.0)) end\n") in
        expect out ~line:5 ~callee:"need_unit" "proved");
    gated "std_clamp_float_contract: a possibly-NaN input is not proved in range" (fun () ->
        let out = run (fprog "  fn c(x : Float) : Int do need_unit(Math.clamp_float(x, 0.0, 1.0)) end\n") in
        U.not_proved out ~line:5 ~callee:"need_unit");
    (* Holds by unfolding `abs` (fp.abs) at the caller too; the lemma states
       it as a law and its call must be accepted. *)
    gated "std_abs_nonneg: abs of a non-NaN is non-negative" (fun () ->
        let out =
          run (fprog "  fn d(x : {Float | !is_nan(_)}) : Int do\n    Math.abs_nonneg(x)\n    need_nonneg(Math.abs(x))\n  end\n")
        in
        expect out ~line:7 ~callee:"need_nonneg" "proved");
    gated "std_sqrt_neg_nan: sqrt of a negative is NaN" (fun () ->
        let out =
          run (fprog "  fn e(x : {Float | _ < 0.0}) : Int do\n    Math.sqrt_neg_nan(x)\n    need_nan(Math.sqrt(x))\n  end\n")
        in
        expect out ~line:7 ~callee:"need_nan" "proved") ]

(* The 2026-11-16 laws for Tuple, Duration, Queue and Deque, as a caller
   sees them.  Header lines 1-3, so a test's first function starts at 4. *)
let wave2_needs =
  {|  fn need_eqi(a : Int, b : {Int | _ == a}) : Int do 0 end
  fn need_le(n : Int, xs : {List(Int) | len(_) <= n}) : Int do 0 end
|}

let w2prog body = "mod U do\n" ^ wave2_needs ^ body ^ "end\n"

let wave2_laws_tests =
  [ gated "std_queue_size_push_back: a push adds one to the size" (fun () ->
        let src call =
          w2prog ("  fn a(q : Queue.Queue(Int)) : Int do\n" ^ call ^ "    need_eqi(Queue.size(q) + 1, Queue.size(Queue.push_back(q, 7)))\n  end\n")
        in
        let out = run (src "    Queue.size_push_back(q, 7)\n") in
        expect out ~line:6 ~callee:"need_eqi" "proved";
        let out = run (src "") in
        U.not_proved out ~line:5 ~callee:"need_eqi");
    gated "std_deque_size_push_front: a push adds one to the size" (fun () ->
        let out =
          run
            (w2prog
               "  fn b(d : Deque.Deque(Int)) : Int do\n    Deque.size_push_front(d, 1)\n    need_eqi(Deque.size(d) + 1, Deque.size(Deque.push_front(d, 1)))\n  end\n")
        in
        expect out ~line:6 ~callee:"need_eqi" "proved");
    gated "std_duration_to_milliseconds_add: milliseconds add up" (fun () ->
        let out =
          run
            (w2prog
               "  fn c(a : Duration.Duration, b : Duration.Duration) : Int do\n    Duration.to_milliseconds_add(a, b)\n    need_eqi(Duration.to_milliseconds(a) + Duration.to_milliseconds(b), Duration.to_milliseconds(Duration.add(a, b)))\n  end\n")
        in
        expect out ~line:6 ~callee:"need_eqi" "proved") ]

let manifest_path () =
  Filename.concat (Filename.dirname (U.exe ())) "../stdlib/lemmas.verified"

let contracts_tests =
  [ gated "range constructors preserve bounds and supply the chosen step" (fun () ->
        let out =
          run
            {|mod U do
  cap verified
  fn unit_step(r : {v : Range.IntRange | v.start == 3 && v.stop == 9 && v.step == 1}) : Int do r.start end
  fn explicit_step(r : {v : Range.IntRange | v.step == 2}) : Int do r.start end
  fn default() : Int do unit_step(Range.new(3, 9)) end
  fn stride() : Int do explicit_step(Range.new_step(3, 9, 2)) end
end
|}
        in
        expect out ~line:5 ~callee:"unit_step" "proved";
        expect out ~line:6 ~callee:"explicit_step" "proved");
    gated "collection constructors expose their lengths to callers" (fun () ->
        let out =
          run
            {|mod U do
  cap verified
  fn two(xs : {List(Int) | len(_) == 2}) : Int do List.length(xs) end
  fn at_most_one(xs : {List(Int) | len(_) <= 1}) : Int do List.length(xs) end
  fn pair() : Int do two(Tuple.to_list((3, 4))) end
  fn option(o : Option(Int)) : Int do at_most_one(Option.to_list(o)) end
  fn singleton(n : Int) : Int do List.head(List.singleton(n)) end
end
|}
        in
        expect out ~line:5 ~callee:"two" "proved";
        expect out ~line:6 ~callee:"at_most_one" "proved";
        expect out ~line:7 ~callee:"List.head" "proved");
    gated "range constructors reject a zero step" (fun () ->
        let out =
          run
            {|mod U do
  fn bad_range() do Range.new_step(3, 9, 0) end
end
|}
        in
        expect out ~line:2 ~callee:"Range.new_step" "violated") ]

let indexing_tests =
  [ gated "nth opt appended suffix" (fun () ->
        let out = run {|mod Suffix do
  cap verified
  fn same(a : Option(Int), b : {Option(Int) | _ == a}) : Option(Int) do b end
  fn symbolic(xs : List(Int), ys : List(Int), i : {Int | _ >= len(xs)}) : Option(Int) do
    List.nth_opt_append_right(xs, ys, i)
    same(List.nth_opt(ys, i - List.length(xs)), List.nth_opt(List.append(xs, ys), i))
  end
  fn split() : Option(Int) do same(Some(2), List.nth_opt(List.append([1], [2, 3]), 1)) end
  fn empty_prefix() : Option(Int) do same(Some(2), List.nth_opt(List.append([], [2]), 0)) end
  fn empty_suffix() : Option(Int) do same(None, List.nth_opt(List.append([1], []), 1)) end
  fn past_end() : Option(Int) do
    List.nth_opt_append_right([1], [2], 2)
    same(None, List.nth_opt(List.append([1], [2]), 2))
  end
  fn wrong_offset() : Option(Int) do same(List.nth_opt([2, 3], 1), List.nth_opt(List.append([1], [2, 3]), 1)) end
end
|} in
        List.iter (fun line -> expect out ~line ~callee:"same" "proved") [6; 8; 9; 10; 13];
        expect out ~line:15 ~callee:"same" "violated");
    gated "nth opt bounds lemma supplies Some and None to a strict caller" (fun () ->
        let out = run {|mod Index do
  cap verified
  fn present(x : {Option(Int) | is_Some(_)}) : Option(Int) do x end
  fn absent(x : {Option(Int) | is_None(_)}) : Option(Int) do x end
  fn indexed(xs : List(Int), i : {Int | _ >= 0 && _ < len(xs)}) : Option(Int) do
    List.nth_opt_in_bounds(xs, i)
    present(List.nth_opt(xs, i))
  end
  fn negative(xs : List(Int)) : Option(Int) do
    List.nth_opt_in_bounds(xs, -1)
    absent(List.nth_opt(xs, -1))
  end
  fn upper(xs : List(Int), i : {Int | _ == len(xs)}) : Option(Int) do
    List.nth_opt_in_bounds(xs, i)
    absent(List.nth_opt(xs, i))
  end
  fn empty() : Option(Int) do absent(List.nth_opt([], 0)) end
  fn wrong() : Option(Int) do present(List.nth_opt([3], 1)) end
end
|} in
        expect out ~line:7 ~callee:"present" "proved";
        List.iter (fun line -> expect out ~line ~callee:"absent" "proved") [11; 15; 17];
        expect out ~line:18 ~callee:"present" "violated");
    gated "a generic Option return bounds contract reports the unsupported subject" (fun () ->
        let out = run {|mod GenericLookup do
  cap verified
  fn lookup(xs : List(a), i : Int) : {Option(a) | is_Some(_) == (i >= 0 && i < len(xs))} do
    match xs do
    Nil -> None
    Cons(h, t) -> if i == 0 do Some(h) else lookup(t, i - 1) end
    end
  end
end
|} in
        expect out ~line:3 ~callee:"lookup" "skip:unreflectable-subject";
        if not (U.has_code out "refinement_unverified") then
          Alcotest.failf "expected the strict return contract to be rejected:\n%s" out) ]

let queue_witnesses = {|mod QueueWitnesses do
  needs IO.Console
  fn main() : Unit do
    let empty = Queue.empty()
    Test.assert_true(Queue.to_list(Queue.push_front(empty, 1)) == [1], "prepend to empty")
    let back_only = Queue.push_back(Queue.push_back(empty, 3), 4)
    let mixed = Queue.push_front(back_only, 2)
    Test.assert_true(Queue.to_list(Queue.push_front(mixed, 1)) == [1, 2, 3, 4], "prepend before both lists")
    Test.assert_true(Option.is_none(Queue.pop_front(empty)), "empty pop")
    match Queue.pop_front(mixed) do
    Some((first, rest)) -> Test.assert_true(first == 2 && Queue.to_list(rest) == [3, 4], "pop a nonempty front")
    None -> Test.assert_true(false, "missing front")
    end
    match Queue.pop_front(back_only) do
    Some((first, rest)) ->
      Test.assert_true(first == 3, "first back-only pop")
      match Queue.pop_front(rest) do
      Some((second, tail)) -> Test.assert_true(second == 4 && Queue.to_list(tail) == [], "second back-only pop")
      None -> Test.assert_true(false, "missing second element")
      end
    None -> Test.assert_true(false, "missing first element")
    end
    let front_only = Queue.push_front(Queue.push_front(empty, 4), 3)
    match Queue.pop_back(front_only) do
    Some((last, rest)) -> Test.assert_true(last == 4 && Queue.to_list(rest) == [3], "last front-only pop")
    None -> Test.assert_true(false, "missing last element")
    end
    Test.assert_true(Queue.peek_front(back_only) == Some(3), "peek across back")
    Test.assert_true(Queue.peek_back(front_only) == Some(4), "peek across front")
    Test.assert_true(Queue.to_list(Queue.from_list([1, 2, 2])) == [1, 2, 2], "list round trip")
    println("queue witnesses passed")
    ()
  end
end
|}

let with_stdlib_mutation ~module_file ~target ~replacement f =
  let stdlib = Filename.concat (Test_helpers.march_project_root ()) "stdlib" in
  let dir = Filename.temp_dir "stdlib_mutant" "" in
  Fun.protect ~finally:(fun () -> U.remove_tree dir) (fun () ->
      Sys.readdir stdlib |> Array.iter (fun file ->
          if Filename.check_suffix file ".march" || file = "lemmas.verified" then begin
            let src = In_channel.with_open_bin (Filename.concat stdlib file) In_channel.input_all in
            let src =
              if file <> module_file then src
              else
                let ls = String.split_on_char '\n' src in
                if List.length (List.filter (String.equal target) ls) <> 1 then
                  Alcotest.failf "expected one mutation site for %S in %s" target module_file;
                String.concat "\n" (List.map (fun l -> if l = target then replacement else l) ls)
            in
            Out_channel.with_open_bin (Filename.concat dir file) (fun oc -> output_string oc src)
          end);
      f ("MARCH_STDLIB=" ^ Filename.quote dir))

let queue_mutation name ~target ~replacement ~lemma ~witness =
  gated name (fun () ->
      with_stdlib_mutation ~module_file:"queue.march" ~target ~replacement (fun env ->
          let checked = run ~env "mod Probe do\n  fn value() : Int do 0 end\nend\n" in
          let rows = stdlib_lemma_rows ~file:"queue.march" checked |> List.filter (fun (_, fn) -> fn = lemma) in
          if not (List.exists (fun (v, _) -> v = "skip" || v = "violated") rows) then
            Alcotest.failf "expected the mutation to break %s:\n%s" lemma checked;
          let ran = run ~env ~args:"" queue_witnesses in
          if not (contains ran ("Assertion failed: " ^ witness)) then
            Alcotest.failf "expected the mutation to fail %s:\n%s" witness ran))

let sort_caller = {|mod SortCaller do
  cap verified
  @[lemma]
  fn order(xs : List(Int)) : {Unit | List.nondecreasing(List.sort(xs))} do
    List.sort_is_nondecreasing(xs)
  end
  @[lemma]
  fn counts(xs : List(Int), value : Int)
    : {Unit | List.occurrences(List.sort(xs), value) == List.occurrences(xs, value)} do
    List.sort_preserves_occurrences(xs, value)
  end
  @[lemma]
  fn whole(xs : List(Int)) : {Unit | multiset(List.sort(xs)) == multiset(xs)} do
    List.sort_preserves_multiset(xs)
  end
  @[lemma]
  fn appended(xs : List(Int), ys : List(Int))
    : {Unit | multiset(List.sort(List.append(xs, ys))) == multiset_sum(multiset(xs), multiset(ys))} do
    List.sort_preserves_multiset(List.append(xs, ys))
    List.multiset_append(xs, ys)
  end
  fn use_count(xs : List(Int), value : Int) : Unit do
    assert multiset(List.sort(xs)) == multiset(xs) by List.sort_preserves_multiset(xs)
    assert multiset_count(multiset(List.sort(xs)), value) == multiset_count(multiset(xs), value) by do () end
  end
  @[lemma]
  fn prepend(x : a, xs : List(a)) : {Unit | multiset(Cons(x, xs)) == multiset_add(multiset(xs), x)} do
    List.multiset_cons(x, xs)
  end
end
|}

let sort_witnesses = {|mod SortWitnesses do
  needs IO.Console

  fn main() : Unit do
    let empty : List(Int) = []
    Test.assert_true(List.sort(empty) == empty, "sort empty input")
    Test.assert_true(List.sort([3, -2, 3, -2, 0]) == [-2, -2, 0, 3, 3], "sort preserves repeated values")
    println("sort witnesses passed")
    ()
  end
end
|}

let sort_tests =
  [ gated "strict callers prove List.sort gives a sorted permutation" (fun () ->
        let out = run sort_caller in
        expect out ~line:5 ~callee:"order" "proved";
        expect out ~line:10 ~callee:"counts" "proved";
        expect out ~line:14 ~callee:"whole" "proved";
        expect out ~line:20 ~callee:"appended" "proved";
        expect out ~line:24 ~callee:"assert" "proved";
        expect out ~line:28 ~callee:"prepend" "proved";
        if U.has_code out "lemma_unproved" || U.has_code out "lemma_unproved_call"
           || U.has_code out "invalid_lemma" || U.has_code out "missing_impl" then
          Alcotest.failf "a sort law was unavailable to the caller:\n%s" out);
    gated "List.sort keeps repeated negative and positive values" (fun () ->
        let out = run ~args:"" sort_witnesses in
        if not (List.mem "sort witnesses passed" (lines out)) || contains out "Assertion failed:" then
          Alcotest.failf "sort witnesses failed:\n%s" out);
    gated "dropping duplicates breaks the permutation proof even when ordering still proves" (fun () ->
        let target = "    Cons(h, t) -> if x <= h do Cons(x, xs) else Cons(h, insert_int(x, t)) end" in
        let replacement =
          "    Cons(h, t) -> if x == h do xs else if x <= h do Cons(x, xs) else Cons(h, insert_int(x, t)) end end"
        in
        with_stdlib_mutation ~module_file:"list.march" ~target ~replacement (fun env ->
            let out = run ~env sort_caller in
            expect out ~line:5 ~callee:"order" "proved";
            U.not_proved out ~line:10 ~callee:"counts";
            U.not_proved out ~line:14 ~callee:"whole";
            let rows = stdlib_lemma_rows out in
            if not (List.mem ("skip", "sort_preserves_multiset") rows
                    || List.mem ("violated", "sort_preserves_multiset") rows) then
              Alcotest.failf "the mutant must break a whole-multiset obligation:\n%s" out;
            let ran = run ~env ~args:"" sort_witnesses in
            if not (contains ran "Assertion failed: sort preserves repeated values") then
              Alcotest.failf "the mutant must lose a duplicate at runtime:\n%s" ran)) ]

let multiset_tests =
  [ gated "multiset equality and counts agree with an independent list model" (fun () ->
      let literal xs = "[" ^ String.concat ", " (List.map string_of_int xs) ^ "]" in
      let pairs = [([], []); ([], [1]); ([-2; 0; -2], [-2; -2; 0]);
                   ([-2; 0; -2], [-2; 0]); ([1; 2; 2], [1; 1; 2])] in
      let equalities = List.map (fun (a, b) ->
          let op = if List.sort Int.compare a = List.sort Int.compare b then "==" else "!=" in
          Printf.sprintf "multiset(%s) %s multiset(%s)" (literal a) op (literal b)) pairs in
      let counts = List.map (fun (xs, value) ->
          let expected = List.length (List.filter (Int.equal value) xs) in
          Printf.sprintf "multiset_count(multiset(%s), %d) == %d" (literal xs) value expected)
          [([], 0); ([-2; 0; -2], -2); ([-2; 0; -2], 1)] in
      let predicates = equalities @ counts @ [
        "multiset_count(multiset_add(multiset([false, true]), true), true) == 2";
        "multiset_sum(multiset([true]), multiset([false, true])) == multiset([true, true, false])" ] in
      let src = "mod BagModel do\n  cap verified\n" ^
        String.concat "" (List.mapi (fun i pred ->
            Printf.sprintf "  @[lemma] fn model_%d() : {Unit | %s} do () end\n" i pred) predicates) ^ "end\n" in
      let out = run src in
      List.iteri (fun i _ -> expect out ~line:(i + 3) ~callee:("model_" ^ string_of_int i) "proved") predicates);
    gated "multiset equality rejects lost duplicates and count rejects a mismatched key type" (fun () ->
      let out = run {|mod BadBag do
  cap verified
  @[lemma] fn deduplicated() : {Unit | multiset([1, 1, -2]) == multiset([1, -2])} do () end
  @[lemma] fn wrong_key() : {Unit | multiset_count(multiset([true, true]), 1) == 2} do () end
end
|} in
      expect out ~line:3 ~callee:"deduplicated" "violated";
      expect out ~line:4 ~callee:"wrong_key" "skip:sort-conflict") ]

let queue_tests =
  [ gated "strict callers use the Queue contents laws" (fun () ->
        let out = run {|mod QueueCaller do
  cap verified
  @[lemma]
  fn prepend(q : Queue.Queue(Int), x : Int)
    : {Unit | Queue.to_list(Queue.push_front(q, x)) == Cons(x, Queue.to_list(q))} do
    Queue.to_list_push_front(q, x)
  end
  @[lemma]
  fn append_one(q : Queue.Queue(Int), x : Int)
    : {Unit | Queue.to_list(Queue.push_back(q, x)) == List.append(Queue.to_list(q), Cons(x, Nil))} do
    Queue.to_list_push_back(q, x)
  end
  @[lemma]
  fn reconstruct(q : Queue.Queue(Int))
    : {Unit | Queue.pop_front_contents(Queue.pop_front(q)) == Queue.to_list(q)} do
    Queue.to_list_pop_front(q)
  end
  @[lemma]
  fn empty_contents() : {Unit | Queue.to_list(Queue.empty()) == Nil} do () end

  @[lemma]
  fn once(x : Int)
    : {Unit | Queue.to_list(Queue.push_back(Queue.empty(), x)) == Cons(x, Nil)} do
    assert Queue.to_list(Queue.empty()) == Nil
    append_one(Queue.empty(), x)
  end
  @[lemma]
  fn twice(x : Int, y : Int)
    : {Unit | Queue.to_list(Queue.push_back(Queue.push_back(Queue.empty(), x), y)) == Cons(x, Cons(y, Nil))} do
    once(x)
    append_one(Queue.push_back(Queue.empty(), x), y)
  end

  @[lemma]
  fn first_and_rest(x : Int, y : Int)
    : {Unit | Queue.pop_front_contents(Queue.pop_front(Queue.push_back(Queue.push_back(Queue.empty(), x), y))) ==
              Cons(x, Cons(y, Nil))} do
    twice(x, y)
    reconstruct(Queue.push_back(Queue.push_back(Queue.empty(), x), y))
  end
  fn second(first : Int, next : Option((Int, Queue.Queue(Int)))) : Option((Int, Int)) do
    match next do
    None -> None
    Some(pair) -> Some((first, Tuple.first(pair)))
    end
  end

  @[lemma]
  fn second_from_contents(h : Int, p : Option((Int, Queue.Queue(Int))), y : Int)
    : {Unit | Queue.pop_front_contents(p) != Cons(y, Nil) || second(h, p) == Some((h, y))} do
    match p do
    None -> ()
    Some(_) -> ()
    end
  end

  fn pair_after_pop(first : Option((Int, Queue.Queue(Int)))) : Option((Int, Int)) do
    match first do
    None -> None
    Some(pair) -> second(Tuple.first(pair), Queue.pop_front(Tuple.second(pair)))
    end
  end

  @[lemma]
  pfn pair_from_nonempty(pair : (Int, Queue.Queue(Int)), x : Int, y : Int)
    : {Unit | Queue.pop_front_contents(Some(pair)) != Cons(x, Cons(y, Nil)) ||
              pair_after_pop(Some(pair)) == Some((x, y))} do
    reconstruct(Tuple.second(pair))
    assert Queue.pop_front_contents(Some(pair)) == Cons(Tuple.first(pair), Queue.to_list(Tuple.second(pair)))
    assert pair_after_pop(Some(pair)) == second(Tuple.first(pair), Queue.pop_front(Tuple.second(pair)))
    second_from_contents(Tuple.first(pair), Queue.pop_front(Tuple.second(pair)), y)
  end

  @[lemma]
  fn pair_from_contents(p : Option((Int, Queue.Queue(Int))), x : Int, y : Int)
    : {Unit | Queue.pop_front_contents(p) != Cons(x, Cons(y, Nil)) || pair_after_pop(p) == Some((x, y))} do
    match p do
    None -> ()
    Some(pair) ->
      pair_from_nonempty(pair, x, y)
    end
  end

  @[lemma]
  fn two_pops(x : Int, y : {Int | _ != x})
    : {Unit | pair_after_pop(Queue.pop_front(Queue.push_back(Queue.push_back(Queue.empty(), x), y))) ==
              Some((x, y))} do
    first_and_rest(x, y)
    pair_from_contents(Queue.pop_front(Queue.push_back(Queue.push_back(Queue.empty(), x), y)), x, y)
  end
end
|} in
        List.iter (fun (line, callee) -> expect out ~line ~callee "proved")
          [6, "prepend"; 11, "append_one"; 16, "reconstruct"; 19, "empty_contents"];
        if U.has_code out "lemma_unproved" || U.has_code out "refinement_unverified" ||
           not (List.exists (fun row ->
             String.starts_with ~prefix:"proved\tuser\t" row &&
             contains row "\tpostcondition\ttwo_pops\t") (lines out)) then
          Alcotest.failf "expected two distinct values to pop in FIFO order:\n%s" out);
    gated "strict caller recovers list size, peeks and the back pop from Queue.from_list" (fun () ->
        let out = run ~expect_success:true {|mod QueueEnds do
  cap verified
  @[lemma]
  fn ends(xs : List(a))
    : {Unit | Queue.size(Queue.from_list(xs)) == len(xs) &&
              Queue.peek_front(Queue.from_list(xs)) == List.head_opt(xs) &&
              Queue.peek_back(Queue.from_list(xs)) == List.head_opt(List.reverse(xs)) &&
              Queue.pop_back_contents(Queue.pop_back(Queue.from_list(xs))) == xs} do
    Queue.to_list_from_list(xs)
    Queue.size_from_list(xs)
    Queue.peek_front_to_list(Queue.from_list(xs))
    Queue.peek_back_to_list(Queue.from_list(xs))
    Queue.to_list_pop_back(Queue.from_list(xs))
  end
end
|} in
        expect out ~line:13 ~callee:"ends" "proved");
    gated "queue witnesses exercise both lists and both ends" (fun () ->
        let out = run ~args:"" queue_witnesses in
        if not (contains out "queue witnesses passed") then Alcotest.failf "%s" out);
    queue_mutation "putting a front push at the back breaks the contents law"
      ~target:"    Queue(front, back) -> Queue(Cons(x, front), back)"
      ~replacement:"    Queue(front, back) -> Queue(front, Cons(x, back))"
      ~lemma:"to_list_push_front" ~witness:"prepend before both lists";
    queue_mutation "popping the back list without reversing it breaks FIFO"
      ~target:"    Queue(Nil, back) -> pop_reversed_front(rev(back, Nil))"
      ~replacement:"    Queue(Nil, back) -> pop_reversed_front(back)"
      ~lemma:"to_list_pop_front" ~witness:"first back-only pop";
    queue_mutation "popping from the back must reverse a front-only queue"
      ~target:"    Queue(front, Nil) -> pop_reversed_back(rev(front, Nil))"
      ~replacement:"    Queue(front, Nil) -> pop_reversed_back(front)"
      ~lemma:"to_list_pop_back" ~witness:"last front-only pop";
    queue_mutation "front peek must respect the reversed back list"
      ~target:"    Queue(Nil, back) -> List.head_opt(rev(back, Nil))"
      ~replacement:"    Queue(Nil, back) -> List.head_opt(back)"
      ~lemma:"peek_front_to_list" ~witness:"peek across back";
    queue_mutation "back peek must find the last element of the front list"
      ~target:"    Queue(front, Nil) -> List.head_opt(rev(front, Nil))"
      ~replacement:"    Queue(front, Nil) -> List.head_opt(front)"
      ~lemma:"peek_back_to_list" ~witness:"peek across front";
    queue_mutation "reversing the input breaks the queue round trip"
      ~target:"    Queue(Nil, rev(xs, Nil))"
      ~replacement:"    Queue(Nil, xs)"
      ~lemma:"to_list_from_list" ~witness:"list round trip" ]

let order_mutation name ~module_file ~target ~replacement ~lemma =
  gated name (fun () ->
      with_stdlib_mutation ~module_file ~target ~replacement (fun env ->
          let out = run ~env "mod Probe do\n  fn value() : Int do 0 end\nend\n" in
          let rows = stdlib_lemma_rows ~file:module_file out in
          if not (List.exists (fun (v, fn) ->
              fn = lemma && (v = "skip" || v = "violated")) rows) then
            Alcotest.failf "%s survived the mutation:\n%s" lemma out))

(* One planted bug that must break each of [lemmas]; their rows are read in
   [rows_file] (the file the lemmas are in, when the bug is planted in another). *)
let law_mutation ?rows_file name ~module_file ~target ~replacement ~lemmas =
  gated name (fun () ->
      with_stdlib_mutation ~module_file ~target ~replacement (fun env ->
          let out = run ~env "mod Probe do\n  fn value() : Int do 0 end\nend\n" in
          let rows = stdlib_lemma_rows ~file:(Option.value rows_file ~default:module_file) out in
          List.iter
            (fun lemma ->
              if not (List.exists (fun (v, fn) -> fn = lemma && (v = "skip" || v = "violated")) rows) then
                Alcotest.failf "%s survived the mutation:\n%s" lemma out)
            lemmas))

(* 2026-12-24: proofs about loops where an implementation bug is likely.  Each
   mutant is a plausible slip (a dropped carry, a missing borrow, a comparison
   that ignores a mismatch or a longer input) and must break its lemma. *)
let impl_mutation_tests =
  [ order_mutation "Sort: an insertion that puts a smaller element second breaks the order proof"
      ~module_file:"sort.march" ~lemma:"insert_sorted_step"
      ~target:"      if strictly_before(cmp, x, h) do Cons(x, sorted)"
      ~replacement:"      if strictly_before(cmp, x, h) do Cons(h, Cons(x, t))";
    order_mutation "Sort: an insertion that loses the rest of the list breaks the permutation proof"
      ~module_file:"sort.march" ~lemma:"insert_sorted_multiset"
      ~target:"      if strictly_before(cmp, x, h) do Cons(x, sorted)"
      ~replacement:"      if strictly_before(cmp, x, h) do Cons(x, t)";
    order_mutation "OrderedMap: an insertion that does not rebalance breaks the AVL proof"
      ~module_file:"ordered_map.march" ~lemma:"tree_insert_avl"
      ~target:"          balance(make_node(l, k, v2, tree_insert(r, cmp, key, val)))"
      ~replacement:"          make_node(l, k, v2, tree_insert(r, cmp, key, val))";
    order_mutation "OrderedMap: a removal that does not rebalance breaks its step"
      ~module_file:"ordered_map.march" ~lemma:"tree_delete_step"
      ~target:"          balance(make_node(l, k, v, tree_delete(r, cmp, key)))"
      ~replacement:"          make_node(l, k, v, tree_delete(r, cmp, key))";
    order_mutation "BigInt: dropping the carry breaks the addition proof"
      ~module_file:"bigint.march" ~lemma:"value_add_carry"
      ~target:"    Cons(y, yr) -> add_carry(yr, limb_carry(y + carry), Cons(limb_low(y + carry), acc))"
      ~replacement:"    Cons(y, yr) -> add_carry(yr, 0, Cons(limb_low(y + carry), acc))";
    order_mutation "BigInt: a carry taken at the wrong base breaks limb_split"
      ~module_file:"bigint.march" ~lemma:"limb_split"
      ~target:"  pfn limb_carry(sum : Int) : Int do sum / 10000 end"
      ~replacement:"  pfn limb_carry(sum : Int) : Int do sum / 1000 end";
    order_mutation "BigInt: a missing borrow breaks the subtraction proof"
      ~module_file:"bigint.march" ~lemma:"value_sub_go"
      ~target:"        sub_go(xr, limb_tail(ys), 1, Cons(x - limb_head(ys) - borrow + 10000, acc))"
      ~replacement:"        sub_go(xr, limb_tail(ys), 0, Cons(x - limb_head(ys) - borrow + 10000, acc))";
    order_mutation "BigInt: multiplying without the carry breaks the single-limb product proof"
      ~module_file:"bigint.march" ~lemma:"value_mul_go"
      ~target:"    Cons(x, rest) -> mul_go(rest, d, limb_carry(x * d + carry), Cons(limb_low(x * d + carry), acc))"
      ~replacement:"    Cons(x, rest) -> mul_go(rest, d, limb_carry(x * d), Cons(limb_low(x * d + carry), acc))";
    order_mutation "Decimal: an odd exponent step that drops its factor breaks pow10_go_value"
      ~module_file:"decimal.march" ~lemma:"pow10_go_value"
      ~target:"      if e % 2 == 1 do pow10_go(b * b, e / 2, acc * b)"
      ~replacement:"      if e % 2 == 1 do pow10_go(b * b, e / 2, acc)";
    order_mutation "Decimal: a last step that forgets the base breaks pow10_is_ten_pow"
      ~module_file:"decimal.march" ~lemma:"pow10_is_ten_pow"
      ~target:"      acc * b"
      ~replacement:"      acc";
    order_mutation "Decimal: scaling up by one power too few breaks scale_up_value"
      ~module_file:"decimal.march" ~lemma:"scale_up_value"
      ~target:"    else coef * pow10(n) end"
      ~replacement:"    else coef * pow10(n - 1) end";
    order_mutation "Decimal: a shift taken the wrong way round leaves the smaller scale unscaled, breaking align_keeps_values"
      ~module_file:"decimal.march" ~lemma:"align_keeps_values"
      ~target:"          (ca, scale_up(cb, sa - sb), sa)"
      ~replacement:"          (ca, scale_up(cb, sb - sa), sa)";
    order_mutation "Decimal: a sum labelled with the smaller scale breaks add_exact"
      ~module_file:"decimal.march" ~lemma:"add_exact"
      ~target:"          (scale_up(ca, sb - sa), cb, sb)"
      ~replacement:"          (scale_up(ca, sb - sa), cb, sa)";
    order_mutation "Decimal: a difference taken the wrong way round breaks sub_add_cancel"
      ~module_file:"decimal.march" ~lemma:"sub_add_cancel"
      ~target:"    Decimal(ca - cb, s)"
      ~replacement:"    Decimal(cb - ca, s)";
    order_mutation "Decimal: a product that adds the coefficients breaks mul_exact"
      ~module_file:"decimal.march" ~lemma:"mul_exact"
      ~target:"        Decimal(ca * cb, sa + sb)"
      ~replacement:"        Decimal(ca + cb, sa + sb)";
    order_mutation "Decimal: comparing raw coefficients without aligning breaks compare_by_value"
      ~module_file:"decimal.march" ~lemma:"compare_by_value"
      ~target:"    let (ca, cb, _) = align(a, b)"
      ~replacement:"    let (ca, cb, _) = (coefficient(a), coefficient(b), 0)";
    order_mutation "Decimal: an equal pair reported as less breaks compare_reflexive"
      ~module_file:"decimal.march" ~lemma:"compare_reflexive"
      ~target:"    if ca < cb do 0 - 1"
      ~replacement:"    if ca <= cb do 0 - 1";
    order_mutation "Decimal: a greater pair reported as less breaks compare_antisymmetric"
      ~module_file:"decimal.march" ~lemma:"compare_antisymmetric"
      ~target:"    else if ca > cb do 1"
      ~replacement:"    else if ca > cb do 0 - 1";
    order_mutation "Decimal: an unscaled smaller operand breaks compare_add"
      ~module_file:"decimal.march" ~lemma:"compare_add"
      ~target:"          (ca, scale_up(cb, sa - sb), sa)"
      ~replacement:"          (ca, cb, sa)";
    order_mutation "Decimal: an unscaled smaller operand breaks mul_distributes"
      ~module_file:"decimal.march" ~lemma:"mul_distributes"
      ~target:"          (scale_up(ca, sb - sa), cb, sb)"
      ~replacement:"          (ca, cb, sb)";
    order_mutation "Decimal: a tie that rounds toward zero breaks round_coef_half_up"
      ~module_file:"decimal.march" ~lemma:"round_coef_half_up"
      ~target:"    if first_dropped >= 5 do"
      ~replacement:"    if first_dropped > 5 do";
    order_mutation "Decimal: a negative value rounded toward zero breaks round_within_half_unit"
      ~module_file:"decimal.march" ~lemma:"round_within_half_unit"
      ~target:"      if coef < 0 do quotient - 1"
      ~replacement:"      if coef < 0 do quotient + 1";
    order_mutation "Decimal: reading the last kept digit instead of the first dropped one breaks round_within_half_unit"
      ~module_file:"decimal.march" ~lemma:"round_within_half_unit"
      ~target:"        let rounded = round_coef(coef, pow10(diff), pow10(diff - 1))"
      ~replacement:"        let rounded = round_coef(coef, pow10(diff), pow10(diff))";
    order_mutation "Decimal: a rounded hundreds count that is not scaled back breaks round_to_power_of_ten"
      ~module_file:"decimal.march" ~lemma:"round_to_power_of_ten"
      ~target:"        if places < 0 do Decimal(rounded * pow10(0 - places), 0)"
      ~replacement:"        if places < 0 do Decimal(rounded * pow10(places), 0)";
    order_mutation "NetFrame: an accepted number that is not recorded can be replayed, breaking window_accept_exact"
      ~module_file:"net_frame.march" ~lemma:"window_accept_exact"
      ~target:"    else Some((hi, window_mark(mask, hi - seq))) end"
      ~replacement:"    else Some((hi, mask)) end";
    order_mutation "NetFrame: a slide one place short breaks window_slide_moves"
      ~module_file:"net_frame.march" ~lemma:"window_slide_moves"
      ~target:"    if n <= 0 do mask else window_slide(window_step(mask), n - 1) end"
      ~replacement:"    if n <= 1 do mask else window_slide(window_step(mask), n - 1) end";
    order_mutation "NetFrame: a slid window that forgets the new number breaks window_accept_exact"
      ~module_file:"net_frame.march" ~lemma:"window_accept_exact"
      ~target:"      Some((seq, int_or(kept, 1)))"
      ~replacement:"      Some((seq, kept))";
    order_mutation "NetFrame: a window one number too wide breaks window_accept_iff_fresh"
      ~module_file:"net_frame.march" ~lemma:"window_accept_iff_fresh"
      ~target:"    else if hi - seq >= 32 do None"
      ~replacement:"    else if hi - seq > 32 do None";
    order_mutation "BigInt: a partial product at the wrong place breaks value_mul_onto"
      ~module_file:"bigint.march" ~lemma:"value_mul_onto"
      ~target:"    Cons(y, rest) -> mul_onto(a, rest, shift + 1, add_digits(acc, shift_left(mul_digit(a, y), shift)))"
      ~replacement:"    Cons(y, rest) -> mul_onto(a, rest, shift + 1, add_digits(acc, mul_digit(a, y)))";
    order_mutation "BigInt: a product with the wrong sign breaks to_integer_mul"
      ~module_file:"bigint.march" ~lemma:"to_integer_mul"
      ~target:"        _   -> BigInt(sa == sb, result_digits)"
      ~replacement:"        _   -> BigInt(sa, result_digits)";
    order_mutation "BigInt: a division that drops the remainder so far breaks value_div_go"
      ~module_file:"bigint.march" ~lemma:"value_div_go"
      ~target:"      else div_go(rest, d, (carry * 10000 + x) % d, Cons((carry * 10000 + x) / d, acc)) end"
      ~replacement:"      else div_go(rest, d, x % d, Cons((carry * 10000 + x) / d, acc)) end";
    order_mutation "SortedSet: a double rotation that is never taken breaks balance_double_branch"
      ~module_file:"sorted_set.march" ~lemma:"balance_double_branch"
      ~target:"          if bf(r) > 0 do"
      ~replacement:"          if bf(r) > 1 do";
    order_mutation "SortedSet: a node whose height forgets its right side breaks make_node_avl"
      ~module_file:"sorted_set.march" ~lemma:"make_node_avl"
      ~target:"    let h = if lh > rh do lh + 1 else rh + 1 end"
      ~replacement:"    let h = lh + 1";
    order_mutation "SortedSet: a rotation that swaps two subtrees breaks rotate_left_keeps_list"
      ~module_file:"sorted_set.march" ~lemma:"rotate_left_keeps_list"
      ~target:"      make_node(new_l, rk, rr)"
      ~replacement:"      make_node(rr, rk, new_l)";
    order_mutation "OrderedMap: a double rotation that is never taken breaks balance_double_branch"
      ~module_file:"ordered_map.march" ~lemma:"balance_double_branch"
      ~target:"        if balance_factor(l) < 0 do"
      ~replacement:"        if balance_factor(l) < -1 do";
    order_mutation "OrderedMap: removing the minimum without rebalancing breaks delete_min_avl"
      ~module_file:"ordered_map.march" ~lemma:"delete_min_avl"
      ~target:"    Node(l, k, v, r, _) -> balance(make_node(tree_delete_min(l), k, v, r))"
      ~replacement:"    Node(l, k, v, r, _) -> make_node(tree_delete_min(l), k, v, r)";
    order_mutation "Crypto.secure_compare: ignoring a mismatch breaks the equality proof"
      ~module_file:"crypto.march" ~lemma:"diff_count_zero_equal"
      ~target:"      Cons(y, yr) -> diff_count(xr, yr, if x == y do diff else diff + 1 end)"
      ~replacement:"      Cons(y, yr) -> diff_count(xr, yr, if x == y do diff else diff end)";
    order_mutation "Crypto.secure_compare: accepting a longer second input breaks the equality proof"
      ~module_file:"crypto.march" ~lemma:"diff_count_zero_equal"
      ~target:"    Nil -> count_extra(bcs, diff)"
      ~replacement:"    Nil -> diff";
    order_mutation "Swim: an ack from any node acknowledging the probe breaks stale_ack_ignored"
      ~module_file:"swim.march" ~lemma:"stale_ack_ignored"
      ~target:"      Some(p) -> if p.target == from do Some({ p with acked: true }) else probe end"
      ~replacement:"      Some(p) -> if p.target == from do Some({ p with acked: true }) else Some({ p with acked: true }) end";
    order_mutation "Swim: an acked probe that can still time out breaks acked_never_overdue"
      ~module_file:"swim.march" ~lemma:"acked_never_overdue"
      ~target:"      Some(p) -> if p.acked do false else now - p.sent_at >= timeout_ms end"
      ~replacement:"      Some(p) -> now - p.sent_at >= timeout_ms";
    order_mutation "Merkle: a size that counts branches breaks size_leaves"
      ~module_file:"merkle.march" ~lemma:"size_leaves"
      ~target:"    MBranch(_, l, r) -> size(l) + size(r)"
      ~replacement:"    MBranch(_, l, r) -> 1 + size(l) + size(r)";
    (* Hamt (2026-12-25): the slot, bitmap and dense-list helpers under Map
       and Set.  A wrong mask, a toggled bit or a lost element must break the
       law that names it. *)
    order_mutation "Hamt: a six-bit slot breaks hash_slot_range"
      ~module_file:"hamt.march" ~lemma:"hash_slot_range"
      ~target:"    int_and(int_shr(h, level * 5), 31)"
      ~replacement:"    int_and(int_shr(h, level * 5), 63)";
    order_mutation "Hamt: toggling the bit instead of setting it breaks bitmap_has_set"
      ~module_file:"hamt.march" ~lemma:"bitmap_has_set"
      ~target:"    int_or(bitmap, int_shl(1, idx))"
      ~replacement:"    int_xor(bitmap, int_shl(1, idx))";
    order_mutation "Hamt: a clear that forgets to invert the mask breaks bitmap_has_clear_other"
      ~module_file:"hamt.march" ~lemma:"bitmap_has_clear_other"
      ~target:"    int_and(bitmap, int_not(int_shl(1, idx)))"
      ~replacement:"    int_and(bitmap, int_shl(1, idx))";
    order_mutation "Hamt: a rank that counts its own slot breaks bitmap_rank_set_higher"
      ~module_file:"hamt.march" ~lemma:"bitmap_rank_set_higher"
      ~target:"    int_popcount(int_and(bitmap, int_shl(1, idx) - 1))"
      ~replacement:"    int_popcount(int_and(bitmap, int_shl(1, idx + 1) - 1))";
    order_mutation "Hamt: an insert that is one place late breaks list_insert_at_hit"
      ~module_file:"hamt.march" ~lemma:"list_insert_at_hit"
      ~target:"    if i == 0 do rev_onto(acc, Cons(elem, xs))"
      ~replacement:"    if i == -1 do rev_onto(acc, Cons(elem, xs))";
    order_mutation "Hamt: an insert that drops the elements it passed breaks list_insert_at_before"
      ~module_file:"hamt.march" ~lemma:"list_insert_at_before"
      ~target:"      Cons(h, t) -> insert_at_go(t, i - 1, Cons(h, acc), elem)"
      ~replacement:"      Cons(h, t) -> insert_at_go(t, i - 1, acc, elem)";
    order_mutation "Hamt: a replace that keeps the old element breaks len_list_replace_at"
      ~module_file:"hamt.march" ~lemma:"len_list_replace_at"
      ~target:"      if i == 0 do rev_onto(acc, Cons(elem, t))"
      ~replacement:"      if i == 0 do rev_onto(acc, Cons(elem, xs))";
    order_mutation "Hamt: a delete that drops the rest of the list breaks list_delete_at_after"
      ~module_file:"hamt.march" ~lemma:"list_delete_at_after"
      ~target:"      if i == 0 do rev_onto(acc, t)"
      ~replacement:"      if i == 0 do rev_onto(acc, Nil)";
    (* 2026-12-31: `Map`'s laws (specs/progress/2026-12-31-map-lookup-laws.md).
       The control first: an edit that changes no code leaves the laws proved,
       so a law that fails below fails for its planted bug. *)
    gated "Map: an edit of a comment leaves the laws proved" (fun () ->
        with_stdlib_mutation ~module_file:"map.march"
          ~target:"  -- At most seven frames deep (one per level)." ~replacement:"  -- At most 7 frames deep."
          (fun env ->
            let out = run ~env "mod Probe do\n  fn value() : Int do 0 end\nend\n" in
            let rows = stdlib_lemma_rows ~file:"map.march" out in
            List.iter
              (fun lemma ->
                if not (List.mem ("proved", lemma) rows) || List.exists (fun (v, fn) -> fn = lemma && v <> "proved") rows then
                  Alcotest.failf "%s is not proved after an edit of a comment:\n%s" lemma out)
              [ "split_get_first"; "insert_then_get"; "insert_other_hash"; "insert_same_hash"; "split_path";
                "insert_keeps_path"; "get_after_insert"; "get_after_insert_other"; "insert_keeps_paths";
                "bucket_remove_hit"; "remove_bucket_hit"; "wf_path_ok"; "split_wf"; "insert_keeps_wf"; "remove_keeps_wf";
                "empty_well_formed"; "insert_keeps_well_formed"; "remove_keeps_well_formed"; "well_formed_paths";
                "remove_then_get"; "remove_other"; "get_after_remove"; "get_after_remove_other"; "matching_node";
                "entries_match_get"; "fold_over_entries"; "merge_go_hit"; "get_after_merge_with_absent";
                "get_after_merge_with_present"; "get_after_merge_with"; "merge_with_commutes";
                "merge_with_idempotent"; "merge_with_associative" ]));
    law_mutation "Map: a bucket insert that keeps the old value breaks get after insert in a bucket"
      ~module_file:"map.march" ~lemmas:[ "bucket_insert_hit" ]
      ~target:"      if cmp_eq(cmp, k, key) do Cons((key, val), rest)"
      ~replacement:"      if cmp_eq(cmp, k, key) do Cons(pair, rest)";
    law_mutation "Map: a bucket insert that drops the entries after it breaks the other keys' law"
      ~module_file:"map.march" ~lemmas:[ "bucket_insert_other" ]
      ~target:"      else Cons(pair, coll_insert(rest, key, val, cmp)) end"
      ~replacement:"      else Cons(pair, Cons((key, val), Nil)) end";
    law_mutation "Map: a split that puts the higher slot's child first breaks its lookups"
      ~module_file:"map.march" ~lemmas:[ "split_get_first"; "split_get_second" ]
      ~target:"        if s1 < s2 do MapBranch(bm, Cons(n1, Cons(n2, Nil)))"
      ~replacement:"        if s1 < s2 do MapBranch(bm, Cons(n2, Cons(n1, Nil)))";
    law_mutation "Map: a split that descends with the hashes swapped breaks the path law"
      ~module_file:"map.march" ~lemmas:[ "split_path" ]
      ~target:"        MapBranch(Hamt.bitmap_set(0, s1), Cons(split(n1, h1, n2, h2, level + 1), Nil))"
      ~replacement:"        MapBranch(Hamt.bitmap_set(0, s2), Cons(split(n1, h2, n2, h1, level + 1), Nil))";
    law_mutation "Map: a colliding insert that forgets the stored key breaks the same-hash law"
      ~module_file:"map.march" ~lemmas:[ "insert_same_hash"; "get_after_insert_other" ]
      ~target:"        else MapBucket(h, Cons((lk, lv), Cons((key, val), Nil))) end"
      ~replacement:"        else MapLeaf(h, key, val) end";
    law_mutation "Map: a new leaf one place late breaks get after insert and the path law"
      ~module_file:"map.march" ~lemmas:[ "insert_then_get"; "insert_keeps_path"; "get_after_insert"; "insert_keeps_paths" ]
      ~target:"          MapBranch(Hamt.bitmap_set(bitmap, slot), Hamt.list_insert_at(children, idx, MapLeaf(h, key, val)))"
      ~replacement:"          MapBranch(Hamt.bitmap_set(bitmap, slot), Hamt.list_insert_at(children, idx + 1, MapLeaf(h, key, val)))";
    law_mutation "Map: an insert that replaces the first child breaks the other keys' law"
      ~module_file:"map.march" ~lemmas:[ "insert_other_hash" ]
      ~target:"          MapBranch(bitmap, Hamt.list_replace_at(children, idx, new_child))"
      ~replacement:"          MapBranch(bitmap, Hamt.list_replace_at(children, 0, new_child))";
    law_mutation "Map: a hash of 31 bits breaks its range, and the laws that need six levels"
      ~module_file:"map.march" ~lemmas:[ "key_hash_range"; "get_after_insert" ]
      ~target:"    int_and(hash(k), 1073741823)"
      ~replacement:"    int_and(hash(k), 2147483647)";
    law_mutation "Map: a lookup that starts one level down breaks get after insert"
      ~module_file:"map.march" ~lemmas:[ "get_after_insert" ]
      ~target:"    HamtMap(node) -> node_get(node, key, key_hash(key), cmp, 0)"
      ~replacement:"    HamtMap(node) -> node_get(node, key, key_hash(key), cmp, 1)";
    law_mutation "Map: a bucket removal that drops the entries after it breaks the other keys' law"
      ~module_file:"map.march" ~lemmas:[ "bucket_remove_other"; "remove_bucket_other" ]
      ~target:"      if cmp_eq(cmp, k, key) do rest"
      ~replacement:"      if cmp_eq(cmp, k, key) do Nil";
    law_mutation "Map: a bucket that shrinks to a leaf of another hash breaks the removal laws"
      ~module_file:"map.march" ~lemmas:[ "remove_bucket_get_at"; "remove_bucket_other" ]
      ~target:"          MapLeaf(ch, ok, ov)"
      ~replacement:"          MapLeaf(ch + 1, ok, ov)";
    law_mutation "Map: a slot of four bits (in Hamt) breaks the law that two hashes part ways"
      ~module_file:"hamt.march" ~rows_file:"map.march" ~lemmas:[ "apart_step" ]
      ~target:"    int_and(int_shr(h, level * 5), 31)"
      ~replacement:"    int_and(int_shr(h, level * 4), 31)";
    (* 2026-12-31: the invariant of a whole trie
       (specs/progress/2026-12-31-map-trie-invariant.md).  A planted bug in
       the code of insert or remove, in a bit helper, or in the invariant
       itself must break the laws that depend on it. *)
    law_mutation "Map: a new leaf with another hash breaks insert keeps the invariant"
      ~module_file:"map.march" ~lemmas:[ "insert_keeps_wf"; "insert_keeps_well_formed" ]
      ~target:"    MapEmpty -> MapLeaf(h, key, val)"
      ~replacement:"    MapEmpty -> MapLeaf(h + 1, key, val)";
    law_mutation "Map: a bucket insert that keeps the old entry too breaks the bucket's invariant"
      ~module_file:"map.march" ~lemmas:[ "bucket_insert_ok"; "insert_keeps_wf"; "insert_keeps_well_formed" ]
      ~target:"      if cmp_eq(cmp, k, key) do Cons((key, val), rest)"
      ~replacement:"      if cmp_eq(cmp, k, key) do Cons((key, val), pairs)";
    law_mutation "Map: a split that sets one slot for two children breaks the invariant of its branch"
      ~module_file:"map.march" ~lemmas:[ "split_wf"; "insert_keeps_wf"; "insert_keeps_well_formed" ]
      ~target:"        let bm = Hamt.bitmap_set(Hamt.bitmap_set(0, s1), s2)"
      ~replacement:"        let bm = Hamt.bitmap_set(Hamt.bitmap_set(0, s2), s2)";
    law_mutation "Map: a removal that keeps the old bitmap breaks remove keeps the invariant"
      ~module_file:"map.march" ~lemmas:[ "remove_branch_wf"; "remove_keeps_wf"; "remove_keeps_well_formed" ]
      ~target:"            _ -> MapBranch(new_bm, new_children)"
      ~replacement:"            _ -> MapBranch(bitmap, new_children)";
    law_mutation "Map: a removal that pulls a lone branch up a level breaks remove keeps the invariant"
      ~module_file:"map.march" ~lemmas:[ "remove_branch_wf"; "remove_keeps_wf"; "remove_keeps_well_formed" ]
      ~target:"              _ -> MapBranch(new_bm, new_children)"
      ~replacement:"              _ -> sole";
    law_mutation "Map: a bucket that shrinks to a leaf of another hash breaks remove keeps the invariant"
      ~module_file:"map.march" ~lemmas:[ "remove_bucket_wf"; "remove_keeps_wf"; "remove_keeps_well_formed" ]
      ~target:"          MapLeaf(ch, ok, ov)"
      ~replacement:"          MapLeaf(ch + 1, ok, ov)";
    law_mutation "Map: a bucket removal that repeats the entries it passes breaks the bucket's invariant"
      ~module_file:"map.march" ~lemmas:[ "absent_remove"; "bucket_remove_ok"; "remove_bucket_wf"; "remove_keeps_well_formed" ]
      ~target:"      else Cons(pair, coll_remove(rest, key, cmp)) end"
      ~replacement:"      else Cons(pair, Cons(pair, coll_remove(rest, key, cmp))) end";
    law_mutation "Map: an invariant that forgets the child count no longer gives the path of a hash"
      ~module_file:"map.march"
      ~lemmas:[ "wf_shape"; "wf_path_ok"; "well_formed_paths"; "wf_replaced_from"; "wf_widened_from"; "wf_narrowed_from"; "wf_lone" ]
      ~target:"    level >= 0 && level < 6 && bitmap >= 0 && bitmap < 65536 * 65536 && List.length(children) == int_popcount(bitmap)"
      ~replacement:"    level >= 0 && level < 6 && bitmap >= 0 && bitmap < 65536 * 65536";
    law_mutation "Map: an invariant the empty trie fails breaks the law of the empty map"
      ~module_file:"map.march" ~lemmas:[ "wf_empty"; "empty_well_formed" ]
      ~target:"    MapEmpty -> true  -- nothing to check"
      ~replacement:"    MapEmpty -> false";
    law_mutation "Hamt: a rank that skips slot 0 breaks the rank of the last slot, and the lone child of a branch in Map"
      ~module_file:"hamt.march" ~lemmas:[ "bitmap_rank_step"; "bitmap_rank_all"; "bitmap_rank_top" ]
      ~target:"    int_popcount(int_and(bitmap, int_shl(1, idx) - 1))"
      ~replacement:"    int_popcount(int_and(bitmap, int_shl(1, idx) - 2))";
    law_mutation "Hamt: a rank that skips slot 0 breaks the first-slot law and the invariant laws in Map"
      ~module_file:"hamt.march" ~rows_file:"map.march"
      ~lemmas:[ "low_slot_found"; "wf_lone"; "branch_delete_others"; "wf_single"; "wf_pair" ]
      ~target:"    int_popcount(int_and(bitmap, int_shl(1, idx) - 1))"
      ~replacement:"    int_popcount(int_and(bitmap, int_shl(1, idx) - 2))";
    law_mutation "Hamt: a set that marks the next slot breaks the 32-slot bound"
      ~module_file:"hamt.march" ~lemmas:[ "bitmap_set_below"; "bitmap_set_32" ]
      ~target:"    int_or(bitmap, int_shl(1, idx))"
      ~replacement:"    int_or(bitmap, int_shl(1, idx + 1))";
    law_mutation "Hamt: a clear that sets every other slot breaks the laws of a cleared bitmap"
      ~module_file:"hamt.march"
      ~lemmas:[ "bitmap_clear_range"; "bitmap_popcount_clear"; "bitmap_rank_clear_higher"; "bitmap_rank_clear_lower" ]
      ~target:"    int_and(bitmap, int_not(int_shl(1, idx)))"
      ~replacement:"    int_or(bitmap, int_not(int_shl(1, idx)))";
    (* 2027-01-01: what the invariant buys
       (specs/progress/2027-01-01-map-remove-entries-merge.md): lookup after
       remove in a whole trie, the entries against lookup, fold against the
       entries, lookup after merge_with. *)
    law_mutation "Map: a removal that puts the old child back breaks get after remove"
      ~module_file:"map.march" ~lemmas:[ "remove_branch_get_kept"; "remove_then_get"; "get_after_remove" ]
      ~target:"            MapBranch(bitmap, Hamt.list_replace_at(children, idx, new_child))"
      ~replacement:"            MapBranch(bitmap, Hamt.list_replace_at(children, idx, child))";
    law_mutation "Map: a removal that drops the next child breaks the other keys' law"
      ~module_file:"map.march" ~lemmas:[ "remove_branch_get_gone"; "remove_other"; "get_after_remove_other" ]
      ~target:"            let new_children = Hamt.list_delete_at(children, idx)"
      ~replacement:"            let new_children = Hamt.list_delete_at(children, idx + 1)";
    law_mutation "Map: a removal that loses the lone leaf of a branch breaks the other keys' law"
      ~module_file:"map.march" ~lemmas:[ "remove_branch_get_gone"; "remove_other"; "get_after_remove_other" ]
      ~target:"              MapLeaf(_, _, _) -> sole"
      ~replacement:"              MapLeaf(_, _, _) -> MapEmpty";
    law_mutation "Map: entries that skip the leaves break the entries law and the fold law"
      ~module_file:"map.march"
      ~lemmas:[ "matching_node"; "entries_match_get"; "to_list_match_get"; "fold_node_entries"; "fold_over_entries" ]
      ~target:"    MapLeaf(_, k, v) -> Cons((k, v), tail)"
      ~replacement:"    MapLeaf(_, k, v) -> tail";
    law_mutation "Map: entries that skip the buckets break the entries law and the fold law"
      ~module_file:"map.march"
      ~lemmas:[ "matching_bucket_hit"; "entries_match_get"; "fold_pairs_onto"; "fold_over_entries" ]
      ~target:"    Cons(pair, rest) -> Cons(pair, pairs_onto(rest, tail))"
      ~replacement:"    Cons(pair, rest) -> pairs_onto(rest, tail)";
    law_mutation "Map: entries that list the children backwards break the fold law"
      ~module_file:"map.march" ~lemmas:[ "entries_step_in"; "fold_children_entries"; "fold_over_entries" ]
      ~target:"    Cons(c, rest) -> node_entries(c, children_entries(rest, tail))"
      ~replacement:"    Cons(c, rest) -> children_entries(rest, node_entries(c, tail))";
    law_mutation "Map: a fold that skips the branches breaks the fold law"
      ~module_file:"map.march" ~lemmas:[ "fold_node_entries"; "fold_children_entries"; "fold_over_entries" ]
      ~target:"    MapBranch(_, children) -> fold_children(acc, children, f)"
      ~replacement:"    MapBranch(_, children) -> acc";
    law_mutation "Map: a merge that overwrites instead of combining breaks lookup after merge_with"
      ~module_file:"map.march" ~lemmas:[ "merge_go_cons"; "merge_go_hit"; "get_after_merge_with_present"; "get_after_merge_with" ]
      ~target:"      let new_val = merge_val(raw_get(acc, k, cmp), v, f)"
      ~replacement:"      let new_val = v";
    law_mutation "Map: a merge that inserts nothing breaks lookup after merge_with"
      ~module_file:"map.march"
      ~lemmas:[ "merge_go_cons"; "merge_go_miss"; "merge_go_hit"; "merge_go_wf"; "get_after_merge_with_absent";
                "get_after_merge_with_present"; "merge_with_keeps_well_formed" ]
      ~target:"      merge_go(rest, raw_insert(acc, k, new_val, cmp), f, cmp)"
      ~replacement:"      merge_go(rest, acc, f, cmp)";
    law_mutation "Map: a merge value that forgets the old value breaks the law of merge_val"
      ~module_file:"map.march" ~lemmas:[ "merge_val_both" ]
      ~target:"      let combine = f(existing)"
      ~replacement:"      let combine = f(new_v)";
    (* 2027-01-01: the algebra of merge_with, one key at a time
       (specs/progress/2027-01-01-merge-with-algebra.md). *)
    law_mutation "Map: a merge value that forgets the old value breaks commutativity and associativity"
      ~module_file:"map.march"
      ~lemmas:[ "merge_opt_commutes"; "merge_opt_associative"; "merge_with_commutes"; "merge_with_associative" ]
      ~target:"      let combine = f(existing)"
      ~replacement:"      let combine = f(new_v)";
    law_mutation "Map: a merge that removes each key of the second map breaks idempotence"
      ~module_file:"map.march" ~lemmas:[ "get_after_merge_with"; "merge_with_idempotent"; "merge_with_commutes" ]
      ~target:"      merge_go(rest, raw_insert(acc, k, new_val, cmp), f, cmp)"
      ~replacement:"      merge_go(rest, raw_remove(acc, k, cmp), f, cmp)";
    law_mutation "Map: a merge that overwrites instead of combining breaks the algebra laws"
      ~module_file:"map.march" ~lemmas:[ "merge_with_commutes"; "merge_with_idempotent"; "merge_with_associative" ]
      ~target:"      let new_val = merge_val(raw_get(acc, k, cmp), v, f)"
      ~replacement:"      let new_val = v";
    (* 2027-01-01: the laws of `merge_with` at String keys with `str_cmp`,
       and the merge laws of VectorClock and the CRDT counters built on them
       (specs/progress/2027-01-01-vector-clock-crdt-merge-laws.md). *)
    law_mutation "Map: a String order that is not strict breaks the str_cmp laws"
      ~module_file:"map.march" ~lemmas:[ "str_same_eq"; "str_merge_steps"; "str_get_after_merge_with" ]
      ~target:"  fn str_lt(a : String, b : String) : Bool do a < b end"
      ~replacement:"  fn str_lt(a : String, b : String) : Bool do a <= b end";
    law_mutation "VectorClock: a String order that is not strict breaks every merge law" ~rows_file:"vector_clock.march"
      ~module_file:"map.march"
      ~lemmas:[ "slot_after_merge"; "merge_keeps_well_formed"; "merge_commutes"; "merge_idempotent"; "merge_associative";
                "merge_dominates" ]
      ~target:"  fn str_lt(a : String, b : String) : Bool do a < b end"
      ~replacement:"  fn str_lt(a : String, b : String) : Bool do a <= b end";
    law_mutation "VectorClock: a merge that returns its first clock breaks commutativity and dominance"
      ~module_file:"vector_clock.march"
      ~lemmas:[ "slot_after_merge"; "merge_commutes"; "merge_takes_larger"; "merge_dominates" ]
      ~target:"      let merged = Map.merge_with(ma, mb, Math.max_of, Map.str_cmp)"
      ~replacement:"      let merged = ma";
    law_mutation "VectorClock: a join that keeps the smaller count breaks dominance" ~rows_file:"vector_clock.march"
      ~module_file:"math.march" ~lemmas:[ "join_value"; "merge_takes_larger"; "merge_dominates"; "merge_keeps_counts" ]
      ~target:"  fn max_of(a : Int) : Int -> Int do fn b -> max_int(a, b) end"
      ~replacement:"  fn max_of(a : Int) : Int -> Int do fn b -> min_int(a, b) end";
    law_mutation "VectorClock: a join that subtracts breaks commutativity, idempotence and associativity"
      ~rows_file:"vector_clock.march" ~module_file:"math.march"
      ~lemmas:[ "join_commutes"; "join_idempotent"; "join_associative"; "merge_commutes"; "merge_idempotent";
                "merge_associative" ]
      ~target:"  fn max_of(a : Int) : Int -> Int do fn b -> max_int(a, b) end"
      ~replacement:
        "  fn max_of(a : Int) : Int -> Int do fn b -> less_by(a, b) end\n  fn less_by(a : Int, b : Int) : Int do a - b end";
    law_mutation "CRDT: a join of count maps that returns the first map breaks its lookup and commutativity"
      ~module_file:"crdt.march" ~lemmas:[ "count_after_max_merge"; "max_merge_commutes" ]
      ~target:"    Map.merge_with(ma, mb, Math.max_of, Map.str_cmp)"
      ~replacement:"    ma";
    law_mutation "CRDT: a join that subtracts breaks the three laws of max_merge" ~rows_file:"crdt.march"
      ~module_file:"math.march" ~lemmas:[ "max_merge_commutes"; "max_merge_idempotent"; "max_merge_associative" ]
      ~target:"  fn max_of(a : Int) : Int -> Int do fn b -> max_int(a, b) end"
      ~replacement:
        "  fn max_of(a : Int) : Int -> Int do fn b -> less_by(a, b) end\n  fn less_by(a : Int, b : Int) : Int do a - b end";
    law_mutation "CRDT: a GCounter merge that ignores its second counter is not the join of the two maps"
      ~module_file:"crdt.march" ~lemmas:[ "pointwise_max" ]
      ~target:"        GCounter(CRDT.max_merge(ma, mb))"
      ~replacement:"        GCounter(CRDT.max_merge(ma, ma))";
    (* 2027-01-01: the clocks and count maps the API builds
       (specs/progress/2027-01-01-clock-and-counter-construction-laws.md). *)
    (* Under `<=` no string is equal to itself, so the inserted key is not
       found; the other two laws stay true (no two keys are ever equal).
       They break under an order that makes two different strings equal. *)
    law_mutation "Map: a String order that is not strict loses the inserted key"
      ~module_file:"map.march" ~lemmas:[ "str_get_after_insert" ]
      ~target:"  fn str_lt(a : String, b : String) : Bool do a < b end"
      ~replacement:"  fn str_lt(a : String, b : String) : Bool do a <= b end";
    law_mutation "Map: a String order that takes two strings of one length as equal breaks the laws of building a map"
      ~module_file:"map.march" ~lemmas:[ "str_eq_same"; "str_insert_keeps_well_formed"; "str_get_after_insert_other" ]
      ~target:"  fn str_lt(a : String, b : String) : Bool do a < b end"
      ~replacement:"  fn str_lt(a : String, b : String) : Bool do string_byte_length(a) < string_byte_length(b) end";
    law_mutation "Map: an empty map that is not the empty trie breaks its two laws"
      ~module_file:"map.march" ~lemmas:[ "raw_empty_is"; "str_empty_well_formed"; "str_get_empty" ]
      ~target:"  fn raw_empty() : Map(k, v) do"
      ~replacement:"  fn raw_empty() : Map(k, v) do\n    let _ = 0\n    HamtMap(MapBranch(1, Nil))\n  end\n  pfn raw_empty_was() : Map(k, v) do";
    law_mutation "VectorClock: a non-strict String order loses the count an increment or an advance wrote"
      ~rows_file:"vector_clock.march" ~module_file:"map.march" ~lemmas:[ "value_after_increment"; "value_after_advance" ]
      ~target:"  fn str_lt(a : String, b : String) : Bool do a < b end"
      ~replacement:"  fn str_lt(a : String, b : String) : Bool do a <= b end";
    law_mutation "VectorClock: an order that takes two actors as one breaks what increment and advance keep"
      ~rows_file:"vector_clock.march" ~module_file:"map.march"
      ~lemmas:[ "increment_keeps_well_formed"; "slot_after_increment_other"; "advance_keeps_well_formed";
                "slot_after_advance_other" ]
      ~target:"  fn str_lt(a : String, b : String) : Bool do a < b end"
      ~replacement:"  fn str_lt(a : String, b : String) : Bool do string_byte_length(a) < string_byte_length(b) end";
    law_mutation "VectorClock: a new clock that already has a slot breaks new_has_no_slot"
      ~module_file:"vector_clock.march" ~lemmas:[ "new_of_map"; "new_has_no_slot" ]
      ~target:"    VectorClock(Map.raw_empty())"
      ~replacement:"    VectorClock(Map.raw_insert(Map.raw_empty(), \"a\", -1, Map.str_cmp))";
    law_mutation "VectorClock: a get that reads a missing slot as 1 is not value_at"
      ~module_file:"vector_clock.march" ~lemmas:[ "get_of_map"; "get_reads_slot" ]
      ~target:"    VectorClock(m) -> Map.raw_get_or(m, actor_id, 0, Map.str_cmp)"
      ~replacement:"    VectorClock(m) -> Map.raw_get_or(m, actor_id, 1, Map.str_cmp)";
    law_mutation "VectorClock: an increment that counts down breaks its value and the non-negative counts"
      ~module_file:"vector_clock.march" ~lemmas:[ "value_after_increment"; "increment_keeps_counts" ]
      ~target:"      VectorClock(Map.raw_insert(m, actor_id, current + 1, Map.str_cmp))"
      ~replacement:"      VectorClock(Map.raw_insert(m, actor_id, current - 1, Map.str_cmp))";
    law_mutation "VectorClock: an increment that writes another actor's slot breaks the frame law"
      ~module_file:"vector_clock.march" ~lemmas:[ "value_after_increment"; "slot_after_increment_other" ]
      ~target:"      VectorClock(Map.raw_insert(m, actor_id, current + 1, Map.str_cmp))"
      ~replacement:"      VectorClock(Map.raw_insert(m, \"a\", current + 1, Map.str_cmp))";
    law_mutation "VectorClock: an advance that lowers a slot breaks its value and the non-negative counts"
      ~module_file:"vector_clock.march" ~lemmas:[ "value_after_advance"; "advance_keeps_counts" ]
      ~target:"      if ts > current do"
      ~replacement:"      if ts < current do";
    law_mutation "VectorClock: an advance that writes another actor's slot breaks the frame law"
      ~module_file:"vector_clock.march" ~lemmas:[ "value_after_advance"; "slot_after_advance_other" ]
      ~target:"        VectorClock(Map.raw_insert(m, actor_id, ts, Map.str_cmp))"
      ~replacement:"        VectorClock(Map.raw_insert(m, \"a\", ts, Map.str_cmp))";
    law_mutation "CRDT: a non-strict String order loses the count add_count wrote" ~rows_file:"crdt.march"
      ~module_file:"map.march" ~lemmas:[ "count_after_add" ]
      ~target:"  fn str_lt(a : String, b : String) : Bool do a < b end"
      ~replacement:"  fn str_lt(a : String, b : String) : Bool do a <= b end";
    law_mutation "CRDT: an order that takes two actors as one breaks what add_count keeps" ~rows_file:"crdt.march"
      ~module_file:"map.march" ~lemmas:[ "add_count_keeps_ok"; "count_after_add_other" ]
      ~target:"  fn str_lt(a : String, b : String) : Bool do a < b end"
      ~replacement:"  fn str_lt(a : String, b : String) : Bool do string_byte_length(a) < string_byte_length(b) end";
    law_mutation "CRDT: an add_count that subtracts breaks its value and the non-negative counts"
      ~module_file:"crdt.march" ~lemmas:[ "count_after_add"; "add_count_keeps_count_ok" ]
      ~target:"    Map.raw_insert(m, actor_id, Map.raw_get_or(m, actor_id, 0, Map.str_cmp) + n, Map.str_cmp)"
      ~replacement:"    Map.raw_insert(m, actor_id, Map.raw_get_or(m, actor_id, 0, Map.str_cmp) - n, Map.str_cmp)";
    law_mutation "CRDT: an add_count that forgets the other actors breaks the frame law"
      ~module_file:"crdt.march" ~lemmas:[ "count_after_add_other" ]
      ~target:"    Map.raw_insert(m, actor_id, Map.raw_get_or(m, actor_id, 0, Map.str_cmp) + n, Map.str_cmp)"
      ~replacement:"    Map.raw_insert(Map.raw_empty(), actor_id, Map.raw_get_or(m, actor_id, 0, Map.str_cmp) + n, Map.str_cmp)";
    law_mutation "CRDT: an empty map with a count in it breaks empty_counts" ~rows_file:"crdt.march"
      ~module_file:"map.march" ~lemmas:[ "empty_counts" ]
      ~target:"  fn raw_empty() : Map(k, v) do"
      ~replacement:"  fn raw_empty() : Map(k, v) do\n    let _ = 0\n    HamtMap(MapBranch(1, Nil))\n  end\n  pfn raw_empty_was() : Map(k, v) do";
    law_mutation "CRDT: a join that keeps the smaller count breaks max_merge_takes_larger" ~rows_file:"crdt.march"
      ~module_file:"math.march" ~lemmas:[ "max_merge_takes_larger" ]
      ~target:"  fn max_of(a : Int) : Int -> Int do fn b -> max_int(a, b) end"
      ~replacement:"  fn max_of(a : Int) : Int -> Int do fn b -> min_int(a, b) end";
    (* 2027-01-01: the counters' own laws, over `GCounter.T` and `PNCounter.T`,
       and the sum of a count map (specs/progress/2027-01-01-counter-laws.md). *)
    law_mutation "GCounter: a merge that ignores its second counter breaks its laws"
      ~module_file:"crdt.march" ~lemmas:[ "merge_counts"; "merge_commutes"; "merge_takes_larger" ]
      ~target:"        GCounter(CRDT.max_merge(ma, mb))"
      ~replacement:"        GCounter(CRDT.max_merge(ma, ma))";
    law_mutation "GCounter: an increment by two breaks its count and its value"
      ~module_file:"crdt.march"
      ~lemmas:[ "increment_counts"; "count_after_increment"; "value_after_increment"; "increment_commutes_with_merge" ]
      ~target:"      GCounter(m) -> GCounter(CRDT.add_count(m, actor_id, 1))"
      ~replacement:"      GCounter(m) -> GCounter(CRDT.add_count(m, actor_id, 2))";
    law_mutation "GCounter: an increment that counts nothing is lost in a merge"
      ~module_file:"crdt.march" ~lemmas:[ "count_after_increment"; "increment_survives_merge" ]
      ~target:"      GCounter(m) -> GCounter(CRDT.add_count(m, actor_id, 1))"
      ~replacement:"      GCounter(m) -> GCounter(CRDT.add_count(m, actor_id, 0))";
    law_mutation "GCounter: an add that takes a negative amount breaks the non-negative counts"
      ~module_file:"crdt.march" ~lemmas:[ "add_counts"; "add_keeps_count_ok"; "steps_keep_non_negative"; "value_after_add" ]
      ~target:"      if n < 0 do c"
      ~replacement:"      if n < 0 - 5 do c";
    law_mutation "GCounter: a new counter that already counts breaks new_is_empty and value_of_new"
      ~module_file:"crdt.march" ~lemmas:[ "new_counts"; "new_is_empty"; "value_of_new" ]
      ~target:"      GCounter(Map.raw_empty())"
      ~replacement:"      GCounter(Map.raw_insert(Map.raw_empty(), \"a\", 1, Map.str_cmp))";
    law_mutation "GCounter: a value that starts at one is not the sum of the counts"
      ~module_file:"crdt.march" ~lemmas:[ "value_is_total"; "value_of_new" ]
      ~target:"      GCounter(m) -> Map.fold(m, 0, Map.add_value)"
      ~replacement:"      GCounter(m) -> Map.fold(m, 1, Map.add_value)";
    law_mutation "PNCounter: a merge that joins the decrements with the other increments breaks its laws"
      ~module_file:"crdt.march" ~lemmas:[ "merge_parts"; "merge_takes_larger" ]
      ~target:"        PNCounter(CRDT.max_merge(pa, pb), CRDT.max_merge(na, nb))"
      ~replacement:"        PNCounter(CRDT.max_merge(pa, pb), CRDT.max_merge(na, pb))";
    law_mutation "PNCounter: a decrement that counts up breaks its parts and its value"
      ~module_file:"crdt.march" ~lemmas:[ "decrement_parts"; "decrement_keeps"; "count_after_decrement"; "value_after_step" ]
      ~target:"      PNCounter(pm, nm) -> PNCounter(pm, CRDT.add_count(nm, actor_id, 1))"
      ~replacement:"      PNCounter(pm, nm) -> PNCounter(CRDT.add_count(pm, actor_id, 1), nm)";
    law_mutation "PNCounter: a new counter with a decrement in it breaks new_is_empty and value_of_new"
      ~module_file:"crdt.march" ~lemmas:[ "new_parts"; "new_is_empty"; "value_of_new" ]
      ~target:"      PNCounter(Map.raw_empty(), Map.raw_empty())"
      ~replacement:"      PNCounter(Map.raw_empty(), Map.raw_insert(Map.raw_empty(), \"a\", 1, Map.str_cmp))";
    law_mutation "PNCounter: a value that adds the decrements is not the difference of the sums"
      ~module_file:"crdt.march" ~lemmas:[ "value_is_total"; "value_after_step" ]
      ~target:"      PNCounter(pm, nm) -> map_sum(pm) - map_sum(nm)"
      ~replacement:"      PNCounter(pm, nm) -> map_sum(pm) + map_sum(nm)";
    law_mutation "CRDT: an add_count that subtracts breaks the sum and the non-negative counts"
      ~module_file:"crdt.march" ~lemmas:[ "total_after_add"; "add_count_keeps_nonneg" ]
      ~target:"    Map.raw_insert(m, actor_id, Map.raw_get_or(m, actor_id, 0, Map.str_cmp) + n, Map.str_cmp)"
      ~replacement:"    Map.raw_insert(m, actor_id, Map.raw_get_or(m, actor_id, 0, Map.str_cmp) - n, Map.str_cmp)";
    law_mutation "Map: a join that keeps the smaller value can lower the sum"
      ~rows_file:"map.march" ~module_file:"math.march" ~lemmas:[ "max_val"; "max_merge_go"; "max_merge_total" ]
      ~target:"  fn max_of(a : Int) : Int -> Int do fn b -> max_int(a, b) end"
      ~replacement:"  fn max_of(a : Int) : Int -> Int do fn b -> min_int(a, b) end";
    law_mutation "CRDT: a join that keeps the smaller count breaks max_merge_total" ~rows_file:"crdt.march"
      ~module_file:"math.march" ~lemmas:[ "max_merge_total"; "value_after_merge" ]
      ~target:"  fn max_of(a : Int) : Int -> Int do fn b -> max_int(a, b) end"
      ~replacement:"  fn max_of(a : Int) : Int -> Int do fn b -> min_int(a, b) end";
    law_mutation "Map: a fold step that adds one more is not the sum of the values"
      ~module_file:"map.march" ~lemmas:[ "fold_pairs_total"; "fold_node_total"; "fold_add_value" ]
      ~target:"    sum + val"
      ~replacement:"    sum + val + 1";
    law_mutation "Map: a bucket insert that keeps the old entry breaks the sum after insert"
      ~module_file:"map.march" ~lemmas:[ "pairs_total_insert"; "insert_total"; "total_after_insert" ]
      ~target:"      if cmp_eq(cmp, k, key) do Cons((key, val), rest)"
      ~replacement:"      if cmp_eq(cmp, k, key) do Cons((key, val), Cons(pair, rest))";
    law_mutation "Map: a merge that overwrites can lower the sum"
      ~module_file:"map.march" ~lemmas:[ "max_merge_go"; "max_merge_total" ]
      ~target:"      let new_val = merge_val(raw_get(acc, k, cmp), v, f)"
      ~replacement:"      let new_val = v";
    law_mutation "Map: a sum that skips a bucket's values is not what fold computes"
      ~module_file:"map.march" ~lemmas:[ "pairs_total_cons"; "fold_pairs_total"; "pairs_total_insert" ]
      ~target:"      val + pairs_total(rest)"
      ~replacement:"      pairs_total(rest)";
    law_mutation "Map: a bucket check that lets minus one through does not bound what a lookup finds"
      ~module_file:"map.march" ~lemmas:[ "pairs_nonneg_cons"; "find_nonneg"; "get_values_nonneg" ]
      ~target:"      val >= 0 && pairs_nonneg(rest)"
      ~replacement:"      val >= 0 - 1 && pairs_nonneg(rest)";
    law_mutation "Hamt: a replace that keeps the old element breaks the sum over the list"
      ~module_file:"hamt.march" ~lemmas:[ "total_replace_at_go"; "total_replace_at" ]
      ~target:"      if i == 0 do rev_onto(acc, Cons(elem, t))"
      ~replacement:"      if i == 0 do rev_onto(acc, Cons(elem, Cons(h, t)))";
    law_mutation "Hamt: an insert that drops the element breaks the sum over the list"
      ~module_file:"hamt.march" ~lemmas:[ "total_insert_at_go"; "total_insert_at" ]
      ~target:"    if i == 0 do rev_onto(acc, Cons(elem, xs))"
      ~replacement:"    if i == 0 do rev_onto(acc, xs)";
    law_mutation "Hamt: a reversal that drops elements breaks the sum and the all-elements laws"
      ~module_file:"hamt.march"
      ~lemmas:[ "total_rev_onto"; "all_rev_onto"; "all_replace_at_go"; "all_replace_at"; "all_insert_at_go"; "all_insert_at" ]
      ~target:"    Cons(h, t) -> rev_onto(t, Cons(h, ys))"
      ~replacement:"    Cons(h, t) -> rev_onto(t, ys)";
    (* 2027-01-01: the order `LWWRegister.merge` keeps the later write in
       (specs/progress/2027-01-01-lww-register-laws.md). *)
    law_mutation "LWWRegister: an order in which the smaller clock sum is later loses a write made on top"
      ~module_file:"crdt.march" ~lemmas:[ "set_wins" ]
      ~target:"        if sa != sb do sa > sb"
      ~replacement:"        if sa != sb do sa < sb";
    (* `merge_by_commutes` stays true under this one: two writes that differ
       in text are still ordered one way.  The key mutation below breaks it. *)
    law_mutation "LWWRegister: a tie-break that is not strict makes a write later than itself"
      ~module_file:"crdt.march" ~lemmas:[ "later_asymmetric"; "later_or_tied"; "merge_by_tied" ]
      ~target:"          else text(va) > text(vb) end"
      ~replacement:"          else text(va) >= text(vb) end";
    law_mutation "LWWRegister: two keys that each count as later break the order and the merge laws"
      ~module_file:"crdt.march"
      ~lemmas:[ "later_asymmetric"; "later_transitive"; "merge_by_commutes"; "merge_by_associative" ]
      ~target:"          if ka != kb do ka > kb"
      ~replacement:"          if ka != kb do true";
    law_mutation "LWWRegister: a merge that keeps the earlier write breaks what it picks"
      ~module_file:"crdt.march" ~lemmas:[ "merge_by_picks"; "merge_by_tied"; "set_wins" ]
      ~target:"      if later_by(b, a, weigh, key, text) do b else a end"
      ~replacement:"      if later_by(b, a, weigh, key, text) do a else b end";
    law_mutation "LWWRegister: a merge that swaps its arguments is not merge_by of them"
      ~module_file:"crdt.march" ~lemmas:[ "merge_is_merge_by" ]
      ~target:"      merge_by(a, b, VectorClock.sum, clock_key, text_of)"
      ~replacement:"      merge_by(b, a, VectorClock.sum, clock_key, text_of)";
    law_mutation "LWWRegister: in merge_ord, two keys that each count as later make the two orders read different values"
      ~module_file:"crdt.march" ~lemmas:[ "merge_ord_by_commutes_in_get"; "merge_ord_by_commutes_in_clock" ]
      ~target:"          if ja != jb do ja > jb"
      ~replacement:"          if ja != jb do true";
    law_mutation "LWWRegister: a merge_ord that keeps the earlier write breaks what it picks"
      ~module_file:"crdt.march" ~lemmas:[ "merge_ord_by_picks" ]
      ~target:"      if later_ord_by(b, a, weigh, key, above) do b else a end"
      ~replacement:"      if later_ord_by(b, a, weigh, key, above) do a else b end";
    law_mutation "LWWRegister: a merge_ord that resets the clock it keeps is not idempotent"
      ~module_file:"crdt.march" ~lemmas:[ "merge_ord_by_idempotent" ]
      ~target:"      if later_ord_by(b, a, weigh, key, above) do b else a end"
      ~replacement:"      if later_ord_by(b, a, weigh, key, above) do b else LWWRegister(get(a), VectorClock.new()) end";
    law_mutation "VectorClock: a sum that starts at one is not the sum of the counts"
      ~module_file:"vector_clock.march" ~lemmas:[ "sum_is_total"; "sum_of_new" ]
      ~target:"    VectorClock(m) -> Map.fold(m, 0, Map.add_value)"
      ~replacement:"    VectorClock(m) -> Map.fold(m, 1, Map.add_value)";
    law_mutation "VectorClock: an increment that counts down lowers the sum"
      ~module_file:"vector_clock.march" ~lemmas:[ "sum_after_increment" ]
      ~target:"      VectorClock(Map.raw_insert(m, actor_id, current + 1, Map.str_cmp))"
      ~replacement:"      VectorClock(Map.raw_insert(m, actor_id, current - 1, Map.str_cmp))";
    law_mutation "LWWRegister: with an increment that counts down, a write on top does not win" ~rows_file:"crdt.march"
      ~module_file:"vector_clock.march" ~lemmas:[ "set_wins" ]
      ~target:"      VectorClock(Map.raw_insert(m, actor_id, current + 1, Map.str_cmp))"
      ~replacement:"      VectorClock(Map.raw_insert(m, actor_id, current - 1, Map.str_cmp))";
    (* 2027-01-01: `ORSet.merge`, one key at a time
       (specs/progress/2027-01-01-orset-merge-laws.md). *)
    law_mutation "ORSet: live tags that keep a tombstoned tag break the live-tag laws"
      ~module_file:"crdt.march" ~lemmas:[ "live_go_cons"; "live_go_empty"; "live_tags_empty" ]
      ~target:"        if has_tag(seen, t, cmp) || has_tag(dead, t, cmp) do"
      ~replacement:"        if has_tag(seen, t, cmp) do";
    law_mutation "ORSet: a join that drops the second side's tags loses an add in the merge"
      ~module_file:"crdt.march" ~lemmas:[ "join_entry_kept"; "join_found_tags"; "tags_after_merge"; "unseen_tag_survives" ]
      ~target:"      (Kept(elem, ta), Kept(_, tb)) -> Kept(elem, List.append(ta, tb))"
      ~replacement:"      (Kept(elem, ta), Kept(_, _)) -> Kept(elem, ta)";
    law_mutation "ORSet: a merge that keeps only the first side's tombstones does not commute"
      ~module_file:"crdt.march" ~lemmas:[ "merge_parts"; "buried_after_merge"; "merge_commutes" ]
      ~target:"        let dead = Map.merge_with(da, db, CRDT.keep_first, Map.str_cmp)"
      ~replacement:"        let dead = da";
    law_mutation "ORSet: a rebuild that stores an entry with no live tag is not the loop the laws read"
      ~module_file:"crdt.march" ~lemmas:[ "rebuild_cons"; "rebuild_hit" ]
      ~target:"        if List.is_empty(ts) do rebuild(rest, acc, dead, cmp)"
      ~replacement:"        if false do rebuild(rest, acc, dead, cmp)";
    law_mutation "ORSet: a join loop that overwrites instead of joining loses the first side's tags"
      ~module_file:"crdt.march" ~lemmas:[ "join_cons"; "join_hit"; "tags_after_merge" ]
      ~target:"        join_go(rest, Map.raw_insert(acc, k, join_found(Map.raw_get(acc, k, cmp), vb), cmp), cmp)"
      ~replacement:"        join_go(rest, Map.raw_insert(acc, k, vb, cmp), cmp)";
    law_mutation "ORSet: a new set with a tombstone in it is not empty"
      ~module_file:"crdt.march" ~lemmas:[ "new_parts"; "new_is_empty" ]
      ~target:"      ORSet(Map.raw_empty(), Map.raw_empty())"
      ~replacement:"      ORSet(Map.raw_empty(), Map.raw_insert(Map.raw_empty(), \"t\", true, Map.str_cmp))";
    law_mutation "ORSet: a merge that keeps only the second side's tombstones does not commute"
      ~module_file:"crdt.march" ~lemmas:[ "alive_either_order"; "merge_commutes" ]
      ~target:"        let dead = Map.merge_with(da, db, CRDT.keep_first, Map.str_cmp)"
      ~replacement:"        let dead = db";
    law_mutation "ORSet: a remove that tombstones nothing breaks what it buries"
      ~module_file:"crdt.march" ~lemmas:[ "bury_cons"; "bury_has"; "buried_after_remove" ]
      ~target:"      Cons(t, rest) -> bury(rest, Map.raw_insert(dead, t, true, cmp), cmp)"
      ~replacement:"      Cons(_, rest) -> bury(rest, dead, cmp)";
    law_mutation "ORSet: a remove that leaves the key in the map does not remove it"
      ~module_file:"crdt.march" ~lemmas:[ "remove_parts"; "gone_after_remove" ]
      ~target:"        Some(entry) -> ORSet(Map.raw_remove(m, k, Map.str_cmp), bury(entry_tags(entry), dead, Map.str_cmp))"
      ~replacement:"        Some(entry) -> ORSet(m, bury(entry_tags(entry), dead, Map.str_cmp))";
    law_mutation "ORSet: an add that drops its tag does not put the key in the set"
      ~module_file:"crdt.march" ~lemmas:[ "add_parts"; "holds_after_add" ]
      ~target:"        let tags = live_tags(Cons(tag, found_tags(Map.raw_get(m, k, Map.str_cmp))), dead, Map.str_cmp)"
      ~replacement:"        let tags = live_tags(found_tags(Map.raw_get(m, k, Map.str_cmp)), dead, Map.str_cmp)";
    law_mutation "ORSet: a contains that answers the opposite is not holds"
      ~module_file:"crdt.march" ~lemmas:[ "holds_key_of"; "holds_key_is_holds" ]
      ~target:"      ORSet(m, _) -> not(List.is_empty(found_tags(Map.raw_get(m, k, Map.str_cmp))))"
      ~replacement:"      ORSet(m, _) -> List.is_empty(found_tags(Map.raw_get(m, k, Map.str_cmp)))";
    law_mutation "Map: a String order that is not strict breaks what an entry matches"
      ~module_file:"map.march" ~lemmas:[ "str_matching_cons" ]
      ~target:"  fn str_lt(a : String, b : String) : Bool do a < b end"
      ~replacement:"  fn str_lt(a : String, b : String) : Bool do a <= b end";
    law_mutation "Map: an order that takes two strings of one length as equal breaks the entries a key matches"
      ~module_file:"map.march" ~lemmas:[ "str_matching_cons"; "str_entries_match_get" ]
      ~target:"  fn str_lt(a : String, b : String) : Bool do a < b end"
      ~replacement:"  fn str_lt(a : String, b : String) : Bool do string_byte_length(a) < string_byte_length(b) end";
    (* Actors and topology: the membership merge order, the tombstone stamp
       join, the settle rule, supervisor child lookup, the load wire form. *)
    order_mutation "Membership: an older creation that wins breaks restart_outranks"
      ~module_file:"membership.march" ~lemma:"restart_outranks"
      ~target:"      if b.creation > a.creation do 1 else -1 end"
      ~replacement:"      if b.creation > a.creation do -1 else 1 end";
    order_mutation "Membership: Suspect ranked level with Alive breaks severity_breaks_ties"
      ~module_file:"membership.march" ~lemma:"severity_breaks_ties"
      ~target:"      Suspect -> 1"
      ~replacement:"      Suspect -> 0";
    order_mutation "GlobalRegistry: a stamp that takes the later time breaks earliest_stamp_never_later"
      ~module_file:"global_registry.march" ~lemma:"earliest_stamp_never_later"
      ~target:"    if a == 0 do b else if b == 0 do a else if a < b do a else b end end end"
      ~replacement:"    if a == 0 do b else if b == 0 do a else if a < b do b else a end end end";
    order_mutation "GlobalRegistry: a stamp that an unstamped copy clears breaks earliest_stamp_unstamped"
      ~module_file:"global_registry.march" ~lemma:"earliest_stamp_unstamped"
      ~target:"    if a == 0 do b else if b == 0 do a else if a < b do a else b end end end"
      ~replacement:"    if a == 0 do b else if b == 0 do 0 else if a < b do a else b end end end";
    order_mutation "Topology: a rejoined node that opens while peers fill the role breaks may_open_waits_after_rejoin"
      ~module_file:"topology.march" ~lemma:"may_open_waits_after_rejoin"
      ~target:"        Some(t) -> if now - t < settle_ms do others < count_of(p) else true end"
      ~replacement:"        Some(t) -> if now - t < settle_ms do others <= count_of(p) else true end";
    order_mutation "Topology: an unsynced node that opens at once breaks may_open_waits_for_sync"
      ~module_file:"topology.march" ~lemma:"may_open_waits_for_sync"
      ~target:"    else if not(synced) && now - started < settle_ms do false"
      ~replacement:"    else if not(synced) && now - started > settle_ms do false";
    order_mutation "DistSupervisor: an index that does not advance breaks find_child_go_in_range"
      ~module_file:"dist_supervisor.march" ~lemma:"find_child_go_in_range"
      ~target:"          find_child_by_ref_go(rest, ref, idx + 1)"
      ~replacement:"          find_child_by_ref_go(rest, ref, idx - 1)";
    order_mutation "ClusterLoad: decoding a field from the wrong position breaks wire_keeps_scores"
      ~module_file:"cluster_load.march" ~lemma:"wire_keeps_scores"
      ~target:"    let cc = nth_or(xs, 0, 0)"
      ~replacement:"    let cc = nth_or(xs, 1, 0)" ]

(* 2026-12-31: `string_byte_at` in the reflected logic.  It is an
   uninterpreted function of the string and the index
   (Reflect_state.byte_sym); each application gets the range -1..255 and
   "-1 exactly outside the string".  The first list must prove; the second
   states things that are false of some string and must not.  The facts reach
   a lemma and not the termination check, so a walk that stops at the first
   -1 still needs its index compared with the length. *)
let string_byte_src =
  {|mod StrByte do
  fn byte(s : String, i : Int) : Int do string_byte_at(s, i) end
  @[decreases(len(s) - i)]
  fn count_from(s : String, i : Int) : Int do
    if i < 0 || i >= string_byte_length(s) do 0 else 1 + count_from(s, i + 1) end
  end
  @[lemma]
  fn in_range(s : String, i : Int) : {Unit | byte(s, i) >= 0 - 1 && byte(s, i) <= 255} do () end
  @[lemma]
  fn inside_is_a_byte(s : String, i : Int) : {Unit | i < 0 || i >= len(s) || byte(s, i) >= 0} do () end
  @[lemma]
  fn outside_is_minus_one(s : String, i : Int) : {Unit | (i >= 0 && i < len(s)) || byte(s, i) == 0 - 1} do () end
  @[lemma]
  fn a_byte_is_inside(s : String, i : Int) : {Unit | byte(s, i) < 0 || (i >= 0 && i < len(s))} do () end
  @[lemma]
  fn same_arguments(s : String, t : String, i : Int, j : Int) : {Unit | s != t || i != j || byte(s, i) == byte(t, j)} do () end
  @[lemma]
  fn empty_has_none(s : String, i : Int) : {Unit | len(s) != 0 || byte(s, i) == 0 - 1} do () end
  @[lemma]
  fn count_is_rest(s : String, i : {Int | _ >= 0}) : {Unit | i > len(s) || count_from(s, i) == len(s) - i} do
    if i >= string_byte_length(s) do () else count_is_rest(s, i + 1) end
  end
  @[lemma]
  fn false_always_a_byte(s : String, i : Int) : {Unit | byte(s, i) >= 0} do () end
  @[lemma]
  fn false_never_a_byte(s : String, i : Int) : {Unit | byte(s, i) < 0} do () end
  @[lemma]
  fn false_ascii_only(s : String, i : Int) : {Unit | byte(s, i) <= 127} do () end
  @[lemma]
  fn false_all_strings_agree(s : String, t : String, i : Int) : {Unit | byte(s, i) == byte(t, i)} do () end
  @[lemma]
  fn false_all_indices_agree(s : String, i : Int, j : Int) : {Unit | byte(s, i) == byte(s, j)} do () end
  @[lemma]
  fn false_equal_length_equal_bytes(s : String, t : String, i : Int) : {Unit | len(s) != len(t) || byte(s, i) == byte(t, i)} do () end
  @[lemma]
  fn false_first_byte_exists(s : String) : {Unit | byte(s, 0) >= 0} do () end
  @[lemma]
  fn false_literal_byte() : {Unit | byte("a", 0) == 98} do () end
end
|}

let proved_in out name =
  List.exists
    (fun l ->
      match String.split_on_char '\t' l with
      | "proved" :: "user" :: _ :: "postcondition" :: c :: _ -> c = name
      | _ -> false)
    (lines out)

(* A call of `certified` in stdlib/html.march: (verdict, line) of each
   precondition row.  `Html.escape` returns through it, so each row is the
   checker's proof that one result of `escape` is the escape of its input. *)
let certificate_rows out =
  List.filter_map
    (fun l ->
      match String.split_on_char '\t' l with
      | v :: "stdlib" :: loc :: rest when contains loc "html.march" && List.mem "certified" rest -> Some (v, loc)
      | _ -> None)
    (lines out)

let probe = "mod Probe do\n  fn value() : Int do 0 end\nend\n"

let html_escape_tests =
  [ gated "string_byte_at: byte laws prove, false statements do not" (fun () ->
        let out = run string_byte_src in
        List.iter
          (fun n -> if not (proved_in out n) then Alcotest.failf "%s should prove:\n%s" n out)
          [ "in_range"; "inside_is_a_byte"; "outside_is_minus_one"; "a_byte_is_inside"; "same_arguments";
            "empty_has_none"; "count_is_rest" ];
        List.iter
          (fun n -> if proved_in out n then Alcotest.failf "%s is false and must not prove:\n%s" n out)
          [ "false_always_a_byte"; "false_never_a_byte"; "false_ascii_only"; "false_all_strings_agree";
            "false_all_indices_agree"; "false_equal_length_equal_bytes"; "false_first_byte_exists";
            "false_literal_byte" ]);
    gated "Html.escape: both checked results carry a proved certificate" (fun () ->
        let out = run probe in
        let rows = certificate_rows out in
        if List.length rows <> 2 then
          Alcotest.failf "expected the two `certified` calls of Html.escape, got %d:\n%s" (List.length rows) out;
        List.iter
          (fun (v, loc) -> if v <> "proved" then Alcotest.failf "certificate at %s is %s, not proved:\n%s" loc v out)
          rows);
    gated "Html.escape: a result returned without the check has no certificate" (fun () ->
        with_stdlib_mutation ~module_file:"html.march"
          ~target:"    if escapes_at(attr, s, 0, o, 0) do certified(attr, s, o)"
          ~replacement:"    if string_byte_length(o) >= 0 do certified(attr, s, o)"
          (fun env ->
            let out = run ~env probe in
            if not (List.exists (fun (v, _) -> v <> "proved") (certificate_rows out)) then
              Alcotest.failf "the unchecked result still has a certificate:\n%s" out));
    gated "Html.escape: a fast path that misses a byte has no certificate" (fun () ->
        with_stdlib_mutation ~module_file:"html.march"
          ~target:"    else if esc_width(attr, string_byte_at(s, i)) == 1 do clean_from(attr, s, i + 1)"
          ~replacement:"    else if string_byte_at(s, i) != 38 do clean_from(attr, s, i + 1)"
          (fun env ->
            let out = run ~env probe in
            if not (List.exists (fun (v, _) -> v <> "proved") (certificate_rows out)) then
              Alcotest.failf "the wrong fast path still has a certificate:\n%s" out));
    order_mutation "Html.escape: a checker that accepts `&gt;` for `<` breaks escapes_sound"
      ~module_file:"html.march" ~lemma:"escapes_sound"
      ~target:"    else if b == 60 do at4(o, j, 38, 108, 116, 59)"
      ~replacement:"    else if b == 60 do at4(o, j, 38, 103, 116, 59)";
    order_mutation "Html.escape: a checker that accepts a byte that does not match breaks escapes_sound"
      ~module_file:"html.march" ~lemma:"escapes_sound"
      ~target:"      if esc_here(attr, b, o, j) do escapes_at(attr, s, i + 1, o, j + esc_width(attr, b)) else false end"
      ~replacement:"      if esc_here(attr, b, o, j) do escapes_at(attr, s, i + 1, o, j + esc_width(attr, b)) else true end";
    order_mutation "Html.escape: an apostrophe left alone breaks esc_has_no_markup"
      ~module_file:"html.march" ~lemma:"esc_has_no_markup"
      ~target:"    else if b == 39 do Cons(38, Cons(35, Cons(51, Cons(57, Cons(59, rest)))))"
      ~replacement:"    else if b == 39 do Cons(39, rest)";
    order_mutation "Html.escape: a backtick left alone in an attribute value breaks esc_in_grammar"
      ~module_file:"html.march" ~lemma:"esc_in_grammar"
      ~target:"    else if attr && b == 96 do Cons(38, Cons(35, Cons(57, Cons(54, Cons(59, rest)))))"
      ~replacement:"    else if attr && b == 96 do Cons(96, rest)";
    order_mutation "Html.escape: `<` and `>` escaped to the same text breaks esc_round_trip"
      ~module_file:"html.march" ~lemma:"esc_round_trip"
      ~target:"    else if b == 62 do Cons(38, Cons(103, Cons(116, Cons(59, rest))))"
      ~replacement:"    else if b == 62 do Cons(38, Cons(108, Cons(116, Cons(59, rest))))";
    order_mutation "Html.escape: a fallback that reads the wrong byte breaks esc_back_is_esc"
      ~module_file:"html.march" ~lemma:"esc_back_is_esc"
      ~target:"    if i < 0 do acc else esc_back(attr, s, i - 1, esc_cons(attr, string_byte_at(s, i), acc)) end"
      ~replacement:"    if i < 0 do acc else esc_back(attr, s, i - 1, esc_cons(attr, string_byte_at(s, 0), acc)) end";
    order_mutation "Html.escape: a wrong width for `&quot;` breaks escapes_complete"
      ~module_file:"html.march" ~lemma:"escapes_complete"
      ~target:"    else if b == 34 do 6"
      ~replacement:"    else if b == 34 do 5";
    order_mutation "URL escaping: lower-case hex digits break pct_in_grammar"
      ~module_file:"html.march" ~lemma:"pct_in_grammar"
      ~target:"  pfn hex_char(d : Int) : Int do if d < 10 do 48 + d else 55 + d end end"
      ~replacement:"  pfn hex_char(d : Int) : Int do if d < 10 do 48 + d else 87 + d end end";
    order_mutation "URL escaping: the low digit written twice breaks pct_round_trip"
      ~module_file:"html.march" ~lemma:"pct_round_trip"
      ~target:"  pfn nib_hi(b : Int) : Int do b / 16 end"
      ~replacement:"  pfn nib_hi(b : Int) : Int do b % 16 end";
    order_mutation "URL escaping: a checker that lets a reserved byte through breaks pct_escapes_sound"
      ~module_file:"html.march" ~lemma:"pct_escapes_sound"
      ~target:"    if url_unreserved(b) do string_byte_at(o, j) == b"
      ~replacement:"    if b != 37 do string_byte_at(o, j) == b";
    order_mutation "URL escaping: a path that keeps a run of dots breaks path_is_no_dot_segment"
      ~module_file:"html.march" ~lemma:"path_is_no_dot_segment"
      ~target:"    if dot_segment(xs) do dot_replacement() else pct_bytes(xs) end"
      ~replacement:"    pct_bytes(xs)";
    order_mutation "URL scheme: a test that does not skip a tab breaks allowed_url_has_allowed_scheme"
      ~module_file:"html.march" ~lemma:"allowed_url_has_allowed_scheme"
      ~target:"      if c <= 32 || c == 127 do scheme_ok(r, t, n)"
      ~replacement:"      if c == 32 || c == 127 do scheme_ok(r, t, n)";
    order_mutation "URL scheme: a case-sensitive test breaks allowed_url_has_allowed_scheme"
      ~module_file:"html.march" ~lemma:"allowed_url_has_allowed_scheme"
      ~target:"      else scheme_ok(r, trie_step(t, ascii_lower(c)), n + 1) end end end end end"
      ~replacement:"      else scheme_ok(r, trie_step(t, c), n + 1) end end end end end";
    order_mutation "URL scheme: a name outside the list allowed breaks allowed_url_has_allowed_scheme"
      ~module_file:"html.march" ~lemma:"allowed_url_has_allowed_scheme"
      ~target:"  pfn trie_allowed(t : Int) : Bool do t == 4 || t == 5 || t == 11 || t == 14 || t == 17 end"
      ~replacement:"  pfn trie_allowed(t : Int) : Bool do t == 4 || t == 5 || t == 11 || t == 14 || t == 17 || t == 99 end" ]

(* 2026-12-31: the JS and CSS escapers of the `~H` sigil, specified in
   stdlib/html.march ("JS contexts", "CSS contexts").  Each mutant is a slip
   in the specification or in the checker that the test program runs
   (test/native/h_escape_proved_spec.march), and must break a law. *)
let js_css_escape_tests =
  [ order_mutation "JS string: an apostrophe left raw breaks js_has_no_unsafe_byte"
      ~module_file:"html.march" ~lemma:"js_has_no_unsafe_byte"
      ~target:"  pfn js_hex_byte(b : Int) : Bool do b < 32 || b == 34 || b == 39 || b == 38 end"
      ~replacement:"  pfn js_hex_byte(b : Int) : Bool do b < 32 || b == 34 || b == 38 end";
    order_mutation "JS string: U+2029 left raw breaks js_has_no_unsafe_byte"
      ~module_file:"html.march" ~lemma:"js_has_no_unsafe_byte"
      ~target:"    Cons(d, _) -> if d == 168 || d == 169 do d else 0 end"
      ~replacement:"    Cons(d, _) -> if d == 168 do d else 0 end";
    order_mutation "JS string: a carriage return and a line feed escaped to the same text break js_round_trip"
      ~module_file:"html.march" ~lemma:"js_round_trip"
      ~target:"    else if b == 13 do Cons(92, Cons(114, rest))"
      ~replacement:"    else if b == 13 do Cons(92, Cons(110, rest))";
    order_mutation "JS string: a checker that accepts `\\u2028` for U+2029 breaks js_escapes_sound"
      ~module_file:"html.march" ~lemma:"js_escapes_sound"
      ~target:"    at4(o, j, 92, 117, 50, 48) && at2(o, j + 4, 50, d - 112)"
      ~replacement:"    at4(o, j, 92, 117, 50, 48) && at2(o, j + 4, 50, 56)";
    order_mutation "JS expression: a checker that does not ask for the closing apostrophe breaks js_expr_accepts_sound"
      ~module_file:"html.march" ~lemma:"js_expr_accepts_sound"
      ~target:"      (if quoted do string_byte_at(o, j) == 39 && j + 1 == string_byte_length(o) else j == string_byte_length(o) end)"
      ~replacement:"      (if quoted do j + 1 == string_byte_length(o) else j == string_byte_length(o) end)";
    order_mutation "JS expression: a checker that accepts a double quote in front breaks js_expr_accepts_sound"
      ~module_file:"html.march" ~lemma:"js_expr_accepts_sound"
      ~target:"    string_byte_at(o, 0) == 39 && js_escapes_at(true, s, 0, o, 1)"
      ~replacement:"    string_byte_at(o, 0) == 34 && js_escapes_at(true, s, 0, o, 1)";
    order_mutation "CSS: an escape with no closing space breaks cssx_in_grammar"
      ~module_file:"html.march" ~lemma:"cssx_in_grammar"
      ~target:"    else Cons(92, Cons(hex_hi(b), Cons(hex_lo(b), Cons(32, rest)))) end"
      ~replacement:"    else Cons(92, Cons(hex_hi(b), Cons(hex_lo(b), rest))) end";
    order_mutation "CSS: a value returned unescaped whatever its shape breaks css_bytes_are_safe"
      ~module_file:"html.march" ~lemma:"css_bytes_are_safe"
      ~target:"    if css_shape(decl, xs, 0, Nil) do xs else cssx_bytes(decl, xs) end"
      ~replacement:"    xs";
    order_mutation "CSS value: a strict checker that keeps `:` and `;` breaks cssx_escapes_sound"
      ~module_file:"html.march" ~lemma:"cssx_escapes_sound"
      ~target:"    if css_plain(decl, b) do string_byte_at(o, j) == b"
      ~replacement:"    if css_plain(true, b) do string_byte_at(o, j) == b";
    order_mutation "CSS: a shape walk that lets a `)` with no `(` through breaks css_shape_walk_is_model"
      ~module_file:"html.march" ~lemma:"css_shape_walk_is_model"
      ~target:"      else if c == 41 do (if depth == 0 do false else css_shape_from(decl, s, i + 1, depth - 1, Nil) end)"
      ~replacement:"      else if c == 41 do (if depth == 0 do true else css_shape_from(decl, s, i + 1, depth - 1, Nil) end)";
    order_mutation "CSS: a shape walk that compares function names case-sensitively breaks css_shape_walk_is_model"
      ~module_file:"html.march" ~lemma:"css_shape_walk_is_model"
      ~target:"      if css_ident(c) do css_shape_from(decl, s, i + 1, depth, Cons(ascii_lower(c), acc))"
      ~replacement:"      if css_ident(c) do css_shape_from(decl, s, i + 1, depth, Cons(c, acc))";
    order_mutation "CSS declaration list: a checker that escapes it as a value breaks css_accepts_sound"
      ~module_file:"html.march" ~lemma:"css_accepts_sound"
      ~target:"    if css_shape_from(decl, s, 0, 0, Nil) do o == s else cssx_escapes_at(decl, s, 0, o, 0) end"
      ~replacement:"    if css_shape_from(decl, s, 0, 0, Nil) do o == s else cssx_escapes_at(false, s, 0, o, 0) end";
    order_mutation "CSS declaration list: a shape that refuses `:` and `;` breaks css_shape_walk_is_model"
      ~module_file:"html.march" ~lemma:"css_shape_walk_is_model"
      ~target:"      else if css_plain(decl, c) do css_shape(decl, r, depth, Nil)"
      ~replacement:"      else if css_plain(false, c) do css_shape(decl, r, depth, Nil)";
    order_mutation "CSS url: a `)` kept breaks cu_bytes_are_safe"
      ~module_file:"html.march" ~lemma:"cu_bytes_are_safe"
      ~target:"    if css_url_safe(b) do Cons(b, rest) else Cons(37, Cons(hex_hi(b), Cons(hex_lo(b), rest))) end"
      ~replacement:"    if css_url_safe(b) || b == 41 do Cons(b, rest) else Cons(37, Cons(hex_hi(b), Cons(hex_lo(b), rest))) end";
    order_mutation "CSS url: the low hex digit written twice breaks cu_same_url"
      ~module_file:"html.march" ~lemma:"cu_same_url"
      ~target:"    if css_url_safe(b) do Cons(b, rest) else Cons(37, Cons(hex_hi(b), Cons(hex_lo(b), rest))) end"
      ~replacement:"    if css_url_safe(b) do Cons(b, rest) else Cons(37, Cons(hex_lo(b), Cons(hex_lo(b), rest))) end";
    order_mutation "CSS url: a checker that skips the scheme test breaks css_url_accepts_sound"
      ~module_file:"html.march" ~lemma:"css_url_accepts_sound"
      ~target:"    if scheme_ok_from(s, 0, 0, 0) do cu_escapes_at(s, 0, o, 0) else is_unsafe_url_replacement(o) end"
      ~replacement:"    if string_byte_length(s) >= 0 do cu_escapes_at(s, 0, o, 0) else is_unsafe_url_replacement(o) end" ]

(* 2026-12-24: string order in the reflected logic.  `<`, `<=`, `>`, `>=` at
   String inside a reflected function compare an uninterpreted Int key
   (Reflect_state.key_sym).  The first list must prove; the second states
   things that are false of byte-wise string order and must not. *)
let string_order_src =
  {|mod StrOrd do
  type P = { addr : String, tag : String, n : Int }
  fn wins(b : P, a : P) : Bool do
    if b.n != a.n do b.n > a.n
    else if b.addr != a.addr do b.addr > a.addr
    else b.tag >= a.tag end end
  end
  fn smax(a : String, b : String) : String do if a >= b do a else b end end
  fn lt(a : String, b : String) : Bool do a < b end
  fn le(a : String, b : String) : Bool do a <= b end
  @[lemma]
  fn lt_irreflexive(a : String) : {Unit | !lt(a, a)} do () end
  @[lemma]
  fn lt_transitive(a : String, b : String, c : String) : {Unit | !lt(a, b) || !lt(b, c) || lt(a, c)} do () end
  @[lemma]
  fn trichotomy(a : String, b : String) : {Unit | lt(a, b) || a == b || lt(b, a)} do () end
  @[lemma]
  fn le_antisymmetric(a : String, b : String) : {Unit | !le(a, b) || !le(b, a) || a == b} do () end
  @[lemma]
  fn literals() : {Unit | lt("a", "b") && lt("a", "ab") && lt("", "a") && !lt("b", "a") && lt("Z", "a") && lt("ab", "b")} do () end
  @[lemma]
  fn empty_least(a : String) : {Unit | le("", a)} do () end
  @[lemma]
  fn through_equality(x : {String | _ == "a"}, y : {String | _ == "b"}) : {Unit | lt(x, y)} do () end
  @[lemma]
  fn wins_total(a : P, b : P) : {Unit | wins(a, b) || wins(b, a)} do () end
  @[lemma]
  fn wins_reflexive(a : P) : {Unit | wins(a, a)} do () end
  @[lemma]
  fn wins_transitive(a : P, b : P, c : P) : {Unit | !wins(a, b) || !wins(b, c) || wins(a, c)} do () end
  @[lemma]
  fn smax_commutes(a : String, b : String) : {Unit | smax(a, b) == smax(b, a)} do () end
  @[lemma]
  fn smax_associates(a : String, b : String, c : String) : {Unit | smax(smax(a, b), c) == smax(a, smax(b, c))} do () end
  @[lemma]
  fn false_any_two_ordered(a : String, b : String) : {Unit | lt(a, b)} do () end
  @[lemma]
  fn false_nothing_between(a : String) : {Unit | !(lt("a", a) && lt(a, "b"))} do () end
  @[lemma]
  fn false_literals_reversed() : {Unit | lt("b", "a")} do () end
  @[lemma]
  fn false_order_follows_length(a : String, b : String) : {Unit | !lt(a, b) || len(a) <= len(b)} do () end
  @[lemma]
  fn false_empty_strictly_least(a : String) : {Unit | lt("", a)} do () end
  @[lemma]
  fn false_le_always(a : String, b : String) : {Unit | le(a, b)} do () end
end
|}

let string_order_tests =
  [ gated "string order: order laws prove, false statements do not" (fun () ->
        let out = run string_order_src in
        let proved name =
          List.exists
            (fun l ->
              match String.split_on_char '\t' l with
              | "proved" :: "user" :: _ :: "postcondition" :: c :: _ -> c = name
              | _ -> false)
            (lines out)
        in
        List.iter
          (fun n -> if not (proved n) then Alcotest.failf "%s should prove:\n%s" n out)
          [ "lt_irreflexive"; "lt_transitive"; "trichotomy"; "le_antisymmetric"; "literals"; "empty_least";
            "through_equality"; "wins_total"; "wins_reflexive"; "wins_transitive"; "smax_commutes";
            "smax_associates" ];
        List.iter
          (fun n -> if proved n then Alcotest.failf "%s is false and must not prove:\n%s" n out)
          [ "false_any_two_ordered"; "false_nothing_between"; "false_literals_reversed";
            "false_order_follows_length"; "false_empty_strictly_least"; "false_le_always" ]);
    order_mutation "Membership: a name tiebreak that drops equality breaks supersedes_reflexive"
      ~module_file:"membership.march" ~lemma:"supersedes_reflexive"
      ~target:"    else b.name >= a.name end end end end"
      ~replacement:"    else b.name > a.name end end end end";
    order_mutation "Membership: an address step that compares names leaves two members unordered, breaking supersedes_total"
      ~module_file:"membership.march" ~lemma:"supersedes_total"
      ~target:"    else if b.addr != a.addr do b.addr > a.addr"
      ~replacement:"    else if b.addr != a.addr do b.name > a.name";
    order_mutation "Random: a 21-bit mask in join52 lets next_int reach 2^53, breaking join52_range"
      ~module_file:"random.march" ~lemma:"join52_range"
      ~target:"    int_and(hi, 1048575) * (65536 * 65536) + lo"
      ~replacement:"    int_and(hi, 2097151) * (65536 * 65536) + lo";
    order_mutation "Random: a range that forgets the + 1 never returns hi, breaking span_pick_small"
      ~module_file:"random.march" ~lemma:"span_pick_small"
      ~target:"    lo + int_mod(raw, hi - lo + 1)"
      ~replacement:"    lo + int_mod(raw, hi - lo)";
    order_mutation "Random: a remainder taken past the span overshoots hi, breaking span_pick_range"
      ~module_file:"random.march" ~lemma:"span_pick_range"
      ~target:"    lo + int_mod(raw, hi - lo + 1)"
      ~replacement:"    lo + int_mod(raw, hi - lo + 2)";
    order_mutation "Random: an output word cut to 33 bits breaks out_word_range"
      ~module_file:"random.march" ~lemma:"out_word_range"
      ~target:"    mask32(s0 + s1 + s3)"
      ~replacement:"    int_and(s0 + s1 + s3, 8589934591)";
    order_mutation "Random: a sign bit read with a two-bit mask breaks sign_bit_is_a_bit"
      ~module_file:"random.march" ~lemma:"sign_bit_is_a_bit"
      ~target:"    int_and(int_shr(a, 31), 1)"
      ~replacement:"    int_and(int_shr(a, 31), 3)";
    order_mutation "Random: a mask that stops one bit short does not cover the span, breaking smear_right_covers"
      ~module_file:"random.march" ~lemma:"smear_right_covers"
      ~target:"    let x = int_or(x, int_shr(x, 1))"
      ~replacement:"    let x = int_and(x, int_shr(x, 1))";
    (* 2026-12-25: laws about functions that can panic. *)
    order_mutation "List: a head that walks to the end breaks head_opt_is_head"
      ~module_file:"list.march" ~lemma:"head_opt_is_head"
      ~target:"    Cons(h, _) -> h"
      ~replacement:"    Cons(h, t) -> if is_empty(t) do h else head(t) end";
    order_mutation "List: an nth that counts from 1 breaks nth_opt_is_nth"
      ~module_file:"list.march" ~lemma:"nth_opt_is_nth"
      ~target:"    Cons(h, t) -> if n == 0 do h else nth(t, n - 1) end"
      ~replacement:"    Cons(h, t) -> if n <= 1 do h else nth(t, n - 1) end";
    order_mutation "List: a last that returns the first element breaks last_is_nth"
      ~module_file:"list.march" ~lemma:"last_is_nth"
      ~target:"    Cons(_, t)   -> last(t)"
      ~replacement:"    Cons(x, _)   -> x";
    order_mutation "List: a minimum loop that keeps the larger value breaks min_onto_le"
      ~module_file:"list.march" ~lemma:"min_onto_le"
      ~target:"    Cons(x, r) -> if x < m do min_onto(r, x) else min_onto(r, m) end"
      ~replacement:"    Cons(x, r) -> if x > m do min_onto(r, x) else min_onto(r, m) end";
    order_mutation "Queue: a front peek that skips an element breaks peek_front_is_head"
      ~module_file:"queue.march" ~lemma:"peek_front_is_head"
      ~target:"    Queue(Cons(h, _), _) -> Some(h)"
      ~replacement:"    Queue(Cons(_, t), _) -> List.head_opt(t)";
    order_mutation "Random: a remove_nth that drops the rest breaks remove_nth_head"
      ~module_file:"random.march" ~lemma:"remove_nth_head"
      ~target:"        if i == n do (h, List.append(List.reverse(acc), t))"
      ~replacement:"        if i == n do (h, List.reverse(acc))";
    order_mutation "DateTime: a leap rule that keeps every century breaks is_leap_bit"
      ~module_file:"datetime.march" ~lemma:"is_leap_bit"
      ~target:"    else if y % 100 == 0 do false"
      ~replacement:"    else if y % 100 == 0 do true";
    order_mutation "DateTime: a month search that counts days from 0 breaks find_month_keeps"
      ~module_file:"datetime.march" ~lemma:"find_month_keeps"
      ~target:"    if rem < dm do (m, rem + 1)"
      ~replacement:"    if rem < dm do (m, rem)";
    order_mutation "DateTime: a backward year search off by one day breaks find_year_bwd_keeps"
      ~module_file:"datetime.march" ~lemma:"find_year_bwd_keeps"
      ~target:"    if need <= diy do (prev, diy - need)"
      ~replacement:"    if need < diy do (prev, diy - need)";
    order_mutation "DateTime: minutes taken from the whole day break timestamp_round_trip"
      ~module_file:"datetime.march" ~lemma:"timestamp_round_trip"
      ~target:"    let min  = (secs % 3600) / 60"
      ~replacement:"    let min  = secs / 60";
    order_mutation "DateTime: a truncating day split breaks split_day before 1970"
      ~module_file:"datetime.march" ~lemma:"split_day"
      ~target:"  pfn day_secs(ts : Int) : Int do int_mod_floor(ts, 86400) end"
      ~replacement:"  pfn day_secs(ts : Int) : Int do ts % 86400 end";
    order_mutation "GlobalRegistry: a node id step that orders neither way breaks tiebreak_total"
      ~module_file:"global_registry.march" ~lemma:"tiebreak_total"
      ~target:"      b.node_id > a.node_id"
      ~replacement:"      b.node_id > a.node_id && b.pid > a.pid";
    (* Msgpack, the cluster wire codec: each mutant is one wrong shift, weight,
       width boundary, sign test or dropped byte. *)
    order_mutation "Msgpack: a neg fixint range one too wide writes -33 as a str format byte, breaking int_round_trip"
      ~module_file:"msgpack.march" ~lemma:"int_round_trip"
      ~target:"    else if n >= -32 && n < 0 do Cons(lo8(n), Nil)              -- neg fixint"
      ~replacement:"    else if n >= -33 && n < 0 do Cons(lo8(n), Nil)              -- neg fixint";
    order_mutation "Msgpack: a uint8 range one too wide writes 256 as one byte, breaking encode_int_is_bytes"
      ~module_file:"msgpack.march" ~lemma:"encode_int_is_bytes"
      ~target:"    else if n >= 128 && n <= 255 do Cons(204, Cons(n, Nil))     -- uint8 (204=0xcc)"
      ~replacement:"    else if n >= 128 && n <= 256 do Cons(204, Cons(n, Nil))     -- uint8 (204=0xcc)";
    order_mutation "Msgpack: an int16 written from 128 down wastes a byte, breaking encode_int_is_smallest"
      ~module_file:"msgpack.march" ~lemma:"encode_int_is_smallest"
      ~target:"    else if n >= -128 && n <= -33 do Cons(208, Cons(lo8(n), Nil)) -- int8 (208=0xd0)"
      ~replacement:"    else if n >= -127 && n <= -33 do Cons(208, Cons(lo8(n), Nil)) -- int8 (208=0xd0)";
    order_mutation "Msgpack: a 16-bit high byte shifted by 4 breaks uint16_round_trip"
      ~module_file:"msgpack.march" ~lemma:"uint16_round_trip"
      ~target:"    Cons(lo8(int_shr(n, 8)), Cons(lo8(n), Nil))"
      ~replacement:"    Cons(lo8(int_shr(n, 4)), Cons(lo8(n), Nil))";
    order_mutation "Msgpack: a sign test that misses -32768 breaks int16_round_trip"
      ~module_file:"msgpack.march" ~lemma:"int16_round_trip"
      ~target:"    else if t == 209 && v >= 32768 do v - 65536"
      ~replacement:"    else if t == 209 && v > 32768 do v - 65536";
    order_mutation "Msgpack: a 32-bit join with a wrong weight breaks uint32_split_join"
      ~module_file:"msgpack.march" ~lemma:"uint32_split_join"
      ~target:"  pfn be32(b0, b1, b2, b3) do b0 * 16777216 + b1 * 65536 + b2 * 256 + b3 end"
      ~replacement:"  pfn be32(b0, b1, b2, b3) do b0 * 16777216 + b1 * 65536 + b2 * 255 + b3 end";
    order_mutation "Msgpack: an int64 byte taken at the wrong shift breaks int64_round_trip"
      ~module_file:"msgpack.march" ~lemma:"int64_round_trip"
      ~target:"    Cons(lo8(int_shr(n, 48)),"
      ~replacement:"    Cons(lo8(int_shr(n, 40)),";
    order_mutation "Msgpack: a 64-bit join with a wrong weight for the second byte breaks int64_split_join"
      ~module_file:"msgpack.march" ~lemma:"int64_split_join"
      ~target:"             + b1   * 281474976710656     -- 2^48"
      ~replacement:"             + b1   * 281474976710655     -- 2^48";
    order_mutation "Msgpack: a uint64 range check that lets the sign bit through breaks decoded_int64_fits"
      ~module_file:"msgpack.march" ~lemma:"decoded_int64_fits"
      ~target:"    if t == 207 do b0 < 64 else b0 < 64 || b0 >= 192 end"
      ~replacement:"    if t == 207 do b0 < 128 else b0 < 64 || b0 >= 192 end";
    order_mutation "Msgpack: a 16-bit integer read with a 4-byte body breaks int_width_matches_encoder"
      ~module_file:"msgpack.march" ~lemma:"int_width_matches_encoder"
      ~target:"    else if t == 205 || t == 209 do 2"
      ~replacement:"    else if t == 205 || t == 209 do 4";
    order_mutation "Msgpack: a fixstr range one too wide writes length 32 as the nil byte, breaking str_header_round_trip"
      ~module_file:"msgpack.march" ~lemma:"str_header_round_trip"
      ~target:"    if len <= 31 do Cons(160 + len, Nil)"
      ~replacement:"    if len <= 32 do Cons(160 + len, Nil)";
    order_mutation "Msgpack: a bin16 header used past 65535 drops the high bytes, breaking bin_header_round_trip"
      ~module_file:"msgpack.march" ~lemma:"bin_header_round_trip"
      ~target:"    else if len <= 65535 do Cons(197, uint16_bytes(len))"
      ~replacement:"    else if len <= 65536 do Cons(197, uint16_bytes(len))";
    order_mutation "Msgpack: an array16 header for a fixarray length breaks array_header_is_smallest"
      ~module_file:"msgpack.march" ~lemma:"array_header_is_smallest"
      ~target:"    if len <= 15 do Cons(144 + len, Nil)"
      ~replacement:"    if len <= 14 do Cons(144 + len, Nil)";
    order_mutation "Msgpack: a map header that starts at the fixarray byte breaks map_header_round_trip"
      ~module_file:"msgpack.march" ~lemma:"map_header_round_trip"
      ~target:"    if len <= 15 do Cons(128 + len, Nil)"
      ~replacement:"    if len <= 15 do Cons(144 + len, Nil)";
    order_mutation "Msgpack: an array16 header read as a fix form breaks array_header_width"
      ~module_file:"msgpack.march" ~lemma:"array_header_width"
      ~target:"    else if t == 197 || t == 218 || t == 220 || t == 222 do 2"
      ~replacement:"    else if t == 197 || t == 218 || t == 222 do 2";
    order_mutation "Msgpack: an int format range that reaches into fixmap breaks tags_are_disjoint"
      ~module_file:"msgpack.march" ~lemma:"tags_are_disjoint"
      ~target:"  pfn is_int_tag(b) do b <= 127 || b >= 224 || (b >= 204 && b <= 211) end"
      ~replacement:"  pfn is_int_tag(b) do b <= 128 || b >= 224 || (b >= 204 && b <= 211) end";
    order_mutation "Msgpack: a Bin element written without its mask breaks bytes_of_is_bytes"
      ~module_file:"msgpack.march" ~lemma:"bytes_of_is_bytes"
      ~target:"    Cons(b, rest) -> Cons(lo8(b), bytes_of(rest))"
      ~replacement:"    Cons(b, rest) -> Cons(b, bytes_of(rest))";
    order_mutation "Msgpack: a body read that drops each byte breaks take_bytes_exact"
      ~module_file:"msgpack.march" ~lemma:"take_bytes_exact"
      ~target:"      Cons(b, rest) -> take_bytes(rest, n - 1, Cons(b, acc))"
      ~replacement:"      Cons(b, rest) -> take_bytes(rest, n - 1, acc)";
    order_mutation "Msgpack: a body read that counts two per byte breaks take_bytes_consumes"
      ~module_file:"msgpack.march" ~lemma:"take_bytes_consumes"
      ~target:"      Cons(b, rest) -> take_bytes(rest, n - 1, Cons(b, acc))"
      ~replacement:"      Cons(b, rest) -> take_bytes(rest, n - 2, Cons(b, acc))";
    order_mutation "Msgpack: an int32 sign extension off by one breaks int32_split_join"
      ~module_file:"msgpack.march" ~lemma:"int32_split_join"
      ~target:"    else if t == 210 && v >= 2147483648 do v - 4294967296"
      ~replacement:"    else if t == 210 && v >= 2147483648 do v - 4294967295";
    order_mutation "Msgpack: a fixstr length read from the wrong base breaks str_header_round_trip"
      ~module_file:"msgpack.march" ~lemma:"str_header_round_trip"
      ~target:"    if t >= 160 do t - 160 else if t >= 144 do t - 144 else t - 128 end end"
      ~replacement:"    if t >= 161 do t - 160 else if t >= 144 do t - 144 else t - 128 end end" ]

(* 2026-12-25: Authority, the capability path and grant checks.  Each mutant is
   a slip that would widen what a grant admits (a parent directory admitted, a
   `..` kept at the root, a method list read with `||`, a mock layer left in
   place) or lose a frame, and must break the named lemma. *)
(* 2026-12-31: `string_starts_with` in the logic (Reflect_state.prefix_sym).
   It is an uninterpreted relation with four facts: reflexive, every string
   starts with "", transitive, and a prefix is no longer than the string.
   The false statements are ones a wrong fact would let through. *)
let string_prefix_src = {|mod Pre do
  ghost pfn pre(a : String, b : String) : Bool do string_starts_with(a, b) end

  pfn any_pre(n : String, ps : List(String)) : Bool do
    match ps do
    Nil -> false
    Cons(p, rest) -> string_starts_with(n, p) || any_pre(n, rest)
    end
  end

  pfn parent(k : String) : String do
    match k do
    "a.b.c" -> "a.b"
    "a.b" -> "a"
    _ -> ""
    end
  end

  @[lemma] pfn reflexive(a : String) : {Unit | pre(a, a)} do () end
  @[lemma] pfn starts_with_empty(a : String) : {Unit | pre(a, "")} do () end
  @[lemma] pfn transitive(a : String, b : String, c : String)
    : {Unit | !pre(a, b) || !pre(b, c) || pre(a, c)} do () end
  @[lemma] pfn not_longer(a : String, b : String) : {Unit | !pre(a, b) || len(b) <= len(a)} do () end
  @[lemma] pfn four_steps(a : String, b : String, c : String, d : String, e : String)
    : {Unit | !pre(a, b) || !pre(b, c) || !pre(c, d) || !pre(d, e) || pre(a, e)} do
    transitive(a, b, c)
    transitive(a, c, d)
    transitive(a, d, e)
  end
  @[lemma] pfn through_equality(a : String, b : String) : {Unit | a != b || pre(a, b)} do () end
  @[lemma] pfn mutual_same_length(a : String, b : String)
    : {Unit | !pre(a, b) || !pre(b, a) || len(a) == len(b)} do () end
  @[lemma] pfn through_a_list(n : String, p : String, ps : List(String))
    : {Unit | !pre(n, p) || !any_pre(p, ps) || any_pre(n, ps)} do
    match ps do
    Nil -> ()
    Cons(_, rest) -> through_a_list(n, p, rest)
    end
  end
  @[lemma] pfn literal_match(k : String)
    : {Unit | parent(parent(parent(k))) == ""} do () end
  @[lemma] pfn literal_match_arm(k : String)
    : {Unit | k != "a.b" || parent(k) == "a"} do () end

  @[lemma] pfn false_symmetric(a : String, b : String) : {Unit | !pre(a, b) || pre(b, a)} do () end
  @[lemma] pfn false_prefix_is_equal(a : String, b : String) : {Unit | !pre(a, b) || a == b} do () end
  @[lemma] pfn false_any_two_related(a : String, b : String) : {Unit | pre(a, b) || pre(b, a)} do () end
  @[lemma] pfn false_never(a : String, b : String) : {Unit | !pre(a, b)} do () end
  @[lemma] pfn false_always(a : String, b : String) : {Unit | pre(a, b)} do () end
  @[lemma] pfn false_strictly_shorter(a : String, b : String)
    : {Unit | !pre(a, b) || len(b) < len(a)} do () end
  @[lemma] pfn false_shorter_is_prefix(a : String, b : String)
    : {Unit | len(b) > len(a) || pre(a, b)} do () end
  @[lemma] pfn false_starts_with_slash(a : String) : {Unit | pre(a, "/")} do () end
  @[lemma] pfn false_common_start(a : String, b : String, c : String)
    : {Unit | !pre(a, b) || !pre(a, c) || pre(b, c)} do () end
  @[lemma] pfn false_backwards(a : String, b : String, c : String)
    : {Unit | !pre(a, b) || !pre(b, c) || pre(c, a)} do () end
  @[lemma] pfn false_literal_match(k : String) : {Unit | parent(parent(k)) == ""} do () end
  @[lemma] pfn false_literal_arm(k : String) : {Unit | parent(k) != "a"} do () end

  fn main() do () end
end
|}

let string_prefix_tests =
  [ gated "string_starts_with: the four facts prove, false statements do not" (fun () ->
        let out = run string_prefix_src in
        let rows name =
          List.filter_map
            (fun l ->
              match String.split_on_char '\t' l with
              | v :: "user" :: _ :: "postcondition" :: c :: _ when c = name -> Some v
              | v :: "user" :: _ :: _ :: "postcondition" :: c :: _ when c = name -> Some v
              | _ -> None)
            (lines out)
        in
        let proved name = let r = rows name in r <> [] && List.for_all (String.equal "proved") r in
        List.iter
          (fun n -> if not (proved n) then Alcotest.failf "%s should prove:\n%s" n out)
          [ "reflexive"; "starts_with_empty"; "transitive"; "not_longer"; "four_steps"; "through_equality";
            "mutual_same_length"; "through_a_list"; "literal_match"; "literal_match_arm" ];
        List.iter
          (fun n ->
            if rows n = [] then Alcotest.failf "no row for %s:\n%s" n out;
            if proved n then Alcotest.failf "%s is false and must not prove:\n%s" n out)
          [ "false_symmetric"; "false_prefix_is_equal"; "false_any_two_related"; "false_never"; "false_always";
            "false_strictly_shorter"; "false_shorter_is_prefix"; "false_starts_with_slash";
            "false_common_start"; "false_backwards"; "false_literal_match"; "false_literal_arm" ]) ]

let authority_mutation_tests =
  let m name ~lemma ~target ~replacement =
    order_mutation ("Authority: " ^ name) ~module_file:"authority.march" ~lemma ~target ~replacement
  in
  [ m "a scope that admits a shorter path (a parent directory) breaks segs_prefix_not_longer"
      ~lemma:"segs_prefix_not_longer"
      ~target:"      Nil -> false"
      ~replacement:"      Nil -> true";
    m "a prefix test that joins its steps with `||` breaks segs_prefix_transitive"
      ~lemma:"segs_prefix_transitive"
      ~target:"      Cons(b, st) -> a == b && segs_prefix(pt, st)"
      ~replacement:"      Cons(b, st) -> a == b || segs_prefix(pt, st)";
    m "a prefix test that ignores segment names breaks segs_prefix_antisymmetric"
      ~lemma:"segs_prefix_antisymmetric"
      ~target:"      Cons(b, st) -> a == b && segs_prefix(pt, st)"
      ~replacement:"      Cons(b, st) -> segs_prefix(pt, st)";
    m "a `..` kept at the root breaks clean_segments_clean"
      ~lemma:"clean_segments_clean"
      ~target:"        Nil -> fold_segments(rest, Nil)"
      ~replacement:"        Nil -> fold_segments(rest, Cons(s, Nil))";
    m "a `.` segment that is kept breaks fold_segments_clean"
      ~lemma:"fold_segments_clean"
      ~target:"      if s == \"\" || s == \".\" do fold_segments(rest, acc)"
      ~replacement:"      if s == \"\" do fold_segments(rest, acc)";
    m "segments left in reverse order break clean_segments_idempotent"
      ~lemma:"clean_segments_idempotent"
      ~target:"    rev(fold_segments(parts, Nil), Nil)"
      ~replacement:"    fold_segments(parts, Nil)";
    m "a reversal that drops what it walks breaks rev_involutive"
      ~lemma:"rev_involutive"
      ~target:"    Cons(x, rest) -> rev(rest, Cons(x, acc))"
      ~replacement:"    Cons(x, rest) -> rev(rest, acc)";
    m "an append that reverses its first list breaks append_cons"
      ~lemma:"append_cons"
      ~target:"  pfn append(a : List(String), b : List(String)) : List(String) do rev(rev(a, Nil), b) end"
      ~replacement:"  pfn append(a : List(String), b : List(String)) : List(String) do rev(a, b) end";
    m "a trailing `/` that keeps the path reversed breaks drop_last_empty_drops_one"
      ~lemma:"drop_last_empty_drops_one"
      ~target:"    Cons(last, r) -> if last == \"\" do rev(r, Nil) else l end"
      ~replacement:"    Cons(last, r) -> if last == \"\" do r else l end";
    m "a method list that passes when any one method is allowed breaks all_member_has"
      ~lemma:"all_member_has"
      ~target:"    Cons(x, rest) -> has_text(l, x) && all_member(rest, l)"
      ~replacement:"    Cons(x, rest) -> has_text(l, x) || all_member(rest, l)";
    m "a method check that stops at the first good method breaks bad_method_complete"
      ~lemma:"bad_method_complete"
      ~target:"      if has_text(scope_methods(), m) do bad_method(rest)"
      ~replacement:"      if has_text(scope_methods(), m) do None";
    m "a name kind that is also the host kind breaks scope_sorts_disjoint"
      ~lemma:"scope_sorts_disjoint"
      ~target:"  pfn name_kind(k : String) : Bool do k == \"IO.Mut\" || k == \"IO.Registry\" end"
      ~replacement:"  pfn name_kind(k : String) : Bool do k == \"IO.Mut\" || k == \"IO.Registry\" || k == \"IO.NetConnect\" end";
    m "a grant looked for only on top of the stack breaks has_layer_is_layer_in"
      ~lemma:"has_layer_is_layer_in"
      ~target:"      Layer(limit, text, _) -> if same_frame(top, limit, text) do true else has_layer(rest, layer) end"
      ~replacement:"      Layer(limit, text, _) -> if same_frame(top, limit, text) do true else false end";
    m "mocks left under the first real layer break drop_mocks_keeps_limits"
      ~lemma:"drop_mocks_keeps_limits"
      ~target:"    Cons(l, rest) -> if is_mock_layer(l) do drop_mocks(rest) else Cons(l, drop_mocks(rest)) end"
      ~replacement:"    Cons(l, rest) -> if is_mock_layer(l) do drop_mocks(rest) else Cons(l, rest) end";
    m "a real layer dropped with the mocks breaks drop_mocks_keeps_limits"
      ~lemma:"drop_mocks_keeps_limits"
      ~target:"    Cons(l, rest) -> if is_mock_layer(l) do drop_mocks(rest) else Cons(l, drop_mocks(rest)) end"
      ~replacement:"    Cons(l, rest) -> drop_mocks(rest)";
    (* 2026-12-31: name scopes, the decision of the layered check, the lattice. *)
    m "a prefix test with its arguments swapped breaks starts_with_any_step"
      ~lemma:"starts_with_any_step"
      ~target:"    Cons(p, rest) -> string_starts_with(n, p) || starts_with_any(n, rest)"
      ~replacement:"    Cons(p, rest) -> string_starts_with(p, n) || starts_with_any(n, rest)";
    m "prefixes that pass when any one is covered break prefixes_under_admit"
      ~lemma:"prefixes_under_admit"
      ~target:"    Cons(p, rest) -> starts_with_any(p, o_pre) && all_prefixes_under(rest, o_pre)"
      ~replacement:"    Cons(p, rest) -> starts_with_any(p, o_pre) || all_prefixes_under(rest, o_pre)";
    m "names that pass when any one is admitted break names_admitted_has"
      ~lemma:"names_admitted_has"
      ~target:"    Cons(n, rest) -> name_admits(o_names, o_pre, n) && all_names_admitted(rest, o_names, o_pre)"
      ~replacement:"    Cons(n, rest) -> name_admits(o_names, o_pre, n) || all_names_admitted(rest, o_names, o_pre)";
    m "names that pass when any one is admitted break name_scope_monotone"
      ~lemma:"name_scope_monotone"
      ~target:"    Cons(n, rest) -> name_admits(o_names, o_pre, n) && all_names_admitted(rest, o_names, o_pre)"
      ~replacement:"    Cons(n, rest) -> name_admits(o_names, o_pre, n) || all_names_admitted(rest, o_names, o_pre)";
    m "a name that must be listed and also under a prefix breaks names_admitted_reflexive"
      ~lemma:"names_admitted_reflexive"
      ~target:"    has_text(ns, n) || starts_with_any(n, pre)"
      ~replacement:"    has_text(ns, n) && starts_with_any(n, pre)";
    m "a mock that refuses what it does not cover breaks mock_layer_never_refuses"
      ~lemma:"mock_layer_never_refuses"
      ~target:"        if first_verdict(passes) do None else refusing_layer(rest, later_verdicts(passes)) end"
      ~replacement:"        if first_verdict(passes) do None else Some(l) end";
    m "a mock that refuses what it does not cover breaks refusal_is_no_mock"
      ~lemma:"refusal_is_no_mock"
      ~target:"        if first_verdict(passes) do None else refusing_layer(rest, later_verdicts(passes)) end"
      ~replacement:"        if first_verdict(passes) do None else Some(l) end";
    m "a layer verdict read the wrong way round breaks failing_layer_refuses"
      ~lemma:"failing_layer_refuses"
      ~target:"        if first_verdict(passes) do refusing_layer(rest, later_verdicts(passes)) else Some(l) end"
      ~replacement:"        if first_verdict(passes) do Some(l) else refusing_layer(rest, later_verdicts(passes)) end";
    m "a layer verdict read the wrong way round breaks all_pass_unrefused"
      ~lemma:"all_pass_unrefused"
      ~target:"        if first_verdict(passes) do refusing_layer(rest, later_verdicts(passes)) else Some(l) end"
      ~replacement:"        if first_verdict(passes) do Some(l) else refusing_layer(rest, later_verdicts(passes)) end";
    m "a failing layer that leaves the answer to the layers outside breaks refusal_ignores_outside"
      ~lemma:"refusal_ignores_outside"
      ~target:"        if first_verdict(passes) do refusing_layer(rest, later_verdicts(passes)) else Some(l) end"
      ~replacement:"        if first_verdict(passes) do refusing_layer(rest, later_verdicts(passes)) else refusing_layer(rest, later_verdicts(passes)) end";
    m "a failing layer that is passed over breaks unrefused_all_pass"
      ~lemma:"unrefused_all_pass"
      ~target:"        if first_verdict(passes) do refusing_layer(rest, later_verdicts(passes)) else Some(l) end"
      ~replacement:"        if first_verdict(passes) do refusing_layer(rest, later_verdicts(passes)) else None end";
    m "a layer with no verdict that passes breaks no_verdict_refuses"
      ~lemma:"no_verdict_refuses"
      ~target:"    Nil -> false  -- no verdict: not passing"
      ~replacement:"    Nil -> true";
    m "a mock with no verdict that covers breaks no_verdict_no_mock"
      ~lemma:"no_verdict_no_mock"
      ~target:"    Nil -> false  -- no verdict: not passing"
      ~replacement:"    Nil -> true";
    m "the same verdict read for every layer breaks passing_layer_steps"
      ~lemma:"passing_layer_steps"
      ~target:"        if first_verdict(passes) do refusing_layer(rest, later_verdicts(passes)) else Some(l) end"
      ~replacement:"        if first_verdict(passes) do refusing_layer(rest, passes) else Some(l) end";
    m "real layers dropped in place of the mocks break unmocked_keeps_refusal"
      ~lemma:"unmocked_keeps_refusal"
      ~target:"    Cons(l, rest) -> if is_mock_layer(l) do drop_mocks(rest) else Cons(l, drop_mocks(rest)) end"
      ~replacement:"    Cons(l, rest) -> if is_mock_layer(l) do Cons(l, drop_mocks(rest)) else drop_mocks(rest) end";
    m "a mock kept by drop_mocks breaks drop_mocks_no_mock"
      ~lemma:"drop_mocks_no_mock"
      ~target:"    Cons(l, rest) -> if is_mock_layer(l) do drop_mocks(rest) else Cons(l, drop_mocks(rest)) end"
      ~replacement:"    Cons(l, rest) -> Cons(l, drop_mocks(rest))";
    m "a mock found under a layer that refuses breaks mocked_is_admitted"
      ~lemma:"mocked_is_admitted"
      ~target:"        if first_verdict(passes) do covering_mock(rest, later_verdicts(passes)) else None end"
      ~replacement:"        if first_verdict(passes) do covering_mock(rest, later_verdicts(passes)) else covering_mock(rest, later_verdicts(passes)) end";
    m "a mock id made up for a layer that is not a mock breaks no_mock_none_found"
      ~lemma:"no_mock_none_found"
      ~target:"        if first_verdict(passes) do covering_mock(rest, later_verdicts(passes)) else None end"
      ~replacement:"        if first_verdict(passes) do covering_mock(rest, later_verdicts(passes)) else Some(0) end";
    m "a mock that does not cover reported as found breaks mock_found_steps"
      ~lemma:"mock_found_steps"
      ~target:"        if first_verdict(passes) do layer_mock_id(l) else covering_mock(rest, later_verdicts(passes)) end"
      ~replacement:"        if first_verdict(passes) do covering_mock(rest, later_verdicts(passes)) else layer_mock_id(l) end";
    m "a walk that stops at a layer that admits breaks cut_keeps_refusal"
      ~lemma:"cut_keeps_refusal"
      ~target:"    if is_mock_layer(l) do p else not(p) end"
      ~replacement:"    if is_mock_layer(l) do p else p end";
    m "a walk that stops at a mock that does not cover breaks cut_keeps_mock"
      ~lemma:"cut_keeps_mock"
      ~target:"    if is_mock_layer(l) do p else not(p) end"
      ~replacement:"    if is_mock_layer(l) do not(p) else not(p) end";
    m "a cycle in the lattice table breaks lattice_depth"
      ~lemma:"lattice_depth"
      ~target:"    \"IO.Network\" -> \"IO\""
      ~replacement:"    \"IO.Network\" -> \"IO.NetConnect\"";
    m "a lattice path of five steps breaks lattice_depth"
      ~lemma:"lattice_depth"
      ~target:"    \"IO.Gpu\" -> \"IO\""
      ~replacement:"    \"IO.Gpu\" -> \"IO.Database\"";
    m "a capability that is its own parent breaks lattice_parent_differs"
      ~lemma:"lattice_parent_differs"
      ~target:"    \"IO.Console\" -> \"IO\""
      ~replacement:"    \"IO.Console\" -> \"IO.Console\"";
    m "a subsumption that denies a capability itself breaks kind_subsumes_reflexive"
      ~lemma:"kind_subsumes_reflexive"
      ~target:"    if parent == child do true"
      ~replacement:"    if parent == child do false";
    m "a climb that stops before the third ancestor breaks kind_subsumes_transitive"
      ~lemma:"kind_subsumes_transitive"
      ~target:"          if p3 == \"\" do false else parent == p3 end"
      ~replacement:"          if p3 == \"\" do false else false end";
    m "a root that everything subsumes breaks kind_subsumes_antisymmetric"
      ~lemma:"kind_subsumes_antisymmetric"
      ~target:"      if p1 == \"\" do false"
      ~replacement:"      if p1 == \"\" do true";
    m "a chain that forgets the parent breaks kind_chain_is_subsumes"
      ~lemma:"kind_chain_is_subsumes"
      ~target:"      if p2 == \"\" do Cons(kind, Cons(p1, Nil))"
      ~replacement:"      if p2 == \"\" do Cons(kind, Nil)";
    m "a climb that stops before the third ancestor breaks kind_chain_monotone"
      ~lemma:"kind_chain_monotone"
      ~target:"          if p3 == \"\" do false else parent == p3 end"
      ~replacement:"          if p3 == \"\" do false else false end" ]

let value_tests =
  [ gated "strict callers combine collection and scalar laws" (fun () ->
        let out = run ~expect_success:true {|mod Values do
  cap verified
  @[lemma]
  fn count(x : a, xs : List(a))
    : {Unit | List.length(Cons(x, xs)) == len(xs) + 1} do
    List.length_matches_len(xs)
    List.length_cons(x, xs)
  end
  @[lemma]
  fn recover(xs : List(a), ys : {List(b) | len(_) == len(xs)})
    : {Unit | Tuple.unzip(Tuple.zip(xs, ys)) == (xs, ys)} do
    Tuple.unzip_zip(xs, ys)
  end
  @[lemma]
  fn scale_ms(n : Int, factor : Int)
    : {Unit | Duration.to_milliseconds(Duration.multiply(Duration.milliseconds(n), factor)) == n * factor} do
    Duration.milliseconds_round_trip(n)
    Duration.multiply_milliseconds(Duration.milliseconds(n), factor)
  end
  @[lemma]
  fn decimal_parts(n : Int, places : Int)
    : {Unit | Decimal.coefficient(Decimal.from_int_scaled(n, places)) == n &&
              Decimal.scale(Decimal.from_int_scaled(n, places)) >= 0} do
    Decimal.scaled_fields(n, places)
  end
  @[lemma]
  fn bounds(lo : Int, hi : Int)
    : {Unit | Range.range_start(Range.new(lo, hi)) == lo &&
              Range.range_stop(Range.new(lo, hi)) == hi} do
    Range.new_endpoints(lo, hi)
  end
end
|} in
        expect out ~line:7 ~callee:"count" "proved";
        expect out ~line:12 ~callee:"recover" "proved";
        expect out ~line:18 ~callee:"scale_ms" "proved";
        expect out ~line:24 ~callee:"decimal_parts" "proved";
        expect out ~line:30 ~callee:"bounds" "proved");
    gated "List as the entry proves length from its own implementation" (fun () ->
        let dir = Test_helpers.march_project_root () in
        let out = U.run_in ~dir "--check --stdlib-source --refine-report-sites=all" "stdlib/list.march" in
        List.iter (Test_refine_lemma.expect_admitted out) [ "length_matches_len"; "length_cons" ];
        (* A prepended module's qualified call must still reach the same
           List implementation when list.march is the relative entry path. *)
        let rows = stdlib_lemma_rows ~file:"value_laws.march" out in
        if not (List.mem ("trusted", "law_list_member") rows) then
          Alcotest.fail "List.member lost its manifest dependency when checking List directly");
    (* The driver hides every diagnostic in a stdlib file from a program that
       only uses it, so a lemma call the checker refuses is seen only when the
       file is the entry (found 2026-12-30: an `if` and a `/` as arguments). *)
    gated "the modules with whole-proof lemmas check without a lemma error as the entry" (fun () ->
        let dir = Test_helpers.march_project_root () in
        List.iter
          (fun m ->
            let out = U.run_in ~dir "--check --stdlib-source" ("stdlib/" ^ m ^ ".march") in
            List.iter
              (fun code -> if U.has_code out code then Alcotest.failf "%s.march: %s\n%s" m code out)
              [ "lemma_argument_impure"; "invalid_lemma"; "invalid_reflect"; "refinement_violated"; "missing_impl" ])
          [ "bigint"; "decimal"; "hamt"; "map"; "net_frame"; "ordered_map"; "sort"; "sorted_set" ]);
    order_mutation "a singleton cannot drop its element"
      ~module_file:"list.march" ~lemma:"singleton_cons"
      ~target:"    Cons(x, Nil)"
      ~replacement:"    Nil";
    order_mutation "tuple unzip cannot reverse the input order"
      ~module_file:"tuple.march" ~lemma:"unzip_zip"
      ~target:"    List.unzip(pairs)"
      ~replacement:"    List.unzip(List.reverse(pairs))";
    order_mutation "duration scaling must multiply the count"
      ~module_file:"duration.march" ~lemma:"multiply_milliseconds"
      ~target:"    match d do Duration(ms) -> Duration(ms * factor) end"
      ~replacement:"    match d do Duration(ms) -> Duration(ms + factor) end";
    order_mutation "decimal products must add both scales"
      ~module_file:"decimal.march" ~lemma:"mul_fields"
      ~target:"        Decimal(ca * cb, sa + sb)"
      ~replacement:"        Decimal(ca * cb, sa)";
    order_mutation "negative decimal scales clamp to zero"
      ~module_file:"decimal.march" ~lemma:"scaled_fields"
      ~target:"    Decimal(n, if scale < 0 do 0 else scale end)"
      ~replacement:"    Decimal(n, scale)";
    order_mutation "descending ranges must exclude the stop"
      ~module_file:"range.march" ~lemma:"stop_boundary"
      ~target:"    (r.step > 0 && i >= r.stop) || (r.step <= 0 && i <= r.stop)"
      ~replacement:"    (r.step > 0 && i >= r.stop) || (r.step <= 0 && i < r.stop)";
    order_mutation "first cannot return the exclusive stop"
      ~module_file:"range.march" ~lemma:"first_nonzero"
      ~target:"    else if past_stop(r, r.start) do None else Some(r.start) end end"
      ~replacement:"    else if past_stop(r, r.start) do None else Some(r.stop) end end";
    order_mutation "size must count the final included element"
      ~module_file:"range.march" ~lemma:"size_nonzero"
      ~target:"      if (if r.step > 0 do re >= rs else rs >= re end) do whole + 1 else whole end"
      ~replacement:"      if (if r.step > 0 do re >= rs else rs >= re end) do whole else whole end";
    order_mutation "a hash miss must skip the collision bucket"
      ~module_file:"map.march" ~lemma:"get_bucket"
      ~target:"    MapBucket(ch, pairs) -> if ch == h do coll_find(pairs, key, cmp) else None end"
      ~replacement:"    MapBucket(ch, pairs) -> if ch == h do coll_find(pairs, key, cmp) else coll_find(pairs, key, cmp) end";
    order_mutation "an unequal key must miss the leaf"
      ~module_file:"map.march" ~lemma:"get_leaf"
      ~target:"        if cmp_eq(cmp, lk, key) do Some(lv) else None end"
      ~replacement:"        if cmp_eq(cmp, lk, key) do Some(lv) else Some(lv) end";
    order_mutation "concat must keep the bytes of both operands"
      ~module_file:"string.march" ~lemma:"concat_byte_size"
      ~target:"  fn concat(a, b) do string_concat(a, b) end"
      ~replacement:"  fn concat(a : String, b : String) do string_concat(a, a) end";
    gated "floor division, guarded panic and ordered string construction" (fun () ->
        let out = run ~args:"--check --refine-report-sites=all --reflect-report" {|mod Calculations do
  fn quotient(x : Int, d : {Int | _ != 0}) : Int do
    if d == 0 do panic("zero") else int_div_floor(x, d) end
  end
  fn rem(x : Int, d : {Int | _ != 0}) : Int do int_mod_floor(x, d) end
  fn wrong(x : Int, d : {Int | _ != 0}) : Int do
    if x == 0 do panic("zero") else d end
  end
  fn unchecked(x : Int, d : Int) : Int do int_div_floor(x, d) end
  fn triple(a : String, b : String, c : String) : String do string_concat3(a, b, c) end
  fn four(a : String, b : String, c : String, d : String) : String do string_concat_n(a, b, c, d) end
  fn append_text(a : String, b : String) : String do a ++ b end
  @[lemma]
  fn ordered(a : String, b : String, c : String, d : String)
    : {Unit | four(a, b, c, d) == append_text(triple(a, b, c), d)} do () end
  @[lemma]
  fn signed_floor() : {Unit | quotient(7, -3) == -3 && rem(7, -3) == -2 &&
                               quotient(-7, -3) == 2 && rem(-7, -3) == -1 &&
                               quotient(-6, -3) == 2 && rem(-6, -3) == 0 &&
                               quotient(-7, 3) == -3 && rem(-7, 3) == 2} do () end
  @[lemma]
  fn three(a : String, b : String, c : String)
    : {Unit | String.byte_size(triple(a, b, c)) ==
              String.byte_size(a) + String.byte_size(b) + String.byte_size(c)} do () end
end
|} in
        List.iter (Test_refine_lemma.expect_admitted out) [ "signed_floor"; "three"; "ordered" ];
        List.iter (fun reason ->
          if not (U.contains out reason) then Alcotest.failf "expected %s" reason)
          (* 2026-12-25, changed on purpose: `wrong` panics on `x == 0`, which
             its contract (`d != 0`) does not rule out.  It was refused (R4:calls
             panic); it is reflected now, with no equation on that path. *)
          [ "\twrong\treflected\tunfold (guard: d != 0), where it does not panic"; "\tunchecked\tno\tR4:divides by" ]);
    gated "strict callers can compute a descending range and doubled byte length" (fun () ->
        let out = run ~expect_success:true {|mod Client do
  cap verified
  @[lemma]
  fn descending(r : {v : Range.IntRange | v.start == 5 && v.stop == -2 && v.step == -3})
    : {Unit | Range.first(r) == Some(5) && Range.size(r) == 3} do
    Range.first_nonzero(r)
    Range.size_nonzero(r)
  end
  @[lemma]
  fn twice(s : String) : {Unit | String.byte_size(String.concat(s, s)) == 2 * String.byte_size(s)} do
    String.concat_byte_size(s, s)
  end
end
|} in
        List.iter (Test_refine_lemma.expect_admitted out) [ "descending"; "twice" ]);
    gated "strict callers use framing, TLS and JSON error laws" (fun () ->
        let out = run ~expect_success:true {|mod ProtocolClient do
  cap verified
  @[lemma]
  fn headers() : {Unit | NetFrame.mac_overhead() == 40 && NetFrame.tag_size() == 32 &&
                         NetFrame.seq_size() == 8} do
    NetFrame.protocol_constants()
    NetFrame.overhead_parts()
  end

  @[lemma]
  fn peer_check() : {Unit | Tls.verify_peer(Tls.h2_client_config())} do
    Tls.client_defaults()
  end

  @[lemma]
  fn offsets(msg : String, path : List(Json.JsonPathStep), before : Int, after : Int, step : Json.JsonPathStep)
    : {Unit | Json.decode_error_at(after, DecodeError(msg, path, before)) == DecodeError(msg, path, after)} do
    Json.error_context(msg, path, step, before, after)
  end
end
|} in
        List.iter (Test_refine_lemma.expect_admitted out) [ "headers"; "peer_check"; "offsets" ]);
    order_mutation "changing the authentication tag width breaks the frame law"
      ~module_file:"net_frame.march" ~lemma:"overhead_parts"
      ~target:"  fn tag_size() : Int do 32 end"
      ~replacement:"  fn tag_size() : Int do 31 end" ]

let data_tests =
  [ gated "strict callers restore columns, unwrap URLs and advance sends" (fun () ->
        let out = run ~expect_success:true {|mod FieldLaws do
  cap verified
  @[lemma]
  fn restore(c : DataFrame.Column, name : String)
    : {Unit | DataFrame.rename_col(DataFrame.rename_col(c, name), DataFrame.col_name(c)) == c} do
    DataFrame.rename_col_fields(c, name)
  end
  @[lemma]
  fn verbatim(s : String, t : Html.TrustedUrl)
    : {Unit | Html.untrust_url(Html.trust_url(s)) == s} do
    Html.trust_url_round_trip(s, t)
  end
  @[lemma]
  fn advance(peer : Int, p : Int, k : Session.Theory.SessionLocal)
    : {Unit | Session.Theory.send_step(LSend(peer, p, k), peer, p) == StepOk(k)} do
    Session.Theory.send_step_exact(peer, p, k, peer, p)
  end
end
|} in
        expect out ~line:6 ~callee:"restore" "proved";
        expect out ~line:11 ~callee:"verbatim" "proved";
        expect out ~line:16 ~callee:"advance" "proved");
    order_mutation "a rename cannot discard the null bitmap"
      ~module_file:"dataframe.march" ~lemma:"rename_col_fields"
      ~target:"    NullableStrCol(_, data, nulls)   -> NullableStrCol(new_name, data, nulls)"
      ~replacement:"    NullableStrCol(_, data, _)       -> StrCol(new_name, data)";
    order_mutation "dropping a name must not discard the tail after the first match"
      ~module_file:"dataframe.march" ~lemma:"keep_step"
      ~target:"      if col_name(c) == name do keep_other_columns(rest, name)"
      ~replacement:"      if col_name(c) == name do Nil";
    order_mutation "limits cannot silently become offsets"
      ~module_file:"dataframe.march" ~lemma:"limit_plan"
      ~target:"    match lf do LazyFrame(plan) -> LazyFrame(Limit(plan, n)) end"
      ~replacement:"    match lf do LazyFrame(plan) -> LazyFrame(Offset(plan, n)) end";
    order_mutation "left joins must keep their join kind"
      ~module_file:"dataframe.march" ~lemma:"left_join_plan"
      ~target:"    LazyFrame(plan) -> LazyFrame(Join(plan, Source(right), keys, Left))"
      ~replacement:"    LazyFrame(plan) -> LazyFrame(Join(plan, Source(right), keys, Inner))";
    order_mutation "URL unwrapping cannot erase the payload"
      ~module_file:"html.march" ~lemma:"trust_url_round_trip"
      ~target:"    match t do TrustedUrl(s) -> s end"
      ~replacement:{|    match t do TrustedUrl(_) -> "" end|};
    order_mutation "a matching peer cannot send a wrong payload"
      ~module_file:"session_theory.march" ~lemma:"send_step_exact"
      ~target:"      LSend(x, y, k) -> if x == t && y == p do StepOk(k) else StepBad end"
      ~replacement:"      LSend(x, _, k) -> if x == t do StepOk(k) else StepBad end";
    order_mutation "a pick must identify its receiver"
      ~module_file:"session_theory.march" ~lemma:"action_endpoints"
      ~target:"      ActPick(_, t, _, _) -> t"
      ~replacement:"      ActPick(f, _, _, _) -> f" ]

let field_tests =
  [ gated "strict callers read messages, check thresholds and compose plot updates" (fun () ->
        let out = run ~expect_success:true {|mod FieldCaller do
  cap verified
  @[lemma]
  fn payload(j : String, r : String, t : String, e : String, data : String)
    : {Unit | Channel.msg_payload(Channel.make_msg(j, r, t, e, data)) == data} do
    Channel.make_msg_fields(j, r, t, e, data)
  end
  @[lemma]
  fn inclusive(l : Logger.Level) : {Unit | Logger.level_enabled(l, l)} do
    Logger.level_enabled_order(l, l)
  end
  @[lemma]
  fn resize(p : Plot.Plot, w : Int, h : Int, t : String)
    : {Unit | Plot.plot_width(Plot.set_title(Plot.set_size(p, w, h), t)) == w &&
              Plot.plot_title(Plot.set_title(Plot.set_size(p, w, h), t)) == Plot.plot_label_value(t)} do
    Plot.set_size_fields(p, w, h)
    Plot.set_title_fields(Plot.set_size(p, w, h), t)
  end
end
|} in
        expect out ~line:6 ~callee:"payload" "proved";
        expect out ~line:10 ~callee:"inclusive" "proved";
        expect out ~line:17 ~callee:"resize" "proved");
    order_mutation "message construction must keep the two references distinct"
      ~module_file:"channel.march" ~lemma:"make_msg_fields"
      ~target:"    ChannelMsg(join_ref, ref, topic, event, payload)"
      ~replacement:"    ChannelMsg(ref, join_ref, topic, event, payload)";
    order_mutation "the message reference accessor must read the second field"
      ~module_file:"channel.march" ~lemma:"make_msg_fields"
      ~target:"    match m do | ChannelMsg(_, r, _, _, _) -> r end"
      ~replacement:"    match m do | ChannelMsg(r, _, _, _, _) -> r end";
    order_mutation "socket assignment keeps earlier bindings"
      ~module_file:"channel.march" ~lemma:"assign_fields"
      ~target:"      ChannelSocket(t, cp, tp, Cons((key, value), a), jr)"
      ~replacement:"      ChannelSocket(t, cp, tp, Cons((key, value), Nil), jr)";
    order_mutation "the log threshold includes equality"
      ~module_file:"logger.march" ~lemma:"level_enabled_order"
      ~target:"    level_rank(level) >= level_rank(min_level)"
      ~replacement:"    level_rank(level) > level_rank(min_level)";
    order_mutation "a log source is independent of the message"
      ~module_file:"logger.march" ~lemma:"log_entry_fields"
      ~target:"  fn entry_source(e)  do match e do LogEntry(_, _, _, s, _) -> s end end"
      ~replacement:"  fn entry_source(e)  do match e do LogEntry(_, s, _, _, _) -> s end end";
    order_mutation "setting a title must preserve the margin"
      ~module_file:"plot.march" ~lemma:"set_title_fields"
      ~target:"    { p with title: Some(t) }"
      ~replacement:"    { p with title: Some(t), margin: 0 }";
    order_mutation "appending a labeled series must keep the new label"
      ~module_file:"plot.march" ~lemma:"add_labeled_series_contents"
      ~target:"    let colored = color_series({ s with label: Some(lbl) }, idx)"
      ~replacement:"    let colored = color_series(s, idx)" ]

let http_tests =
  [ gated "a strict caller composes request updates across a change of body type" (fun () ->
        let out = run ~expect_success:true {|mod RequestCaller do
  cap verified
  @[lemma]
  fn retarget(req : Http.Request(a), h : String, p : String, data : b)
    : {Unit | Http.host(Http.set_body(Http.set_path(Http.set_host(req, h), p), data)) == h &&
              Http.path(Http.set_body(Http.set_path(Http.set_host(req, h), p), data)) == p &&
              Http.body(Http.set_body(Http.set_path(Http.set_host(req, h), p), data)) == data &&
              Http.method(Http.set_body(Http.set_path(Http.set_host(req, h), p), data)) == Http.method(req) &&
              Http.scheme(Http.set_body(Http.set_path(Http.set_host(req, h), p), data)) == Http.scheme(req) &&
              Http.port(Http.set_body(Http.set_path(Http.set_host(req, h), p), data)) == Http.port(req) &&
              Http.query(Http.set_body(Http.set_path(Http.set_host(req, h), p), data)) == Http.query(req) &&
              Http.headers(Http.set_body(Http.set_path(Http.set_host(req, h), p), data)) == Http.headers(req)} do
    Http.set_host_fields(req, h)
    Http.set_path_fields(Http.set_host(req, h), p)
    Http.set_body_fields(Http.set_path(Http.set_host(req, h), p), data)
  end
  @[lemma]
  fn transport(req : Http.Request(a), m : Http.Method, s : Http.Scheme, p : Int)
    : {Unit | Http.port(Http.set_port(Http.set_scheme(Http.set_method(req, m), s), p)) == Some(p) &&
              Http.method(Http.set_port(Http.set_scheme(Http.set_method(req, m), s), p)) == m &&
              Http.scheme(Http.set_port(Http.set_scheme(Http.set_method(req, m), s), p)) == s &&
              Http.body(Http.set_port(Http.set_scheme(Http.set_method(req, m), s), p)) == Http.body(req)} do
    Http.set_method_fields(req, m)
    Http.set_scheme_fields(Http.set_method(req, m), s)
    Http.set_port_fields(Http.set_scheme(Http.set_method(req, m), s), p)
  end
end
|} in
        expect out ~line:15 ~callee:"retarget" "proved";
        expect out ~line:25 ~callee:"transport" "proved");
    gated "strict callers classify arbitrary response codes and retain extension methods" (fun () ->
        let out = run ~expect_success:true {|mod ResponseCaller do
  cap verified
  @[lemma]
  fn classify(n : Int, hs : List(Http.Header), data : a)
    : {Unit | Http.response_status_code(Response(Status(n), hs, data)) == n &&
              Http.response_is_success(Response(Status(n), hs, data)) == (n >= 200 && n < 300) &&
              Http.response_is_redirect(Response(Status(n), hs, data)) == (n >= 300 && n < 400) &&
              Http.response_headers(Response(Status(n), hs, data)) == hs &&
              Http.response_body(Response(Status(n), hs, data)) == data} do
    Http.status_code_value(n)
    Http.response_fields(Status(n), hs, data)
    Http.response_code(Response(Status(n), hs, data))
    Http.response_ranges(Response(Status(n), hs, data))
  end
  @[lemma]
  fn extension(name : String) : {Unit | Http.method_to_string(Other(name)) == name} do
    Http.other_method_name(name)
  end
end
|} in
        expect out ~line:13 ~callee:"classify" "proved";
        expect out ~line:17 ~callee:"extension" "proved");
    order_mutation "the spelling of an extension method must survive"
      ~module_file:"http.march" ~lemma:"other_method_name"
      ~target:"    Other(s) -> s"
      ~replacement:{|    Other(_) -> "GET"|};
    order_mutation "created must be 201 even though 200 is also successful"
      ~module_file:"http.march" ~lemma:"named_status_codes"
      ~target:"  fn status_created() : Status do Status(201) end"
      ~replacement:"  fn status_created() : Status do Status(200) end";
    order_mutation "the response must keep its headers"
      ~module_file:"http.march" ~lemma:"response_fields"
      ~target:"    Response(_, h, _) -> h"
      ~replacement:"    Response(_, _, _) -> Nil";
    order_mutation "reading the code must not replace the response status"
      ~module_file:"http.march" ~lemma:"response_code"
      ~target:"    status_code(response_status(resp))"
      ~replacement:"    200";
    order_mutation "300 must not be classified as a successful response"
      ~module_file:"http.march" ~lemma:"response_ranges"
      ~target:"    c >= 200 && c < 300"
      ~replacement:"    c >= 200 && c <= 300";
    order_mutation "request getter must return its own String field"
      ~module_file:"http.march" ~lemma:"request_fields"
      ~target:"    Request(_, _, h, _, _, _, _, _) -> h"
      ~replacement:"    Request(_, _, _, _, pa, _, _, _) -> pa";
    order_mutation "ignoring the new port breaks the read after write law"
      ~module_file:"http.march" ~lemma:"set_port_fields"
      ~target:"    Request(m, sc, h, _, pa, q, hd, bd) -> Request(m, sc, h, Some(new_port), pa, q, hd, bd)"
      ~replacement:"    Request(m, sc, h, p, pa, q, hd, bd) -> Request(m, sc, h, p, pa, q, hd, bd)";
    order_mutation "writing the host must preserve the path"
      ~module_file:"http.march" ~lemma:"set_host_fields"
      ~target:"    Request(m, sc, _, p, pa, q, hd, bd) -> Request(m, sc, new_host, p, pa, q, hd, bd)"
      ~replacement:"    Request(m, sc, _, p, _, q, hd, bd) -> Request(m, sc, new_host, p, new_host, q, hd, bd)";
    order_mutation "changing the body type must preserve the optional query"
      ~module_file:"http.march" ~lemma:"set_body_fields"
      ~target:"    Request(m, sc, h, p, pa, q, hd, _) -> Request(m, sc, h, p, pa, q, hd, new_body)"
      ~replacement:"    Request(m, sc, h, p, pa, _, hd, _) -> Request(m, sc, h, p, pa, None, hd, new_body)";
    order_mutation "prepending a sanitized header must keep earlier headers"
      ~module_file:"http.march" ~lemma:"prepend_header_fields"
      ~target:"      Request(m, sc, h, p, pa, q, Cons(header, hd), bd)"
      ~replacement:"      Request(m, sc, h, p, pa, q, Cons(header, Nil), bd)";
    order_mutation "replacing a query must preserve headers"
      ~module_file:"http.march" ~lemma:"replace_query_fields"
      ~target:"    Request(m, sc, h, p, pa, _, hd, bd) -> Request(m, sc, h, p, pa, value, hd, bd)"
      ~replacement:"    Request(m, sc, h, p, pa, _, hd, bd) -> Request(m, sc, h, p, pa, value, Nil, bd)" ]

let tests =
  [ gated "std_len_append: List.len_append gives the caller len(append) (without it: a skip)" (fun () ->
        let body call =
          "  fn a(xs : {List(Int) | len(_) == 1}, ys : {List(Int) | len(_) == 2}) : Int do\n" ^ call
          ^ "    need3(List.append(xs, ys))\n  end\n"
        in
        let out = run (prog (body "    List.len_append(xs, ys)\n")) in
        expect out ~line:8 ~callee:"need3" "proved";
        let out = run (prog (body "")) in
        U.not_proved out ~line:7 ~callee:"need3");
    gated "std_reverse_reverse: reverse(reverse(xs)) == xs from the accumulator lemma chain" (fun () ->
        let out =
          run (prog "  fn b(xs : List(Int)) : Int do\n    List.reverse_reverse(xs)\n    need_eq(xs, List.reverse(List.reverse(xs)))\n  end\n")
        in
        expect out ~line:8 ~callee:"need_eq" "proved");
    gated "std_take_drop: append(take(xs, n), drop(xs, n)) == xs" (fun () ->
        let out =
          run
            (prog
               "  fn c(xs : List(Int), n : Int) : Int do\n    List.take_drop(xs, n)\n    need_eq(xs, List.append(List.take(xs, n), List.drop(xs, n)))\n  end\n")
        in
        expect out ~line:8 ~callee:"need_eq" "proved");
    gated "std_len_take: len(take(xs, n)) == n for 0 <= n <= len(xs)" (fun () ->
        let out =
          run
            (prog
               "  fn d(xs : List(Int), n : {Int | _ >= 0 && _ <= len(xs)}) : Int do\n    List.len_take(xs, n)\n    need_n(n, List.take(xs, n))\n  end\n")
        in
        expect out ~line:7 ~callee:"List.len_take" "proved";
        expect out ~line:8 ~callee:"need_n" "proved");
    gated "std_len_take: an out-of-range n gives no fact (lemma_unproved_call)" (fun () ->
        let out =
          run
            (prog
               "  fn d(xs : List(Int), n : Int) : Int do\n    List.len_take(xs, n)\n    need_n(n, List.take(xs, n))\n  end\n")
        in
        if not (List.exists (fun l -> contains l "[lemma_unproved_call]") (lines out)) then
          Alcotest.failf "expected lemma_unproved_call:\n%s" out;
        U.not_proved out ~line:8 ~callee:"need_n");
    gated "std_filter_len: filter's proved length contract, len(_) <= len(xs)" (fun () ->
        let out = run (prog "  fn e(xs : List(Int)) : Int do need_le(xs, List.filter(xs, fn x -> x > 0)) end\n") in
        expect out ~line:6 ~callee:"need_le" "proved");
    gated "collection laws compose in a strict caller" (fun () ->
        let out = run ~expect_success:true {|mod CollectionCaller do
  cap verified
  @[lemma]
  fn split(xs : List(a), n : Int)
    : {Unit | List.append(Tuple.first(List.split_at(xs, n)), Tuple.second(List.split_at(xs, n))) == xs} do
    List.split_at_rejoin(xs, n)
  end
  @[lemma]
  fn shorter(xs : List(a), ys : List(b))
    : {Unit | len(List.zip(xs, ys)) <= len(xs) && len(List.zip(xs, ys)) <= len(ys)} do
    List.len_zip(xs, ys)
  end
  @[lemma]
  fn round_trip(xs : List(Int), ys : {List(Bool) | len(_) == len(xs)})
    : {Unit | List.unzip(List.zip(xs, ys)) == (xs, ys)} do
    List.unzip_zip(xs, ys)
  end
  @[lemma]
  fn first_error(x : a, err : e, rest : List(Result(a, e)))
    : {Unit | Result.collect(Cons(Ok(x), Cons(Err(err), rest))) == Err(err)} do
    Result.collect_first_err(err, rest)
    Result.collect_ok_cons(x, Cons(Err(err), rest))
  end
end
|} in
        expect out ~line:6 ~callee:"split" "proved";
        expect out ~line:11 ~callee:"shorter" "proved";
        expect out ~line:16 ~callee:"round_trip" "proved";
        expect out ~line:22 ~callee:"first_error" "proved";
        List.iter (fun (file, laws) ->
            let rows = stdlib_lemma_rows ~file out in
            List.iter (fun law ->
                if not (List.mem ("trusted", law) rows) then
                  Alcotest.failf "missing verified law %s in %s" law file) laws)
          [ "option.march", [ "to_result_some"; "to_result_none" ];
            "result.march", [ "collect_first_err"; "collect_ok_cons"; "collect_nil" ];
            "list.march", [ "tail_opt_cons"; "tail_opt_empty"; "split_at_parts"; "split_at_rejoin";
                            "reverse_snoc"; "zip_cons"; "len_zip"; "unzip_zip" ];
            "deque.march", [ "peek_front_singleton" ];
            "http.march", [ "redirect_range"; "informational_range" ] ]);
    gated "unzip_zip cannot recover a discarded suffix" (fun () ->
        let out = run {|mod Unequal do
  cap verified
  fn invalid(xs : {List(Int) | len(_) == 1}, ys : {List(Bool) | len(_) == 0}) : Unit do
    List.unzip_zip(xs, ys)
    ()
  end
end
|} in
        expect out ~line:4 ~callee:"List.unzip_zip" "violated");
    gated "a strict caller composes list and deque order laws" (fun () ->
        let out = run ~expect_success:true {|mod CollectionOrder do
  cap verified
  @[lemma]
  fn batches(left : List(List(a)), right : List(List(a)))
    : {Unit | List.concat(List.append(left, right)) == List.append(List.concat(left), List.concat(right))} do
    List.concat_append(left, right)
  end
  @[lemma]
  fn numbered(xs : List(a), i : Int)
    : {Unit | len(List.enumerate(xs)) == len(xs) &&
        List.nth_opt(List.enumerate(xs), i) == List.indexed_option(i, List.nth_opt(xs, i))} do
    List.len_enumerate(xs)
    List.nth_enumerate(xs, i)
  end
  @[lemma]
  fn joined(left : List(a), right : List(a))
    : {Unit | Deque.to_list(Deque.concat(Deque.from_list(left), Deque.from_list(right))) == List.append(left, right) &&
        Deque.size(Deque.concat(Deque.from_list(left), Deque.from_list(right))) == len(left) + len(right)} do
    Deque.to_list_from_list(left)
    Deque.to_list_from_list(right)
    Deque.size_from_list(left)
    Deque.size_concat(Deque.from_list(left), Deque.from_list(right))
    Deque.to_list_concat(Deque.from_list(left), Deque.from_list(right))
  end
end
|} in
        expect out ~line:6 ~callee:"batches" "proved";
        expect out ~line:13 ~callee:"numbered" "proved";
        expect out ~line:23 ~callee:"joined" "proved");
    order_mutation "reversing each concat batch breaks the contents law"
      ~module_file:"list.march" ~lemma:"concat_cons"
      ~target:"    Cons(xs, rest) -> concat_onto(rest, reverse_onto(xs, acc))"
      ~replacement:"    Cons(xs, rest) -> concat_onto(rest, reverse_onto(reverse(xs), acc))";
    order_mutation "numbering from one breaks lookup even though the length is unchanged"
      ~module_file:"list.march" ~lemma:"nth_enumerate"
      ~target:"    enumerate_onto(xs, 0, Nil)"
      ~replacement:"    enumerate_onto(xs, 1, Nil)";
    order_mutation "reversing the right deque breaks concatenation order"
      ~module_file:"deque.march" ~lemma:"to_list_concat"
      ~target:"    push_all(to_list(d2), d1)"
      ~replacement:"    push_all(List.reverse(to_list(d2)), d1)";
    order_mutation "dropping a successful value breaks the collect law"
      ~module_file:"result.march" ~lemma:"collect_ok_cons"
      ~target:"      Ok(x)  -> collect_onto(rest, Cons(x, acc))"
      ~replacement:"      Ok(_)  -> collect_onto(rest, acc)";
    gated "strict caller reconstructs the original list from either deque pop" (fun () ->
        let out = run ~expect_success:true {|mod PopOrder do
  cap verified
  @[lemma]
  fn both_ends(xs : List(a))
    : {Unit | Deque.pop_front_contents(len(xs), Deque.pop_front(Deque.from_list(xs))) == Some(xs) &&
        Deque.pop_back_contents(len(xs), Deque.pop_back(Deque.from_list(xs))) == Some(xs)} do
    Deque.size_from_list(xs)
    Deque.to_list_from_list(xs)
    Deque.to_list_pop_front(Deque.from_list(xs))
    Deque.to_list_pop_back(Deque.from_list(xs))
  end
end
|} in
        expect out ~line:10 ~callee:"both_ends" "proved");
    order_mutation "front pop must reverse the back list"
      ~module_file:"deque.march" ~lemma:"to_list_pop_front"
      ~target:"    Deque(n, Nil, other) -> pop_reversed_front(n, List.reverse(other))"
      ~replacement:"    Deque(n, Nil, other) -> pop_reversed_front(n, other)";
    order_mutation "back pop must reverse the front list"
      ~module_file:"deque.march" ~lemma:"to_list_pop_back"
      ~target:"    Deque(n, other, Nil) -> pop_reversed_back(n, List.reverse(other))"
      ~replacement:"    Deque(n, other, Nil) -> pop_reversed_back(n, other)";
    order_mutation "a successful pop must decrement the stored size"
      ~module_file:"deque.march" ~lemma:"to_list_pop_front"
      ~target:"    Deque(n, Cons(x, rest), other) -> (Some(x), Deque(n - 1, rest, other))"
      ~replacement:"    Deque(n, Cons(x, rest), other) -> (Some(x), Deque(n, rest, other))";
    gated "stdlib lemmas: every shipped lemma is admitted from the manifest (trusted, not re-proved)" (fun () ->
        let out = run "mod U do\n  fn f(n : Int) : Int do n end\nend\n" in
        let check_file file lemmas =
          let rows = stdlib_lemma_rows ~file out in
          List.iter
            (fun name ->
              if not (List.mem ("trusted", name) rows) then
                Alcotest.failf "%s: %s is not admitted from the manifest" file name;
              if List.exists (fun (v, c) -> c = name && v <> "trusted") rows then
                Alcotest.failf "%s: %s was re-proved although the manifest matches" file name)
            lemmas
        in
        check_file "list.march"
          [ "append_nil"; "append_assoc"; "len_append"; "nth_opt_append_right"; "nth_opt_in_bounds";
            "reverse_onto_append"; "reverse_append"; "reverse_reverse"; "len_reverse_onto";
            "len_reverse"; "len_take_onto"; "len_take"; "len_drop"; "take_onto_drop"; "take_drop";
            "is_empty_len"; "head_opt_nth_opt"; "head_opt_append"; "reverse_onto_single";
            "drop_last_snoc"; "len_drop_last"; "drop_drop"; "drop_beyond"; "take_beyond";
            "nth_opt_drop"; "nth_opt_take"; "nth_opt_reverse"; "take_nil"; "take_cons"; "take_take";
            "drop_take"; "len_sort"; "sort_sorted"; "sort_idempotent"; "multiset_reverse";
            "sort_append_comm"; "sort_reverse"; "sort_append_sort"; "sum_int_sort";
            "occurrences_append"; "occurrences_reverse" ];
        check_file "list.march"
          [ "head_opt_is_head"; "tail_opt_is_tail"; "nth_opt_is_nth"; "head_tail_cons"; "head_is_nth"; "last_is_nth";
            "min_onto_le"; "max_onto_ge"; "minimum_maximum_head"; "head_opt_reverse_is_last" ];
        check_file "queue.march" [ "peek_front_is_head"; "peek_back_is_last" ];
        check_file "bigint.march"
          [ "limb_split"; "value_normalize"; "value_add_digits"; "value_mul_digit"; "value_sub_digits";
            "limbs_add_digits"; "to_integer_negate"; "to_integer_zero_one"; "value_div_digit" ];
        check_file "crypto.march" [ "diff_count_ge"; "diff_count_same"; "diff_count_zero_equal" ];
        check_file "authority.march"
          [ "segs_prefix_reflexive"; "segs_prefix_transitive"; "segs_prefix_antisymmetric";
            "segs_prefix_not_longer"; "segs_prefix_append"; "rev_rev"; "append_cons"; "append_nil";
            "rev_involutive"; "has_text_rev"; "fold_segments_clean"; "clean_segments_clean";
            "fold_segments_of_clean"; "clean_segments_idempotent"; "drop_last_empty_drops_one";
            "all_member_weaken"; "all_member_reflexive"; "all_member_has"; "all_member_transitive";
            "bad_method_sound"; "bad_method_complete"; "scope_sorts_disjoint"; "has_layer_is_layer_in";
            "top_frame_in_force"; "same_frame_same_sort"; "drop_mocks_keeps_limits"; "drop_mocks_idempotent";
            (* 2026-12-31 *)
            "starts_with_any_step"; "starts_with_any_weaken"; "prefixes_under_weaken"; "prefixes_under_reflexive";
            "prefixes_under_admit"; "prefixes_under_transitive"; "names_admitted_has"; "name_scope_monotone";
            "name_admits_weaken"; "names_admitted_weaken"; "names_admitted_reflexive"; "names_admitted_transitive";
            "cut_keeps_refusal"; "cut_keeps_mock"; "no_verdict_refuses"; "no_verdict_no_mock"; "mock_layer_steps"; "mock_found_steps";
            "real_layer_mock_steps"; "passing_layer_steps"; "failing_layer_refuses";
            "mock_layer_never_refuses"; "refusal_is_no_mock"; "all_pass_unrefused"; "refusal_ignores_outside";
            "unrefused_all_pass"; "unmocked_keeps_refusal"; "drop_mocks_no_mock"; "mocked_is_admitted";
            "no_mock_none_found"; "lattice_depth"; "lattice_parent_differs"; "kind_subsumes_reflexive";
            "kind_subsumes_transitive"; "kind_subsumes_antisymmetric"; "has_text_cons"; "kind_chain_is_subsumes";
            "kind_chain_monotone" ];
        check_file "swim.march"
          [ "ack_probe_idempotent"; "ack_probe_commutes"; "stale_ack_ignored"; "acked_never_overdue";
            "ack_never_makes_overdue"; "overdue_is_stable" ];
        check_file "membership.march"
          [ "key_cmp_reflexive"; "key_cmp_antisymmetric"; "key_cmp_transitive"; "key_cmp_strict_transitive";
            "refutation_wins"; "severity_breaks_ties"; "stale_alive_loses"; "restart_outranks";
            "verdict_same_creation"; "supersedes_reflexive"; "supersedes_total"; "supersedes_transitive";
            "supersedes_antisymmetric"; "supersedes_follows_key" ];
        check_file "consistent_hash.march" [ "ring_insert_length" ];
        check_file "hamt.march"
          [ "hash_slot_range"; "bitmap_has_set"; "bitmap_has_set_other"; "bitmap_has_clear"; "bitmap_has_clear_other";
            "bitmap_rank_range"; "bitmap_rank_le_popcount"; "bitmap_rank_below_popcount"; "bitmap_rank_monotone";
            "bitmap_rank_strict"; "bitmap_rank_set_higher"; "bitmap_rank_set_lower"; "bitmap_popcount_set";
            "len_list_insert_at"; "list_insert_at_hit"; "list_insert_at_before"; "list_insert_at_after";
            "len_list_replace_at"; "list_replace_at_hit"; "list_replace_at_other"; "len_list_delete_at";
            "list_delete_at_before"; "list_delete_at_after"; "branch_insert_keeps_shape"; "branch_insert_then_get";
            "branch_insert_keeps_others"; "bitmap_rank_step"; "bitmap_rank_all"; "bitmap_rank_top"; "bitmap_set_below";
            "bitmap_set_32"; "bitmap_clear_range"; "bitmap_rank_clear_higher"; "bitmap_rank_clear_lower";
            "bitmap_popcount_clear"; "list_insert_at_nil"; "list_insert_at_front"; "list_insert_at_back" ];
        check_file "random.march"
          [ "mask32_range"; "mask32_idempotent"; "mask32_keeps_a_word"; "mask32_drops_high_bits"; "mul32_range";
            "out_word_range"; "join52_range"; "join52_keeps_low"; "join62_range"; "sign_bit_is_a_bit";
            "sign_bit_reads_bit_31"; "smear_right_covers"; "smear_right_zero"; "span_pick_range";
            "span_pick_single"; "span_pick_small"; "remove_nth_head" ];
        check_file "datetime.march"
          (* Lemmas whose proof passes a call of a calendar loop to another
             lemma (`days_round_trip`, `add_days_exact`, …) have no row in a
             program that does not use them: the loops are reflected on
             demand.  `reflect-loops` checks a caller of those. *)
          [ "leap_count_step"; "year_step"; "find_year_fwd_keeps"; "find_year_bwd_keeps";
            "find_month_keeps"; "months_fill_year"; "split_day";
            "timestamp_round_trip"; "from_timestamp_time_valid"; "from_timestamp_date_valid";
            "diff_after_add"; "compare_antisymmetric" ];
        check_file "global_registry.march"
          [ "tiebreak_reflexive"; "tiebreak_total"; "tiebreak_transitive"; "earliest_stamp_commutes"; "earliest_stamp_associates"; "earliest_stamp_idempotent";
            "earliest_stamp_unstamped"; "earliest_stamp_never_later" ];
        check_file "topology.march"
          [ "may_open_unranked"; "may_open_waits_for_sync"; "may_open_waits_after_rejoin";
            "may_open_fills_shortfall"; "may_open_after_settle"; "may_open_stays"; "may_open_fewer_others";
            "settled_stays" ];
        check_file "dist_supervisor.march" [ "find_child_go_in_range"; "find_child_in_range" ];
        check_file "cluster_load.march" [ "nth_or_head"; "nth_or_tail"; "wire_positions"; "wire_keeps_scores" ];
        check_file "node_queue.march" [ "line_size_join"; "line_answer_waiting"; "fits_when_empty"; "fits_monotone" ];
        check_file "merkle.march" [ "size_leaves"; "size_leaf_hashes"; "size_positive"; "contains_root_hash" ];
        check_file "option.march" [ "zip_some_some"; "zip_none_left"; "zip_some_none"; "to_list_some"; "to_list_none" ];
        check_file "result.march" [ "to_option_err"; "to_option_to_result" ];
        check_file "math.march" [ "checked_mod_is_some"; "clamp_int_identity"; "min_max_absorption" ];
        check_file "tuple.march" [ "to_list_make"; "zip_agrees"; "unzip_zip" ];
        check_file "list.march" [ "empty_nil"; "singleton_cons"; "length_matches_len"; "length_cons" ];
        check_file "duration.march" [ "milliseconds_round_trip"; "multiply_milliseconds" ];
        check_file "decimal.march"
          (* The other Decimal lemmas (`add_exact`, `compare_by_value`, ...)
             show a row only in a program that uses them, as DateTime's loop
             lemmas do; the mutation tests cover those. *)
          [ "from_int_fields"; "scaled_fields"; "zero_coefficient"; "abs_fields"; "mul_fields";
            "ten_pow_positive"; "pow10_is_ten_pow"; "scale_up_value"; "add_at_own_scale"; "sub_at_own_scale";
            "compare_reflexive"; "compare_antisymmetric"; "compare_transitive"; "order_swap" ];
        check_file "tls.march" [ "config_fields"; "client_defaults"; "server_defaults"; "version_codes" ];
        check_file "net_frame.march"
          [ "protocol_constants"; "overhead_parts"; "window_accept_iff_fresh"; "window_refuses_replay" ];
        check_file "sorted_set.march"
          [ "avl_height_is_depth"; "balance_keeps_list"; "balance_restores_avl"; "delete_min_avl"; "delete_min_list"; "tree_size_is_length" ];
        check_file "ordered_map.march"
          [ "avl_height_is_depth"; "balance_keeps_list"; "balance_restores_avl"; "delete_min_avl"; "delete_min_list"; "tree_size_is_length" ];
        check_file "json.march" [ "error_context" ];
        check_file "range.march" [ "new_endpoints"; "stop_boundary"; "first_nonzero"; "size_nonzero" ];
        check_file "map.march"
          [ "get_leaf"; "get_bucket"; "split_get_first"; "split_get_second"; "split_get_other"; "bucket_insert_hit";
            "bucket_insert_other"; "insert_then_get"; "insert_other_hash"; "insert_same_hash"; "split_path";
            "insert_keeps_path"; "bucket_remove_hit"; "bucket_remove_other"; "remove_bucket_hit"; "remove_leaf_get";
            "get_empty"; "empty_paths"; "get_after_insert"; "get_after_insert_other"; "insert_keeps_paths";
            "wf_path_ok"; "wf_replaced_from"; "wf_widened_from"; "wf_narrowed_from"; "bucket_insert_ok";
            "bucket_remove_ok"; "split_wf"; "insert_keeps_wf"; "low_slot_found"; "wf_lone"; "remove_branch_wf";
            "remove_keeps_wf"; "empty_well_formed"; "insert_keeps_well_formed"; "remove_keeps_well_formed";
            "well_formed_paths"; "lone_slot"; "get_beside_deleted"; "remove_branch_get_kept"; "remove_branch_get_lone";
            "remove_branch_get_gone"; "remove_then_get"; "remove_other"; "get_after_remove"; "get_after_remove_other";
            "matching_bucket_hit"; "off_path_from"; "after_from"; "before_from"; "matching_node"; "entries_match_get";
            "to_list_match_get"; "fold_node_entries"; "fold_children_entries"; "fold_over_entries"; "merge_val_new";
            "merge_val_both"; "merge_go_wf"; "merge_go_miss"; "merge_go_hit"; "merge_with_keeps_well_formed";
            "get_after_merge_with_absent"; "get_after_merge_with_present"; "get_after_merge_with";
            "merge_opt_commutes"; "merge_opt_idempotent"; "merge_opt_associative"; "merge_with_commutes";
            "merge_with_idempotent"; "merge_with_associative"; "str_eq_same"; "str_same_eq"; "str_bucket_single";
            "str_single"; "str_one_match"; "str_no_bridge"; "str_bridge_path"; "str_unbridged"; "str_merge_steps";
            "str_first_of_matching"; "str_first_key"; "str_get_after_merge_with"; "str_merge_with_keeps_well_formed" ;
            "raw_empty_is"; "str_empty_well_formed"; "str_get_empty"; "str_insert_keeps_well_formed";
            "str_get_after_insert"; "str_get_after_insert_other"; "pairs_total_insert"; "split_total"; "insert_total";
            "total_after_insert"; "total_empty"; "fold_add_value"; "str_total_after_insert"; "get_values_nonneg";
            "insert_keeps_values_nonneg"; "entries_nonneg"; "max_merge_go"; "max_merge_total"; "str_matching_cons";
            "str_entries_match_get" ];
        check_file "vector_clock.march"
          [ "merge_keeps_well_formed"; "slot_after_merge"; "join_commutes"; "join_idempotent"; "join_associative";
            "merge_commutes"; "merge_idempotent"; "merge_associative"; "join_value"; "merge_takes_larger";
            "merge_dominates"; "merge_keeps_counts"; "slot_of_map"; "value_of_map"; "value_of_slot"; "get_of_map";
            "increment_of_map"; "advance_of_map"; "counts_of_slot"; "new_of_map"; "none_counts"; "new_well_formed";
            "new_has_no_slot"; "get_reads_slot"; "increment_keeps_well_formed"; "value_after_increment";
            "slot_after_increment_other"; "increment_keeps_counts"; "counts_value"; "advance_keeps_well_formed";
            "value_after_advance"; "slot_after_advance_other"; "advance_keeps_counts"; "sum_is_total"; "sum_of_new";
            "sum_after_increment" ];
        check_file "crdt.march"
          [ "max_merge_keeps_ok"; "count_after_max_merge"; "max_merge_commutes"; "max_merge_idempotent";
            "max_merge_associative"; "empty_counts"; "none_count"; "some_count"; "count_of_get_or";
            "add_count_keeps_ok"; "count_after_add"; "count_after_add_other"; "add_count_keeps_count_ok";
            "max_merge_takes_larger"; "total_after_add"; "add_count_keeps_nonneg"; "nonneg_count_ok"; "max_merge_total";
            "merge_counts"; "merge_commutes"; "merge_idempotent"; "merge_associative"; "merge_takes_larger";
            "increment_survives_merge"; "increment_commutes_with_merge"; "value_is_total"; "value_after_increment";
            "value_after_add"; "value_after_merge"; "merge_parts"; "value_after_step"; "later_asymmetric";
            "later_transitive"; "later_or_tied"; "tied_same_rank"; "merge_by_picks"; "merge_by_idempotent";
            "merge_by_commutes"; "merge_by_tied"; "merge_by_commutes_in_text"; "merge_by_associative"; "set_wins";
            "merge_is_merge_by"; "merge_ord_by_picks"; "merge_ord_by_commutes_in_get";
            "merge_ord_by_commutes_in_clock"; "merge_ord_by_idempotent"; "live_tags_empty"; "any_alive_append"; "rebuild_hit"; "rebuild_miss"; "join_hit";
            "join_miss"; "tags_after_merge"; "buried_after_merge"; "holds_after_merge"; "unseen_tag_survives";
            "merge_self"; "new_is_empty"; "holds_key_is_holds"; "bury_has"; "gone_after_remove";
            "tags_after_remove_other"; "buried_after_remove"; "remove_spares_unseen_add"; "add_keeps_well_formed";
            "holds_after_add" ];
        check_file "string.march" [ "concat_byte_size"; "concat_empty"; "concat_is_empty" ];
        check_file "deque.march" [ "to_list_concat_assoc"; "peek_front_is_head" ];
        check_file "dataframe.march"
          [ "rename_col_fields"; "schema_cons"; "key_equality"; "limit_plan"; "left_join_plan" ];
        check_file "html.march"
          [ "raw_round_trip"; "trust_html_round_trip"; "trust_attr_round_trip";
            "trust_url_round_trip"; "trust_css_round_trip"; "trust_js_round_trip" ];
        check_file "session_theory.march"
          [ "choice_informed"; "send_step_exact"; "recv_step_exact"; "fragment_composes" ];
        check_file "channel.march"
          [ "assign_fields"; "close_msg_fields"; "make_msg_fields"; "msg_round_trip";
            "new_socket_fields"; "noreply_state"; "reply_fields"; "stop_fields" ];
        check_file "logger.march"
          [ "float_value"; "int_to_level_clamps"; "level_codes"; "level_enabled_order";
            "level_round_trip"; "log_entry_fields"; "log_values" ];
        check_file "plot.march"
          [ "add_labeled_series_contents"; "add_labeled_series_layout"; "add_series_contents"; "add_series_layout";
            "labeled_fields"; "line_series_fields"; "new_fields"; "new_sized_fields";
            "scatter_series_fields"; "set_size_fields"; "set_title_fields"; "set_x_range_fields";
            "set_xlabel_fields"; "set_y_range_fields"; "set_ylabel_fields"; "styled_fields";
            "with_grid_fields"; "with_legend_fields" ];
        check_file "http.march"
          [ "standard_method_names"; "other_method_name"; "named_status_codes"; "status_code_value";
            "response_fields"; "response_round_trip"; "response_code"; "response_ranges";
            "request_fields"; "set_method_fields"; "set_scheme_fields"; "set_host_fields";
            "set_port_fields"; "set_path_fields"; "set_body_fields"; "prepend_header_fields"; "replace_query_fields" ];
        check_file "queue.march"
          [ "to_list_empty"; "to_list_from_list"; "size_from_list"; "to_list_pop_back";
            "peek_front_to_list"; "peek_back_to_list" ];
        check_file "msgpack.march"
          [ "tags_are_disjoint"; "int8_round_trip"; "uint16_round_trip"; "int16_round_trip";
            "uint32_split_join"; "int32_split_join"; "uint32_round_trip"; "int32_round_trip";
            "low_word_split_join"; "from_int64_halves"; "int64_split_join"; "int64_bytes_then";
            "uint64_round_trip"; "int64_round_trip"; "int_round_trip"; "encode_int_is_bytes";
            "encode_int_is_smallest"; "int_width_matches_encoder"; "decoded_int64_fits"; "size16_round_trip";
            "size32_round_trip"; "str_header_round_trip"; "bin_header_round_trip"; "array_header_round_trip";
            "map_header_round_trip"; "str_header_width"; "bin_header_width"; "array_header_width";
            "map_header_width"; "str_header_is_smallest"; "bin_header_is_smallest";
            "array_header_is_smallest"; "map_header_is_smallest"; "list_len_shift"; "list_len_not_negative";
            "append_nil"; "rev_rev"; "bytes_of_is_bytes"; "take_bytes_exact"; "bin_body_round_trip";
            "take_bytes_consumes" ]);
    gated "stdlib_lemma_manifest: a stale manifest entry makes the lemma prove again" (fun () ->
        let entries = In_channel.with_open_bin (manifest_path ()) In_channel.input_all in
        let wrong =
          String.split_on_char '\n' entries
          |> List.map (fun l ->
                 match String.split_on_char '\t' l with
                 | [ "List.len_append"; _ ] -> "List.len_append\t00000000000000000000000000000000"
                 | _ -> l)
          |> String.concat "\n"
        in
        let f = Filename.temp_file "lemmas" ".verified" in
        Out_channel.with_open_bin f (fun oc -> output_string oc wrong);
        Fun.protect ~finally:(fun () -> Sys.remove f) (fun () ->
            let out = run ~env:("MARCH_LEMMA_MANIFEST=" ^ Filename.quote f) "mod U do\n  fn f(n : Int) : Int do n end\nend\n" in
            let rows = stdlib_lemma_rows out in
            if not (List.mem ("proved", "len_append") rows) then
              Alcotest.failf "len_append must be proved again with a stale entry:\n%s" out;
            if not (List.mem ("trusted", "append_nil") rows) then
              Alcotest.failf "the other entries still admit their lemmas:\n%s" out));
    (* `hash` is an unknown function in the logic, so an `impl Hash` cannot
       change a proof and is not part of a lemma's digest.  Before 2027-01-01
       this program proved every `Map` law that reaches `hash` again, and
       about 50 of them ran out of budget there. *)
    gated "stdlib_lemma_manifest: a program's own Hash impl keeps the Map laws admitted" (fun () ->
        let out =
          run "mod U do\n  type Rec = { a : Int, b : Int }\n  derive Eq, Hash for Rec\n  fn f(n : Int) : Int do n end\nend\n"
        in
        let rows = stdlib_lemma_rows ~file:"map.march" out in
        List.iter
          (fun name ->
            if not (List.mem ("trusted", name) rows) then
              Alcotest.failf "map.march: %s is not admitted from the manifest" name;
            if List.exists (fun (v, c) -> c = name && v <> "trusted") rows then
              Alcotest.failf "map.march: %s was proved again although only a Hash impl was added" name)
          [ "key_hash_range"; "get_after_insert"; "get_after_insert_other"; "wf_leaf" ]);
    Alcotest.test_case "stdlib_lemma_manifest: stdlib/lemmas.verified is fresh" `Slow (fun () ->
        if not (U.z3_available ()) then Alcotest.skip ();
        let root = Test_helpers.march_project_root () in
        let out = Filename.temp_file "manifest" ".out" in
        let rc =
          Test_helpers.Sys.command
            (Printf.sprintf "cd %s && MARCH_BIN=%s scripts/gen-lemma-manifest.sh --check > %s 2>&1"
               (Filename.quote root) (Filename.quote (U.exe ())) (Filename.quote out))
        in
        let text = In_channel.with_open_bin out In_channel.input_all in
        Sys.remove out;
        if rc <> 0 then Alcotest.failf "stdlib/lemmas.verified is stale (run scripts/gen-lemma-manifest.sh):\n%s" text) ]
  @ indexing_tests @ queue_tests @ sort_tests @ multiset_tests @ impl_mutation_tests @ string_order_tests @ html_escape_tests @ js_css_escape_tests
  @ string_prefix_tests @ authority_mutation_tests
  @ [ gated "the production merge uses the strict part of either comparator form" (fun () ->
        let out = U.run {|mod CheckedComparators do
  cap verified
  needs IO.Console
  fn ascending(x : Int, y : Int) : Bool do x < y end
  fn descending(x : Int, y : Int) : Bool do x >= y end
  fn strict_order(x : Int, y : Int) : {Bool | _ == (x < y)} do
    List.strict_before(x, y, ascending)
  end
  fn reverse_order(x : Int, y : Int) : {Bool | _ == (x > y)} do
    List.strict_before(x, y, descending)
  end
  fn sorting(xs : List(Int)) : List(Int) needs IO.Console do
    List.sort_by(xs, fn (a, b) -> do
      println(a)
      a < b
    end)
  end
end
|} in
        U.expect out ~uses:"List.strict_before" ~line:6 ~callee:"strict_order" "proved";
        U.expect out ~uses:"List.strict_before" ~line:9 ~callee:"reverse_order" "proved";
        List.iter (fun code ->
          if U.has_code out code then Alcotest.failf "the sort callers must check without %s:\n%s" code out)
          ["refinement_unverified"; "callback_arity_mismatch"; "type_mismatch"]);
      gated "the bottom-up merge model preserves the multiset for every choice schedule" (fun () ->
        let path = "refine/quantifiers/merge_replay.march" in
        let staged = Filename.concat (Filename.dirname Sys.executable_name) path in
        let file = if Sys.file_exists staged then staged else Filename.concat "test" path in
        let out = U.run (In_channel.with_open_bin file In_channel.input_all) in
        let rows = List.filter (fun line -> U.contains line "\tuser\t") (String.split_on_char '\n' out) in
        if List.length rows <> 42 || List.exists (fun line -> not (String.starts_with ~prefix:"proved\t" line)) rows
           || U.has_code out "lemma_unproved" || U.has_code out "refinement_unverified"
        then Alcotest.failf "expected every merge model obligation to prove:\n%s" out);
      gated "a cyclic comparator fails the strict transitivity law" (fun () ->
        let out = U.run {|mod CyclicComparator do
  cap verified
  fn cyclic(x : Int, y : Int) : Bool do
    (x == 0 && y == 1) || (x == 1 && y == 2) || (x == 2 && y == 0)
  end
  @[lemma]
  fn transitive(x : Int, y : Int, z : Int) : {Unit | !cyclic(x, y) || !cyclic(y, z) || cyclic(x, z)} do
    ()
  end
end
|} in
        U.not_proved out ~line:8 ~callee:"transitive";
        if not (U.has_code out "lemma_unproved" || U.has_code out "refinement_violated") then
          Alcotest.failf "the cyclic comparator was accepted:\n%s" out) ]

(* The cases above, in five groups by what a case re-proves (2027-01-01).

   They were one group, `reflect-stdlib-list`.  A planted-bug case edits one
   stdlib file and proves that file's lemmas again, which takes 25 to 70 s
   for `html.march`, `authority.march` and `map.march`.  With about 240 cases
   the one group ran for 83 minutes on CI's 4-vCPU runner while the other
   three processes had nothing left to do: 134 minutes for the whole suite,
   against a limit of 150, and the `Map` laws of the trie invariant went over
   it.  A group is one process, so the heavy files get a group each
   ([Test_refinecheck] starts them first).  No case was added or removed. *)
let in_group (prefixes : string list) ((name, _, _) : unit Alcotest.test_case) : bool =
  List.exists (fun p -> String.starts_with ~prefix:p name) prefixes

(* `Map`: every case re-proves `map.march`, about 70 s each, so two groups
   (the cases alternate between them). *)
let map_tests, tests = List.partition (in_group [ "Map" ]) tests
let map_tests_1 = List.filteri (fun i _ -> i mod 2 = 0) map_tests
let map_tests_2 = List.filteri (fun i _ -> i mod 2 = 1) map_tests

(* `Hamt`, `VectorClock`, `CRDT` and the four types of `crdt.march`: the files
   `map.march` is built on and the ones built on it. *)
let trie_tests, tests = List.partition (in_group [ "Hamt"; "VectorClock"; "CRDT"; "GCounter"; "PNCounter"; "LWWRegister"; "ORSet" ]) tests

(* Two groups, alternating, as for `Map`: the clock and CRDT laws brought
   this to about 75 cases, each of which re-proves `crdt.march` or a file
   under it. *)
let trie_tests_1 = List.filteri (fun i _ -> i mod 2 = 0) trie_tests
let trie_tests_2 = List.filteri (fun i _ -> i mod 2 = 1) trie_tests

(* `Authority` and the `~H` escapers: `authority.march`, `html.march`. *)
let web_tests, tests = List.partition (in_group [ "Authority"; "Html.escape"; "CSS"; "URL"; "JS" ]) tests
