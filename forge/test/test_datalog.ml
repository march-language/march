(* Tests for the Datalog engine (lib/datalog) and its first client, forge's
   dependency graph (forge/lib/depgraph.ml). *)

module D = March_datalog.Datalog
open March_forge

let sym s = D.Sym s

let run ?provenance src =
  match D.of_string src with
  | Error e -> Alcotest.failf "program rejected: %s" (D.string_of_error e)
  | Ok p -> (
    match D.run ?provenance p [] with
    | Ok db -> db
    | Error e -> Alcotest.failf "run failed: %s" (D.string_of_error e))

let rows db pred = List.map (fun t -> String.concat "," (List.map D.string_of_const t)) (D.facts db pred)
let check_rows msg expected db pred = Alcotest.(check (list string)) msg expected (rows db pred)

let expect_error msg src pred =
  match D.of_string src with
  | Ok _ -> Alcotest.failf "%s: program was accepted" msg
  | Error e -> if not (pred e) then Alcotest.failf "%s: wrong error: %s" msg (D.string_of_error e)

(* ── The engine ───────────────────────────────────────────────────────── *)

let graph = {|
  edge(a, b). edge(b, c). edge(c, d). edge(x, y).
  path(X, Y) :- edge(X, Y).
  path(X, Z) :- edge(X, Y), path(Y, Z).
|}

let test_transitive_closure () =
  check_rows "closure" [ "a,b"; "a,c"; "a,d"; "b,c"; "b,d"; "c,d"; "x,y" ] (run graph) "path"

let test_query () =
  let db = run graph in
  let got =
    D.query db { pred = "path"; args = [ Const (sym "a"); Var "To" ] }
    |> List.map (function [ ("To", c) ] -> D.string_of_const c | _ -> "?")
  in
  Alcotest.(check (list string)) "bound first column" [ "b"; "c"; "d" ] got;
  Alcotest.(check bool) "mem" true (D.mem db ("path", [ sym "b"; sym "d" ]));
  Alcotest.(check bool) "not mem" false (D.mem db ("path", [ sym "d"; sym "a" ]))

let test_negation () =
  let db = run (graph ^ {|
    node(X) :- edge(X, _).
    node(Y) :- edge(_, Y).
    unreachable(X) :- node(X), not path(a, X), X != a.
    leaf(X) :- node(X), not edge(X, _).
  |}) in
  check_rows "negation over a lower stratum" [ "x"; "y" ] db "unreachable";
  check_rows "existential wildcard under not" [ "d"; "y" ] db "leaf"

let test_two_negation_levels () =
  let db = run {|
    item(1). item(2). item(3). item(4).
    blocked(2). blocked(3).
    allowed(X) :- item(X), not blocked(X).
    rejected(X) :- item(X), not allowed(X).
  |} in
  check_rows "allowed" [ "1"; "4" ] db "allowed";
  check_rows "rejected" [ "2"; "3" ] db "rejected"

let test_comparisons () =
  let db = run {|
    size(a, 5). size(b, 100). size(c, 250). size("d-e", -3).
    big(X) :- size(X, N), N >= 100.
    smaller(X, Y) :- size(X, N), size(Y, M), N < M, X != Y.
    negative(X) :- size(X, N), N < 0.
  |} in
  check_rows "ge" [ "b"; "c" ] db "big";
  check_rows "quoted symbol, negative int" [ "\"d-e\"" ] db "negative";
  Alcotest.(check int) "lt pairs" 6 (List.length (D.facts db "smaller"))

let test_mutual_recursion () =
  let db = run {|
    zero(0). succ(0, 1). succ(1, 2). succ(2, 3). succ(3, 4).
    even(X) :- zero(X).
    even(Y) :- succ(X, Y), odd(X).
    odd(Y)  :- succ(X, Y), even(X).
  |} in
  check_rows "even" [ "0"; "2"; "4" ] db "even";
  check_rows "odd" [ "1"; "3" ] db "odd"

let test_repeated_variable () =
  let db = run {|
    edge(a, a). edge(a, b). edge(b, b).
    loop(X) :- edge(X, X).
  |} in
  check_rows "same variable twice in one atom" [ "a"; "b" ] db "loop"

