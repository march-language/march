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
  let src = {|[r1] p(X, "a b") :- q(X, _), not r(X, 3), X != y, X <= "z".|} in
  match D.parse src with
  | Ok [ r ] ->
    let printed = D.string_of_rule r in
    (match D.parse printed with
     | Ok [ r' ] -> Alcotest.(check string) "stable" printed (D.string_of_rule r')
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
      ( "depgraph",
        Alcotest.test_case "queries" `Quick test_depgraph
        :: Alcotest.test_case "explain" `Quick test_depgraph_explain
        :: q [ prop_why_matches_deptree ] ) ]
