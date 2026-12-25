(* Int builtins in the refinement logic (2026-12-24).  Group `reflect-int-ops`.

   `int_mod`, `int_div`, `int_abs`, `int_not`, `int_and`, `int_or`, `int_xor`,
   `int_shl`, `int_shr` and `int_popcount` have a meaning in a reflected body
   and in a predicate.  Three things are pinned:
   - the meaning is the one the program runs: each exact encoding is compared
     with OCaml's own 63-bit operation on concrete values, and the value one
     off is refused;
   - what is only bounded (`int_and` of two unknowns, a shift by an unknown
     amount) proves its bounds and nothing more;
   - the facts that are false at the edges of Int stay unproved: `int_abs` of
     the smallest Int, a left shift that leaves 63 bits, `&` of two negatives.

   Every case drives the real compiler through [Test_refine_unfold]. *)

module U = Test_refine_unfold

let gated = U.gated
let run = U.run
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

let laws = {|mod M do
  fn mask32(x : Int) : Int do int_and(x, 65536 * 65536 - 1) end
  fn pick(raw : Int, lo : Int, hi : {Int | _ >= lo}) : Int do lo + int_mod(raw, hi - lo + 1) end
  fn half(n : Int) : Int do int_div(n, 2) end
  fn absv(n : Int) : Int do int_abs(n) end

  @[lemma]
  fn mask_range(x : Int) : {Unit | mask32(x) >= 0 && mask32(x) < 4294967296} do () end
  @[lemma]
  fn mask_idem(x : Int) : {Unit | mask32(mask32(x)) == mask32(x)} do () end
  @[lemma]
  fn pick_range(raw : {Int | _ >= 0}, lo : Int, hi : {Int | _ >= lo})
    : {Unit | pick(raw, lo, hi) >= lo && pick(raw, lo, hi) <= hi} do () end
  @[lemma]
  fn half_is_slash(n : Int) : {Unit | half(n) == n / 2 && int_mod(n, 2) == n % 2} do () end
  @[lemma]
  fn abs_ok(n : {Int | _ > -1000}) : {Unit | absv(n) >= 0 && (absv(n) == n || absv(n) == 0 - n)} do () end
  @[lemma]
  fn and_bound(a : Int, b : {Int | _ >= 0}) : {Unit | int_and(a, b) >= 0 && int_and(a, b) <= b} do () end
  @[lemma]
  fn and_commutes(a : Int, b : Int) : {Unit | int_and(a, b) == int_and(b, a) && int_and(a, a) == a} do () end
  @[lemma]
  fn or_xor(a : {Int | _ >= 0}, b : {Int | _ >= 0})
    : {Unit | int_or(a, b) >= a && int_or(a, b) <= a + b && int_xor(a, b) >= 0 && int_xor(a, b) <= int_or(a, b)} do () end
  @[lemma]
  fn or_and_sum(a : Int, b : Int) : {Unit | int_or(a, b) + int_and(a, b) == a + b} do () end
  @[lemma]
  fn shifts(a : {Int | _ >= 0 && _ < 1000})
    : {Unit | int_shr(int_shl(a, 4), 4) == a && int_shr(a, 1) == a / 2 && int_shl(a, 3) == a * 8} do () end
  @[lemma]
  fn shr_rounds_down(a : {Int | _ < 0 && _ > -9}) : {Unit | int_shr(a, 3) == -1} do () end
  @[lemma]
  fn shr_unknown(a : {Int | _ >= 0}, n : Int) : {Unit | int_shr(a, n) >= 0 && int_shr(a, n) <= a} do () end
  @[lemma]
  fn not_inv(a : Int) : {Unit | int_not(int_not(a)) == a && int_not(a) == 0 - a - 1} do () end
  @[lemma]
  fn xor_self(a : Int) : {Unit | int_xor(a, a) == 0 && int_or(a, a) == a && int_or(a, 0) == a} do () end
  @[lemma]
  fn pop_range(a : Int) : {Unit | int_popcount(a) >= 0 && int_popcount(a) <= 63} do () end

  @[lemma]
  fn false_pick_neg(raw : Int, lo : Int, hi : {Int | _ >= lo}) : {Unit | pick(raw, lo, hi) >= lo} do () end
  @[lemma]
  fn false_abs_nonneg(n : Int) : {Unit | absv(n) >= 0} do () end
  @[lemma]
  fn false_and_nonneg(a : Int, b : Int) : {Unit | int_and(a, b) >= 0} do () end
  @[lemma]
  fn false_and_exact(a : {Int | _ >= 0}, b : {Int | _ >= 0}) : {Unit | int_and(a, b) == b} do () end
  @[lemma]
  fn false_shl_any(a : Int) : {Unit | int_shl(a, 3) == a * 8} do () end
  @[lemma]
  fn false_shr_unknown(a : Int, n : Int) : {Unit | int_shr(a, n) == a / 2} do () end
  @[lemma]
  fn false_xor_zero(a : Int, b : Int) : {Unit | int_xor(a, b) == 0} do () end
  @[lemma]
  fn false_pop_one(a : {Int | _ > 0}) : {Unit | int_popcount(a) == 1} do () end
end
|}