let test_rejects () =
  expect_error "head variable" "p(X, Y) :- q(X)."
    (function D.Unsafe_variable { var = "Y"; _ } -> true | _ -> false);
  expect_error "negated variable" "p(X) :- q(X), not r(Y)."
    (function D.Unsafe_variable { var = "Y"; _ } -> true | _ -> false);
  expect_error "compared variable" "p(X) :- q(X), Y > 3."
    (function D.Unsafe_variable { var = "Y"; _ } -> true | _ -> false);
  expect_error "non-ground fact" "p(X)."
    (function D.Unsafe_variable _ -> true | _ -> false);
  expect_error "negative cycle" "p(X) :- q(X), not p(X)."
    (function D.Unstratified { pred = "p" } -> true | _ -> false);
  expect_error "negative cycle through two relations"
    "a(X) :- n(X), not b(X).  b(X) :- n(X), not a(X)."
    (function D.Unstratified _ -> true | _ -> false);
  expect_error "arity" "p(a, b).  q(X) :- p(X)."
    (function D.Arity_mismatch { pred = "p"; _ } -> true | _ -> false);
  expect_error "parse error carries the line" "p(a).\nq(b) :- .\n"
    (function D.Parse_error { line = 2; _ } -> true | _ -> false)

let test_run_checks_fact_arity () =
  match D.of_string "q(X) :- p(X)." with
  | Error e -> Alcotest.failf "rejected: %s" (D.string_of_error e)
  | Ok p -> (
    match D.run p [ ("p", [ sym "a"; sym "b" ]) ] with
    | Error (D.Arity_mismatch { pred = "p"; _ }) -> ()
    | _ -> Alcotest.fail "a base fact of the wrong arity was accepted")

let test_explain () =
  let db = run (graph ^ "[far] far(X) :- path(a, X), not edge(a, X).") in
  let proof =
    match D.explain db ("far", [ sym "c" ]) with
    | Some p -> D.string_of_proof p
    | None -> Alcotest.fail "no proof"
  in
  Alcotest.(check string) "proof tree"
    "far(c)  [far]\n\
    \  path(a, c)  [path#2]\n\
    \    edge(a, b)\n\
    \    path(b, c)  [path#1]\n\
    \      edge(b, c)\n\
    \  not edge(a, c)\n"
    proof;
  Alcotest.(check bool) "no proof of a false fact" true (D.explain db ("far", [ sym "b" ]) = None)

let test_all_derivations () =
  let db = run ~provenance:D.All {|
    edge(a, b). edge(a, c). edge(b, d). edge(c, d).
    path(X, Y) :- edge(X, Y).
    path(X, Z) :- edge(X, Y), path(Y, Z).
  |} in
  let ds = D.derivations db ("path", [ sym "a"; sym "d" ]) in
  Alcotest.(check int) "two ways round the diamond" 2 (List.length ds);
  Alcotest.(check int) "a base fact has none" 0 (List.length (D.derivations db ("edge", [ sym "a"; sym "b" ])))

