(* `forge test --affected` runs every test whose verdict a change can move.

   The generated case writes a project from a model: functions whose value
   depends on a constant of their own and on other functions, through a plain
   call, a module-level `let`, a closure, a function passed by name, functions kept in a list, and an
   `Eq` or `Show` impl that only a builtin (`==`, `to_string`) calls.  One
   test per function pins its first value.  Then it edits constants, one step
   at a time, and after each step compares three verdicts:

     - the model's: the tests whose value is no longer the pinned one;
     - a full run of the binary;
     - `forge test --affected`.

   All three must name the same failing tests, so a test that was wrongly left
   out is caught as soon as its verdict moves.  In the other direction, a test
   that reaches no edit since it last passed must not run.

   The focused case takes one project through what the model has no room for:
   tests that read a file, that share a vault, that end the process, a `main`
   that no test calls, a comment added above a test, and the refused flag
   combinations.

   MARCH_AFFECTED_SEED and MARCH_AFFECTED_STEPS change the generated run. *)

let resolve env_var =
  match Sys.getenv_opt env_var with
  | None | Some "" ->
    Printf.eprintf "test_affected: %s is not set. The dune rule must pass it (see forge/test/dune).\n" env_var;
    exit 2
  | Some rel -> if Filename.is_relative rel then Filename.concat (Sys.getcwd ()) rel else rel

let forge = lazy (resolve "MARCH_TEST_FORGE_BIN")
let march = lazy (resolve "MARCH_TEST_BIN")
let stdlib = lazy (resolve "MARCH_TEST_STDLIB_DIR")
let runtime = lazy (resolve "MARCH_TEST_RUNTIME_DIR")
let read file = In_channel.with_open_bin file In_channel.input_all
let write file text = Out_channel.with_open_bin file (fun oc -> output_string oc text)
let env_int name default = Option.value ~default (Option.bind (Sys.getenv_opt name) int_of_string_opt)

let tree () =
  let t = Unix.realpath (Filename.temp_dir "forge_affected" "") in
  List.iter (fun d -> Unix.mkdir (Filename.concat t d) 0o755) [ "home"; "bin"; "app"; "app/lib"; "app/test" ];
  Unix.symlink (Lazy.force march) (Filename.concat t "bin/march");
  write (Filename.concat t "app/forge.toml")
    "[package]\nname = \"app\"\nversion = \"0.1.0\"\ntype = \"lib\"\n";
  t

(* Run a command in the project with a fixed environment: status, output. *)
let run t cmd =
  let out = Filename.concat t "out.txt" in
  let status =
    Sys.command
      (Printf.sprintf "cd %s/app && env -i PATH=%s/bin:/usr/bin:/bin HOME=%s/home MARCH_STDLIB=%s MARCH_RUNTIME_DIR=%s %s > %s 2>&1"
         t t t (Filename.quote (Lazy.force stdlib)) (Filename.quote (Lazy.force runtime)) cmd (Filename.quote out)) in
  (status, read out)

let forge_test t flags = run t (Printf.sprintf "%s test %s" (Filename.quote (Lazy.force forge)) flags)

(* The tests a `--verbose` run reports with this mark, sorted. *)
let marked mark out =
  let p = "  " ^ mark ^ " " in
  let n = String.length p in
  List.sort compare
    (List.filter_map (fun l ->
         if String.starts_with ~prefix:p l then Some (String.sub l n (String.length l - n)) else None)
        (String.split_on_char '\n' out))

let passed = marked "\xe2\x9c\x93" and failed = marked "\xe2\x9c\x97"
let ran out = List.sort compare (passed out @ failed out)
let names = Alcotest.(list string)
let contains = fun hay needle ->
  let n = String.length needle in
  let rec at i = i + n <= String.length hay && (String.sub hay i n = needle || at (i + 1)) in
  at 0

(* ── The model ──────────────────────────────────────────────────────── *)

