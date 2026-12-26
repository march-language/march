(* Checked Datalog rule literals (`~dl"..."`) and `derive Relation`.

   Three things are held here.

   1. PARITY.  [March_dlcheck.Dl_check] repeats, in the compiler, the static
      stage of the Datalog engine, which is March code (stdlib/datalog.march).
      If the two disagreed, a literal the compiler accepted could panic in
      `Datalog.of_string_exn` at run time, or a good one could be refused.
      So [engine_error] must give the engine's own answer, word for word, on
      a few hundred generated rule texts: valid programs, and the same
      programs damaged a character or a token at a time.  The engine's side
      is one interpreted March program that prints its verdict on each text.

   2. THE SCHEMA CHECK, which the engine does not have: relations nothing
      defines, declared relations at the wrong width, kinds that clash.

   3. END TO END: a record type with `derive Relation`, a `~dl` literal over
      it and typed rows back, interpreted and compiled, same output.

   The rendered diagnostics (carets inside the literal) are pinned by the
   golden corpus: test/errors/dl_rule_*.march. *)

open Test_helpers
module D = March_dlcheck.Dl_check

(* ── The corpus ────────────────────────────────────────────────────────── *)

let seeds =
  [ "path(X, Y) :- edge(X, Y). path(X, Z) :- edge(X, Y), path(Y, Z).";
    "edge(a, b). edge(b, c). reach(X) :- edge(a, X). reach(Y) :- reach(X), edge(X, Y).";
    "node(X) :- edge(X, _). node(Y) :- edge(_, Y).\nunreached(X) :- node(X), not reach(X).\nreach(a).\nreach(Y) :- reach(X), edge(X, Y).";
    "lattice dist min.\ndist(a, 0).\ndist(Y, D) :- dist(X, C), edge(X, Y, W), D := C + W.";
    "lattice best max.\nbest(X, V) :- score(X, V).\nbest(X, V) :- best(Y, W), link(Y, X), V := W - 1.";
    "[base] big(X) :- n(X), X > 10.\n[\"step two\"] small(X) :- n(X), not big(X), X != 3.";
    "sum(X, Y, Z) :- n(X), n(Y), Z := X + Y * 2 - (X - 1).";
    "p(X) :- q(X, \"hello world\"), X >= -3, X <= 7. q(1, \"hello world\"). q(-4, other).";
    "% a comment\nowns(alice, \"repo/one\").\ncan(U, R) :- owns(U, R).   % trailing\ncan(U, R) :- member(U, G), can(G, R).";
    "a(X) :- b(X), not c(X). c(X) :- d(X), not e(X). e(X) :- b(X), X < 5.";
    "win(X) :- move(X, Y), not win(Y).";
    "p(X) :- q(X), not r(X). r(X) :- q(X), not p(X).";
    "lattice m min. m(K, V) :- e(K, V). bad(K) :- m(K, V), V > 3. m(K, V) :- bad(K), e(K, V).";
    "even(0). even(N) :- odd(M), N := M + 1, N < 20. odd(N) :- even(M), N := M + 1, N < 20.";
    "same(X, X) :- n(X). diff(X, Y) :- n(X), n(Y), X != Y. zero() :- n(0). flag() :- zero().";
    "t(X, Y, Z) :- e(X, Y), e(Y, Z), not e(X, Z), X = a." ]

