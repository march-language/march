(* Reflection of loops written with Int recursion and of helpers nested in a
   function (2026-12-24).  Group `reflect-loops`.

   Two things are pinned here:
   - a recursive function that only lacks a termination proof is reflected
     when the checker finds a metric for it, with no `@[decreases]` written,
     and only when a predicate or a lemma of the program reaches it;
   - a recursive lemma gets its induction the same way, and a recursion that
     reaches no base case is still rejected;
   - a local `fn` that reads parameters of the function it is written in is
     reflected with those parameters passed along, under a narrow rule, and
     every shape outside the rule stays out of the logic.

   Every case drives the real compiler through [Test_refine_unfold]. *)

module U = Test_refine_unfold

let gated = U.gated
let run = U.run
let contains = U.contains
let lines = U.lines

let proved out name =
  List.exists
    (fun l ->
      match String.split_on_char '\t' l with
      | "proved" :: "user" :: _ :: "postcondition" :: c :: _ -> c = name
      | _ -> false)
    (lines out)

let must_prove out names =
  List.iter (fun n -> if not (proved out n) then Alcotest.failf "%s should prove:\n%s" n out) names

let must_not_prove out names =
  List.iter (fun n -> if proved out n then Alcotest.failf "%s must not prove:\n%s" n out) names

(* The `--reflect-report` row of [name]: "reflected" or its blocker. *)
let report src =
  let out = run ~args:"--check --reflect-report" src in
  fun name ->
    match
      List.find_map
        (fun l ->
          match String.split_on_char '\t' l with
          | "reflect" :: _ :: n :: verdict :: rest when n = name ->
            Some (if verdict = "no" then String.concat " " rest else verdict)
          | _ -> None)
        (lines out)
    with
    | Some v -> v
    | None -> Alcotest.failf "no reflect row for %s in:\n%s" name out

let reflected rep name =
  let v = rep name in
  if v <> "reflected" then Alcotest.failf "%s should be reflected, got: %s" name v

let blocked rep name ~by =
  let v = rep name in
  if not (contains v by) then Alcotest.failf "%s should be blocked by %s, got: %s" name by v

let int_recursion = {|mod M do
  fn count_down(n : Int) : Int do
    if n <= 0 do 0 else 1 + count_down(n - 1) end
  end

  fn count_up(i : Int, hi : Int) : Int do
    if i >= hi do 0 else 1 + count_up(i + 1, hi) end
  end

  fn tri(n : Int) : Int do
    fn loop(k : Int, acc : Int) : Int do
      if k <= 0 do acc else loop(k - 1, acc + k) end
    end
    loop(n, 0)
  end

  fn runs_away(n : Int) : Int do
    if n == 100 do 0 else runs_away(n + 1) end
  end

  @[lemma]
  fn count_down_nonneg(n : Int) : {Unit | count_down(n) >= 0} do
    if n <= 0 do () else count_down_nonneg(n - 1) end
  end

  @[lemma]
  fn count_down_exact(n : {Int | _ >= 0}) : {Unit | count_down(n) == n} do
    if n == 0 do () else count_down_exact(n - 1) end
  end

  @[lemma]
  @[decreases(hi - i)]
  fn count_up_exact(i : Int, hi : {Int | _ >= i}) : {Unit | count_up(i, hi) == hi - i} do
    if i >= hi do () else count_up_exact(i + 1, hi) end
  end

  @[lemma]
  fn tri_zero() : {Unit | tri(0) == 0} do () end

  @[lemma]
  fn false_count_down(n : Int) : {Unit | count_down(n) == n} do
    if n <= 0 do () else false_count_down(n - 1) end
  end

  @[lemma]
  fn false_runs_away() : {Unit | runs_away(101) == 0} do () end
end
|}

let captures = {|mod M do
  fn rep(a : Int, b : Int) : Int do
    fn go(i : Int, acc : Int) : Int do
      if i >= b do acc else go(i + 1, acc + a) end
    end
    go(0, 0) - a
  end

  fn pick(s : String, n : Int) : Int do
    fn go(i : Int) : Int do if i >= n do string_byte_length(s) else go(i + 1) end end
    go(0)
  end

  @[lemma]
  fn rep_none(a : Int) : {Unit | rep(a, 0) == 0 - a} do () end

  @[lemma]
  fn rep_once(a : Int) : {Unit | rep(a, 1) == 0} do with fuel(rep, 4) do () end end

  @[lemma]
  fn rep_ground() : {Unit | rep(2, 3) == 4} do with fuel(rep, 8) do () end end

  @[lemma]
  fn pick_len(s : String) : {Unit | pick(s, 0) == string_byte_length(s)} do () end

  @[lemma]
  fn false_rep_swapped() : {Unit | rep(2, 3) == 3} do with fuel(rep, 8) do () end end

  @[lemma]
  fn false_rep_once(a : Int) : {Unit | rep(a, 1) == a} do with fuel(rep, 4) do () end end
end
|}

