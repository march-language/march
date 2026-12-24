(* The March Datalog engine (stdlib/datalog.march) is a port of the OCaml one
   (lib/datalog/datalog.ml).  This test holds the two equal.

   It builds a list of scenarios from a fixed random seed, runs each through
   the OCaml engine to get a transcript (lines of text), writes a March
   program that runs the same scenarios through `Datalog` and prints its own
   transcript, compiles and runs that program, and compares line by line.

   Covered: parsing and printing, every static check, evaluation with
   negation, arithmetic and lattices, add and retract (both the incremental
   path and the re-evaluating one), every recorded derivation, queries, and
   the demand rewrite (the rewritten rules themselves, and what they derive).

   Not compared: the order in which derivations are found, and so which proof
   `explain` picks.  Each engine is free to scan rows in its own order.  The
   set of derivations is compared, and the March side checks that every fact
   that holds has a proof. *)

module D = March_datalog.Datalog

(* ── The toolchain under test, passed by the dune rule ────────────────── *)

let resolve env_var =
  match Sys.getenv_opt env_var with
  | None | Some "" ->
    Printf.eprintf "test_datalog_port: %s is not set. The dune rule must pass it (see forge/test/dune).\n" env_var;
    exit 2
  | Some rel -> if Filename.is_relative rel then Filename.concat (Sys.getcwd ()) rel else rel

(* ── Scenarios ────────────────────────────────────────────────────────── *)

type scenario =
  | Static of { text : string; max_rounds : int }
  | Steps of { rules : string; given : string list; ops : (bool * string) list; queries : string list }
  | Demand of { rules : string; given : string list; query : string }

let node i = Printf.sprintf "n%d" i
let weight a b = 1 + ((a + (2 * b)) mod 4)
let plain (a, b) = Printf.sprintf "edge(%s, %s)" (node a) (node b)
let heavy (a, b) = Printf.sprintf "edge(%s, %s, %d)" (node a) (node b) (weight a b)

let closures =
  [ "path(X,Y) :- edge(X,Y). path(X,Z) :- edge(X,Y), path(Y,Z).";
    "path(X,Y) :- edge(X,Y). path(X,Z) :- path(X,Y), edge(Y,Z).";
    "path(X,Y) :- edge(X,Y). path(X,Z) :- path(X,Y), path(Y,Z)." ]

let negation =
  "path(X,Y) :- edge(X,Y). path(X,Z) :- edge(X,Y), path(Y,Z). node(X) :- edge(X,_). node(Y) :- edge(_,Y). \
   cut(X) :- node(X), not path(n0, X)."

let shortest =
  "lattice dist min. dist(n0, 0). dist(Y, D) :- dist(X, C), edge(X, Y, W), D := C + W. \
   far(X) :- dist(X, D), D > 3."

let step_programs =
  [ ("path(X,Y) :- edge(X,Y). path(X,Z) :- path(X,Y), edge(Y,Z). two(X,Z) :- path(X,Y), path(Y,Z), X != Z.", plain,
     [ "path(X, Y)"; "path(n0, Y)"; "two(X, n1)"; "path(X, X)" ]);
    (negation, plain, [ "cut(X)"; "node(_)"; "path(n0, n3)" ]);
    (shortest, heavy, [ "dist(X, D)"; "far(X)"; "edge(n0, Y, W)" ]) ]

let demand_programs =
  List.map (fun r -> (r, [ "path" ])) closures
  @ [ ( "path(X,Y) :- edge(X,Y). path(X,Z) :- edge(X,Y), path(Y,Z). node(X) :- edge(X,_). node(Y) :- edge(_,Y). \
         lone(X) :- node(X), not path(X, n0). q(X, Y) :- lone(X), edge(Y, X). \
         far(X, Y) :- path(X, Y), not edge(X, Y), X != Y.",
        [ "path"; "lone"; "q"; "far" ] );
      ( "path(n5, n0). path(X,Y) :- edge(X,Y). path(X,Z) :- path(X,Y), path(Y,Z). \
         hop(X, Z, N) :- path(X, Y), edge(Y, Z), N := 1 + 1.",
        [ "path"; "hop" ] ) ]

