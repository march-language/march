(* Partial functions in the refinement logic (2026-12-25).  Group
   `reflect-partial`.

   A function that can stop the program (`panic`, `todo`, a runtime `assert`)
   is reflected, with no equation on a path that stops.  What is pinned:
   - true laws about such a function prove under a hypothesis that rules the
     stop out;
   - the same laws without the hypothesis do not prove;
   - nothing false proves: no fact about a call that panics, directly or
     through a callee, and no use of a callee's declared contract where it
     panics;
   - a lemma's body may name such a function only inside an `assert`;
   - `@[measure]` stays total;
   - `MARCH_REFLECT_PARTIAL=0` restores the R4 refusal;
   - the RED control: with the callee guard taken out
     (`MARCH_REFLECT_PERTURB=partial-no-callee-guard`) a false law proves and
     the parity net reports the panic, so these tests can fail.

   Every case drives the real compiler through [Test_refine_unfold]. *)

module U = Test_refine_unfold

let gated = U.gated
let run = U.run
let contains = U.contains

(* The verdict of each path of lemma (or function) [name]: its
   `postcondition` rows.  A lemma is proved when every path is. *)
let verdicts out name =
  List.filter_map
    (fun l ->
      match String.split_on_char '\t' l with
      | (("proved" | "violated" | "trusted") as v) :: "user" :: _ :: "postcondition" :: c :: _ when c = name -> Some v
      | "skip" :: "user" :: _ :: _ :: "postcondition" :: c :: _ when c = name -> Some "skip"
      | _ -> None)
    (U.lines out)

let is_proved out name =
  match verdicts out name with [] -> false | vs -> List.for_all (( = ) "proved") vs

let must_prove out names =
  List.iter (fun n -> if not (is_proved out n) then Alcotest.failf "%s should prove:\n%s" n out) names

let must_not_prove out names =
  List.iter (fun n -> if is_proved out n then Alcotest.failf "%s must not prove:\n%s" n out) names

