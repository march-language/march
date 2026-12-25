(* Law coverage and law strength (specs/2026-11-04-law-coverage-design.md; the plan is
   specs/plans/2026-11-04-law-coverage-plan.md).

   Group `law-coverage`.  Every case drives the REAL compiler through
   [Test_refine_unfold]'s helpers (a private HOME and a fresh project directory per
   run) and asserts the printed report lines. *)

module U = Test_refine_unfold
module L = Test_refine_lemma

let gated = U.gated
let contains = U.contains
let lines = U.lines

let coverage ?(env = "") ?(args = "--check --law-coverage") src = U.run ~env ~args src

let m body = "mod M do\n" ^ body ^ "end\n"

let has out l = List.exists (fun x -> x = l || String.starts_with ~prefix:l x) (lines out)

let expect out l =
  if not (has out l) then Alcotest.failf "expected a line starting %S in:\n%s" l out

let expect_no out l = if has out l then Alcotest.failf "expected no line starting %S in:\n%s" l out

let line_of out prefix = List.find_opt (String.starts_with ~prefix) (lines out)

let ends_with out prefix suffix =
  match line_of out prefix with
  | Some l when String.ends_with ~suffix l -> ()
  | Some l -> Alcotest.failf "line %S should end %S" l suffix
  | None -> Alcotest.failf "no line starting %S in:\n%s" prefix out

(* The definition named [name] in [src] (a `mod M do .. end`), parsed only. *)
let parsed_fn src name : March_ast.Ast.fn_def =
  match March_parser.Parse.module_ src with
  | Error _ -> Alcotest.failf "does not parse:\n%s" src
  | Ok m -> (
    match
      List.find_map
        (function
          | March_ast.Ast.DFn (fd, _) when fd.March_ast.Ast.fn_name.March_ast.Ast.txt = name -> Some fd
          | _ -> None)
        m.March_ast.Ast.mod_decls
    with
    | Some fd -> fd
    | None -> Alcotest.failf "no fn %s" name)

let descs fd = List.map (fun (e : March_refinecheck.Law_strength.edit) -> e.March_refinecheck.Law_strength.ed_desc) (March_refinecheck.Law_strength.edits fd)