let statics =
  [ (* accepted programs *)
    "edge(a, b). edge(b, c). path(X, Y) :- edge(X, Y). [step] path(X, Z) :- edge(X, Y), path(Y, Z).";
    "node(a). node(b). edge(a, b). leaf(X) :- node(X), not edge(X, _).";
    (* The order of `facts`: integers by value below symbols by text, over more rows than one merge run. *)
    "v(b, 2). v(10, a). v(2, b). v(a, 10). v(1, c). v(ab, 1). v(b, 10). v(a, 2). v(9, z). v(b, a). w(Y, X) :- v(X, Y).";
    "a(x). b(X) :- a(X). c(X) :- a(X), not b(X). d(X) :- a(X), not c(X).";
    "n(0). n(M) :- n(N), M := N + 1, M < 6. big(N) :- n(N), N >= 3. calc(M) :- n(N), M := (N + 1) * 2 - (N - 1).";
    "even(0). odd(M) :- even(N), M := N + 1, M < 9. even(M) :- odd(N), M := N + 1, M < 9.";
    "edge(a, a). edge(a, b). loop(X) :- edge(X, X). pair(X, Y) :- edge(X, Y), X != Y.";
    "lattice top max. score(a, 3). score(a, 7). score(b, 2). top(X, S) :- score(X, S). best(X) :- top(X, S), S >= 7.";
    "lattice low min. v(a, 5). v(a, zed). v(b, 9). low(X, V) :- v(X, V).";
    "lattice len max. len(a, 0). edge(a, b). edge(b, c). len(Y, D) :- len(X, C), edge(X, Y), D := C + 1.";
    "size(a, 3). size(b, 12). size(c, x). big(X) :- size(X, N), N > 5. sym(X) :- size(X, N), N >= a.";
    "p(\"two words\", 1). p(\"Upper\", 2). p(not_reserved, -3). q(X, N) :- p(X, M), N := M * -2.";
    "% a comment\np(a). % another\nq(X) :- p(X).";
    "cost(a, 2). cost(b, 3). total(S) :- cost(a, X), cost(b, Y), S := X + Y, S = 5.";
    (* rejected programs: one per check *)
    "p(X, Y) :- q(X).";
    "p(X) :- q(X), not r(Y).";
    "p(X) :- q(X), X < Y.";
    "p(X) :- q(X), N := M + 1.";
    "p(a, b). p(a).";
    "q(a). p(X) :- q(X), not p(X).";
    "a(X) :- b(X), not c(X). c(X) :- d(X), a(X). b(k). d(k).";
    "lattice dist min. dist(a, 0). edge(a, b, 1). dist(Y, D) :- dist(X, C), edge(X, Y, W), D := C + W, D < 10.";
    "lattice dist min. dist(a, 0). edge(a, b, 1). dist(Y, D) :- dist(X, C), edge(X, Y, W), D := W - C.";
    "lattice dist min. dist(a, 0). edge(a, b, 1). dist(Y, D) :- dist(X, C), edge(X, Y, W), D := C * -1.";
    "lattice d min. lattice e max. d(a, 0). e(X, V) :- d(X, V).";
    "lattice p min. lattice p max. p(a, 1).";
    "lattice p min. p().";
    "p(a). q(N) :- p(X), N := X + 1.";
    "n(0). n(M) :- n(N), M := N + 1.";
    (* parse errors *)
    "p(a).\nq(X) :- p(X)";
    "p(a) :- .";
    "p(a, ).";
    "p(\"open).";
    "p(a) & q(b).";
    "lattice p sum.";
    "p(X) :- q(X), X.";
    "[] p(a)." ]

let rand = Random.State.make [| 2026; 12; 24 |]
let pick_int n = Random.State.int rand n
let edge () = (pick_int 6, pick_int 6)
let edges n = List.init n (fun _ -> edge ())
let dedup xs = List.fold_left (fun acc x -> if List.mem x acc then acc else acc @ [ x ]) [] xs