let test_print_parse_round_trip () =
  let src = {|[r1] p(X, "a b", N) :- q(X, _), not r(X, 3), X != y, X <= "z", N := (X + 2) * 3 - (X - -1).|} in
  match D.parse src with
  | Ok { rules = [ r ]; _ } ->
    let printed = D.string_of_rule r in
    (match D.parse printed with
     | Ok { rules = [ r' ]; _ } -> Alcotest.(check string) "stable" printed (D.string_of_rule r')
     | _ -> Alcotest.failf "did not re-parse: %s" printed)
  | _ -> Alcotest.fail "did not parse"

(* ── Properties on random graphs ──────────────────────────────────────── *)

let node i = Printf.sprintf "n%d" i

let gen_edges =
  QCheck2.Gen.(list_size (int_bound 14) (pair (int_bound 5) (int_bound 5)))

let print_edges es = String.concat " " (List.map (fun (a, b) -> Printf.sprintf "%d>%d" a b) es)

(* The closure by plain breadth-first search: the reference answer. *)
let bfs_closure edges =
  let succ a = List.filter_map (fun (x, y) -> if x = a then Some y else None) edges in
  let from a =
    let seen = Hashtbl.create 8 in
    let rec go = function
      | [] -> ()
      | x :: tl ->
        if Hashtbl.mem seen x then go tl
        else (Hashtbl.add seen x (); go (succ x @ tl))
    in
    go (succ a);
    Hashtbl.fold (fun k () acc -> k :: acc) seen []
  in
  List.concat_map (fun a -> List.map (fun b -> (a, b)) (from a)) [ 0; 1; 2; 3; 4; 5 ]
  |> List.sort_uniq compare

let closure_with rules edges =
  let facts = List.map (fun (a, b) -> ("edge", [ sym (node a); sym (node b) ])) edges in
  match Result.bind (D.of_string rules) (fun p -> D.run p facts) with
  | Error e -> failwith (D.string_of_error e)
  | Ok db -> D.facts db "path"

let expected edges =
  List.map (fun (a, b) -> [ sym (node a); sym (node b) ]) (bfs_closure edges) |> List.sort compare

let formulations =
  [ "path(X,Y) :- edge(X,Y). path(X,Z) :- edge(X,Y), path(Y,Z).";  (* right-linear *)
    "path(X,Y) :- edge(X,Y). path(X,Z) :- path(X,Y), edge(Y,Z).";  (* left-linear *)
    "path(X,Y) :- edge(X,Y). path(X,Z) :- path(X,Y), path(Y,Z)." ]  (* non-linear *)

let prop_closure =
  QCheck2.Test.make ~count:300 ~name:"three formulations of closure agree with BFS"
    ~print:print_edges gen_edges (fun edges ->
      List.for_all (fun rules -> closure_with rules edges = expected edges) formulations)

let prop_order_independent =
  QCheck2.Test.make ~count:300 ~name:"result does not depend on rule or fact order"
    ~print:print_edges gen_edges (fun edges ->
      closure_with "path(X,Z) :- path(X,Y), edge(Y,Z). path(X,Y) :- edge(X,Y)." (List.rev edges)
      = closure_with (List.hd formulations) edges)

let prop_first_proof_is_finite =
  QCheck2.Test.make ~count:200 ~name:"every derived fact has a finite proof"
    ~print:print_edges gen_edges (fun edges ->
      let facts = List.map (fun (a, b) -> ("edge", [ sym (node a); sym (node b) ])) edges in
      match Result.bind (D.of_string (List.nth formulations 2)) (fun p -> D.run p facts) with
      | Error _ -> false
      | Ok db -> List.for_all (fun t -> D.explain db ("path", t) <> None) (D.facts db "path"))

(* ── forge's dependency graph ─────────────────────────────────────────── *)

let adj edges name =
  List.filter_map (fun (a, b) -> if node a = name then Some (node b) else None) edges
  |> List.sort_uniq compare

let prop_why_matches_deptree =
  QCheck2.Test.make ~count:500 ~name:"Depgraph.why = Deptree.why, as a set of paths"
    ~print:(fun (es, t) -> Printf.sprintf "%s target=%d" (print_edges es) t)
    QCheck2.Gen.(pair gen_edges (int_bound 5))
    (fun (edges, t) ->
      let deps_of = adj edges and root = node 0 and target = node t in
      Depgraph.why ~root ~deps_of ~target
      = List.sort_uniq compare (Deptree.why ~root ~deps_of ~target))

let deps = function
  | "app" -> [ "http"; "json" ]
  | "http" -> [ "tls"; "json" ]
  | "tls" -> [ "crypto" ]
  | "crypto" -> [ "tls" ]  (* a cycle *)
  | _ -> []

let test_depgraph () =
  Alcotest.(check (list string)) "reachable" [ "crypto"; "http"; "json"; "tls" ]
    (Depgraph.reachable ~root:"app" ~deps_of:deps);
  Alcotest.(check (list string)) "cyclic" [ "crypto"; "tls" ]
    (Depgraph.cyclic ~root:"app" ~deps_of:deps);
  Alcotest.(check (list (list string))) "why json"
    [ [ "app"; "http"; "json" ]; [ "app"; "json" ] ]
    (Depgraph.why ~root:"app" ~deps_of:deps ~target:"json");
  Alcotest.(check (list (list string))) "why of the root" [ [ "app" ] ]
    (Depgraph.why ~root:"app" ~deps_of:deps ~target:"app");
  Alcotest.(check (list (list string))) "why of a stranger" []
    (Depgraph.why ~root:"app" ~deps_of:deps ~target:"zzz")

let test_depgraph_explain () =
  Alcotest.(check (option string)) "proof"
    (Some
       "reaches(app, crypto)  [transitive]\n\
       \  depends(app, http)\n\
       \  reaches(http, crypto)  [transitive]\n\
       \    depends(http, tls)\n\
       \    reaches(tls, crypto)  [direct]\n\
       \      depends(tls, crypto)\n")
    (Depgraph.explain ~root:"app" ~deps_of:deps ~from:"app" ~target:"crypto");
  Alcotest.(check (option string)) "no proof" None
    (Depgraph.explain ~root:"app" ~deps_of:deps ~from:"json" ~target:"app")

(* ── Arithmetic and lattice columns ───────────────────────────────────── *)

let shortest = {|
  lattice dist min.
  dist(n0, 0).
  [step] dist(Y, D) :- dist(X, C), edge(X, Y, W), D := C + W.
|}

let test_lattice_min () =
  let db = run (shortest ^ {|
    edge(n0, n1, 4). edge(n0, n2, 1). edge(n2, n1, 2). edge(n1, n3, 5). edge(n3, n0, 1).
    far(X) :- dist(X, D), D > 3.
  |}) in
  check_rows "one row per key, the smallest value" [ "n0,0"; "n1,3"; "n2,1"; "n3,8" ] db "dist";
  check_rows "a comparison on a finished lattice" [ "n3" ] db "far";
  Alcotest.(check bool) "an improved value is gone" false (D.mem db ("dist", [ sym "n1"; D.Int 4 ]));
  match D.explain db ("dist", [ sym "n1"; D.Int 3 ]) with
  | None -> Alcotest.fail "no proof of a lattice value"
  | Some p ->
    Alcotest.(check string) "proof of a lattice value"
      "dist(n1, 3)  [step]\n\
      \  dist(n2, 1)  [step]\n\
      \    dist(n0, 0)\n\
      \    edge(n0, n2, 1)\n\
      \  edge(n2, n1, 2)\n"
      (D.string_of_proof p)

let test_lattice_max () =
  let db = run {|
    lattice top max.
    score(a, 3). score(a, 9). score(b, 2). score(a, 5).
    top(K, V) :- score(K, V).
    total(K, T) :- top(K, V), T := V * 2 - (1 + 1).
  |} in
  check_rows "largest value per key" [ "a,9"; "b,2" ] db "top";
  check_rows "arithmetic into a plain relation" [ "a,16"; "b,2" ] db "total"

let test_lattice_rejects () =
  expect_error "a comparison on a value that is still changing"
    "lattice d min. d(Y, E) :- d(X, C), e(X, Y), C > 4, E := C + 1."
    (function D.Unstratified { pred = "d" } -> true | _ -> false);
  expect_error "negating a value that is still changing"
    "lattice d min. d(Y, E) :- d(X, C), e(X, Y), E := 0 - C."
    (function D.Unstratified _ -> true | _ -> false);
  expect_error "a changing value used as a key"
    "lattice d min. d(C, E) :- d(X, C), E := C + 1."
    (function D.Unstratified _ -> true | _ -> false);
  expect_error "min feeding max in one recursion"
    "lattice lo min. lattice hi max. lo(X, V) :- hi(X, V). hi(X, V) :- lo(X, V)."
    (function D.Unstratified _ -> true | _ -> false);
  expect_error "a lattice needs a value column" "lattice p min. p() :- q(a)."
    (function D.Bad_lattice { pred = "p" } -> true | _ -> false);
  expect_error "declared twice" "lattice p min. lattice p max. p(a, 1)."
    (function D.Bad_lattice _ -> true | _ -> false);
  expect_error "unbound right-hand side" "p(X, N) :- q(X), N := M + 1."
    (function D.Unsafe_variable { var = "M"; _ } -> true | _ -> false)

let run_result ?max_rounds src =
  Result.bind (D.of_string src) (fun p -> D.run ?max_rounds p [])

let test_divergence_is_reported () =
  (match run_result ~max_rounds:50 "n(0). n(Y) :- n(X), Y := X + 1." with
   | Error (D.Diverged { rounds = 50 }) -> ()
   | _ -> Alcotest.fail "counting upward did not stop with Diverged");
  (match run_result ~max_rounds:50 (shortest ^ "edge(n0, n1, 1). edge(n1, n0, -3).") with
   | Error (D.Diverged _) -> ()
   | _ -> Alcotest.fail "a negative cycle did not stop with Diverged");
  (match run_result "n(0). n(Y) :- n(X), X < 20, Y := X + 1." with
   | Ok db -> Alcotest.(check int) "a bounded count terminates" 21 (List.length (D.facts db "n"))
   | Error e -> Alcotest.failf "bounded count: %s" (D.string_of_error e));
  match run_result "p(a). q(Y) :- p(X), Y := X + 1." with
  | Error (D.Not_an_integer _) -> ()
  | _ -> Alcotest.fail "arithmetic on a symbol was accepted"

(* Shortest distances from node 0 by Bellman-Ford: the reference answer. *)
let weight a b = 1 + ((a + (2 * b)) mod 4)

let bellman_ford edges =
  let d = Array.make 6 max_int in
  d.(0) <- 0;
  for _ = 1 to 6 do
    List.iter (fun (a, b) -> if d.(a) < max_int && d.(a) + weight a b < d.(b) then d.(b) <- d.(a) + weight a b) edges
  done;
  List.filter_map (fun i -> if d.(i) < max_int then Some [ sym (node i); D.Int d.(i) ] else None) [ 0; 1; 2; 3; 4; 5 ]
  |> List.sort compare

let weighted edges = List.map (fun (a, b) -> ("edge", [ sym (node a); sym (node b); D.Int (weight a b) ])) edges

let prop_shortest_paths =
  QCheck2.Test.make ~count:300 ~name:"min lattice = Bellman-Ford" ~print:print_edges gen_edges
    (fun edges ->
      match Result.bind (D.of_string shortest) (fun p -> D.run p (weighted edges)) with
      | Error _ -> false
      | Ok db -> D.facts db "dist" = bellman_ford edges)

(* ── Laws of the engine ───────────────────────────────────────────────── *)
(* Each law here has a lemma about the model in lib/datalog/theory.march.
   The lemma is proved; this is the same statement tested on the engine. *)

let gen_const =
  QCheck2.Gen.(oneof [ map (fun n -> D.Int n) (int_range (-5) 5); map (fun n -> sym (node n)) (int_bound 3) ])

let print_const = D.string_of_const

let law_join_is_a_join =
  QCheck2.Test.make ~count:500 ~name:"L1 join: commutative, associative, idempotent"
    ~print:(fun (a, b, c) -> String.concat " " (List.map print_const [ a; b; c ]))
    QCheck2.Gen.(triple gen_const gen_const gen_const)
    (fun (a, b, c) ->
      List.for_all
        (fun l ->
          D.join l a b = D.join l b a
          && D.join l (D.join l a b) c = D.join l a (D.join l b c)
          && D.join l a a = a)
        [ D.Min; D.Max ])

let law_join_bounds =
  QCheck2.Test.make ~count:500 ~name:"L2 join: min never above, max never below"
    ~print:(fun (a, b) -> print_const a ^ " " ^ print_const b)
    QCheck2.Gen.(pair gen_const gen_const)
    (fun (a, b) ->
      D.const_le (D.join D.Min a b) a && D.const_le (D.join D.Min a b) b
      && D.const_le a (D.join D.Max a b) && D.const_le b (D.join D.Max a b)
      && (D.const_le a b || D.const_le b a))

let law_offers_any_order =
  QCheck2.Test.make ~count:300 ~name:"L1/L4 lattice relation: offers in any order, split anywhere"
    ~print:(fun os -> String.concat " " (List.map (fun (k, v) -> Printf.sprintf "%d=%d" k v) os))
    QCheck2.Gen.(list_size (int_bound 12) (pair (int_bound 3) (int_range (-9) 9)))
    (fun offers ->
      let prog = match D.of_string "lattice top max. top(K, V) :- offer(K, V)." with Ok p -> p | Error _ -> assert false in
      let fact (k, v) = ("offer", [ D.Int k; D.Int v ]) in
      let all order = match D.run prog (List.map fact order) with Ok db -> D.facts db "top" | Error _ -> [] in
      let in_two_rounds =
        let n = List.length offers / 2 in
        let first = List.filteri (fun i _ -> i < n) offers and rest = List.filteri (fun i _ -> i >= n) offers in
        match D.run prog (List.map fact first) with
        | Error _ -> []
        | Ok db -> ignore (D.add db (List.map fact rest)); D.facts db "top"
      in
      all offers = all (List.rev offers) && all offers = in_two_rounds)

let law_more_facts_more_conclusions =
  QCheck2.Test.make ~count:300 ~name:"L3 no negation: more facts never remove a conclusion"
    ~print:(fun (a, b) -> print_edges a ^ " | " ^ print_edges b)
    QCheck2.Gen.(pair gen_edges gen_edges)
    (fun (some, more) ->
      let small = closure_with (List.hd formulations) some in
      let large = closure_with (List.hd formulations) (some @ more) in
      List.for_all (fun t -> List.mem t large) small)

let law_fixpoint =
  QCheck2.Test.make ~count:300 ~name:"L3 fixpoint: giving the conclusions back derives nothing new"
    ~print:print_edges gen_edges (fun edges ->
      let once = closure_with (List.hd formulations) edges in
      let facts = List.map (fun (a, b) -> ("edge", [ sym (node a); sym (node b) ])) edges in
      match Result.bind (D.of_string (List.hd formulations)) (fun p -> D.run p (facts @ List.map (fun t -> ("path", t)) once)) with
      | Ok db -> D.facts db "path" = once
      | Error _ -> false)

(* ── Incremental add and retract ──────────────────────────────────────── *)

type op = Add of (int * int) | Del of (int * int)

let gen_ops =
  QCheck2.Gen.(
    list_size (int_range 1 16)
      (map2 (fun add e -> if add then Add e else Del e) (map (fun n -> n < 3) (int_bound 4)) (pair (int_bound 5) (int_bound 5))))

let print_ops ops =
  String.concat " " (List.map (function Add (a, b) -> Printf.sprintf "+%d>%d" a b | Del (a, b) -> Printf.sprintf "-%d>%d" a b) ops)

(* Programs to drive: the relations to compare, the rules, how an edge is given. *)
let plain (a, b) = ("edge", [ sym (node a); sym (node b) ])
let heavy (a, b) = ("edge", [ sym (node a); sym (node b); D.Int (weight a b) ])

let incremental_programs =
  [ ( "no negation (incremental path)",
      [ "path"; "two" ],
      "path(X,Y) :- edge(X,Y). path(X,Z) :- path(X,Y), edge(Y,Z). two(X,Z) :- path(X,Y), path(Y,Z), X != Z.",
      plain );
    ( "negation (re-evaluated)",
      [ "path"; "node"; "cut" ],
      "path(X,Y) :- edge(X,Y). path(X,Z) :- edge(X,Y), path(Y,Z). node(X) :- edge(X,_). node(Y) :- edge(_,Y). \
       cut(X) :- node(X), not path(n0, X).",
      plain );
    ("lattice (re-evaluated)", [ "dist" ], shortest, heavy) ]

let snapshot db preds = List.concat_map (fun p -> List.map (fun t -> (p, t)) (D.facts db p)) ("edge" :: preds)
let minus xs ys = List.filter (fun x -> not (List.mem x ys)) xs

let sorted_derivations db f =
  List.sort compare (D.derivations db f)

let prop_incremental (name, preds, rules, fact) =
  QCheck2.Test.make ~count:200 ~name:("add/retract = a fresh run: " ^ name) ~print:print_ops gen_ops
    (fun ops ->
      let prog = match D.of_string rules with Ok p -> p | Error e -> failwith (D.string_of_error e) in
      let fresh given = match D.run ~provenance:D.All prog (List.map fact given) with Ok db -> db | Error e -> failwith (D.string_of_error e) in
      let db = fresh [] in
      let given = ref [] in
      List.for_all
        (fun op ->
          let before = snapshot db preds in
          let change =
            match op with
            | Add e ->
              if not (List.mem e !given) then given := e :: !given;
              D.add db [ fact e ]
            | Del e ->
              given := List.filter (fun x -> x <> e) !given;
              D.retract db [ fact e ]
          in
          let reference = fresh (List.rev !given) in
          let after = snapshot db preds in
          let visible fs = List.filter (fun (p, _) -> List.mem p ("edge" :: preds)) fs in
          after = snapshot reference preds
          && (match change with
              | Error _ -> false
              | Ok c ->
                List.sort compare (visible c.D.added) = List.sort compare (minus after before)
                && List.sort compare (visible c.D.removed) = List.sort compare (minus before after))
          && List.for_all
               (fun f ->
                 D.explain db f <> None && sorted_derivations db f = sorted_derivations reference f)
               after)
        ops)

let test_retract_keeps_what_is_still_derived () =
  let prog = match D.of_string "path(X,Y) :- edge(X,Y). path(X,Z) :- edge(X,Y), path(Y,Z)." with Ok p -> p | Error _ -> assert false in
  let e a b = ("edge", [ sym a; sym b ]) in
  let db = match D.run prog [ e "a" "b"; e "b" "c"; e "a" "c"; ("path", [ sym "a"; sym "c" ]) ] with Ok db -> db | Error _ -> assert false in
  let removed fs = match D.retract db fs with Ok c -> List.map D.string_of_fact c.D.removed | Error _ -> [ "error" ] in
  Alcotest.(check (list string)) "a given fact that is also derived stays" [] (removed [ ("path", [ sym "a"; sym "c" ]) ]);
  Alcotest.(check (list string)) "one of two routes: path(a, c) stays" [ "edge(a, c)" ] (removed [ e "a" "c" ]);
  Alcotest.(check (list string)) "the last route goes" [ "edge(b, c)"; "path(a, c)"; "path(b, c)" ] (removed [ e "b" "c" ]);
  Alcotest.(check (list string)) "retracting a fact that was never given" [] (removed [ e "x" "y" ]);
  let added = match D.add db [ e "b" "c" ] with Ok c -> List.map D.string_of_fact c.D.added | Error _ -> [ "error" ] in
  Alcotest.(check (list string)) "and comes back" [ "edge(b, c)"; "path(a, c)"; "path(b, c)" ] added;
  Alcotest.(check bool) "with a proof" true (D.explain db ("path", [ sym "a"; sym "c" ]) <> None)

(* ── Demand ───────────────────────────────────────────────────────────── *)

let demand_programs =
  formulations
  @ [ (* path is negated below, so it is evaluated in full and only q and lone are rewritten *)
      "path(X,Y) :- edge(X,Y). path(X,Z) :- edge(X,Y), path(Y,Z). node(X) :- edge(X,_). node(Y) :- edge(_,Y). \
       lone(X) :- node(X), not path(X, n0). q(X, Y) :- lone(X), edge(Y, X). \
       far(X, Y) :- path(X, Y), not edge(X, Y), X != Y.";
      (* a rewritten relation that also receives given facts *)
      "path(n5, n0). path(X,Y) :- edge(X,Y). path(X,Z) :- path(X,Y), path(Y,Z). \
       hop(X, Z, N) :- path(X, Y), edge(Y, Z), N := 1 + 1." ]

let gen_query =
  QCheck2.Gen.(
    let arg name = oneof [ return (D.Var name); map (fun n -> D.Const (sym (node n))) (int_bound 5) ] in
    quad (int_bound (List.length demand_programs - 1)) (int_bound 3) (arg "X") (arg "Y"))

let prop_demand =
  QCheck2.Test.make ~count:600 ~name:"demand: same answers as the full program"
    ~print:(fun (es, (p, which, x, y)) ->
      Printf.sprintf "%s program=%d query=%d %s" (print_edges es) p which (D.string_of_atom { pred = "?"; args = [ x; y ] }))
    QCheck2.Gen.(pair gen_edges gen_query)
    (fun (edges, (p, which, x, y)) ->
      let src = match D.parse (List.nth demand_programs p) with Ok s -> s | Error e -> failwith (D.string_of_error e) in
      let defined = List.sort_uniq compare (List.filter_map (fun (r : D.rule) -> if r.body = [] then None else Some r.head.pred) src.rules) in
      let pred = List.nth defined (which mod List.length defined) in
      let arity = List.length (List.find (fun (r : D.rule) -> r.head.pred = pred) src.rules).head.args in
      let q = { D.pred; args = List.filteri (fun i _ -> i < arity) [ x; y; D.Var "N" ] } in
      let facts = List.map plain edges in
      let answers src q = match Result.bind (D.compile src) (fun p -> D.run p facts) with Ok db -> D.query db q | Error e -> failwith (D.string_of_error e) in
      let src', q' = D.demand src q in
      D.base_pred q'.pred = pred && answers src q = answers src' q')

let test_demand_derives_less () =
  let n = 120 in
  let facts = List.init n (fun i -> ("edge", [ D.Int i; D.Int (i + 1) ])) in
  let src = match D.parse (List.hd formulations) with Ok s -> s | Error _ -> assert false in
  let q = { D.pred = "path"; args = [ Const (D.Int (n - 3)); Var "To" ] } in
  let count src pred = match Result.bind (D.compile src) (fun p -> D.run p facts) with Ok db -> List.length (D.facts db pred) | Error e -> failwith (D.string_of_error e) in
  let src', q' = D.demand src q in
  Alcotest.(check int) "the full closure" (n * (n + 1) / 2) (count src "path");
  Alcotest.(check int) "with demand: only what the query can reach" 6 (count src' q'.pred);
  Alcotest.(check bool) "bookkeeping relations are marked" true
    (List.exists (fun (r : D.rule) -> D.is_demand_pred r.head.pred) src'.rules);
  let lat = match D.parse shortest with Ok s -> s | Error _ -> assert false in
  let asked = { D.pred = "dist"; args = [ Const (sym "n1"); Var "D" ] } in
  Alcotest.(check bool) "a lattice query is left alone" true (D.demand lat asked = (lat, asked))

(* ── The model's lemmas are proved ────────────────────────────────────── *)

(* lib/datalog/theory.march states the laws above about a model and proves
   them with z3.  `march --check` exits 0 with a warning for a lemma it could
   not prove, so the check is on the text of the output. *)
let test_theory_is_proved () =
  let here = Filename.dirname Sys.executable_name in
  let abs p = if Filename.is_relative p then Filename.concat (Sys.getcwd ()) p else p in
  let march = abs (Filename.concat here "../../bin/main.exe") in
  let theory = abs (Filename.concat here "../../lib/datalog/theory.march") in
  if not (Sys.file_exists march) then Alcotest.failf "compiler not built: %s" march;
  if not (Sys.file_exists theory) then Alcotest.failf "theory not staged: %s" theory;
  let dir = Filename.temp_dir "datalog_theory" "" in
  let out = Filename.concat dir "out.txt" in
  let cmd = Printf.sprintf "cd %s && %s --check %s > %s 2>&1" (Filename.quote dir) (Filename.quote march) (Filename.quote theory) (Filename.quote out) in
  let status = Sys.command cmd in
  let text = In_channel.with_open_bin out In_channel.input_all in
  ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote dir)));
  let has needle =
    let n = String.length needle and m = String.length text in
    let rec at i = i + n <= m && (String.sub text i n = needle || at (i + 1)) in
    at 0
  in
  if has "solver_unavailable" then
    Alcotest.fail "z3 was not found, so no lemma was checked: put z3 on PATH or set MARCH_Z3";
  if status <> 0 || has "lemma_unproved" || has "refinement_violated" || has "is false" then
    Alcotest.failf "theory.march has a lemma that is not proved:\n%s" text

let () =
  let q = List.map QCheck_alcotest.to_alcotest in
  Alcotest.run "datalog"
    [ ( "engine",
        [ Alcotest.test_case "transitive closure" `Quick test_transitive_closure;
          Alcotest.test_case "query" `Quick test_query;
          Alcotest.test_case "stratified negation" `Quick test_negation;
          Alcotest.test_case "two negation levels" `Quick test_two_negation_levels;
          Alcotest.test_case "comparisons" `Quick test_comparisons;
          Alcotest.test_case "mutual recursion" `Quick test_mutual_recursion;
          Alcotest.test_case "repeated variable" `Quick test_repeated_variable;
          Alcotest.test_case "rejected programs" `Quick test_rejects;
          Alcotest.test_case "base fact arity" `Quick test_run_checks_fact_arity;
          Alcotest.test_case "explain" `Quick test_explain;
          Alcotest.test_case "all derivations" `Quick test_all_derivations;
          Alcotest.test_case "print/parse round trip" `Quick test_print_parse_round_trip ] );
      ("properties", q [ prop_closure; prop_order_independent; prop_first_proof_is_finite ]);
      ( "lattices",
        [ Alcotest.test_case "min" `Quick test_lattice_min;
          Alcotest.test_case "max and arithmetic" `Quick test_lattice_max;
          Alcotest.test_case "rejected programs" `Quick test_lattice_rejects;
          Alcotest.test_case "divergence is reported" `Quick test_divergence_is_reported ]
        @ q [ prop_shortest_paths ] );
      ( "laws",
        q [ law_join_is_a_join; law_join_bounds; law_offers_any_order; law_more_facts_more_conclusions; law_fixpoint ]
        @ [ Alcotest.test_case "the model's lemmas are proved" `Slow test_theory_is_proved ] );
      ( "incremental",
        Alcotest.test_case "retract keeps what is still derived" `Quick test_retract_keeps_what_is_still_derived
        :: q (List.map prop_incremental incremental_programs) );
      ( "demand",
        Alcotest.test_case "derives less" `Quick test_demand_derives_less :: q [ prop_demand ] );
      ( "depgraph",
        Alcotest.test_case "queries" `Quick test_depgraph
        :: Alcotest.test_case "explain" `Quick test_depgraph_explain
        :: q [ prop_why_matches_deptree ] ) ]