let edit_tests =
  [ Alcotest.test_case "edits_reverse: return-a-parameter and drop-the-recursive-call" `Quick (fun () ->
        let ds = descs (parsed_fn (m L.defs4_6) "rev") in
        List.iter
          (fun d -> if not (List.mem d ds) then Alcotest.failf "missing edit %S in [%s]" d (String.concat "; " ds))
          [ "return `xs` unchanged"; "drop the recursive call" ]);
    Alcotest.test_case "edits_deterministic: two calls agree" `Quick (fun () ->
        let fd = parsed_fn (m L.defs4_6) "cat" in
        Alcotest.(check (list string)) "same edits" (descs fd) (descs fd));
    Alcotest.test_case "edits_cap: at most 20 edits" `Quick (fun () ->
        let body = String.concat " + " (List.init 30 (fun i -> string_of_int (i + 2))) in
        let fd = parsed_fn (m (Printf.sprintf "  fn f(n : Int) : Int do n + %s end\n" body)) "f" in
        Alcotest.(check int) "capped" 20 (List.length (March_refinecheck.Law_strength.edits fd)));
    Alcotest.test_case "edits_no_self: every edit changes the definition" `Quick (fun () ->
        let fd = parsed_fn (m L.defs4_6) "cat" in
        List.iter
          (fun (e : March_refinecheck.Law_strength.edit) ->
            if e.March_refinecheck.Law_strength.ed_fn = fd then
              Alcotest.failf "edit %S changed nothing" e.March_refinecheck.Law_strength.ed_desc)
          (March_refinecheck.Law_strength.edits fd));
    Alcotest.test_case "edits_kinds: literal, comparison and arm edits are worded as specified" `Quick (fun () ->
        let fd =
          parsed_fn
            (m
               {|  fn g(n : Int) : Int do
    match n < 0 do
      true -> 0
      false -> n
    end
  end
|})
            "g"
        in
        let ds = descs fd in
        List.iter
          (fun d -> if not (List.mem d ds) then Alcotest.failf "missing edit %S in [%s]" d (String.concat "; " ds))
          [ "change 0 to 1"; "change `<` to `<=`"; "swap the results of two match arms"; "return `n` unchanged" ]) ]

let len_cat =
  {|  @[lemma]
  fn len_cat(xs : List(a), ys : List(a)) : {Unit | len(cat(xs, ys)) == len(xs) + len(ys)} do
    match xs do
      Nil -> ()
      Cons(_, t) -> len_cat(t, ys)
    end
  end
|}

let len_rev =
  {|  @[lemma]
  fn len_rev(xs : List(a)) : {Unit | len(rev(xs)) == len(xs)} do
    match xs do
      Nil -> ()
      Cons(h, t) ->
        len_rev(t)
        len_cat(rev(t), Cons(h, Nil))
    end
  end
|}

let strength ?(env = "") src = U.run ~env ~args:"--check --law-strength" src

(* The strength lines printed under the row for [fn] (label "covered" or an impl). *)
let strength_block out ~label fn =
  let ls = lines out in
  let rec skip = function
    | [] -> []
    | l :: rest when String.starts_with ~prefix:(Printf.sprintf "  %s  %s  " label fn) l -> take rest
    | _ :: rest -> skip rest
  and take = function l :: rest when String.starts_with ~prefix:"    " l -> l :: take rest | _ -> [] in
  skip ls

let weak_reverse = m ("  fn lonely(n : Int) : Int do n end\n" ^ L.defs4_6 ^ len_cat ^ len_rev)

let strength_tests =
  [ gated "weak_reverse: a length law leaves `rev` returning its input unchanged" (fun () ->
        let out = strength weak_reverse in
        let b = strength_block out ~label:"covered" "rev" in
        if not (List.exists (String.starts_with ~prefix:"    survives: return `xs` unchanged") b) then
          Alcotest.failf "expected the identity edit to survive len_rev:\n%s" out;
        (* `Cons(h, cat(t, ys))` with its fields swapped does not typecheck: never judged. *)
        if contains out "swap the fields of `Cons`" then Alcotest.failf "an ill-typed edit was judged:\n%s" out);
    gated "still_weak_with_involution: an involution law keeps the identity edit" (fun () ->
        let out =
          strength
            (m
               {|  fn neg(n : Int) : Int do 0 - n end
  @[lemma]
  fn neg_neg(n : Int) : {Unit | neg(neg(n)) == n} do () end
|})
        in
        let b = strength_block out ~label:"covered" "neg" in
        if not (List.exists (String.starts_with ~prefix:"    survives: return `n` unchanged") b) then
          Alcotest.failf "neg(neg(n)) == n holds for the identity, so the edit survives:\n%s" out);
    gated "killed_by_rev_cat: rev_cat rules out the identity edit" (fun () ->
        let out = strength (m (L.defs4_6 ^ len_cat ^ len_rev ^ L.cat_nil ^ L.cat_assoc ^ L.rev_cat)) in
        let b = strength_block out ~label:"covered" "rev" in
        if b = [] then Alcotest.failf "no strength lines for rev:\n%s" out;
        if List.exists (String.starts_with ~prefix:"    survives: return `xs` unchanged") b then
          Alcotest.failf "rev_cat is false for the identity, so the edit is killed:\n%s" out);
    gated "equivalent_dropped: swapping the operands of `+` changes nothing and is not reported" (fun () ->
        let out =
          strength
            (m
               {|  fn add2(a : Int, b : Int) : Int do a + b end
  @[lemma]
  fn add2_def(a : Int, b : Int) : {Unit | add2(a, b) == a + b} do () end
|})
        in
        if contains out "swap the arguments of `+`" then Alcotest.failf "an equivalent edit was reported:\n%s" out;
        if strength_block out ~label:"covered" "add2" = [] then Alcotest.failf "no strength lines for add2:\n%s" out);
    Alcotest.test_case "no_generator: a parameter sort with no generator is not run" `Quick (fun () ->
        (* A reflected function whose parameters have no generator has laws the
           checker cannot admit either (an opaque sort), so this is pinned on
           [judge] and the report directly. *)
        let fd =
          (* A function-typed parameter has no generator (a tuple had none
             until tuples became a predicate sort, 2026-11-06). *)
          parsed_fn (m "  fn first(p : Int -> Int) : Int do\n    p(0)\n  end\n") "first"
        in
        let module LS = March_refinecheck.Law_strength in
        let module LC = March_refinecheck.Law_coverage in
        let dummy = { March_ast.Ast.mod_name = fd.March_ast.Ast.fn_name; mod_decls = [] } in
        let v = LS.judge ~module_:dummy ~name:"first" ~laws:[] ~typecheck:(fun _ -> true) fd in
        Alcotest.(check bool) "not run" true v.LS.v_no_gen;
        let e =
          { LC.e_module = "M"; e_name = "first"; e_public = true; e_span = fd.March_ast.Ast.fn_name.March_ast.Ast.span;
            e_status = LC.Covered [ "law" ]; e_reflection = LC.Uncovered; e_general_by = []; e_reduced_by = []; e_impl = None; e_qname = "first"; e_fd = fd; e_laws = [ "law" ] }
        in
        let ls = LC.report_lines ~strength:(fun _ -> Some v) [ e ] in
        if not (List.mem "    strength: not run (no input generator)" ls) then
          Alcotest.failf "no not-run line in:\n%s" (String.concat "\n" ls);
        if List.exists (fun l -> contains l "0 of 0") ls then Alcotest.failf "reads as zero survivors:\n%s" (String.concat "\n" ls));
    gated "budget_partial: a tiny budget gives a partial verdict" (fun () ->
        let out = strength ~env:"MARCH_LAW_STRENGTH_MS=1" weak_reverse in
        let b = strength_block out ~label:"covered" "rev" in
        if not (List.exists (String.starts_with ~prefix:"    strength: partial (budget), ") b) then
          Alcotest.failf "expected a partial verdict:\n%s" out);
    gated "recursive_edit_calls_itself: the edited copy recurses into itself" (fun () ->
        let out =
          strength
            (m
               {|  fn count(xs : List(a)) : Int do
    match xs do
      Nil -> 0
      Cons(_, t) -> 1 + count(t)
    end
  end
  @[lemma]
  fn count_cons(x : a, xs : List(a)) : {Unit | count(Cons(x, xs)) == 1 + count(xs)} do () end
|})
        in
        let b = strength_block out ~label:"covered" "count" in
        if not (List.exists (String.starts_with ~prefix:"    survives: change 0 to 1") b) then
          Alcotest.failf "with the edit recursing into itself, count_cons still holds:\n%s" out);
    gated "strength_then_lemma_test: strength leaves --lemma-test unchanged" (fun () ->
        let lt out = List.filter (String.starts_with ~prefix:"lemma-test") (lines out) in
        let a = U.run ~args:"--check --lemma-test" weak_reverse in
        let b = U.run ~args:"--check --law-strength --lemma-test" weak_reverse in
        Alcotest.(check (list string)) "lemma-test lines" (lt a) (lt b));
    gated "strength_deterministic: two runs agree" (fun () ->
        (* The default budget is 5 s of wall clock per function, so on a loaded
           machine two runs judge different numbers of edits. *)
        let run () = strength ~env:"MARCH_LAW_STRENGTH_MS=600000" weak_reverse in
        let a = run () in
        let b = run () in
        Alcotest.(check (list string)) "same report"
          (List.filter (fun l -> String.starts_with ~prefix:"law coverage" l || String.starts_with ~prefix:"  " l) (lines a))
          (List.filter (fun l -> String.starts_with ~prefix:"law coverage" l || String.starts_with ~prefix:"  " l) (lines b)));
    gated "strength_json: the strength object on covered entries" (fun () ->
        let out = U.run ~args:"--check --law-coverage-json --law-strength" weak_reverse in
        let recs =
          List.filter_map
            (fun l ->
              if String.starts_with ~prefix:"{\"kind\":\"law-coverage\"" l then Some (Yojson.Safe.from_string l) else None)
            (lines out)
        in
        let open Yojson.Safe.Util in
        let rev = List.find (fun j -> member "fn" j |> to_string = "rev") recs in
        let st = member "strength" rev in
        if st = `Null then Alcotest.failf "no strength on rev:\n%s" out;
        if not (List.exists (fun sv -> member "desc" sv |> to_string = "return `xs` unchanged") (member "survivors" st |> to_list))
        then Alcotest.failf "survivors lack the identity edit:\n%s" out;
        ignore (member "total" st |> to_int);
        ignore (member "undecided" st |> to_int);
        if member "no_generator" st |> to_bool then Alcotest.fail "rev has a generator";
        List.iter
          (fun j ->
            if member "status" j |> to_string <> "covered" && member "strength" j <> `Null then
              Alcotest.failf "an entry that is not covered has no strength:\n%s" out)
          recs) ]