let out_of_rule = {|mod M do
  fn refined(n : {Int | _ >= 0}) : Int do
    fn go(i : Int) : Int do if i >= n do 0 else 1 + go(i + 1) end end
    go(0)
  end

  fn late(n : Int) : Int do
    let k = n + 1
    fn go(i : Int) : Int do if i >= n do 0 else 1 + go(i + 1) end end
    go(k)
  end

  fn rebound(n : Int) : Int do
    fn go(i : Int) : Int do if i >= n do 0 else 1 + go(i + 1) end end
    let n = 0
    go(n)
  end

  fn inner(n : Int) : Int do
    fn go(i : Int) : Int do
      if i >= n do 0
      else
        let n = i
        n + go(i + 1)
      end
    end
    go(0)
  end

  fn exact(n : Int) : Int do
    fn go(i : Int) : Int do if i == n do 0 else 1 + go(i + 1) end end
    go(0)
  end

  @[lemma]
  fn refined_out() : {Unit | refined(0) == 0} do () end
  @[lemma]
  fn late_out() : {Unit | late(0) == 0} do () end
  @[lemma]
  fn rebound_out() : {Unit | rebound(5) == 5} do () end
  @[lemma]
  fn inner_out() : {Unit | inner(0) == 0} do () end
  @[lemma]
  fn exact_out() : {Unit | exact(0) == 0} do () end
end
|}

(* Nothing reasons about `count_down` here, so it is not searched. *)
let unreached = {|mod M do
  fn count_down(n : Int) : Int do
    if n <= 0 do 0 else 1 + count_down(n - 1) end
  end
  fn inc(n : {Int | _ >= 0}) : {Int | _ > 0} do n + 1 end
end
|}

(* Recursive lemmas with no written metric.  `tri_closed` and `fill_len` are
   real inductions.  The three `false_*` lemmas recurse without getting
   closer to a base case, so their recursive call is no induction hypothesis
   and they must stay invalid: accepting one would prove `1 == 2`. *)
let lemma_induction = {|mod M do
  fn tri(n : Int) : Int do
    if n <= 0 do 0 else n + tri(n - 1) end
  end

  fn fill(i : Int, n : Int, acc : Int) : Int do
    if i >= n do acc else fill(i + 1, n, acc + 1) end
  end

  @[lemma]
  fn tri_closed(n : {Int | _ >= 0}) : {Unit | 2 * tri(n) == n * (n + 1)} do
    if n == 0 do () else tri_closed(n - 1) end
  end

  @[lemma]
  fn fill_len(i : Int, n : {Int | _ >= i}, acc : Int) : {Unit | fill(i, n, acc) == acc + n - i} do
    if i >= n do () else fill_len(i + 1, n, acc + 1) end
  end

  @[lemma]
  fn false_same(n : Int) : {Unit | 1 == 2} do false_same(n) end

  @[lemma]
  fn false_down(n : Int) : {Unit | 1 == 2} do false_down(n - 1) end

  @[lemma]
  fn false_up(n : Int) : {Unit | 1 == 2} do
    if n > 100 do false_up(n + 1) else false_up(n + 1) end
  end

  fn use_it(n : {Int | _ >= 0}) : {Int | _ == n * (n + 1)} do
    tri_closed(n)
    2 * tri(n)
  end
end
|}

