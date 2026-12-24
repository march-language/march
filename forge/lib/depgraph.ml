(** The dependency graph as Datalog facts and rules.

    The first client of [March_datalog]. It answers the same question as
    [Deptree.why], plus two that a hand-written walk does not: which packages
    sit on a dependency cycle, and why one package reaches another.  Pure over
    an injected adjacency function, like [Deptree]. *)

module D = March_datalog.Datalog

let rules =
  {|
  [direct]     reaches(X, Y) :- depends(X, Y).
  [transitive] reaches(X, Z) :- depends(X, Y), reaches(Y, Z).
  [cycle]      cyclic(X)     :- reaches(X, X).
  |}

let program =
  match D.of_string rules with
  | Ok p -> p
  | Error e -> failwith ("Depgraph.rules: " ^ D.string_of_error e)

(* One [depends(a, b)] fact per edge that can be reached from [root]. *)
let facts ~root ~deps_of =
  let seen = Hashtbl.create 32 in
  let out = ref [] in
  let rec visit name =
    if not (Hashtbl.mem seen name) then begin
      Hashtbl.add seen name ();
      List.iter
        (fun d ->
          out := ("depends", [ D.Sym name; D.Sym d ]) :: !out;
          visit d)
        (deps_of name)
    end
  in
  visit root;
  List.rev !out

let solve ?(provenance = D.First) ~root ~deps_of () =
  match D.run ~provenance program (facts ~root ~deps_of) with
  | Ok db -> db
  | Error e -> failwith ("Depgraph.solve: " ^ D.string_of_error e)

let names rows = List.filter_map (function [ D.Sym s ] -> Some s | _ -> None) rows

(* Evaluate only what the query [goal] needs (see [Datalog.demand]).  Returns
   the database and the atom that stands for [goal] in it. *)
let ask ?(provenance = D.Off) ~root ~deps_of goal =
  let source = match D.parse rules with Ok s -> s | Error e -> failwith (D.string_of_error e) in
  let source, goal = D.demand source goal in
  match Result.bind (D.compile source) (fun p -> D.run ~provenance p (facts ~root ~deps_of)) with
  | Ok db -> (db, goal)
  | Error e -> failwith ("Depgraph.ask: " ^ D.string_of_error e)

(* Every package [root] depends on, directly or not, sorted. *)
let reachable ~root ~deps_of =
  let db, goal = ask ~root ~deps_of { pred = "reaches"; args = [ Const (Sym root); Var "X" ] } in
  D.query db goal |> List.filter_map (function [ (_, D.Sym s) ] -> Some s | _ -> None)

(* Packages that depend on themselves through some chain, sorted. *)
let cyclic ~root ~deps_of =
  names (D.facts (solve ~provenance:D.Off ~root ~deps_of ()) "cyclic")

(* All dependency paths from [root] to [target], root first, as a sorted set.
   Same contract as [Deptree.why]: a path does not repeat a package and stops
   the first time it meets [target].  Each path is one way to prove
   [reaches(root, target)], read off the recorded derivations.

   The query is demand-driven: only [reaches(x, target)] for packages [x]
   below [root] is derived, not the closure of the whole graph. *)
let why ~root ~deps_of ~target =
  if root = target then [ [ root ] ]
  else begin
    let db, goal =
      ask ~provenance:D.All ~root ~deps_of
        { pred = "reaches"; args = [ Const (Sym root); Const (Sym target) ] }
    in
    let rec paths visited x =
      D.derivations db (goal.pred, [ D.Sym x; D.Sym target ])
      |> List.concat_map (fun (d : D.derivation) ->
             let next =
               List.find_map (function "depends", [ _; D.Sym y ] -> Some y | _ -> None) d.premises
             in
             match (d.rule, next) with
             | "direct", _ -> [ [ x; target ] ]
             | "transitive", Some y when y <> target && not (List.mem y visited) ->
               List.map (fun p -> x :: p) (paths (y :: visited) y)
             | _ -> [])
    in
    List.sort_uniq compare (paths [ root ] root)
  end

(* One proof that [from] reaches [target], as an indented tree; [None] when it
   does not. *)
let explain ~root ~deps_of ~from ~target =
  let db = solve ~root ~deps_of () in
  Option.map D.string_of_proof (D.explain db ("reaches", [ D.Sym from; D.Sym target ]))