let targeted =
  [ ""; "   \n  % only a comment\n"; "p("; "p(X)"; "p(X) :- ."; "p(X) :- q(X),."; "p(X) :- q(X) r(X).";
    "p(X) :- q(Y)."; "p(X) :- not q(X)."; "p(X) :- q(X), not r(X, Y)."; "p(X) :- q(X), not r(X, _).";
    "p(X) :- q(X), Y > 3."; "p(X) :- q(X), Y := Z + 1."; "p(X, Y) :- q(X), Y := X + 1.";
    "p(X) :- q(X). p(X, Y) :- q(X), q(Y)."; "p(a). p(a, b)."; "p(X) :- q(X), q(X, X).";
    "lattice p min. p(X) :- q(X)."; "lattice p min. lattice p max. p(X, V) :- q(X, V).";
    "lattice p min. p() :- q()."; "lattice p."; "lattice p mid."; "lattice."; "lattice p min";
    "lattice(X) :- q(X)."; "not(X) :- q(X)."; "p(X) :- not(X)."; "p(X) :- q(X), not not q(X).";
    "P(X) :- q(X)."; "p(X) :- Q(X)."; "p(x) :- q(x)."; "p(_) :- q(_)."; "p(_X) :- q(_X).";
    "p(X) :- q(X), not r(_X)."; "p(\"a b\")."; "p(\"unterminated)."; "p(\"two\nlines\").";
    "p(\"esc \\\" quote\")."; "p(1) :- q(2)."; "p(-1)."; "p(X) :- q(X), X - 1 > 0."; "p(X) :- q(X), X > .";
    "p(X) :- q(X), X ! 3."; "p(X) :- q(X), X == 3."; "p(X) :- q(X), X => 3."; "p(X) :- q(X), _ := X + 1.";
    "p(X) :- q(X), Y := (X + 1."; "p(X) :- q(X), Y := X + ."; "p(X) :- q(X), Y := X * * 2.";
    "[] p(X) :- q(X)."; "[r1 p(X) :- q(X)."; "[R1] p(X) :- q(X)."; "[1] p(X) :- q(X).";
    "p(X) :- q(X)"; "p(X) :- q(X).."; "p(X) : - q(X)."; "p(X) :- q(X) & r(X)."; "p(X); q(X).";
    "p(X,) :- q(X)."; "p(,X) :- q(X)."; "p() :- q()."; "p :- q."; "p(X) :- q(X), 3 < X.";
    "p(X) :- q(X), a < b."; "p(X) :- q(X), X < Y."; "p(X) :- q(X), Y := 3, Z := Y + X, r(Z).";
    "p(X) :- q(X), Y := Z + 1, Z := X + 1."; "p(X) :- q(X), Y := Y + 1.";
    "a(X) :- b(X). b(X) :- c(X), not a(X). c(1)."; "a(X) :- b(X), not a(X).";
    "lattice d min. d(K, V) :- e(K, V). d(K, V) :- d(K, W), V := W + 1.";
    "lattice d min. d(K, V) :- e(K, V). d(K, V) :- d(K, W), V := 0 - W.";
    "lattice d min. d(K, V) :- e(K, V). d(K, V) :- d(K, W), V := W * 2.";
    "lattice d min. d(K, V) :- e(K, V). d(K, V) :- d(K, W), V := W * -2.";
    "lattice d min. d(K, V) :- e(K, V). d(V, K) :- d(K, V).";
    "lattice d min. d(K, V) :- e(K, V). d(K, V) :- d(K, V), e(V, K).";
    "lattice d min. lattice u max. d(K, V) :- e(K, V). u(K, V) :- d(K, V). d(K, V) :- u(K, V).";
    "lattice d min. d(K, V) :- e(K, V). f(K) :- d(K, V), not g(V). g(V) :- f(V).";
    "lattice nothing min. p(1)."; "lattice d min. d(1)."; "lattice d min. d(K, V) :- e(K, V), not d(V, K).";
    (* a negative factor on either side turns the order round *)
    "lattice d min. d(K, V) :- e(K, V). d(K, V) :- d(K, W), V := -2 * W.";
    "lattice d min. d(K, V) :- e(K, V). d(K, V) :- d(K, W), V := 2 * W.";
    "lattice d min. d(K, V) :- e(K, V). d(K, V) :- d(K, W), V := W * 0.";
    (* a fact with a variable: the rule is named `fact` *)
    "p(X)."; "p(X, a)."; "p(a). p(Y, Y).";
    (* one rule with two mistakes: the width is reported before the variable *)
    "p(X) :- q(Y), q(Y, Y)."; "p(X) :- q(X), not r(Z), r(X, X)."; "p(X, Y) :- q(X). q(X, Y) :- p(X).";
    (* an earlier rule's mistake comes first, whatever its kind *)
    "p(X) :- q(Y). q(X) :- q(X, X)."; "q(X) :- q(X, X). p(X) :- q(Y)." ]

(* Damage a text: drop a span, change a character, swap two neighbours, or
   put a fragment in. *)
let damaged (st : Random.State.t) (s : string) : string =
  let n = String.length s in
  if n < 2 then s ^ "p("
  else
    let alphabet = "().,:-=<>!_ XYZabc12\"%[]+*\n" in
    let i = Random.State.int st n in
    match Random.State.int st 6 with
    | 0 ->
      let l = 1 + Random.State.int st (min 4 (n - i)) in
      String.sub s 0 i ^ String.sub s (i + l) (n - i - l)
    | 1 ->
      let c = alphabet.[Random.State.int st (String.length alphabet)] in
      String.sub s 0 i ^ String.make 1 c ^ String.sub s (i + 1) (n - i - 1)
    | 2 ->
      let c = alphabet.[Random.State.int st (String.length alphabet)] in
      String.sub s 0 i ^ String.make 1 c ^ String.sub s i (n - i)
    | 3 when i + 1 < n ->
      String.sub s 0 i ^ String.make 1 s.[i + 1] ^ String.make 1 s.[i]
      ^ String.sub s (i + 2) (n - i - 2)
    | 4 ->
      let frags = [| "not "; ", X > 1"; " lattice p min. "; ", Q := X + 1"; "_"; " :- "; ", r(X, _)" |] in
      String.sub s 0 i ^ frags.(Random.State.int st (Array.length frags)) ^ String.sub s i (n - i)
    | _ ->
      (* two seeds glued: shared relation names at other widths *)
      s ^ " " ^ List.nth seeds (Random.State.int st (List.length seeds))

let long_digits s =
  let run = ref 0 and worst = ref 0 in
  String.iter (fun c -> if c >= '0' && c <= '9' then (incr run; worst := max !worst !run) else run := 0) s;
  !worst > 15

let corpus : string list Lazy.t =
  lazy
    (let st = Random.State.make [| 20261225 |] in
     let once = List.concat_map (fun s -> List.init 14 (fun _ -> damaged st s)) seeds in
     let twice = List.concat_map (fun s -> List.init 4 (fun _ -> damaged st (damaged st s))) seeds in
     seeds @ targeted @ once @ twice
     |> List.filter (fun s -> not (long_digits s))
     |> List.sort_uniq compare)

(* A rule text as a March string literal. *)
let march_string s =
  let b = Buffer.create (String.length s + 8) in
  Buffer.add_char b '"';
  String.iter
    (function
      | '"' -> Buffer.add_string b "\\\""
      | '\\' -> Buffer.add_string b "\\\\"
      | '\n' -> Buffer.add_string b "\\n"
      | '$' -> Buffer.add_string b "\\$"
      | c -> Buffer.add_char b c)
    s;
  Buffer.add_char b '"';
  Buffer.contents b

let in_temp_dir f =
  let dir = Filename.temp_file "march_dl_check" "" in
  Sys.remove dir;
  Unix.mkdir dir 0o755;
  Fun.protect (fun () -> f dir) ~finally:(fun () -> ignore (Sys.command ("rm -rf " ^ Filename.quote dir)))

let write path text =
  let oc = open_out_bin path in
  output_string oc text;
  close_out oc

(* ── 1. Parity with the engine ─────────────────────────────────────────── *)

let test_parity () =
  let texts = Lazy.force corpus in
  let main_exe = find_main_exe () in
  in_temp_dir (fun dir ->
      let src = Filename.concat dir "verdicts.march" in
      let b = Buffer.create 65536 in
      Buffer.add_string b
        "mod Verdicts do\n  needs IO.Console\n\n  pfn verdict(text : String) : String do\n    \
         match Datalog.of_string(text) do\n      Ok(_) -> \"ok\"\n      Err(e) -> Datalog.error_to_string(e)\n    \
         end\n  end\n\n  fn main() do\n";
      List.iter
        (fun t -> Buffer.add_string b (Printf.sprintf "    println(verdict(%s))\n" (march_string t)))
        texts;
      Buffer.add_string b "  end\nend\n";
      write src (Buffer.contents b);
      let rc, out =
        run_capture (Printf.sprintf "cd %s && %s %s 2>&1" (Filename.quote dir) (Filename.quote main_exe)
                       (Filename.quote src))
      in
      if rc <> 0 then Alcotest.failf "the engine's program failed (rc=%d):\n%s" rc out;
      let lines = String.split_on_char '\n' (String.trim out) in
      if List.length lines <> List.length texts then
        Alcotest.failf "the engine printed %d verdicts for %d texts:\n%s" (List.length lines)
          (List.length texts) out;
      let bad = ref [] and refused = ref 0 in
      List.iter2
        (fun text engine ->
          let ours = match D.engine_error text with None -> "ok" | Some m -> m in
          if ours <> "ok" then incr refused;
          if ours <> engine then bad := (text, engine, ours) :: !bad)
        texts lines;
      (* The corpus must exercise both answers, or agreement proves little. *)
      let n = List.length texts in
      if !refused < n / 4 || n - !refused < n / 10 then
        Alcotest.failf "corpus is lopsided: %d refused of %d" !refused n;
      match List.rev !bad with
      | [] -> ()
      | bad ->
        Alcotest.failf "%d of %d texts: the compiler's check and the engine disagree.\n%s"
          (List.length bad) n
          (String.concat "\n"
             (List.map
                (fun (t, e, o) -> Printf.sprintf "  text:   %S\n  engine: %s\n  check:  %s" t e o)
                (List.filteri (fun i _ -> i < 8) bad))))

(* Every refusal carries a place inside the text. *)
let test_positions () =
  List.iter
    (fun text ->
      match D.check ~schema:(fun _ -> None) ~known:[] text with
      | [] -> ()
      | ps ->
        List.iter
          (fun (p : D.problem) ->
            if p.off < 0 || p.off > String.length text || p.len < 0
               || p.off + p.len > String.length text || p.line < 1 || p.col < 1 then
              Alcotest.failf "position out of the text: off %d len %d line %d col %d in %S" p.off p.len
                p.line p.col text)
          ps)
    (Lazy.force corpus)

(* [check] refuses exactly what [engine_error] refuses, when the schema is
   told that every relation read is declared (so the schema adds nothing). *)
let test_check_extends_engine () =
  List.iter
    (fun text ->
      let engine = D.engine_error text in
      let ps = D.check ~schema:(fun _ -> None) ~known:[] text in
      match engine with
      | Some m ->
        (match ps with
         | [ p ] ->
           (* The compiler words it as a sentence; the engine's words are
              held by the parity case. *)
           let last = p.msg.[String.length p.msg - 1] in
           if last <> '.' then Alcotest.failf "not a sentence, for %S: %s (engine: %s)" text p.msg m
         | _ -> Alcotest.failf "%d problems for a text the engine refuses: %S" (List.length ps) text)
      | None ->
        List.iter
          (fun (p : D.problem) ->
            let prefix = "Nothing defines the relation" in
            let kinds = "is used as" in
            let has needle =
              let ln = String.length needle and lm = String.length p.msg in
              let rec go i = i + ln <= lm && (String.sub p.msg i ln = needle || go (i + 1)) in
              go 0
            in
            if not (has prefix || has kinds) then
              Alcotest.failf "unexpected problem with an empty schema, %S: %s" text p.msg)
          ps)
    (Lazy.force corpus)

(* ── 2. The schema check ───────────────────────────────────────────────── *)

let schema = function
  | "edge" -> Some { D.rel_type = "Edge"; rel_cols = [ ("from", D.Sym); ("to", D.Sym); ("w", D.Int) ] }
  | "path" -> Some { D.rel_type = "Path"; rel_cols = [ ("from", D.Sym); ("to", D.Sym) ] }
  | "score" -> Some { D.rel_type = "Score"; rel_cols = [ ("who", D.Sym); ("points", D.Int) ] }
  | _ -> None

let known = [ "edge"; "path"; "score" ]

let contains hay needle =
  let ln = String.length needle and lh = String.length hay in
  let rec go i = i + ln <= lh && (String.sub hay i ln = needle || go (i + 1)) in
  go 0

(* [expect text findings]: each finding is the text the caret must cover and a
   fragment of the message; nothing else may be reported. *)
let expect text findings () =
  let ps = D.check ~schema ~known text in
  let show (p : D.problem) = Printf.sprintf "%S: %s" (String.sub text p.off p.len) p.msg in
  if List.length ps <> List.length findings then
    Alcotest.failf "%d problems, want %d, for %S:\n%s" (List.length ps) (List.length findings) text
      (String.concat "\n" (List.map show ps));
  List.iter2
    (fun (p : D.problem) (at, fragment) ->
      if String.sub text p.off p.len <> at || not (contains p.msg fragment) then
        Alcotest.failf "want %S with \"%s\", got %s" at fragment (show p))
    ps findings

let test_note () =
  match D.check ~schema ~known "path(X, Y) :- egde(X, Y, _)." with
  | [ { note = Some n; _ } ] ->
    Alcotest.(check string) "spelling hint" "Did you mean `edge`?" n
  | _ -> Alcotest.fail "want one problem with a note"

let schema_cases =
  [ ("accepted", expect "path(X, Y) :- edge(X, Y, _). path(X, Z) :- edge(X, Y, _), path(Y, Z)." []);
    ("a local relation needs no declaration",
     expect "far(X) :- edge(a, X, W), W > 10. path(a, X) :- far(X), not near(X). near(X) :- edge(a, X, 1)." []);
    ("unknown relation", expect "path(X, Y) :- edg(X, Y, _)." [ ("edg", "Nothing defines the relation `edg`") ]);
    ("unknown relation under not",
     expect "path(X, Y) :- edge(X, Y, _), not blocked(X)." [ ("blocked", "Nothing defines") ]);
    ("a head is a definition", expect "blocked(a). path(X, Y) :- edge(X, Y, _), not blocked(X)." []);
    ("width, body", expect "path(X, Y) :- edge(X, Y)." [ ("edge", "`edge` has 3 columns, but it is written with 2") ]);
    ("width, head", expect "path(X) :- edge(X, _, _)." [ ("path", "`path` has 2 columns, but it is written with 1") ]);
    ("width, every use",
     expect "path(X, Y) :- edge(X, Y), edge(Y, X)." [ ("edge", "3 columns"); ("edge", "3 columns") ]);
    ("variable at two kinds", expect "path(X, W) :- edge(X, _, W)." [ ("W", "`W` is used as a String and as an Int") ]);
    ("variable at two kinds across atoms",
     expect "path(X, Y) :- edge(X, Y, N), score(N, _)." [ ("N", "`N` is used as") ]);
    ("constant in an Int column", expect "path(X, Y) :- edge(X, Y, heavy)." [ ("heavy", "the constant `heavy` is a String") ]);
    ("constant in a String column", expect "path(X, 3) :- edge(X, _, _)." [ ("3", "the constant `3` is an Int") ]);
    ("arithmetic on a String", expect "score(X, N) :- edge(X, Y, _), N := Y + 1." [ ("Y", "an operand of arithmetic") ]);
    ("arithmetic result in a String column",
     expect "path(X, N) :- edge(X, _, W), N := W + 1." [ ("N", "`N` is used as") ]);
    ("comparison across kinds", expect "path(X, Y) :- edge(X, Y, W), W > X." [ ("W", "The comparison of `W`") ]);
    ("comparison with a constant", expect "path(X, Y) :- edge(X, Y, W), W > ten." [ ("W", "The comparison of `W`") ]);
    ("kinds flow through a local relation",
     expect "far(X, W) :- edge(X, _, W). path(X, Y) :- far(X, Y)." [ ("Y", "`Y` is used as") ]);
    ("kinds flow from a local fact",
     expect "limit(10). limit(high). ok(X) :- limit(X)." [ ("high", "Column 1 of `limit`") ]);
    ("wildcards carry no kind", expect "path(X, Y) :- edge(X, Y, _), score(_, _), edge(_, _, _)." []);
    ("a variable belongs to its rule",
     expect "path(X, Y) :- edge(X, Y, _). score(X, Y) :- edge(X, _, Y)." []);
    ("an engine error comes alone",
     expect "path(X, Y) :- edg(X, Z)." [ ("Y", "The variable `Y` is not bound") ]);
    ("the end of the text points at its last character",
     expect "path(X, Y) :- edge(X, Y, _)  " [ (")", "Expected `.` here.") ]);
    ("an empty text is accepted", expect "" []);
    ("spelling hint", test_note) ]

(* ── 3. End to end ─────────────────────────────────────────────────────── *)

let e2e_src = {|mod DlE2e do
  needs IO.Console

  type Edge = { from : String, to : String, cost : Int }
  type Reach = { from : String, to : String }
  type HTTPHop = { host : String, hops : Int }
  derive Relation for Edge
  derive Relation for Reach
  derive Relation for HTTPHop

  fn main() do
    let prog = ~dl"""
      reach(X, Y) :- edge(X, Y, _).
      reach(X, Z) :- edge(X, Y, _), reach(Y, Z).
      lattice http_hop min.
      http_hop(a, 0).
      http_hop(Y, N) :- http_hop(X, M), edge(X, Y, C), N := M + C.
    """
    let edges = [{ from: "a", to: "b", cost: 1 }, { from: "b", to: "c", cost: 2 },
                 { from: "a", to: "c", cost: 5 }]
    match Datalog.run(prog, Datalog.encode_all(edge_relation(), edges)) do
      Err(e) -> println(Datalog.error_to_string(e))
      Ok(db) ->
        println(Datalog.relation_name(http_hop_relation()))
        println(string_join(List.map(Datalog.rows(db, reach_relation()), fn r -> r.from ++ ">" ++ r.to), " "))
        println(string_join(List.map(Datalog.rows(db, http_hop_relation()),
                                     fn h -> h.host ++ "=" ++ int_to_string(h.hops)), " "))
        println(bool_to_string(Datalog.holds(db, reach_relation(), { from: "a", to: "c" })))
        println(bool_to_string(Datalog.holds(db, reach_relation(), { from: "c", to: "a" })))
        println(int_to_string(List.fold_left(Datalog.rows(db, edge_relation()), 0, fn (n, e) -> n + e.cost)))
        let odd = Datalog.fact("reach", [Datalog.int(1), Datalog.sym("x")])
        println(bool_to_string(Option.is_none(Datalog.decode_fact(reach_relation(), odd))))
        println(bool_to_string(Option.is_none(Datalog.decode_fact(edge_relation(), Datalog.encode(reach_relation(), { from: "a", to: "b" })))))
    end
  end
end
|}

let e2e_expected = "http_hop\na>b a>c b>c\na=0 b=1 c=3\ntrue\nfalse\n8\ntrue\ntrue\n"

let test_e2e_interp () =
  let main_exe = find_main_exe () in
  in_temp_dir (fun dir ->
      let src = Filename.concat dir "dl_e2e.march" in
      write src e2e_src;
      let rc, out =
        run_capture (Printf.sprintf "cd %s && %s %s 2>&1" (Filename.quote dir) (Filename.quote main_exe)
                       (Filename.quote src))
      in
      if rc <> 0 then Alcotest.failf "interpreted run failed (rc=%d):\n%s" rc out;
      Alcotest.(check string) "interpreted output" e2e_expected out)

let test_e2e_compiled () =
  let main_exe = find_main_exe () in
  in_temp_dir (fun dir ->
      let src = Filename.concat dir "dl_e2e.march" in
      write src e2e_src;
      let bin = Filename.concat dir "dl_e2e" in
      match compile_march ~cmd_prefix:(Printf.sprintf "cd %s && " (Filename.quote dir)) ~main_exe ~bin ~src () with
      | `Skipped -> ()
      | `Ok bin ->
        let rc, out = run_capture (Filename.quote bin ^ " 2>&1") in
        if rc <> 0 then Alcotest.failf "compiled run failed (rc=%d):\n%s" rc out;
        Alcotest.(check string) "compiled output" e2e_expected out)

(* ── 4. Typed queries and a decision with its proof ─────────────────────────

   An access policy for clinical charts: three rules, one of them with
   negation.  Each decision is `Datalog.why` of a typed row, so an ALLOW
   prints the facts and rules it rests on; the last two lines are typed
   queries through the `<t>_where` function `derive Relation` writes.  The
   same program is the worked example of docs/datalog.md. *)

let policy_src = {|mod Policy do
  needs IO.Console

  -- The facts: who treats whom, who is on call where, where patients are,
  -- which charts exist, which are restricted, and who was given consent.
  type Treats     = { clinician : String, patient : String }
  type OnCall     = { clinician : String, ward : String }
  type Admitted   = { patient : String, ward : String }
  type Chart      = { id : String, patient : String, kind : String }
  type Restricted = { chart : String }
  type Consent    = { chart : String, clinician : String }
  -- The decision the rules derive.
  type MayRead    = { clinician : String, chart : String }

  derive Relation for Treats
  derive Relation for OnCall
  derive Relation for Admitted
  derive Relation for Chart
  derive Relation for Restricted
  derive Relation for Consent
  derive Relation for MayRead

  fn policy() : Datalog.DlProgram do
    ~dl"""
      [treating] may_read(C, R) :- treats(C, P), chart(R, P, _), not restricted(R).
      [on_call]  may_read(C, R) :- on_call(C, W), admitted(P, W), chart(R, P, _), not restricted(R).
      [consent]  may_read(C, R) :- restricted(R), consent(R, C).
    """
  end

  fn facts() : List(Datalog.DlFact) do
    List.concat([
      Datalog.encode_all(treats_relation(), [{ clinician: "dr_okafor", patient: "p1" }]),
      Datalog.encode_all(on_call_relation(), [{ clinician: "dr_lind", ward: "w3" }]),
      Datalog.encode_all(admitted_relation(), [{ patient: "p1", ward: "w3" }, { patient: "p2", ward: "w4" }]),
      Datalog.encode_all(chart_relation(), [
        { id: "c1", patient: "p1", kind: "labs" },
        { id: "c2", patient: "p1", kind: "psych" },
        { id: "c3", patient: "p2", kind: "labs" }]),
      Datalog.encode_all(restricted_relation(), [{ chart: "c2" }]),
      Datalog.encode_all(consent_relation(), [{ chart: "c2", clinician: "dr_okafor" }])
    ])
  end

  -- One decision, with its reason: the proof when the rules allow it.
  fn decide(db : Datalog.DlDb, clinician : String, chart : String) : String do
    let ask = { clinician: clinician, chart: chart }
    match Datalog.why(db, may_read_relation(), ask) do
      Some(proof) -> "ALLOW " ++ clinician ++ " " ++ chart ++ "\n" ++ Datalog.proof_to_string(proof)
      None -> "DENY  " ++ clinician ++ " " ++ chart ++ ": no rule allows it"
    end
  end

  fn main() do
    match Datalog.run(policy(), facts()) do
      Err(e) -> println(Datalog.error_to_string(e))
      Ok(db) ->
        println(decide(db, "dr_okafor", "c1"))
        println(decide(db, "dr_okafor", "c2"))
        println(decide(db, "dr_lind", "c1"))
        println(decide(db, "dr_lind", "c2"))
        println(decide(db, "dr_lind", "c3"))
        let readers = may_read_where(db, { clinician: None, chart: Some("c1") })
        println("c1 readers: " ++ string_join(List.map(readers, fn r -> r.clinician), ", "))
        let mine = may_read_where(db, { clinician: Some("dr_okafor"), chart: None })
        println("dr_okafor reads: " ++ string_join(List.map(mine, fn r -> r.chart), ", "))
    end
  end
end
|}

let policy_expected = 
  "ALLOW dr_okafor c1\n"
  ^ "may_read(dr_okafor, c1)  [treating]\n"
  ^ "  treats(dr_okafor, p1)\n"
  ^ "  chart(c1, p1, labs)\n"
  ^ "  not restricted(c1)\n"
  ^ "\n"
  ^ "ALLOW dr_okafor c2\n"
  ^ "may_read(dr_okafor, c2)  [consent]\n"
  ^ "  restricted(c2)\n"
  ^ "  consent(c2, dr_okafor)\n"
  ^ "\n"
  ^ "ALLOW dr_lind c1\n"
  ^ "may_read(dr_lind, c1)  [on_call]\n"
  ^ "  on_call(dr_lind, w3)\n"
  ^ "  admitted(p1, w3)\n"
  ^ "  chart(c1, p1, labs)\n"
  ^ "  not restricted(c1)\n"
  ^ "\n"
  ^ "DENY  dr_lind c2: no rule allows it\n"
  ^ "DENY  dr_lind c3: no rule allows it\n"
  ^ "c1 readers: dr_lind, dr_okafor\n"
  ^ "dr_okafor reads: c1, c2\n"

let test_policy_interp () =
  let main_exe = find_main_exe () in
  in_temp_dir (fun dir ->
      let src = Filename.concat dir "policy.march" in
      write src policy_src;
      let rc, out =
        run_capture (Printf.sprintf "cd %s && %s %s 2>&1" (Filename.quote dir) (Filename.quote main_exe)
                       (Filename.quote src))
      in
      if rc <> 0 then Alcotest.failf "interpreted run failed (rc=%d):\n%s" rc out;
      Alcotest.(check string) "interpreted output" policy_expected out)

let test_policy_compiled () =
  let main_exe = find_main_exe () in
  in_temp_dir (fun dir ->
      let src = Filename.concat dir "policy.march" in
      write src policy_src;
      let bin = Filename.concat dir "policy" in
      match compile_march ~cmd_prefix:(Printf.sprintf "cd %s && " (Filename.quote dir)) ~main_exe ~bin ~src () with
      | `Skipped -> ()
      | `Ok bin ->
        let rc, out = run_capture (Filename.quote bin ^ " 2>&1") in
        if rc <> 0 then Alcotest.failf "compiled run failed (rc=%d):\n%s" rc out;
        Alcotest.(check string) "compiled output" policy_expected out)

(* A pattern is checked like any record: a field the type lacks, a missing
   field, a value of the wrong type and a bare value are all refused. *)
let reject_pattern pat =
  Printf.sprintf
    {|mod R do
  needs IO.Console
  type Reach = { from : String, to : String }
  derive Relation for Reach
  fn main() do
    match Datalog.run(~dl"reach(a, b).", Nil) do
      Err(_) -> ()
      Ok(db) ->
        let found = reach_where(db, %s)
        println(int_to_string(List.length(found)))
    end
  end
end
|} pat

(* ── 5. A literal is computed once ──────────────────────────────────────────

   The desugarer moves each `~dl"..."` literal to a private zero-argument
   function of its module (`$dl<n>`), and that function's result is computed
   once: compiled code caches it through `march_module_let_value`, which
   makes the whole program value immortal; the interpreter keeps it in the
   function's closure. *)

let run_both name src expected () =
  let main_exe = find_main_exe () in
  in_temp_dir (fun dir ->
      let file = Filename.concat dir (name ^ ".march") in
      write file src;
      let rc, out =
        run_capture (Printf.sprintf "cd %s && %s %s 2>&1" (Filename.quote dir) (Filename.quote main_exe)
                       (Filename.quote file))
      in
      if rc <> 0 then Alcotest.failf "interpreted run failed (rc=%d):\n%s" rc out;
      Alcotest.(check string) "interpreted output" expected out;
      let bin = Filename.concat dir name in
      match compile_march ~cmd_prefix:(Printf.sprintf "cd %s && " (Filename.quote dir)) ~main_exe ~bin ~src:file () with
      | `Skipped -> ()
      | `Ok bin ->
        let rc, out = run_capture (Filename.quote bin ^ " 2>&1") in
        if rc <> 0 then Alcotest.failf "compiled run failed (rc=%d):\n%s" rc out;
        Alcotest.(check string) "compiled output" expected out)

(* Eight tasks read one literal at once: the first evaluations race for the
   cell, and every task must see a whole program. *)
let once_parallel_src = {|mod P do
  needs IO.Console, IO.Spawn
  type Edge = { from : String, to : String }
  type Reach = { from : String, to : String }
  derive Relation for Edge
  derive Relation for Reach

  fn rules() : Datalog.DlProgram do
    ~dl"""
      reach(X, Y) :- edge(X, Y).
      reach(X, Z) :- edge(X, Y), reach(Y, Z).
    """
  end

  fn work(i : Int, acc : Int) : Int do
    if i == 0 do acc else
      match Datalog.run(rules(), Datalog.encode_all(edge_relation(), [{ from: "a", to: "b" }, { from: "b", to: "c" }])) do
        Ok(db) -> work(i - 1, acc + List.length(reach_where(db, { from: Some("a"), to: None })))
        Err(_) -> work(i - 1, acc)
      end
    end
  end

  fn main() do
    let ts = List.map(List.range(0, 8), fn _ -> Authority.must(Task.async(fn () -> work(100, 0))))
    let total = List.fold_left(ts, 0, fn (n, t) -> n + Task.await_unwrap(t))
    println(int_to_string(total))
  end
end
|}

(* The relation's type is declared after the function the literal stands in.
   The literal's own function names no relation function, so the order the
   typechecker checks a module's functions in has to put it after them
   ([Typecheck_reorder.dependency_order_dfn_run]). *)
let once_late_src = {|mod R do
  needs IO.Console
  fn rules() : Datalog.DlProgram do
    ~dl"reach(X, Y) :- edge(X, Y)."
  end
  fn main() do
    match Datalog.run(rules(), Nil) do
      Ok(db) -> println(int_to_string(List.length(Datalog.facts(db, "reach"))))
      Err(_) -> println("err")
    end
  end
  type Edge = { from : String, to : String }
  derive Relation for Edge
end
|}

(* A literal in a nested module and one in the module around it: each gets
   its own function, in its own module. *)
let once_nested_src = {|mod N do
  needs IO.Console
  mod Inner do
    type Edge = { from : String, to : String }
    derive Relation for Edge
    fn rules() : Datalog.DlProgram do
      ~dl"reach(X, Y) :- edge(X, Y)."
    end
    fn count(n : Int) : Int do
      match Datalog.run(rules(), Datalog.encode_all(edge_relation(), [{ from: "a", to: "b" }])) do
        Ok(db) -> n + List.length(Datalog.facts(db, "reach"))
        Err(_) -> n
      end
    end
  end
  fn main() do
    let other = ~dl"p(1). q(X) :- p(X)."
    match Datalog.run(other, Nil) do
      Ok(db) -> println(int_to_string(Inner.count(List.length(Datalog.facts(db, "q")))))
      Err(_) -> println("err")
    end
  end
end
|}

(* The emitted IR holds the cache: one cell per literal, filled through the
   runtime, and no call of `Datalog.of_string_exn` outside the `$init`
   bodies. *)
let test_once_ir () =
  let main_exe = find_main_exe () in
  in_temp_dir (fun dir ->
      let file = Filename.concat dir "nest.march" in
      write file once_nested_src;
      let ll = Filename.concat dir "nest.ll" in
      let rc, out =
        run_capture (Printf.sprintf "cd %s && %s --emit-llvm %s -o %s 2>&1" (Filename.quote dir)
                       (Filename.quote main_exe) (Filename.quote file) (Filename.quote ll))
      in
      if rc <> 0 then Alcotest.failf "--emit-llvm failed (rc=%d):\n%s" rc out;
      let ir = In_channel.with_open_bin ll In_channel.input_all in
      let count needle =
        let n = String.length needle and k = ref 0 and i = ref 0 in
        (try
           while true do
             let j = Str.search_forward (Str.regexp_string needle) ir !i in
             incr k; i := j + n
           done
         with Not_found -> ());
        !k
      in
      Alcotest.(check int) "one cached call per literal" 2 (count "call ptr @march_module_let_value(");
      Alcotest.(check int) "one cell per literal" 2 (count "$cell = internal global ptr null");
      if count "$dl0$init()" = 0 then Alcotest.fail "the literal's body was not emitted as $dl0$init")

(* ── 6. add and retract equal a fresh run ───────────────────────────────────

   60 random sequences of 40 updates over a program with recursion, negation
   above it, two lattices, given facts for relations that also have rules,
   and a chain of relations inside one stratum.  After each update: every
   relation equals a fresh run's, the reported change is the difference, and
   every fact has a proof.  The program prints how many sequences went
   wrong.  Compiled only: interpreted it takes many minutes. *)
let incremental_src = {|mod Inc do
  needs IO.Console
  fn src() : String do
    "path(X, Y) :- edge(X, Y). path(X, Z) :- edge(X, Y), path(Y, Z). "
    ++ "cut(X, Y) :- node(X), node(Y), not path(X, Y). "
    ++ "island(X) :- node(X), not linked(X). linked(X) :- edge(X, _). linked(Y) :- edge(_, Y). "
    ++ "lattice dist min. lattice cost min. "
    ++ "dist(X, Y, C) :- road(X, Y, C). dist(X, Z, C) :- dist(X, Y, A), road(Y, Z, B), C := A + B. "
    ++ "near(X, Y) :- dist(X, Y, C), C < 4. far(X, Y) :- node(X), node(Y), not near(X, Y). "
    ++ "cheap(X) :- cost(X, C), C < 3. odd(X) :- cheap(X), not island(X). "
    ++ "last(X) :- middle(X). middle(X) :- other(X), node(Y). other(X) :- tag(X)."
  end
  fn nxt(s : Int) : Int do int_mod_euclid(s * 1103515245 + 12345, 2147483648) end
  fn pick(s : Int, n : Int) : Int do int_mod_euclid(int_shr(s, 12), n) end
  fn f_of(s : Int) : (Datalog.DlFact, Int) do
    let s1 = nxt(s)
    let s2 = nxt(s1)
    let s3 = nxt(s2)
    let s4 = nxt(s3)
    let a = Datalog.int(pick(s2, 6))
    let b = Datalog.int(pick(s3, 6))
    let c = Datalog.int(pick(s4, 6) + 1)
    let k = pick(s1, 11)
    let f = if k < 3 do Datalog.fact("edge", [a, b])
      else if k < 5 do Datalog.fact("road", [a, b, c])
      else if k == 5 do Datalog.fact("node", [a])
      else if k == 6 do Datalog.fact("cost", [a, c])
      else if k == 7 do Datalog.fact("path", [a, b])
      else if k == 8 do Datalog.fact("dist", [a, b, c])
      else if k == 9 do Datalog.fact("linked", [a])
      else Datalog.fact("tag", [a]) end end end end end end end
    (f, s4)
  end
  fn key(fs : List(Datalog.DlFact)) : String do string_join(List.map(fs, fn f -> Datalog.fact_to_string(f)), " ") end
  fn preds() : List(String) do ["edge","road","node","cost","path","dist","linked","tag","cut","island","near","far","cheap","odd","other","middle","last"] end
  fn all(db : Datalog.DlDb) : List(Datalog.DlFact) do
    List.flat_map(preds(), fn p -> List.map(Datalog.facts(db, p), fn r -> Datalog.fact(p, r)))
  end
  fn minus(xs : List(Datalog.DlFact), ys : List(Datalog.DlFact)) : List(String) do
    let k = List.map(ys, fn f -> Datalog.fact_to_string(f))
    List.filter(List.map(xs, fn f -> Datalog.fact_to_string(f)), fn x -> !List.any(k, fn y -> y == x))
  end
  fn sorted(xs : List(String)) : String do string_join(List.sort_by(xs, fn (a, b) -> a < b), " ") end
  fn has(xs : List(Datalog.DlFact), f : Datalog.DlFact) : Bool do
    let k = Datalog.fact_to_string(f)
    List.any(xs, fn g -> Datalog.fact_to_string(g) == k)
  end
  fn no_proof(o : Option(a)) : Bool do
    match o do
      Some(_) -> false
      None -> true
    end
  end
  fn unproved(db : Datalog.DlDb, fs : List(Datalog.DlFact)) : Int do
    List.length(List.filter(fs, fn f -> no_proof(Datalog.explain(db, f))))
  end
  fn steps(prog : Datalog.DlProgram, db : Datalog.DlDb, given : List(Datalog.DlFact), n : Int, s : Int, prov : Datalog.DlProvenance) : Int do
    if n == 0 do 0 else
      let s1 = nxt(s)
      let (f, s2) = f_of(s1)
      let (g, s3) = f_of(s2)
      let del = pick(s1, 5) < 2 && !List.is_empty(given)
      let h = if del do List.nth(given, pick(s3, List.length(given))) else f end
      let given2 = if del do List.filter(given, fn x -> Datalog.fact_to_string(x) != Datalog.fact_to_string(h))
        else List.append(given, List.filter([f, g], fn x -> !has(given, x))) end
      let r = if del do Datalog.retract(db, [h]) else Datalog.add(db, [f, g]) end
      match r do
        Err(_) -> 1
        Ok((db2, Datalog.DlChange(up, down))) ->
          match Datalog.run_with(prog, given2, prov, 1000000) do
            Err(_) -> 1
            Ok(fresh) ->
              let a = all(db2)
              let b = all(fresh)
              let before = all(db)
              let b1 = if key(a) != key(b) do 1 else 0 end
              let b2 = if sorted(minus(a, before)) != sorted(List.map(up, fn f -> Datalog.fact_to_string(f))) do 1 else 0 end
              let b3 = if sorted(minus(before, a)) != sorted(List.map(down, fn f -> Datalog.fact_to_string(f))) do 1 else 0 end
              let bad = b1 + b2 + b3 + unproved(db2, a)
              if bad > 0 do
                println("BAD " ++ int_to_string(n) ++ " " ++ (if del do "retract " else "add " end) ++ Datalog.fact_to_string(h))
                1
              else
                steps(prog, db2, given2, n - 1, s3, prov)
              end
          end
      end
    end
  end
  fn seeds(prog : Datalog.DlProgram, k : Int, acc : Int) : Int do
    if k == 0 do acc else
      let prov = if int_mod_euclid(k, 2) == 0 do Datalog.DlFirst else Datalog.DlAll end
      match Datalog.run_with(prog, Nil, prov, 1000000) do
        Ok(db) -> seeds(prog, k - 1, acc + steps(prog, db, Nil, 40, k * 7919, prov))
        Err(_) -> 999
      end
    end
  end
  fn main() do
    match Datalog.of_string(src()) do
      Err(e) -> println(Datalog.error_to_string(e))
      Ok(prog) ->
        println("bad sequences: " ++ int_to_string(seeds(prog, 60, 0)))
    end
  end
end
|}

let test_incremental () =
  let main_exe = find_main_exe () in
  in_temp_dir (fun dir ->
      let file = Filename.concat dir "inc.march" in
      write file incremental_src;
      let bin = Filename.concat dir "inc" in
      match compile_march ~cmd_prefix:(Printf.sprintf "cd %s && " (Filename.quote dir)) ~main_exe ~bin ~src:file () with
      | `Skipped -> ()
      | `Ok bin ->
        let rc, out = run_capture (Filename.quote bin ^ " 2>&1") in
        if rc <> 0 then Alcotest.failf "run failed (rc=%d):\n%s" rc out;
        Alcotest.(check string) "sequences that differ from a fresh run" "bad sequences: 0\n" out)

(* A literal the compiler refuses never reaches the engine: `--check` exits 1
   with `[dl_rule]`, and a derive on a type that is not a relation is refused
   at the derive. *)
let check_rejects name body fragment () =
  let main_exe = find_main_exe () in
  in_temp_dir (fun dir ->
      let src = Filename.concat dir (name ^ ".march") in
      write src body;
      let rc, out =
        run_capture (Printf.sprintf "cd %s && %s --check %s 2>&1" (Filename.quote dir)
                       (Filename.quote main_exe) (Filename.quote src))
      in
      if rc = 0 then Alcotest.failf "`march --check` accepted it:\n%s" out;
      if not (contains out fragment) then Alcotest.failf "want \"%s\" in:\n%s" fragment out)

let reject_literal =
  {|mod R do
  needs IO.Console
  type Edge = { from : String, to : String }
  derive Relation for Edge
  fn main() do
    let _ = ~dl"path(X, Y) :- egde(X, Y)."
    println("unreachable")
  end
end
|}

let reject_derive ty =
  Printf.sprintf "mod R do\n  %s\n  derive Relation for T\n  fn main() do () end\nend\n" ty

let tests =
  [ ("dl_check",
     [ Alcotest.test_case "the check agrees with the engine on the corpus" `Slow test_parity;
       Alcotest.test_case "every problem has a position in the text" `Quick test_positions;
       Alcotest.test_case "check refuses what the engine refuses" `Quick test_check_extends_engine ]
     @ List.map (fun (name, f) -> Alcotest.test_case ("schema: " ^ name) `Quick f) schema_cases);
    ("dl_relation",
     [ Alcotest.test_case "derive Relation, ~dl, typed rows (interpreted)" `Slow test_e2e_interp;
       Alcotest.test_case "derive Relation, ~dl, typed rows (compiled)" `Slow test_e2e_compiled;
       Alcotest.test_case "a refused literal fails the build" `Slow
         (check_rejects "lit" reject_literal "[dl_rule]");
       Alcotest.test_case "derive Relation on a variant" `Slow
         (check_rejects "variant" (reject_derive "type T = A | B(Int)") "derived from a record type");
       Alcotest.test_case "derive Relation with a Float field" `Slow
         (check_rejects "float" (reject_derive "type T = { name : String, x : Float }")
            "`x` is neither `String` nor `Int`");
       Alcotest.test_case "derive Relation on a generic record" `Slow
         (check_rejects "generic" (reject_derive "type T(a) = { name : String, x : a }") "type parameters");
       Alcotest.test_case "a policy decision with its proof (interpreted)" `Slow test_policy_interp;
       Alcotest.test_case "a policy decision with its proof (compiled)" `Slow test_policy_compiled;
       Alcotest.test_case "a where pattern with an unknown field" `Slow
         (check_rejects "pat_field" (reject_pattern {|{ from: Some("a"), too: None }|}) "Field `too`");
       Alcotest.test_case "a where pattern with a missing field" `Slow
         (check_rejects "pat_missing" (reject_pattern {|{ from: Some("a") }|}) "Field `to` is required");
       Alcotest.test_case "a where pattern with a value of the wrong type" `Slow
         (check_rejects "pat_type" (reject_pattern {|{ from: Some(1), to: None }|}) "expected `String` but got `Int`");
       Alcotest.test_case "a literal shared by eight tasks" `Slow
         (run_both "once_par" once_parallel_src "1600\n");
       Alcotest.test_case "a relation declared after the literal" `Slow
         (run_both "once_late" once_late_src "0\n");
       Alcotest.test_case "literals in a nested module and around it" `Slow
         (run_both "once_nest" once_nested_src "2\n");
       Alcotest.test_case "the emitted IR caches each literal" `Slow test_once_ir;
       Alcotest.test_case "add and retract equal a fresh run" `Slow test_incremental;
       Alcotest.test_case "a where pattern with a bare value" `Slow
         (check_rejects "pat_bare" (reject_pattern {|{ from: "a", to: None }|})
            "expected `Option(String)` but got `String`") ]) ]
