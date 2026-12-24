(* forge is moving from OCaml to March, one module at a time
   (forge/march/README.md).  A module that exists in both languages is held
   equal here, the way test_datalog_port.ml holds the two Datalog engines
   equal.

   The test builds dependency graphs from a fixed random seed, asks the OCaml
   modules every question they answer to get a transcript (lines of text),
   writes a March program that asks the March modules the same questions,
   compiles and runs it, and compares line by line.

   Held equal so far:
     forge/lib/deptree.ml   and forge/march/deptree.march   (ForgeDeptree)
     forge/lib/depgraph.ml  and forge/march/depgraph.march  (ForgeDepgraph)

   Not compared: which proof `explain` prints when there are several.  Each
   Datalog engine scans rows in its own order.  The transcript says only
   whether there is a proof, and the March side checks that the proof it got
   ends in the fact that was asked for. *)

open March_forge

(* ── The toolchain under test, passed by the dune rule ────────────────── *)

let resolve env_var =
  match Sys.getenv_opt env_var with
  | None | Some "" ->
    Printf.eprintf "test_forge_march: %s is not set. The dune rule must pass it (see forge/test/dune).\n" env_var;
    exit 2
  | Some rel -> if Filename.is_relative rel then Filename.concat (Sys.getcwd ()) rel else rel

(* ── Graphs ───────────────────────────────────────────────────────────── *)

type graph = { adj : (string * string list) list; targets : string list }

let rng = Random.State.make [| 20261224 |]
let pick n = Random.State.int rng n
let pkg i = Printf.sprintf "p%d" i

(* [n] packages; each depends on up to three others, itself included, so
   there are cycles, self loops, diamonds and packages nothing reaches.  A
   dependency may also name a package that has no entry (not installed). *)
let random_graph () =
  let n = 2 + pick 7 in
  let deps _ =
    List.sort_uniq compare (List.init (pick 4) (fun _ -> if pick 12 = 0 then "ghost" else pkg (pick n)))
  in
  { adj = List.init n (fun i -> (pkg i, deps i)); targets = List.init n pkg @ [ "ghost"; "zzz" ] }

let fixed =
  [ { adj = [ ("app", [ "http"; "json" ]); ("http", [ "tls"; "json" ]); ("tls", [ "crypto" ]); ("json", []); ("crypto", []) ];
      targets = [ "app"; "json"; "crypto"; "zzz" ] };
    { adj = [ ("a", [ "b" ]); ("b", [ "c" ]); ("c", [ "a"; "d" ]); ("d", []) ]; targets = [ "a"; "c"; "d" ] };
    { adj = [ ("solo", []) ]; targets = [ "solo"; "other" ] } ]

let graphs = fixed @ List.init 40 (fun _ -> random_graph ())

(* ── The OCaml side of the transcript ─────────────────────────────────── *)

let line tag xs = tag ^ ": " ^ String.concat " " xs
let path p = String.concat "->" p

let expected g =
  let root = fst (List.hd g.adj) in
  let deps_of name = Option.value ~default:[] (List.assoc_opt name g.adj) in
  [ "== graph " ^ root;
    line "tree" (List.map (fun l -> "[" ^ l ^ "]") (Deptree.render_tree ~root ~deps_of));
    line "reachable" (Depgraph.reachable ~root ~deps_of);
    line "cyclic" (Depgraph.cyclic ~root ~deps_of) ]
  @ List.concat_map
      (fun target ->
        [ line ("walk " ^ target) (List.map path (Deptree.why ~root ~deps_of ~target));
          line ("why " ^ target) (List.map path (Depgraph.why ~root ~deps_of ~target));
          line ("explain " ^ target)
            [ (match Depgraph.explain ~root ~deps_of ~from:root ~target with Some _ -> "proved" | None -> "none") ] ])
      g.targets

(* ── The March side ───────────────────────────────────────────────────── *)

let march_string s = "\"" ^ String.escaped s ^ "\""
let march_list f xs = "[" ^ String.concat ", " (List.map f xs) ^ "]"

let call g =
  Printf.sprintf "    graph_case(%s, %s)"
    (march_list (fun (name, deps) -> Printf.sprintf "(%s, %s)" (march_string name) (march_list march_string deps)) g.adj)
    (march_list march_string g.targets)