(* [Stored] keeps functions in a list and picks one at run time, so no pass
   can turn the call into a direct one; [Eq_inside] and [Show_inside] meet the
   impl under a list, where the comparison walks the data. *)
type kind = Call | Let | Closure | By_name | Stored | Eq_impl | Eq_inside | Show_impl | Show_inside

type node = { id : int; kind : kind; const : int; child : int option }

let kinds = [| Call; Let; Closure; By_name; Stored; Eq_impl; Eq_inside; Show_impl; Show_inside |]
let modules = 3
let modname i = Printf.sprintf "M%d" (i mod modules)

(* v_i(n), as the March source below computes it. *)
let rec value nodes i n =
  let nd = nodes.(i) in
  let child x = match nd.child with Some c -> value nodes c x | None -> x in
  match nd.kind with
  | Call | Let | By_name -> nd.const + child n
  | Closure -> (n + nd.const) + (1 + nd.const) + child n
  | Stored -> nd.const + n + child n
  | Eq_impl | Eq_inside -> (if n mod nd.const = (n + 12) mod nd.const then 1000 else 0) + child n
  | Show_impl -> nd.const + child n
  | Show_inside -> nd.const + 2 + child n

(* Modules never import upwards: a child's module has the smaller or the same
   index, so the import graph has no cycle. *)
let source nodes m =
  let b = Buffer.create 1024 in
  let pr fmt = Printf.bprintf b fmt in
  pr "mod M%d do\n" m;
  Array.iter (fun nd ->
      if nd.id mod modules = m then begin
        let i = nd.id and c = nd.const in
        let name = match nd.child with
          | None -> "id" ^ string_of_int m
          | Some k -> Printf.sprintf "%sv%d" (if k mod modules = m then "" else modname k ^ ".") k in
        let child x = Printf.sprintf "%s(%s)" name x in
        match nd.kind with
        | Call -> pr "  fn v%d(n : Int) : Int do %d + %s end\n" i c (child "n")
        | Let -> pr "  let c%d = %d\n  fn v%d(n : Int) : Int do c%d + %s end\n" i c i i (child "n")
        | Closure ->
          pr "  fn v%d(n : Int) : Int do List.fold_left(List.map([n, 1], fn x -> x + %d), 0, fn (a, x) -> a + x) + %s end\n"
            i c (child "n")
        | By_name ->
          pr "  pfn ap%d(f : Int -> Int, n : Int) : Int do f(n) end\n" i;
          pr "  fn v%d(n : Int) : Int do %d + ap%d(%s, n) end\n" i c i name
        | Stored ->
          pr "  pfn fs%d() : List(Int -> Int) do [fn x -> x + %d, %s] end\n" i c name;
          pr "  fn v%d(n : Int) : Int do List.fold_left(fs%d(), 0, fn (a, f) -> a + f(n)) end\n" i i
        | Eq_impl | Eq_inside ->
          let l, r = if nd.kind = Eq_inside then "[", "]" else "", "" in
          pr "  type E%d = E%d(Int)\n  impl Eq(E%d) do\n    fn eq(a, b) do match (a, b) do (E%d(x), E%d(y)) -> x %% %d == y %% %d end end\n  end\n"
            i i i i i c c;
          pr "  fn v%d(n : Int) : Int do (if %sE%d(n)%s == %sE%d(n + 12)%s do 1000 else 0 end) + %s end\n"
            i l i r l i r (child "n")
        | Show_impl | Show_inside ->
          let l, r = if nd.kind = Show_inside then "[", "]" else "", "" in
          pr "  type S%d = S%d(Int)\n  impl Show(S%d) do\n    fn show(a) do match a do S%d(_) -> string_repeat(\"x\", %d) end end\n  end\n"
            i i i i c;
          pr "  fn v%d(n : Int) : Int do string_byte_length(to_string(%sS%d(n)%s)) + %s end\n" i l i r (child "n")
      end) nodes;
  pr "  fn id%d(n : Int) : Int do n end\nend\n" m;
  Buffer.contents b