(* One lemma per (operation, operands): the value OCaml computes must prove,
   and that value plus one must not.  The operand reaches the operation
   through a parameter pinned by its refinement, so the encoding is used,
   not literal folding. *)
let differential =
  let values = [ 0; 1; -1; 7; -7; 255; -256; 65535; 123456789; -123456789; 4294967296; -4294967297; max_int; min_int; min_int + 1 ] in
  let masks = [ 0; 1; 255; 65535; 4294967295; 1048575 ] in
  let shifts = [ 0; 1; 3; 16; 31; 61 ] in
  let lit n = if n < 0 then Printf.sprintf "(0 - %d - 1)" (-(n + 1)) else string_of_int n in
  let cases = ref [] in
  let add op call expect = cases := (op, call, expect) :: !cases in
  List.iter
    (fun a ->
      List.iter (fun m -> add "and" (Printf.sprintf "int_and(a, %d)" m) (a land m);
                          add "or" (Printf.sprintf "int_or(a, %d)" m) (a lor m);
                          add "xor" (Printf.sprintf "int_xor(a, %d)" m) (a lxor m)) masks;
      List.iter (fun n -> add "shr" (Printf.sprintf "int_shr(a, %d)" n) (a asr n)) shifts;
      List.iter (fun d -> add "mod" (Printf.sprintf "int_mod(a, %s)" (lit d)) (a mod d);
                          if not (a = min_int && d = -1) then add "div" (Printf.sprintf "int_div(a, %s)" (lit d)) (a / d))
        [ 3; -3; 7; 4294967296 ];
      add "abs" "int_abs(a)" (if a < 0 then 0 - a else a);
      add "not" "int_not(a)" (lnot a))
    values;
  let cases = List.rev !cases in
  let buf = Buffer.create 4096 in
  Buffer.add_string buf "mod D do\n";
  let i = ref 0 in
  (* The cases were added value by value, in order: recover each one's value. *)
  let per_value = List.length cases / List.length values in
  List.iteri
    (fun k (_, call, expect) ->
      let a = List.nth values (k / per_value) in
      (* `int_abs` of the smallest Int is itself; OCaml's `0 - min_int` agrees. *)
      let right = lit expect in
      Buffer.add_string buf
        (Printf.sprintf "  @[lemma]\n  fn ok%d(a : {Int | _ == %s}) : {Unit | %s == %s} do () end\n" k (lit a) call right);
      (* The wrong value: one above, or one below at the largest Int. *)
      let wrong = if expect = max_int then expect - 1 else expect + 1 in
      Buffer.add_string buf
        (Printf.sprintf "  @[lemma]\n  fn bad%d(a : {Int | _ == %s}) : {Unit | %s == %s} do () end\n" k (lit a) call (lit wrong));
      incr i)
    cases;
  Buffer.add_string buf "end\n";
  (Buffer.contents buf, !i)

(* The halving steps (2026-12-25): one step of each bit operation, so that a
   lemma can do induction on a bit position (`stdlib/hamt.march`).  Each is
   an identity of 63-bit two's-complement integers.  [halving_holds] checks
   that on OCaml's own operations; the lemmas below check that the solver is
   given exactly that identity, and that a neighbour which is false (or true
   only inside the range a step is stated for) does not prove. *)
let popcount (x : int) : int =
  let n = ref 0 in
  for i = 0 to 62 do if (x lsr i) land 1 = 1 then incr n done;
  !n

let halving_holds () =
  let values =
    [ 0; 1; 2; 3; 5; 6; 7; 255; 256; 65535; 123456789; 4294967296; max_int; max_int - 1;
      -1; -2; -3; -7; -256; -123456789; -4294967297; min_int; min_int + 1 ]
  in
  let both_odd a m = if a land 1 = 1 && m land 1 = 1 then 1 else 0 in
  List.iter
    (fun a ->
      List.iter
        (fun m ->
          if a land m <> (2 * ((a asr 1) land (m asr 1))) + both_odd a m then Alcotest.failf "and step fails at %d %d" a m)
        values;
      for n = 1 to 61 do
        if a asr n <> (a asr 1) asr (n - 1) then Alcotest.failf "shr step fails at %d %d" a n
      done;
      if a >= 0 && popcount a <> popcount (a asr 1) + (a land 1) then Alcotest.failf "popcount step fails at %d" a;
      if a land (-1) <> a then Alcotest.failf "and -1 fails at %d" a)
    values;
  for n = 0 to 61 do
    if 1 lsl n < 1 then Alcotest.failf "1 << %d is not positive" n;
    if n >= 1 && 1 lsl n <> 2 * (1 lsl (n - 1)) then Alcotest.failf "shl step fails at %d" n
  done;
  (* The step the checker does NOT state: halving a negative value keeps its
     sign bit, so the count does not drop. *)
  Alcotest.(check bool) "popcount step is false for -1" true (popcount (-1) <> popcount (-1 asr 1) + 1)

(* A recursive lemma has one row per path; it is admitted only when no path
   is left unproved. *)
let must_admit out names =
  must_prove out names;
  List.iter
    (fun n -> if U.contains out (Printf.sprintf "the lemma `%s` is not proved" n) then Alcotest.failf "%s is not admitted:\n%s" n out)
    names

let halving = {|mod H do
  @[lemma]
  fn and_halve(a : Int, m : Int)
    : {Unit | int_and(a, m) == 2 * int_and(int_shr(a, 1), int_shr(m, 1))
                + (if int_and(a, 1) == 1 && int_and(m, 1) == 1 do 1 else 0 end)} do () end
  @[lemma]
  fn and_all_ones(a : Int, m : {Int | _ == 0 - 1}) : {Unit | int_and(a, m) == a && int_and(m, a) == a} do () end
  @[lemma]
  fn shr_halve(a : Int, n : {Int | _ >= 1 && _ <= 61}) : {Unit | int_shr(a, n) == int_shr(int_shr(a, 1), n - 1)} do () end
  @[lemma]
  fn shl_one_doubles(n : {Int | _ >= 1 && _ <= 61})
    : {Unit | int_shl(1, n) == 2 * int_shl(1, n - 1) && int_shl(1, n) >= 2} do () end
  @[lemma]
  fn pop_halve(a : {Int | _ >= 0}) : {Unit | int_popcount(a) == int_popcount(int_shr(a, 1)) + int_and(a, 1)} do () end
  @[lemma]
  fn one_bit(n : {Int | _ >= 0 && _ <= 61}) : {Unit | int_popcount(int_shl(1, n)) == 1} do
    if n == 0 do () else one_bit(n - 1) end
  end
  @[lemma]
  fn low_bits(n : {Int | _ >= 0 && _ <= 61}) : {Unit | int_popcount(int_shl(1, n) - 1) == n} do
    if n == 0 do () else low_bits(n - 1) end
  end

  @[lemma]
  fn false_and_halve_no_carry(a : Int, m : Int)
    : {Unit | int_and(a, m) == 2 * int_and(int_shr(a, 1), int_shr(m, 1))} do () end
  @[lemma]
  fn false_and_halve_one_odd(a : Int, m : Int)
    : {Unit | int_and(a, m) == 2 * int_and(int_shr(a, 1), int_shr(m, 1)) + int_and(a, 1)} do () end
  @[lemma]
  fn false_shr_halve_any(a : Int, n : Int) : {Unit | int_shr(a, n) == int_shr(int_shr(a, 1), n - 1)} do () end
  @[lemma]
  fn false_shl_one_any(n : Int) : {Unit | int_shl(1, n) >= 1} do () end
  @[lemma]
  fn false_shl_two_doubles(n : {Int | _ >= 1 && _ <= 61}) : {Unit | int_shl(2, n) == 2 * int_shl(2, n - 1)} do () end
  @[lemma]
  fn false_pop_halve_neg(a : Int) : {Unit | int_popcount(a) == int_popcount(int_shr(a, 1)) + int_and(a, 1)} do () end
  @[lemma]
  fn false_two_bits(n : {Int | _ >= 0 && _ <= 61}) : {Unit | int_popcount(int_shl(1, n)) == 2} do
    if n == 0 do () else false_two_bits(n - 1) end
  end
  @[lemma]
  fn false_low_bits(n : {Int | _ >= 0 && _ <= 61}) : {Unit | int_popcount(int_shl(1, n) - 1) == n + 1} do
    if n == 0 do () else false_low_bits(n - 1) end
  end
end
|}

let tests =
  [ Alcotest.test_case "the halving identities hold of OCaml's 63-bit operations" `Quick halving_holds;
    gated "one halving step of each bit operation is in the logic" (fun () ->
        let out = run halving in
        must_admit out [ "and_halve"; "and_all_ones"; "shr_halve"; "shl_one_doubles"; "pop_halve"; "one_bit"; "low_bits" ]);
    gated "a halving step outside its range, or a wrong one, stays unproved" (fun () ->
        let out = run halving in
        must_not_prove out
          [ "false_and_halve_no_carry"; "false_and_halve_one_odd"; "false_shr_halve_any"; "false_shl_one_any";
            "false_shl_two_doubles"; "false_pop_halve_neg"; "false_two_bits"; "false_low_bits" ]);
    gated "the builtins have their meaning in bodies and in predicates" (fun () ->
        let out = run laws in
        must_prove out
          [ "mask_range"; "mask_idem"; "pick_range"; "half_is_slash"; "abs_ok"; "and_bound"; "and_commutes"; "or_xor";
            "or_and_sum"; "shifts"; "shr_rounds_down"; "shr_unknown"; "not_inv"; "xor_self"; "pop_range" ]);
    gated "what is false at the edges of Int, or is only bounded, stays unproved" (fun () ->
        let out = run laws in
        must_not_prove out
          [ "false_pick_neg"; "false_abs_nonneg"; "false_and_nonneg"; "false_and_exact"; "false_shl_any";
            "false_shr_unknown"; "false_xor_zero"; "false_pop_one" ]);
    gated "each exact encoding gives the value OCaml's 63-bit operation gives" (fun () ->
        let src, n = differential in
        let out = run src in
        for k = 0 to n - 1 do
          if not (proved out (Printf.sprintf "ok%d" k)) then
            Alcotest.failf "ok%d should prove; its lemma:\n%s" k
              (String.concat "\n" (List.filter (fun l -> U.contains l (Printf.sprintf "fn ok%d(" k)) (String.split_on_char '\n' src)));
          if proved out (Printf.sprintf "bad%d" k) then
            Alcotest.failf "bad%d must not prove; its lemma:\n%s" k
              (String.concat "\n" (List.filter (fun l -> U.contains l (Printf.sprintf "fn bad%d(" k)) (String.split_on_char '\n' src)))
        done) ]