(* A program that uses stdlib laws about Int loops.  `DateTime`'s calendar
   functions carry no `@[decreases]`; they are reflected because this
   program's lemma calls reach them. *)
let stdlib_loops = {|mod M do
  fn back(ts : Int) : {Int | _ == ts} do
    DateTime.timestamp_round_trip(ts)
    DateTime.to_timestamp(DateTime.from_timestamp(ts))
  end

  fn back_alone(ts : Int) : {Int | _ == ts} do
    DateTime.to_timestamp(DateTime.from_timestamp(ts))
  end

  fn back_wrong(ts : Int) : {Int | _ == ts + 1} do
    DateTime.timestamp_round_trip(ts)
    DateTime.to_timestamp(DateTime.from_timestamp(ts))
  end

  fn later(dt : DateTime.DateTime, n : {Int | _ > 0}) : {Int | _ > 0} do
    DateTime.add_days_exact(dt, n)
    DateTime.to_timestamp(DateTime.add_days(dt, n)) - DateTime.to_timestamp(dt)
  end

  fn weekday(dt : DateTime.DateTime) : {Int | _ >= 0 && _ <= 6} do
    DateTime.day_of_week_range(dt)
    DateTime.day_of_week(dt)
  end
end
|}

let tests =
  [ gated "Int recursion: reflected by a metric the checker finds, with no annotation" (fun () ->
        let rep = report int_recursion in
        List.iter (reflected rep) [ "count_down"; "count_up"; "tri"; "tri/loop" ];
        blocked rep "runs_away" ~by:"R2:");
    gated "Int recursion: laws by induction prove, false ones do not" (fun () ->
        let out = run int_recursion in
        must_prove out [ "count_down_nonneg"; "count_down_exact"; "count_up_exact"; "tri_zero" ];
        must_not_prove out [ "false_count_down"; "false_runs_away" ]);
    gated "captures: a helper that reads the enclosing function's parameters is reflected" (fun () ->
        let rep = report captures in
        List.iter (reflected rep) [ "rep"; "rep/go"; "pick"; "pick/go" ]);
    gated "captures: each capture reaches its own extra parameter" (fun () ->
        let out = run captures in
        must_prove out [ "rep_none"; "rep_once"; "rep_ground"; "pick_len" ];
        must_not_prove out [ "false_rep_swapped"; "false_rep_once" ]);
    gated "captures: every shape outside the rule keeps its blocker" (fun () ->
        let rep = report out_of_rule in
        List.iter (fun n -> blocked rep n ~by:"R1:captures n") [ "refined/go"; "late/go"; "rebound/go"; "inner/go" ];
        blocked rep "exact/go" ~by:"R2:";
        let out = run out_of_rule in
        must_not_prove out [ "refined_out"; "late_out"; "rebound_out"; "inner_out"; "exact_out" ]);
    gated "captures: with the rule switched off, the same helpers are blocked" (fun () ->
        let rep src =
          let out = run ~env:"MARCH_REFLECT_PERTURB=no-captures" ~args:"--check --reflect-report" src in
          fun name -> List.exists (fun l -> contains l ("\t" ^ name ^ "\tno\tR1:captures")) (lines out)
        in
        if not (rep captures "rep/go") then Alcotest.fail "the control did not block rep/go");
    gated "lemmas: an induction over an Int proves with no written metric" (fun () ->
        let out = run lemma_induction in
        must_prove out [ "tri_closed"; "fill_len"; "use_it" ];
        if contains out "`tri_closed` is not a valid lemma" || contains out "`fill_len` is not a valid lemma" then
          Alcotest.failf "the inductions should be valid lemmas:\n%s" out);
    gated "lemmas: a recursion that reaches no base case is still not an induction" (fun () ->
        let out = run lemma_induction in
        must_not_prove out [ "false_same"; "false_down"; "false_up" ];
        List.iter
          (fun n ->
            if not (contains out ("`" ^ n ^ "` is not a valid lemma")) then
              Alcotest.failf "%s must be rejected as a lemma:\n%s" n out)
          [ "false_same"; "false_down"; "false_up" ]);
    gated "lemmas: with the search off, the same inductions are rejected" (fun () ->
        let out = run ~env:"MARCH_REFLECT_INFER=0" lemma_induction in
        must_not_prove out [ "tri_closed"; "fill_len" ]);
    gated "stdlib: a caller gets DateTime's round trip from the lemma, and not without it" (fun () ->
        let out = run stdlib_loops in
        must_prove out [ "back"; "later"; "weekday" ];
        must_not_prove out [ "back_alone"; "back_wrong" ]);
    gated "demand: a function no predicate or lemma reaches is not searched" (fun () ->
        let out = run ~env:"MARCH_REFLECT_DEBUG=1" ~args:"--check" unreached in
        if contains out "reflect-infer:" then Alcotest.failf "nothing should be searched:\n%s" out);
    gated "demand: MARCH_REFLECT_INFER=0 switches the search off" (fun () ->
        let out = run ~env:"MARCH_REFLECT_INFER=0" int_recursion in
        must_not_prove out [ "count_down_nonneg"; "count_down_exact" ]) ]