let review_fix_tests =
  [ gated "divergent_edit_not_survivor: an edit that makes the function loop does not survive" (fun () ->
        (* `ro(Cons(h, acc), t)` (its arguments swapped) never terminates on a
           non-empty list; its length law holds only on the inputs that do not
           reach that, which must not make it a survivor. *)
        let out =
          strength
            {|mod D do
  fn ro(lst : List(Int), acc : List(Int)) : List(Int) do
    match lst do
      Nil -> acc
      Cons(h, t) -> ro(t, Cons(h, acc))
    end
  end
  @[lemma]
  fn len_ro(xs : List(Int), acc : List(Int)) : {Unit | len(ro(xs, acc)) == len(xs) + len(acc)} do
    match xs do
      Nil -> ()
      Cons(h, t) -> len_ro(t, Cons(h, acc))
    end
  end
end
|}
        in
        if contains out "survives: swap the arguments of `ro`" then
          Alcotest.failf "a diverging edit was reported as surviving:\n%s" out);
    gated "no_change_not_strong: no behaviour-changing edit never reads as zero survivors" (fun () ->
        let out =
          strength
            (m
               {|  fn one(a : Int, b : Int) : List(Int) do Cons(a + b, Nil) end
  @[lemma]
  fn one_def(a : Int, b : Int) : {Unit | one(a, b) == Cons(a + b, Nil)} do () end
|})
        in
        (* `one`'s edits: swapping the operands of `+` (equivalent, dropped) and
           swapping `Cons`'s fields (ill-typed, not judged). *)
        let b = strength_block out ~label:"covered" "one" in
        Alcotest.(check (list string)) "no edit changed it" [ "    strength: no edit changed its behaviour" ] b);
    gated "impl_unproved_shown: an impl whose law is not proved says so" (fun () ->
        let src =
          m
            {|  interface Monoid(a) do
    fn combine : a -> a -> a
    @[lemma]
    fn combine_assoc(x : a, y : a, z : a) : {Unit | combine(combine(x, y), z) == combine(x, combine(y, z))}
  end
  impl Monoid(Int) do
    fn combine(x, y) do
      if x < 0 do y else x + y end
    end
  end
|}
        in
        let out = coverage src in
        expect out "  impl Monoid for Int: combine  unproved only  ";
        let json = coverage ~args:"--check --law-coverage-json" src in
        let open Yojson.Safe.Util in
        let r =
          List.find_map
            (fun l ->
              if String.starts_with ~prefix:"{\"kind\":\"law-coverage\"" l then Some (Yojson.Safe.from_string l) else None)
            (lines json)
        in
        match r with
        | None -> Alcotest.failf "no record:\n%s" json
        | Some j ->
          Alcotest.(check string) "status" "unproved-only" (member "status" j |> to_string);
          if member "impl" j = `Null then Alcotest.fail "the impl is named");
    gated "qualified calls in an entry module count towards its own laws" (fun () ->
        let out = coverage
          {|mod Sample do
  fn singleton(x : Int) : List(Int) do Cons(x, Nil) end
  @[lemma]
  fn contents(x : Int) : {Unit | Sample.singleton(x) == Cons(x, Nil)} do () end
end
|}
        in
        expect out "law coverage: Sample: 1 of 1 pure functions have a law";
        ends_with out "  covered  singleton  " "(contents)");
    gated "imported_module_named_by_its_own_path: --law-coverage-all names a library module by its own path" (fun () ->
        let lib = [ ("a.march", "mod A do\n" ^ "  fn cat(xs : List(a), ys : List(a)) : List(a) do\n    match xs do\n      Nil -> ys\n      Cons(h, t) -> Cons(h, cat(t, ys))\n    end\n  end\nend\n") ] in
        let src =
          "mod B do\n  use A\n  @[lemma]\n  fn cat_nil(xs : List(a)) : {Unit | A.cat(xs, Nil) == xs} do\n    match xs do\n      Nil -> ()\n      Cons(_, t) -> cat_nil(t)\n    end\n  end\nend\n"
        in
        let only = U.run_lib ~args:"--check --law-coverage" ~lib src in
        if contains only "  cat  " then Alcotest.failf "--law-coverage reports only the entry file:\n%s" only;
        let all = U.run_lib ~args:"--check --law-coverage-all" ~lib src in
        expect all "law coverage: A: 1 of 1 pure functions have a law";
        ends_with all "  covered  cat  " "(cat_nil)";
        if contains all "B.A" then Alcotest.failf "the library module keeps its own name:\n%s" all) ]

let rev_only_bad =
  {|  @[lemma]
  fn bad(xs : List(a)) : {Unit | rev(xs) == xs} do () end
|}

let tests =
  [ gated "covered_uncovered: a law's theorem covers what it calls" (fun () ->
        let out = coverage (m (L.defs4_6 ^ L.cat_nil)) in
        ends_with out "  covered  cat  " "(cat_nil)";
        expect out "  uncovered (public)  rev  ";
        expect out "law coverage: M: ");
    gated "unproved_only: a law the checker does not admit covers nothing" (fun () ->
        let out = coverage (m (L.defs4_6 ^ L.cat_nil ^ rev_only_bad)) in
        ends_with out "  unproved only  rev  " "(bad)";
        if not (contains out "(1 more only by unproved laws)") then
          Alcotest.failf "the summary counts the unproved-only function apart:\n%s" out);
    gated "private_fn: a pfn with no law is uncovered (private)" (fun () ->
        let out = coverage (m ("  pfn helper(n : Int) : Int do n + 1 end\n" ^ L.defs4_6 ^ L.cat_nil)) in
        expect out "  uncovered (private)  helper  ");
    gated "proof_only_call: a call in the proof body does not cover" (fun () ->
        let src =
          m
            (L.defs4_6
            ^ {|  pfn helper(xs : List(a)) : List(a) do xs end
  @[lemma]
  fn cat_nil(xs : List(a)) : {Unit | cat(xs, Nil) == xs} do
    match xs do
      Nil -> ()
      Cons(_, t) ->
        assert helper(t) == t
        cat_nil(t)
    end
  end
|})
        in
        let out = coverage src in
        expect out "  uncovered (private)  helper  ");
    gated "lemmas_not_listed: a lemma is not a function to cover" (fun () ->
        let out = coverage (m (L.defs4_6 ^ L.cat_nil)) in
        List.iter
          (fun l ->
            if String.starts_with ~prefix:"  " l && contains l "  cat_nil  " then
              Alcotest.failf "a lemma was listed as a function: %S" l)
          (lines out));
    gated "no_lemmas: every pure function is uncovered" (fun () ->
        let out =
          coverage (m "  fn f(n : Int) : Int do n + 1 end\n  fn g(n : Int) : Int do n * 2 end\n")
        in
        expect out "law coverage: M: 0 of 2 pure functions have a law";
        expect out "  uncovered (public)  f  ";
        expect out "  uncovered (public)  g  ");
    gated "qualified_stdlib_call: a stdlib function in a theorem is not listed" (fun () ->
        let src =
          m
            {|  fn f(xs : List(Int)) : List(Int) do xs end
  @[lemma]
  fn f_id(xs : List(Int)) : {Unit | List.append(f(xs), Nil) == List.append(xs, Nil)} do () end
|}
        in
        let out = coverage src in
        ends_with out "  covered  f  " "(f_id)";
        expect_no out "  covered  append";
        expect_no out "  uncovered (public)  append");
    gated "stdlib coverage excludes caller declarations and caller laws" (fun () ->
        let src = m {|  fn caller_only(x : Int) : Int do x end
  @[lemma]
  fn caller_law(xs : List(Int)) : {Unit | List.append(xs, Nil) == xs} do
    List.append_nil(xs)
  end
|} in
        let out =
          coverage ~args:"--check --law-coverage-stdlib --law-coverage-json" src
          |> lines |> List.filter (String.starts_with ~prefix:"{\"kind\":\"law-coverage\"")
          |> String.concat "\n"
        in
        expect out "{\"kind\":\"law-coverage\",\"module\":\"Queue\",\"fn\":\"pop_back\"";
        let range_blocker name rule reason =
          let prefix = Printf.sprintf {|{"kind":"law-coverage","module":"Range","fn":"%s"|} name in
          match List.find_opt (String.starts_with ~prefix) (lines out) with
          | Some row when contains row (Printf.sprintf {|"blocker":{"rule":"%s","reason":"%s"|} rule reason)
                          && contains row {|"column":|} && contains row {|"end_line":|}
                          && contains row {|"end_column":|} -> ()
          | _ -> Alcotest.failf "missing blocker or source span for Range.%s" name
        in
        (* 2026-12-25, changed on purpose: `Range.contains` panics on a zero
           step, which no longer blocks (reflect-partial).  Its next blocker
           is the builtin it calls. *)
        range_blocker "contains" "R6" "calls int_mod_euclid";
        range_blocker "map" "R6" "calls Range.to_list, which is not reflected";
        if not (contains out "\"status\":\"not-reflected\"") || not (contains out "\"to_list_pop_back\"") || contains out "caller_only" || contains out "caller_law"
           || contains out "\"fn\":\"pop_back_contents\"" then
          Alcotest.fail "expected only library functions and their library laws");
    gated "warm_cache: a second run still prints the report" (fun () ->
        let dir = Filename.temp_dir "lawcov" "" in
        let f = Filename.concat dir "m.march" in
        Out_channel.with_open_bin f (fun oc -> output_string oc (m (L.defs4_6 ^ L.cat_nil)));
        let a = U.run_in ~dir "--check --law-coverage" "m.march" in
        let b = U.run_in ~dir "--check --law-coverage" "m.march" in
        expect a "law coverage: M: ";
        expect b "law coverage: M: ");
    gated "absent_without_flag: plain --check prints no report" (fun () ->
        let out = coverage ~args:"--check" (m (L.defs4_6 ^ L.cat_nil)) in
        if contains out "law coverage" then Alcotest.failf "no report without the flag:\n%s" out);
    gated "impl_method_covered: an impl's method is covered via its interface's law" (fun () ->
        let out = coverage (m L.monoid) in
        ends_with out "  impl Monoid for Int: combine  " "(combine_assoc (via Monoid))";
        List.iter
          (fun l -> if contains l "__law_" then Alcotest.failf "a generated copy leaked into the report: %S" l)
          (lines out));
    gated "impl_without_laws: an impl of a law-less interface has no rows" (fun () ->
        let src =
          m
            {|  interface Sized(a) do
    fn size : a -> Int
  end
  impl Sized(Int) do
    fn size(x) do x end
  end
  fn f(n : Int) : Int do n + 1 end
|}
        in
        let out = coverage src in
        expect_no out "  impl ";
        expect out "  uncovered (public)  f  ");
    gated "json_shape: --law-coverage-json prints one record per function" (fun () ->
        let out = coverage ~args:"--check --law-coverage-json" (m (L.defs4_6 ^ L.cat_nil)) in
        let recs =
          List.filter_map
            (fun l ->
              if String.starts_with ~prefix:"{\"kind\":\"law-coverage\"" l then Some (Yojson.Safe.from_string l)
              else None)
            (lines out)
        in
        let find name =
          List.find_opt (fun j -> Yojson.Safe.Util.(member "fn" j |> to_string) = name) recs
        in
        match find "cat" with
        | None -> Alcotest.failf "no record for cat:\n%s" out
        | Some j ->
          let open Yojson.Safe.Util in
          Alcotest.(check string) "status" "covered" (member "status" j |> to_string);
          Alcotest.(check (list string)) "covered_by" [ "cat_nil" ] (member "covered_by" j |> to_list |> List.map to_string);
          Alcotest.(check string) "module" "M" (member "module" j |> to_string);
          Alcotest.(check bool) "public" true (member "public" j |> to_bool);
          if member "impl" j <> `Null then Alcotest.fail "impl is null for a plain function");
    gated "general coverage excludes fixed arguments within a parameterized theorem" (fun () ->
        let out = coverage ~args:"--check --law-coverage-json" (m {|
  fn left(n : Int) : Int do n end
  fn right(n : Int) : Int do n end
  fn restricted(xs : List(Int)) : List(Int) do xs end
  fn pair(x : Int, y : Int) : (Int, Int) do (x, y) end
  fn whole(xs : List(Int)) : List(Int) do xs end
  fn lookup(x : Int) : Result(Int, String) do Ok(x) end
  fn recover(x : Int) : Int do
    match lookup(x) do Ok(v) -> v | Err(_) -> 0 end
  end
  @[lemma]
  @[symbolic]
  fn recovery(x : Int, e : String)
    : {Unit | on_result(recover(x), lookup(x), Err(e), 0)} do () end
  fn advance(x : Int) : Int do x + 1 end
  fn finish_at(x : Int) : Int do x end
  fn pipeline(x : Int) : Int do finish_at(advance(x)) end
  @[lemma]
  @[symbolic]
  fn uses_intermediate(x : Int, a : Int, b : Int)
    : {Unit | on_results(pipeline(x), advance(x), a, finish_at(a), b, b)} do () end
  fn vacuous(x : Int) : Int do x end
  fn fixed(xs : List(Int)) : List(Int) do xs end
  @[lemma]
  @[symbolic]
  fn exactly_two(xs : {List(Int) | len(_) == 2})
    : {Unit | fixed(xs) == xs} do () end
  @[lemma]
  @[symbolic]
  fn mixed(x : Int, xs : List(Int), b : Bool)
    : {Unit | left(x) == x && right(3) == 3 && List.map([3], fn x -> right(x)) == [3] &&
              restricted(if b do [x] else [x, x] end) == (if b do [x] else [x, x] end) &&
              vacuous(x) == vacuous(x) && pair(x, x) == (x, x) && pair(x, 1) == (x, 1) && whole(xs) == xs} do () end
|}) in
        let open Yojson.Safe.Util in
        let rows = lines out |> List.filter (String.starts_with ~prefix:"{\"kind\":\"law-coverage\"")
                             |> List.map Yojson.Safe.from_string in
        let count name =
          match List.find_opt (fun r -> member "fn" r = `String name) rows with
          | None -> Alcotest.failf "missing %s" name
          | Some r -> List.length (member "general_by" r |> to_list) in
        Alcotest.(check int) "response subject" 1 (count "recover");
        Alcotest.(check int) "intercepted dependency" 0 (count "lookup");
        Alcotest.(check int) "ordered subject" 1 (count "pipeline");
        Alcotest.(check int) "first dependency" 0 (count "advance");
        Alcotest.(check int) "second dependency" 0 (count "finish_at");
        Alcotest.(check int) "variable" 1 (count "left");
        Alcotest.(check int) "ground" 0 (count "right");
        Alcotest.(check int) "finite shapes" 0 (count "restricted");
        Alcotest.(check int) "aliased or fixed input" 0 (count "pair");
        Alcotest.(check int) "reflexive equation" 0 (count "vacuous");
        Alcotest.(check int) "length fixed by refinement" 0 (count "fixed");
        Alcotest.(check int) "arbitrary length" 1 (count "whole")) ]
  @ edit_tests @ strength_tests @ review_fix_tests