let scenarios =
  let static = List.map (fun text -> Static { text; max_rounds = 60 }) statics in
  (* The round limit, on both sides of the number of rounds this needs. *)
  let limits =
    List.map
      (fun max_rounds -> Static { text = "n(0). n(M) :- n(N), M := N + 1, M < 6. top(N) :- n(N), N >= 5."; max_rounds })
      [ 0; 1; 3; 4; 5; 6; 7 ]
  in
  let steps =
    List.concat_map
      (fun (rules, fact, queries) ->
        List.init 8 (fun _ ->
            let given = dedup (edges (3 + pick_int 6)) in
            (* A retract takes back an edge that is given at that point, so it
               has consequences to remove and, in a dense graph, facts that
               stay because another path still derives them. *)
            let live = ref given in
            let ops =
              List.init (3 + pick_int 7) (fun _ ->
                  if pick_int 2 = 0 || !live = [] then begin
                    let e = edge () in
                    if not (List.mem e !live) then live := e :: !live;
                    (true, fact e)
                  end
                  else begin
                    let e = List.nth !live (pick_int (List.length !live)) in
                    live := List.filter (fun x -> x <> e) !live;
                    (false, fact e)
                  end)
            in
            Steps { rules; given = List.map fact given; ops; queries }))
      step_programs
  in
  let demand =
    List.concat_map
      (fun (rules, preds) ->
        List.init 7 (fun _ ->
            let given = List.map plain (dedup (edges (pick_int 12))) in
            let pred = List.nth preds (pick_int (List.length preds)) in
            let arg name = if pick_int 2 = 0 then name else node (pick_int 6) in
            let args = if pred = "hop" then [ arg "X"; arg "Y"; "N" ] else if pred = "lone" then [ arg "X" ] else [ arg "X"; arg "Y" ] in
            Demand { rules; given; query = Printf.sprintf "%s(%s)" pred (String.concat ", " args) }))
      demand_programs
  in
  static @ limits @ steps @ demand

(* ── The OCaml side of the transcript ─────────────────────────────────── *)

let sorted xs = List.sort compare xs
let line tag xs = tag ^ ": " ^ String.concat " " xs

let source_of text = match D.parse text with Ok s -> s | Error e -> failwith (D.string_of_error e)

let facts_of texts : D.fact list =
  List.concat_map
    (fun text ->
      List.map
        (fun (r : D.rule) -> (r.head.pred, List.filter_map (function D.Const c -> Some c | D.Var _ -> None) r.head.args))
        (source_of (text ^ ".")).rules)
    texts

let atom_of text : D.atom = (List.hd (source_of (text ^ ".")).rules).head

let preds_of (src : D.source) (facts : D.fact list) =
  let of_rule (r : D.rule) =
    r.head.pred :: List.filter_map (function D.Pos a | D.Neg a -> Some a.pred | _ -> None) r.body
  in
  List.sort_uniq compare (List.map fst facts @ List.concat_map of_rule src.rules)

let all_facts db preds : D.fact list = List.concat_map (fun p -> List.map (fun t -> (p, t)) (D.facts db p)) preds
let dump db preds = sorted (List.map D.string_of_fact (all_facts db preds))