let test_source nodes pinned =
  let b = Buffer.create 1024 in
  Buffer.add_string b "mod TestAll do\n";
  Array.iter (fun nd ->
      Printf.bprintf b "  test \"v%d.\" do assert %s.v%d(3) == %d end\n" nd.id (modname nd.id) nd.id pinned.(nd.id)) nodes;
  Buffer.add_string b "end\n";
  Buffer.contents b

let draw_const kind = match kind with Eq_impl | Eq_inside -> 2 + Random.int 9 | _ -> 1 + Random.int 40

let draw count =
  Array.init count (fun id ->
      let kind = if id < Array.length kinds then kinds.(id) else kinds.(Random.int (Array.length kinds)) in
      let lower = List.filter (fun j -> j mod modules <= id mod modules) (List.init id Fun.id) in
      let child = if lower = [] || Random.int 5 = 0 then None
        else Some (List.nth lower (Random.int (List.length lower))) in
      { id; kind; const = draw_const kind; child })

let rec reaches nodes i j = i = j || (match nodes.(i).child with Some c -> reaches nodes c j | None -> false)

let generated () =
  Random.init (env_int "MARCH_AFFECTED_SEED" 7);
  let t = tree () in
  let count = 14 in
  let nodes = ref (draw count) in
  let pinned = Array.init count (fun i -> value !nodes i 3) in
  let put () =
    for m = 0 to modules - 1 do write (Printf.sprintf "%s/app/lib/m%d.march" t m) (source !nodes m) done in
  put ();
  write (t ^ "/app/test/test_all.march") (test_source !nodes pinned);
  let all = List.init count (fun i -> Printf.sprintf "v%d." i) in
  let status, out = forge_test t "--affected --verbose" in
  Alcotest.(check int) ("the first run passes:\n" ^ out) 0 status;
  Alcotest.check names "the first run runs everything" (List.sort compare all) (ran out);
  let left_out = ref 0 and moved = ref 0 in
  let failing = ref [] in
  for step = 1 to env_int "MARCH_AFFECTED_STEPS" 4 do
    let edited = List.sort_uniq compare (List.init (1 + Random.int 2) (fun _ -> Random.int count)) in
    let next = Array.map (fun nd ->
        if List.mem nd.id edited then { nd with const = draw_const nd.kind } else nd) !nodes in
    let really = List.filter (fun j -> next.(j) <> !nodes.(j)) edited in
    nodes := next;
    put ();
    let bad = List.filter (fun i -> value next i 3 <> pinned.(i)) (List.init count Fun.id) in
    let show l = List.sort compare (List.map (Printf.sprintf "v%d.") l) in
    let what = Printf.sprintf "step %d, edited %s" step (String.concat " " (show really)) in
    let _, out = forge_test t "--affected --verbose" in
    let _, full = run t ".march/build/test/app_test --verbose" in
    Alcotest.check names (what ^ ": a full run agrees with the model") (show bad) (failed full);
    Alcotest.check names (what ^ ": --affected finds the same failures") (show bad) (failed out);
    let may_run = List.filter (fun i ->
        List.mem i !failing || List.exists (reaches next i) really) (List.init count Fun.id) in
    Alcotest.check names (what ^ ": it runs exactly what reaches an edit or has not passed") (show may_run) (ran out);
    left_out := !left_out + count - List.length may_run;
    moved := !moved + List.length bad;
    failing := bad
  done;
  Alcotest.(check bool) "some tests were left out" true (!left_out > 0);
  Alcotest.(check bool) "some verdicts moved" true (!moved > 0);
  ignore (Sys.command ("rm -rf " ^ Filename.quote t))

(* ── What the model has no room for ─────────────────────────────────── *)