(* `t_*` are true, `f_*` are false or about a call that stops. *)
let laws = {|mod M do
  fn pos(x : Int) : Int do
    if x < 0 do panic("negative") else x + 1 end
  end
  fn boom(x : Int) : {r : Int | r > x && r < x} do panic("always") end
  fn checked(x : Int) : Int do
    assert x > 0
    x * 2
  end
  fn hd(xs : List(Int)) : Int do
    match xs do
    Nil -> panic("empty")
    Cons(h, _) -> h
    end
  end
  fn hd_opt(xs : List(Int)) : Option(Int) do
    match xs do
    Nil -> None
    Cons(h, _) -> Some(h)
    end
  end
  fn at(xs : List(Int), n : Int) : Int do
    match xs do
    Nil -> panic("out of bounds")
    Cons(h, t) -> if n == 0 do h else at(t, n - 1) end
    end
  end
  fn at_opt(xs : List(Int), n : Int) : Option(Int) do
    match xs do
    Nil -> None
    Cons(h, t) -> if n == 0 do Some(h) else at_opt(t, n - 1) end
    end
  end
  -- A call that can panic, whose value the result does not use.
  fn unused(x : Int) : Int do
    let y = pos(x)
    7
  end
  fn in_cond(x : Int) : Int do
    if pos(x) > 3 do 1 else 2 end
  end
  fn plus(x : Int) : Int do pos(x) + 1 end
  fn stmt(x : Int) : Int do
    if x < 0 do panic("negative") else () end
    x + 1
  end
  fn asserted(x : Int) : Int do
    assert pos(x) > 1
    x
  end
  -- Recursion that never reaches a value: every path stops.
  fn drain(xs : List(Int)) : Int do
    match xs do
    Nil -> panic("empty")
    Cons(_, t) ->
      let r = drain(t)
      0
    end
  end
  fn ok_post(x : Int) : {r : Int | r > 0} do pos(x) end

  @[lemma]
  fn t_pos(x : {Int | _ >= 0}) : {Unit | pos(x) == x + 1} do () end
  @[lemma]
  fn t_checked(x : Int) : {Unit | x <= 0 || checked(x) == x * 2} do () end
  @[lemma]
  fn t_hd(xs : List(Int)) : {Unit | xs == Nil || hd_opt(xs) == Some(hd(xs))} do () end
  @[lemma]
  fn t_at(xs : List(Int), n : Int) : {Unit | n < 0 || n >= len(xs) || at_opt(xs, n) == Some(at(xs, n))} do
    match xs do
    Nil -> ()
    Cons(_, t) -> t_at(t, n - 1)
    end
  end
  @[lemma]
  fn t_unused(x : {Int | _ >= 0}) : {Unit | unused(x) == 7} do () end
  @[lemma]
  fn t_in_cond() : {Unit | in_cond(5) == 1} do () end
  @[lemma]
  fn t_plus(x : {Int | _ >= 0}) : {Unit | plus(x) == x + 2} do
    assert pos(x) == x + 1
  end
  @[lemma]
  fn t_stmt(x : {Int | _ >= 0}) : {Unit | stmt(x) == x + 1} do () end
  @[lemma]
  fn t_asserted(x : {Int | _ >= 1}) : {Unit | asserted(x) == x} do
    assert pos(x) == x + 1
  end

  @[lemma]
  fn f_pos(x : Int) : {Unit | pos(x) == x + 1} do () end
  @[lemma]
  fn f_pos_at_minus_one() : {Unit | pos(0 - 1) == 0} do () end
  @[lemma]
  fn f_pos_any_value(v : Int) : {Unit | pos(0 - 1) != v} do () end
  @[lemma]
  fn f_checked(x : Int) : {Unit | checked(x) == x * 2} do () end
  @[lemma]
  fn f_hd(xs : List(Int)) : {Unit | hd_opt(xs) == Some(hd(xs))} do () end
  @[lemma]
  fn f_at(xs : List(Int), n : Int) : {Unit | at_opt(xs, n) == Some(at(xs, n))} do
    match xs do
    Nil -> ()
    Cons(_, t) -> f_at(t, n - 1)
    end
  end
  @[lemma]
  fn f_boom_false() : {Unit | 1 == 2} do
    assert boom(0) == boom(0)
  end
  @[lemma]
  fn f_boom_value() : {Unit | boom(1) == 1} do () end
  @[lemma]
  fn f_boom_not(x : Int) : {Unit | boom(x) != 0} do () end
  @[lemma]
  fn f_boom_contract() : {Unit | boom(0) > 0} do () end
  @[lemma]
  fn f_unused() : {Unit | unused(0 - 2) == 7} do () end
  @[lemma]
  fn f_in_cond(x : Int) : {Unit | in_cond(x) == 1 || in_cond(x) == 2} do () end
  @[lemma]
  fn f_plus() : {Unit | plus(0 - 1) == 1} do () end
  @[lemma]
  fn f_stmt() : {Unit | stmt(0 - 2) == 0 - 1} do () end
  @[lemma]
  fn f_asserted() : {Unit | asserted(0) == 0} do () end
  @[lemma]
  fn f_drain() : {Unit | drain(Cons(1, Nil)) == 0} do () end
end
|}

let true_laws = [ "t_pos"; "t_checked"; "t_hd"; "t_at"; "t_unused"; "t_in_cond"; "t_plus"; "t_stmt"; "t_asserted" ]

let false_laws =
  [ "f_pos"; "f_pos_at_minus_one"; "f_pos_any_value"; "f_checked"; "f_hd"; "f_at"; "f_boom_false"; "f_boom_value";
    "f_boom_not"; "f_boom_contract"; "f_unused"; "f_in_cond"; "f_plus"; "f_stmt"; "f_asserted"; "f_drain" ]

(* A proof that calls a function that can panic as the program would. *)
let body_call = {|mod M do
  fn boom(x : Int) : {r : Int | r > x && r < x} do panic("always") end
  fn pos(x : Int) : Int do
    if x < 0 do panic("negative") else x + 1 end
  end
  @[lemma]
  fn f_let() : {Unit | 1 == 2} do
    let y = boom(0)
    ()
  end
  @[lemma]
  fn f_cond(x : Int) : {Unit | 1 == 2} do
    if boom(x) > 0 do () else () end
  end
  @[lemma]
  fn t_in_assert(x : {Int | _ >= 0}) : {Unit | pos(x) > 0} do
    assert pos(x) == x + 1
  end
end
|}