let driver =
  {|mod ForgeMarchPort do
  needs IO.Console

  fn out(s : String) : Unit do
    println(s)
    ()
  end

  fn line(tag : String, xs : List(String)) : String do
    tag ++ ": " ++ string_join(xs, " ")
  end

  fn path(p : List(String)) : String do
    string_join(p, "->")
  end

  fn lookup(adj : List((String, List(String))), name : String) : List(String) do
    match adj do
      Nil -> Nil
      Cons((n, deps), rest) -> if n == name do deps else lookup(rest, name) end
    end
  end

  fn root_of(adj : List((String, List(String)))) : String do
    match adj do
      Cons((n, _), _) -> n
      Nil -> ""
    end
  end

  -- "proved" only when the proof printed is a proof of the fact asked for.
  fn explained(root : String, deps_of : String -> List(String), target : String) : String do
    match ForgeDepgraph.explain(root, deps_of, root, target) do
      None -> "none"
      Some(text) ->
        if string_starts_with(text, "reaches(" ++ root ++ ", " ++ target ++ ")") do "proved" else "wrong: " ++ text end
    end
  end

  fn target_lines(root : String, deps_of : String -> List(String), targets : List(String)) : Unit do
    match targets do
      Nil -> ()
      Cons(t, rest) ->
        out(line("walk " ++ t, List.map(ForgeDeptree.why(root, deps_of, t), path)))
        out(line("why " ++ t, List.map(ForgeDepgraph.why(root, deps_of, t), path)))
        out(line("explain " ++ t, [explained(root, deps_of, t)]))
        target_lines(root, deps_of, rest)
    end
  end

  fn graph_case(adj : List((String, List(String))), targets : List(String)) : Unit do
    let root = root_of(adj)
    let deps_of = fn name -> lookup(adj, name)
    out("== graph " ++ root)
    out(line("tree", List.map(ForgeDeptree.render_tree(root, deps_of), fn l -> "[" ++ l ++ "]")))
    out(line("reachable", ForgeDepgraph.reachable(root, deps_of)))
    out(line("cyclic", ForgeDepgraph.cyclic(root, deps_of)))
    target_lines(root, deps_of, targets)
  end

  fn main() do
|}

let program = driver ^ String.concat "\n" (List.map call graphs) ^ "\n  end\nend\n"

let read file = In_channel.with_open_bin file In_channel.input_all

let run_march () =
  let march = resolve "MARCH_TEST_BIN" in
  Unix.putenv "MARCH_RUNTIME_DIR" (resolve "MARCH_TEST_RUNTIME_DIR");
  Unix.putenv "MARCH_STDLIB" (resolve "MARCH_TEST_STDLIB_DIR");
  Unix.putenv "MARCH_LIB_PATH" (resolve "MARCH_TEST_FORGE_MARCH_DIR");
  let dir = Filename.temp_dir "forge_march" "" in
  Unix.putenv "HOME" dir;
  let file name = Filename.concat dir name in
  Out_channel.with_open_bin (file "forge_march_port.march") (fun oc -> output_string oc program);
  let sh fmt = Printf.ksprintf (fun cmd -> Sys.command (Printf.sprintf "cd %s && %s" (Filename.quote dir) cmd)) fmt in
  let status = sh "%s --compile -o port_bin forge_march_port.march > compile.txt 2>&1" (Filename.quote march) in
  if status <> 0 then Alcotest.failf "the March driver did not compile:\n%s" (read (file "compile.txt"));
  let status = sh "./port_bin > out.txt 2> err.txt" in
  if status <> 0 then Alcotest.failf "the March driver exited with %d:\n%s" status (read (file "err.txt"));
  let out = read (file "out.txt") in
  ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote dir)));
  String.split_on_char '\n' (String.trim out)

let test_port_agrees () =
  let want = List.concat_map expected graphs in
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
    Alcotest.failf "forge in March disagrees with forge in OCaml at line %d of %d\n  OCaml: %s\n  March: %s" (i + 1)
      (List.length want) w g

(* The transcript must be worth comparing: graphs with cycles, with several
   paths to one package, with unreachable targets, and with trees that mark a
   repeated package. *)
let test_transcript_has_content () =
  let want = List.concat_map expected graphs in
  let starts prefix l = String.length l >= String.length prefix && String.sub l 0 (String.length prefix) = prefix in
  let has sub l =
    let n = String.length sub and m = String.length l in
    let rec go i = i + n <= m && (String.sub l i n = sub || go (i + 1)) in
    go 0
  in
  let count p = List.length (List.filter p want) in
  List.iter
    (fun (what, n, at_least) -> if n < at_least then Alcotest.failf "only %d %s, expected at least %d" n what at_least)
    [ ("graphs", count (starts "== graph"), 40);
      ("graphs with a cycle", count (fun l -> starts "cyclic: p" l), 10);
      ("targets with two or more paths", count (fun l -> starts "why " l && List.length (String.split_on_char ' ' l) >= 4), 20);
      ("targets with no path", count (fun l -> starts "explain " l && has ": none" l), 20);
      ("targets with a proof", count (fun l -> starts "explain " l && has ": proved" l), 60);
      ("trees that mark a repeat", count (fun l -> starts "tree: " l && has "(*)" l), 10) ]

let () =
  Alcotest.run "forge_march"
    [ ( "port",
        [ Alcotest.test_case "the transcript covers every kind of graph" `Quick test_transcript_has_content;
          Alcotest.test_case "forge in March agrees with forge in OCaml" `Slow test_port_agrees ] ) ]