let focused () =
  let t = tree () in
  let lib one =
    write (t ^ "/app/lib/box.march")
      (Printf.sprintf {|mod Box do
  needs IO.Console
  needs IO.FileRead
  needs IO.Mut
  fn one() : Int do %s end
  fn two() : Int do 2 end
  fn main() do println(text() ++ int_to_string(one())) end
  fn text() : String do Authority.must(File.read("data.txt")) |> Result.unwrap_or("") end
  fn put(v : Int) : Int do
    let t = Authority.must(Vault.new("box"))
    Vault.set(t, "k", v)
    v
  end
end
|} one) in
  let tests ?(top = "") ?(middle = "") () =
    write (t ^ "/app/test/test_box.march")
      (Printf.sprintf {|mod TestBox do
%s  needs IO.FileRead
  needs IO.Mut
  needs IO.Clock
  needs IO.Process
  test "one" do assert Box.one() == 1 end
%s  test "two" do assert Box.two() == 2 end
  test "file" do assert Box.text() == "hello" end
  test "vault with one" do assert Box.put(Box.one()) == 1 end
  test "vault with two" do assert Box.put(Box.two()) == 2 end
  test "property" do Check.all(Gen.int(0, 9), fn n -> n + Box.two() > n) end
end
|} top middle) in
  let go what expected_ran expected_failed =
    let status, out = forge_test t "--affected --explain --verbose" in
    Alcotest.check names (what ^ ": ran\n" ^ out) (List.sort compare expected_ran) (ran out);
    Alcotest.check names (what ^ ": failed") (List.sort compare expected_failed) (failed out);
    Alcotest.(check bool) (what ^ ": exit status") (expected_failed = []) (status = 0);
    out in
  let says out needle = Alcotest.(check bool) (needle ^ " in:\n" ^ out) true (contains out needle) in
  write (t ^ "/app/data.txt") "hello";
  lib "1"; tests ();
  let all = [ "one"; "two"; "file"; "vault with one"; "vault with two"; "property" ] in
  says (go "first run" all []) "all 6 tests, because there is no record";
  (* Only the input moves: no definition changed, and the test must notice. *)
  write (t ^ "/app/data.txt") "bye";
  says (go "a file changed" [ "file" ] [ "file" ]) "the builtin file_read, which needs IO.FileRead";
  write (t ^ "/app/data.txt") "hello";
  ignore (go "the file is back" [ "file" ] []);
  (* `one` changes: the vault test that uses it runs, and with it the other
     test of the same vault, whose result can depend on what it finds there. *)
  lib "3 - 2";
  let out = go "one changed" [ "one"; "file"; "vault with one"; "vault with two" ] [] in
  says out "it uses Box.one (lib/box.march:5), which changed";
  says out "it shares state (IO.Mut) with a test that runs";
  (* Lines move, nothing else does; then a test appears in the middle. *)
  tests ~top:"  -- a comment\n  -- and another\n" ();
  ignore (go "comments added" [ "file" ] []);
  (* The process ends inside the new test: the tests after it have not run,
     so the next run owes them.  The ones left out keep their pass. *)
  let dies = "  test \"dies\" do Authority.ignore(Process.exit(3)) end\n" in
  tests ~middle:dies ();
  let status, out = forge_test t "--affected --verbose" in
  Alcotest.check names ("nothing finished\n" ^ out) [] (ran out);
  Alcotest.(check bool) "a run that ends early fails" true (status <> 0);
  tests ();
  ignore (go "the test that ended the process is gone" [ "file" ] []);
  List.iter (fun (flags, needle) ->
      let status, out = forge_test t flags in
      Alcotest.(check bool) (flags ^ " is refused") true (status <> 0);
      says out needle)
    [ ("--affected test/test_box.march", "cannot be combined with test files");
      ("--affected --coverage", "cannot be combined with --coverage");
      ("--affected --skip-properties", "cannot be combined with skipped properties");
      ("--explain", "--explain needs --affected") ];
  ignore (Sys.command ("rm -rf " ^ Filename.quote t))

let () =
  Alcotest.run "forge test --affected"
    [ ("affected",
       [ Alcotest.test_case "generated edits: same failures as a full run, nothing else runs" `Slow generated;
         Alcotest.test_case "files, shared state, moved lines, a run that ends early" `Slow focused ]) ]