(* Each relation's rows in the order `facts` gives them: not sorted again here. *)
let ordered db preds =
  List.filter_map
    (fun p ->
      match D.facts db p with
      | [] -> None
      | rows -> Some (String.concat "|" (List.map (fun t -> D.string_of_fact (p, t)) rows)))
    preds

let string_of_derivation (d : D.derivation) =
  Printf.sprintf "%s<%s|%s>" d.rule
    (String.concat ";" (List.map D.string_of_fact d.premises))
    (String.concat ";" (List.map D.string_of_atom d.absent))

let derivation_lines db preds =
  List.filter_map
    (fun f ->
      match D.derivations db f with
      | [] -> None
      | ds -> Some (D.string_of_fact f ^ "=" ^ String.concat "," (sorted (List.map string_of_derivation ds))))
    (all_facts db preds)
  |> sorted

let binding b = String.concat "," (List.map (fun (v, c) -> v ^ "=" ^ D.string_of_const c) b)
let answers db q = sorted (List.map binding (D.query db q))

let rules_line (src : D.source) =
  [ line "rules" (sorted (List.map D.string_of_rule src.rules));
    line "lattices" (List.map (fun (p, l) -> p ^ (match l with D.Min -> ":min" | D.Max -> ":max")) src.lattices) ]

let expected = function
  | Static { text; max_rounds } ->
    [ "== static" ]
    @ (match D.parse text with
       | Error e -> [ "error: " ^ D.string_of_error e ]
       | Ok src ->
         rules_line src
         @ (match Result.bind (D.compile src) (fun p -> D.run ~provenance:D.All ~max_rounds p []) with
            | Error e -> [ "error: " ^ D.string_of_error e ]
            | Ok db ->
              let preds = preds_of src [] in
              [ line "facts" (dump db preds); line "ordered" (ordered db preds);
                line "derivations" (derivation_lines db preds); "proofs: ok" ]))
  | Steps { rules; given; ops; queries } ->
    let src = source_of rules in
    let prog = match D.compile src with Ok p -> p | Error e -> failwith (D.string_of_error e) in
    let db = match D.run ~provenance:D.All prog (facts_of given) with Ok db -> db | Error e -> failwith (D.string_of_error e) in
    let preds = preds_of src (facts_of (given @ List.map snd ops)) in
    let state () =
      [ line "facts" (dump db preds); line "ordered" (ordered db preds);
        line "derivations" (derivation_lines db preds); "proofs: ok" ]
      @ List.map (fun q -> line ("query " ^ q) (answers db (atom_of q))) queries
    in
    (* The database is mutable and OCaml evaluates the operands of `@` right
       to left, so each step is bound before the next one runs. *)
    let before = state () in
    let step (is_add, f) =
      let change = (if is_add then D.add else D.retract) db (facts_of [ f ]) in
      let after = state () in
      (match change with
       | Error e -> [ "error: " ^ D.string_of_error e ]
       | Ok c ->
         [ Printf.sprintf "%s %s: +%s -%s" (if is_add then "add" else "retract") f
             (String.concat " " (sorted (List.map D.string_of_fact c.D.added)))
             (String.concat " " (sorted (List.map D.string_of_fact c.D.removed))) ])
      @ after
    in
    let rec steps = function [] -> [] | op :: rest -> let lines = step op in lines @ steps rest in
    ("== steps" :: before) @ steps ops
  | Demand { rules; given; query } ->
    let src = source_of rules in
    let q = atom_of query in
    let src', q' = D.demand src q in
    let facts = facts_of given in
    let run src = match Result.bind (D.compile src) (fun p -> D.run p facts) with Ok db -> db | Error e -> failwith (D.string_of_error e) in
    let db = run src and db' = run src' in
    [ "== demand " ^ query; "asks: " ^ D.string_of_atom q' ]
    @ rules_line src'
    @ [ line "full" (answers db q); line "demand" (answers db' q'); line "facts" (dump db' (preds_of src' facts)) ]

(* ── The March side ───────────────────────────────────────────────────── *)

let march_string s =
  let b = Buffer.create (String.length s + 2) in
  Buffer.add_char b '"';
  String.iter
    (function
      | '"' -> Buffer.add_string b "\\\""
      | '\\' -> Buffer.add_string b "\\\\"
      | '\n' -> Buffer.add_string b "\\n"
      | c -> Buffer.add_char b c)
    s;
  Buffer.add_char b '"';
  Buffer.contents b

let march_list f xs = "[" ^ String.concat ", " (List.map f xs) ^ "]"

let call = function
  | Static { text; max_rounds } -> Printf.sprintf "    static_case(%s, %d)" (march_string text) max_rounds
  | Steps { rules; given; ops; queries } ->
    Printf.sprintf "    steps_case(%s, %s, %s, %s)" (march_string rules) (march_list march_string given)
      (march_list (fun (is_add, f) -> Printf.sprintf "(%b, %s)" is_add (march_string f)) ops)
      (march_list march_string queries)
  | Demand { rules; given; query } ->
    Printf.sprintf "    demand_case(%s, %s, %s)" (march_string rules) (march_list march_string given) (march_string query)

let driver =
  {|mod DatalogPort do
  needs IO.Console

  fn out(s : String) : Unit do
    println(s)
    ()
  end

  fn sorted(xs : List(String)) : List(String) do
    List.sort_by(xs, fn (a, b) -> a < b)
  end

  fn line(tag : String, xs : List(String)) : String do
    tag ++ ": " ++ string_join(xs, " ")
  end

  fn source_of(text : String) : Datalog.DlSource do
    match Datalog.parse(text) do
      Ok(src) -> src
      Err(e) -> panic(Datalog.error_to_string(e))
    end
  end

  fn rules_of(src : Datalog.DlSource) : List(Datalog.DlRule) do
    match src do
      Datalog.DlSource(rules, _) -> rules
    end
  end

  fn head_fact(r : Datalog.DlRule) : Datalog.DlFact do
    match r do
      Datalog.DlRule(_, Datalog.DlAtom(p, args), _) ->
        Datalog.fact(p, List.filter_map(args, fn t ->
          match t do
            Datalog.DlVal(c) -> Some(c)
            Datalog.DlVar(_) -> None
          end))
    end
  end

  fn facts_of(texts : List(String)) : List(Datalog.DlFact) do
    List.flat_map(texts, fn text -> List.map(rules_of(source_of(text ++ ".")), head_fact))
  end

  fn atom_of(text : String) : Datalog.DlAtom do
    match rules_of(source_of(text ++ ".")) do
      Cons(Datalog.DlRule(_, head, _), _) -> head
      Nil -> panic("no atom in " ++ text)
    end
  end

  fn derivation_text(d : Datalog.DlDerivation) : String do
    match d do
      Datalog.DlDerivation(rule, premises, absent) ->
        rule ++ "<" ++ string_join(List.map(premises, Datalog.fact_to_string), ";")
        ++ "|" ++ string_join(List.map(absent, Datalog.atom_to_string), ";") ++ ">"
    end
  end

  fn fact_of_text(text : String) : Datalog.DlFact do
    head_fact(Datalog.DlRule("", atom_of(text), Nil))
  end

  fn derivation_lines(db : Datalog.DlDb) : List(String) do
    sorted(List.filter_map(Datalog.dump(db), fn text ->
      match Datalog.derivations(db, fact_of_text(text)) do
        Nil -> None
        ds -> Some(text ++ "=" ++ string_join(sorted(List.map(ds, derivation_text)), ","))
      end))
  end

  fn proofs(db : Datalog.DlDb) : String do
    let missing = List.filter(Datalog.dump(db), fn text ->
      match Datalog.explain(db, fact_of_text(text)) do
        Some(_) -> false
        None -> true
      end)
    match missing do
      Nil -> "proofs: ok"
      _ -> line("proofs: missing", missing)
    end
  end

  fn binding(b : List((String, Datalog.DlConst))) : String do
    string_join(List.map(b, fn pair ->
      let (v, c) = pair
      v ++ "=" ++ Datalog.const_to_string(c)), ",")
  end

  fn answers(db : Datalog.DlDb, q : Datalog.DlAtom) : List(String) do
    sorted(List.map(Datalog.query(db, q), binding))
  end

  fn rules_lines(src : Datalog.DlSource) do
    match src do
      Datalog.DlSource(rules, lats) ->
        out(line("rules", sorted(List.map(rules, Datalog.rule_to_string))))
        out(line("lattices", List.map(lats, fn pair ->
          let (p, l) = pair
          if l == Datalog.DlMin do p ++ ":min" else p ++ ":max" end)))
    end
  end

  fn pred_of_text(text : String) : String do
    match fact_of_text(text) do
      Datalog.DlFact(p, _) -> p
    end
  end

  fn ordered(db : Datalog.DlDb) : List(String) do
    List.map(List.dedup(sorted(List.map(Datalog.dump(db), pred_of_text))), fn p ->
      string_join(List.map(Datalog.facts(db, p), fn row -> Datalog.fact_to_string(Datalog.DlFact(p, row))), "|"))
  end

  fn show_state(db : Datalog.DlDb, queries : List(String)) do
    out(line("facts", Datalog.dump(db)))
    out(line("ordered", ordered(db)))
    out(line("derivations", derivation_lines(db)))
    out(proofs(db))
    List.fold_left(queries, (), fn (_, q) -> out(line("query " ++ q, answers(db, atom_of(q)))))
  end

  fn static_case(text : String, max_rounds : Int) do
    out("== static")
    match Datalog.parse(text) do
      Err(e) -> out("error: " ++ Datalog.error_to_string(e))
      Ok(src) ->
        rules_lines(src)
        match Datalog.compile(src) do
          Err(e) -> out("error: " ++ Datalog.error_to_string(e))
          Ok(prog) ->
            match Datalog.run_with(prog, Nil, Datalog.DlAll, max_rounds) do
              Err(e) -> out("error: " ++ Datalog.error_to_string(e))
              Ok(db) -> show_state(db, Nil)
            end
        end
    end
  end

  fn change_text(c : Datalog.DlChange) : String do
    match c do
      Datalog.DlChange(added, removed) ->
        "+" ++ string_join(sorted(List.map(added, Datalog.fact_to_string)), " ")
        ++ " -" ++ string_join(sorted(List.map(removed, Datalog.fact_to_string)), " ")
    end
  end

  fn run_ops(db : Datalog.DlDb, ops : List((Bool, String)), queries : List(String)) do
    match ops do
      Nil -> ()
      Cons(op, rest) ->
        let (is_add, f) = op
        let result = if is_add do Datalog.add(db, facts_of([f])) else Datalog.retract(db, facts_of([f])) end
        match result do
          Err(e) ->
            out("error: " ++ Datalog.error_to_string(e))
            show_state(db, queries)
            run_ops(db, rest, queries)
          Ok(pair) ->
            let (db2, change) = pair
            out((if is_add do "add " else "retract " end) ++ f ++ ": " ++ change_text(change))
            show_state(db2, queries)
            run_ops(db2, rest, queries)
        end
    end
  end

  fn must_run(src : Datalog.DlSource, facts : List(Datalog.DlFact), prov : Datalog.DlProvenance) : Datalog.DlDb do
    match Datalog.compile(src) do
      Err(e) -> panic(Datalog.error_to_string(e))
      Ok(prog) ->
        match Datalog.run_with(prog, facts, prov, 1000000) do
          Err(e) -> panic(Datalog.error_to_string(e))
          Ok(db) -> db
        end
    end
  end

  fn steps_case(rules : String, given : List(String), ops : List((Bool, String)), queries : List(String)) do
    out("== steps")
    let db = must_run(source_of(rules), facts_of(given), Datalog.DlAll)
    show_state(db, queries)
    run_ops(db, ops, queries)
  end

  fn demand_case(rules : String, given : List(String), query : String) do
    out("== demand " ++ query)
    let src = source_of(rules)
    let q = atom_of(query)
    let (src2, q2) = Datalog.demand(src, q)
    let facts = facts_of(given)
    let db = must_run(src, facts, Datalog.DlFirst)
    let db2 = must_run(src2, facts, Datalog.DlFirst)
    out("asks: " ++ Datalog.atom_to_string(q2))
    rules_lines(src2)
    out(line("full", answers(db, q)))
    out(line("demand", answers(db2, q2)))
    out(line("facts", Datalog.dump(db2)))
  end

  fn main() do
|}

let program = driver ^ String.concat "\n" (List.map call scenarios) ^ "\n  end\nend\n"

let read path = In_channel.with_open_bin path In_channel.input_all

let run_march () =
  let march = resolve "MARCH_TEST_BIN" in
  Unix.putenv "MARCH_RUNTIME_DIR" (resolve "MARCH_TEST_RUNTIME_DIR");
  Unix.putenv "MARCH_STDLIB" (resolve "MARCH_TEST_STDLIB_DIR");
  let dir = Filename.temp_dir "datalog_port" "" in
  Unix.putenv "HOME" dir;
  let file name = Filename.concat dir name in
  Out_channel.with_open_bin (file "datalog_port.march") (fun oc -> output_string oc program);
  let sh fmt = Printf.ksprintf (fun cmd -> Sys.command (Printf.sprintf "cd %s && %s" (Filename.quote dir) cmd)) fmt in
  let status = sh "%s --compile -o port_bin datalog_port.march > compile.txt 2>&1" (Filename.quote march) in
  if status <> 0 then Alcotest.failf "the March driver did not compile:\n%s" (read (file "compile.txt"));
  let status = sh "./port_bin > out.txt 2> err.txt" in
  if status <> 0 then Alcotest.failf "the March driver exited with %d:\n%s" status (read (file "err.txt"));
  let out = read (file "out.txt") in
  ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote dir)));
  String.split_on_char '\n' (String.trim out)