let measure = {|mod M do
  fn boom(n : Int) : Int do panic("no") end
  @[measure]
  fn sz(xs : List(Int)) : Int do
    match xs do
    Nil -> boom(0)
    Cons(_, t) -> 1 + sz(t)
    end
  end
  @[measure]
  fn sz2(xs : List(Int)) : Int do
    match xs do
    Nil -> panic("empty")
    Cons(_, t) -> 1
    end
  end
end
|}

(* The stdlib's checked accessors, as a user sees them. *)
let stdlib_accessors = {|mod M do
  @[lemma]
  fn t_head(xs : {List(a) | len(_) > 0}) : {Unit | List.head_opt(xs) == Some(List.head(xs))} do
    match xs do
    Nil -> ()
    Cons(_, _) -> ()
    end
  end
  @[lemma]
  fn t_nth(xs : List(a), n : {Int | _ >= 0 && _ < len(xs)}) : {Unit | List.nth_opt(xs, n) == Some(List.nth(xs, n))} do
    match xs do
    Nil -> ()
    Cons(_, t) -> if n == 0 do () else t_nth(t, n - 1) end
    end
  end
  @[lemma]
  fn f_head(xs : List(a)) : {Unit | List.head_opt(xs) == Some(List.head(xs))} do
    match xs do
    Nil -> ()
    Cons(_, _) -> ()
    end
  end
  @[lemma]
  fn f_nth(xs : List(a), n : Int) : {Unit | List.nth_opt(xs, n) == Some(List.nth(xs, n))} do
    match xs do
    Nil -> ()
    Cons(_, t) -> if n == 0 do () else f_nth(t, n - 1) end
    end
  end
  -- `List.head` of an unconstrained list has no known value.
  @[lemma]
  fn f_head_any(xs : List(Int), x : Int) : {Unit | List.head(xs) == x} do
    match xs do
    Nil -> ()
    Cons(_, _) -> ()
    end
  end
  -- Nor has it one at the empty list, where it panics: not 0, not any value.
  @[lemma]
  fn f_head_nil() : {Unit | List.head(List.empty()) == 0} do () end
  @[lemma]
  fn f_head_nil_not(v : Int) : {Unit | List.head(List.empty()) != v} do () end
  -- Nothing follows from a value at a stopping input either.
  @[lemma]
  fn f_head_nil_derived() : {Unit | List.head(List.empty()) + List.last(List.empty()) == 0} do () end
  @[lemma]
  fn f_nth_out(xs : {List(Int) | len(_) == 2}) : {Unit | List.nth(xs, 2) == List.nth(xs, 1)} do
    match xs do
    Nil -> ()
    Cons(_, _) -> ()
    end
  end
  -- A statement that names a stopping call but holds for every value is fine.
  @[lemma]
  fn t_head_nil_refl() : {Unit | List.head(List.empty()) == List.head(List.empty())} do () end
end
|}

let report = "--check --reflect-report"

let tests =
  [ gated "true laws about a partial function prove under the non-panic hypothesis" (fun () ->
        must_prove (run laws) true_laws);
    gated "the same laws without the hypothesis, and every fact about a call that stops, do not prove" (fun () ->
        must_not_prove (run laws) false_laws);
    gated "a contract on a function that returns nothing is no fact: ok_post proves, false does not" (fun () ->
        let out = run laws in
        (* `boom`'s declared result `r > x && r < x` is unsatisfiable; it
           holds of every value `boom` returns because it returns none. *)
        must_not_prove out [ "f_boom_false"; "f_boom_contract" ];
        if List.mem "violated" (verdicts out "ok_post") then
          Alcotest.failf "ok_post's contract holds wherever it returns:\n%s" out;
        (* `boom` itself checks: a body that never returns meets any contract. *)
        must_prove out [ "boom" ]);
    gated "the report: reflected, where it does not panic" (fun () ->
        let out = run ~args:report laws in
        List.iter
          (fun f ->
            if not
                 (List.exists
                    (fun l -> contains l ("\t" ^ f ^ "\treflected\tunfold, where it does not panic"))
                    (U.lines out))
            then Alcotest.failf "%s should be reflected as partial:\n%s" f out)
          [ "pos"; "boom"; "checked"; "hd"; "at"; "unused"; "in_cond"; "plus"; "stmt"; "asserted"; "drain"; "ok_post" ];
        List.iter
          (fun f ->
            if not (List.exists (fun l -> String.ends_with ~suffix:("\t" ^ f ^ "\treflected\tunfold") l) (U.lines out))
            then Alcotest.failf "%s is total and reads as before:\n%s" f out)
          [ "hd_opt"; "at_opt" ]);
    gated "the definitions: no case where the function stops, a guard for each callee that can" (fun () ->
        let out = run ~env:"MARCH_REFLECT_DEBUG=templates" ~args:"--check" laws in
        let block name =
          (* The lines of one `template <name>` block. *)
          let rec take acc = function
            | l :: rest when String.length l > 2 && String.sub l 0 2 = "  " -> take (l :: acc) rest
            | _ -> List.rev acc
          in
          let rec find = function
            | l :: rest when l = "template " ^ name ^ " (partial)" -> Some (take [] rest)
            | _ :: rest -> find rest
            | [] -> None
          in
          match find (U.lines out) with
          | Some ls ->
            (* The symbols carry positions; keep the function's name. *)
            let re = Str.regexp "|r:user:\\([a-z_]+\\)#[^|]*|" in
            List.map (fun l -> Str.global_replace re "\\1" l) ls
          | None -> Alcotest.failf "no partial definition of %s:\n%s" name out
        in
        let same name want = Alcotest.(check (list string)) name want (block name) in
        same "pos" [ "  case (not (< $rp0 0)) => (+ $rp0 1)" ];
        same "boom" [];
        same "checked" [ "  case (> $rp0 0) => (* 2 $rp0)" ];
        (* `pos(x)` is not in the result: its guard is. *)
        same "unused" [ "  case (not (< $rp0 0)) => 7" ];
        same "in_cond"
          [ "  case (> (pos $rp0) 3) & (not (< $rp0 0)) => 1"; "  case (not (> (pos $rp0) 3)) & (not (< $rp0 0)) => 2" ];
        same "plus" [ "  case (not (< $rp0 0)) => (+ (pos $rp0) 1)" ];
        same "stmt" [ "  case (not (< $rp0 0)) => (+ $rp0 1)" ];
        (* A result that IS the call needs no guard: where `pos` stops, so
           does `ok_post`. *)
        same "ok_post" [ "  case  => (pos $rp0)" ];
        (* `drain` calls itself for a value it does not return: a recursive
           function has no closed condition for "returns", so no case. *)
        same "drain" []);
    gated "the parity net: the interpreter stops only where the definition has no case" (fun () ->
        let out = run ~args:"--check --reflect-parity" laws in
        if not (contains out "0 mismatch, 0 interpreter failure") then Alcotest.failf "parity:\n%s" out;
        if contains out "parity: RED" then Alcotest.failf "parity is RED:\n%s" out);
    gated "a lemma's body may call a partial function only inside an assert (L2)" (fun () ->
        let out = run body_call in
        List.iter
          (fun l ->
            if not (contains out (Printf.sprintf "`%s` is not a valid lemma (L2): it calls boom, which can panic, outside an `assert`" l))
            then Alcotest.failf "%s should be rejected:\n%s" l out)
          [ "f_let"; "f_cond" ];
        must_not_prove out [ "f_let"; "f_cond" ];
        must_prove out [ "t_in_assert" ]);
    gated "@[measure] stays total: one that can panic, or calls a function that can, is invalid_measure" (fun () ->
        let out = run ~args:report measure in
        if not (contains out "@[measure] `sz` is not reflected: it calls boom, which can panic [invalid_measure]") then
          Alcotest.failf "sz:\n%s" out;
        if not (contains out "@[measure] `sz2` must be total (it calls `panic`, which does not return) [invalid_measure]") then
          Alcotest.failf "sz2:\n%s" out);
    gated "the stdlib's checked accessors agree with their Option twins, in bounds only" (fun () ->
        let out = run stdlib_accessors in
        must_prove out [ "t_head"; "t_nth"; "t_head_nil_refl" ];
        must_not_prove out [ "f_head"; "f_nth"; "f_head_any"; "f_head_nil"; "f_head_nil_not"; "f_head_nil_derived"; "f_nth_out" ]);
    (* Found by the refine oracle (test/native/closure_scalar_abi.march): the
       caller of a specialised call was taken for one of its reasons to stop,
       so `List.map`'s definition at a call inside a function that also calls
       `List.head` lost its recursive case, and two proofs with it. *)
    gated "a specialised call keeps its definition inside a function that can panic" (fun () ->
        let out = run {|mod M do
  fn dbl(x : Int) : Int do x * 2 end
  fn first_doubled() : Int do List.head(List.map([10, 20, 30], dbl)) end
  fn first_lambda() : Int do List.head(List.map([5, 6, 7], fn x -> x * 2)) end
end
|} in
        let head_rows =
          List.filter
            (fun l ->
              match String.split_on_char '\t' l with
              | "proved" :: "user" :: _ :: "precondition" :: "List.head" :: _ -> true
              | _ -> false)
            (U.lines out)
        in
        if List.length head_rows <> 2 then
          Alcotest.failf "both `List.head` preconditions should prove through `List.map`:\n%s" out);
    (* z3 4.16 stops answering some queries about a Float function defined
       on part of its inputs (`Stats.min_val` under `len(_) > 0`: 4 minutes
       and `solver_unavailable` for a 12-line program).  Such a function
       keeps the refusal it had. *)
    gated "a function that can panic and has a Float in its signature keeps R4" (fun () ->
        let out = run ~args:report {|mod M do
  fn lo(xs : {List(Float) | len(_) > 0}) : Float do
    match xs do
    Nil -> panic("empty")
    Cons(h, _) -> h
    end
  end
  fn scale(x : Float, n : Int) : Int do
    if n < 0 do panic("negative") else n end
  end
  fn count(n : Int) : Int do
    if n < 0 do panic("negative") else n end
  end
end
|} in
        let row f want =
          if not (List.exists (fun l -> contains l ("\t" ^ f ^ "\t" ^ want)) (U.lines out)) then
            Alcotest.failf "%s should read %s:\n%s" f want out
        in
        row "lo" "no\tR4:calls panic";
        row "scale" "no\tR4:calls panic";
        row "count" "reflected\tunfold, where it does not panic");
    gated "MARCH_REFLECT_PARTIAL=0 restores the R4 refusal" (fun () ->
        let out = run ~env:"MARCH_REFLECT_PARTIAL=0" ~args:"--check --refine-report-sites=all --reflect-report" laws in
        List.iter
          (fun (f, why) ->
            if not (List.exists (fun l -> contains l ("\t" ^ f ^ "\tno\t" ^ why)) (U.lines out)) then
              Alcotest.failf "%s should be blocked by %s:\n%s" f why out)
          [ ("pos", "R4:calls panic"); ("boom", "R4:calls panic"); ("checked", "R4:has a runtime `assert`");
            ("hd", "R4:calls panic"); ("unused", "R6:calls pos, which is not reflected") ];
        if contains out "where it does not panic" then Alcotest.failf "nothing is partial with the switch off:\n%s" out;
        must_not_prove out (true_laws @ false_laws));
    gated "RED control: an equation on the stopping path makes the false laws prove and the parity net red" (fun () ->
        let env = "MARCH_REFLECT_PERTURB=partial-panic-equation" in
        let out = run ~env laws in
        (* `pos` then has `x < 0 => pos(x) = x + 1`. *)
        if not (is_proved out "f_pos" && is_proved out "f_pos_at_minus_one") then
          Alcotest.failf "the perturbation should prove f_pos and f_pos_at_minus_one:\n%s" out;
        let par = run ~env ~args:"--check --reflect-parity" laws in
        if not (contains par "INTERPRETER-FAILURE" && contains par "parity: RED") then
          Alcotest.failf "the parity net should report the panic:\n%s" par);
    gated "RED control: without the callee guard a false law proves and the parity net reports the panic" (fun () ->
        let env = "MARCH_REFLECT_PERTURB=partial-no-callee-guard" in
        let out = run ~env laws in
        if not (is_proved out "f_unused" && is_proved out "f_in_cond") then
          Alcotest.failf "the perturbation should prove f_unused and f_in_cond:\n%s" out;
        let par = run ~env ~args:"--check --reflect-parity" laws in
        if not (contains par "INTERPRETER-FAILURE" && contains par "parity: RED") then
          Alcotest.failf "the parity net should report the panic:\n%s" par) ]