let test_port_agrees () =
  let want = List.concat_map expected scenarios in
  let got = run_march () in
  let rec first_difference i = function
    | w :: ws, g :: gs -> if String.equal w g then first_difference (i + 1) (ws, gs) else Some (i, w, g)
    | [], [] -> None
    | w :: _, [] -> Some (i, w, "(no more lines)")
    | [], g :: _ -> Some (i, "(no more lines)", g)
  in
  match first_difference 0 (want, got) with
  | None -> ()
  | Some (i, w, g) ->
    let header =
      let rec back j = if j < 0 then "?" else if String.length (List.nth want j) > 1 && String.sub (List.nth want j) 0 2 = "==" then List.nth want j else back (j - 1) in
      back (min i (List.length want - 1))
    in
    Alcotest.failf "the engines disagree at line %d of %d (scenario `%s`)\n  OCaml: %s\n  March: %s" (i + 1)
      (List.length want) header w g

(* stdlib/datalog.march states laws of `int_join` and `order` as lemmas.
   `march --check` exits 0 with a warning for a lemma it could not prove, so
   the check is on the text of the output. *)
let lemma_floor = 15

let test_lemmas_are_proved () =
  let march = resolve "MARCH_TEST_BIN" in
  let stdlib = resolve "MARCH_TEST_STDLIB_DIR" in
  Unix.putenv "MARCH_STDLIB" stdlib;
  let source = Filename.concat stdlib "datalog.march" in
  let dir = Filename.temp_dir "datalog_lemmas" "" in
  let out = Filename.concat dir "out.txt" in
  let status =
    Sys.command
      (Printf.sprintf "cd %s && %s --check %s > %s 2>&1" (Filename.quote dir) (Filename.quote march) (Filename.quote source) (Filename.quote out))
  in
  let text = read out in
  ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote dir)));
  let count needle hay =
    let n = String.length needle and m = String.length hay in
    let rec go i acc = if i + n > m then acc else go (i + 1) (if String.sub hay i n = needle then acc + 1 else acc) in
    go 0 0
  in
  if count "solver_unavailable" text > 0 then
    Alcotest.fail "z3 was not found, so no lemma was checked: put z3 on PATH or set MARCH_Z3";
  List.iter
    (fun bad -> if count bad text > 0 then Alcotest.failf "stdlib/datalog.march: `%s`\n%s" bad text)
    [ "lemma_unproved"; "refinement_violated"; "refinement_unchecked" ];
  if status <> 0 then Alcotest.failf "march --check stdlib/datalog.march exited with %d:\n%s" status text;
  let stated = count "@[lemma]" (read source) in
  if stated < lemma_floor then
    Alcotest.failf "stdlib/datalog.march states %d lemmas; it stated %d when this test was written" stated lemma_floor

(* The transcript must be worth comparing: every kind of line is present,
   and both an accepted and a rejected program were seen. *)
let test_transcript_has_content () =
  let want = List.concat_map expected scenarios in
  let count prefix = List.length (List.filter (fun l -> String.length l >= String.length prefix && String.sub l 0 (String.length prefix) = prefix) want) in
  List.iter
    (fun (prefix, at_least) ->
      if count prefix < at_least then Alcotest.failf "only %d `%s` lines, expected at least %d" (count prefix) prefix at_least)
    [ ("== static", 30); ("== steps", 24); ("== demand", 30); ("error: ", 15); ("add ", 40); ("retract ", 40);
      ("derivations: ", 60); ("query ", 100); ("asks: ", 30); ("ordered: ", 50) ];
  let nonempty prefix = List.exists (fun l -> String.length l > String.length prefix + 4 && String.sub l 0 (String.length prefix) = prefix) want in
  List.iter (fun p -> if not (nonempty p) then Alcotest.failf "every `%s` line is empty" p) [ "facts: "; "ordered: "; "derivations: "; "demand: "; "full: " ]

let () =
  Alcotest.run "datalog_port"
    [ ( "port",
        [ Alcotest.test_case "the transcript covers every kind of line" `Quick test_transcript_has_content;
          Alcotest.test_case "the March engine agrees with the OCaml engine" `Slow test_port_agrees;
          Alcotest.test_case "the March engine's lemmas are proved" `Slow test_lemmas_are_proved ] ) ]
