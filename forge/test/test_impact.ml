(* `forge impact` (forge/march/impact.march over `march facts --api
   --diagnostics`) against a plain reference.

   Each generated case is a project and a package, and a second version of the
   package in which some functions got a new body, a new parameter, a new
   comment, or are gone.  The reference knows what it changed and who calls
   what, so it says which project functions must stop compiling, which must
   run changed code, and which changes nobody uses.  The compiler has the last
   word on the first list: the project really is checked with the new version
   installed, and must fail in exactly those functions.

   Fixed cases cover what the generator does not: types, constructors, record
   fields, inferred types, contracts, git and path versions, and the
   questions that have no answer. *)

let env_path v =
  match Sys.getenv_opt v with
  | None | Some "" -> Printf.eprintf "test_impact: %s is not set (see forge/test/dune).\n" v; exit 2
  | Some p -> if Filename.is_relative p then Filename.concat (Sys.getcwd ()) p else p

let forge = lazy (env_path "MARCH_TEST_FORGE_BIN")
let march = lazy (env_path "MARCH_TEST_BIN")
let stdlib = lazy (env_path "MARCH_TEST_STDLIB_DIR")
let work = lazy (Filename.temp_dir "forge_impact" "")

let read f = In_channel.with_open_bin f In_channel.input_all
let sh fmt = Printf.ksprintf (fun c -> if Sys.command c <> 0 then failwith ("failed: " ^ c)) fmt
let mk root rel text =
  let f = Filename.concat root rel in
  sh "mkdir -p %s" (Filename.quote (Filename.dirname f));
  Out_channel.with_open_bin f (fun oc -> output_string oc text)

let bin = lazy (
  let d = Filename.concat (Lazy.force work) "bin" in
  sh "mkdir -p %s" d;
  Unix.symlink (Lazy.force march) (Filename.concat d "march");
  d)

let path_env = lazy (match Sys.getenv_opt "PATH" with Some p -> p | None -> "/usr/bin:/bin")

let cmd dir args out =
  let home = Filename.concat (Lazy.force work) "home" in
  sh "mkdir -p %s" home;
  Printf.sprintf "(cd %s && env -i PATH=%s:%s HOME=%s MARCH_STDLIB=%s %s %s > %s 2>&1; echo \"exit $?\" >> %s)"
    dir (Lazy.force bin) (Lazy.force path_env) home (Lazy.force stdlib) (Lazy.force forge) args out out

let run dir args =
  let out = Filename.temp_file ~temp_dir:(Lazy.force work) "out" ".txt" in
  ignore (Sys.command (cmd dir args out));
  read out

let has text part =
  let n = String.length part in
  let rec at i = i + n <= String.length text && (String.sub text i n = part || at (i + 1)) in
  at 0

let toml name version kind deps =
  Printf.sprintf "[package]\nname = \"%s\"\nversion = \"%s\"\ntype = \"%s\"\n\n[deps]\n%s" name version kind deps

(* ── Generated upgrades ──────────────────────────────────────────────── *)

type change = Same | Comment | Body | Param | Gone
type fn = { id : int; calls : int list; change : change }        (* calls: earlier functions of the package *)
type user = { uid : int; lib : int list; own : int list }        (* own: earlier functions of the project *)

let rng = Random.State.make [| 20261229 |]
let pick n = Random.State.int rng n
let subset odds xs = List.filter (fun _ -> pick odds = 0) xs
let range n = List.init n Fun.id

let generate () =
  let fns = List.map (fun id -> { id; calls = subset 3 (range id); change = Same }) (range 9) in
  let fns =
    List.map (fun f ->
        let change = match pick 8 with 0 -> Comment | 1 -> Body | 2 -> Param | 3 -> Gone | _ -> Same in
        (* The new version must compile: what the package calls stays. *)
        let called = List.exists (fun g -> List.mem f.id g.calls) fns in
        { f with change = (if change = Gone && called then Body else change) }) fns
  in
  let users = List.map (fun uid -> { uid; lib = subset 4 (range 9); own = subset 3 (range uid) }) (range 7) in
  (fns, users)

let find fns i = List.find (fun f -> f.id = i) fns

let lib_source ~after fns =
  let shown = if after then List.filter (fun f -> f.change <> Gone) fns else fns in
  let one f =
    let change = if after then f.change else Same in
    let call i =
      if after && (find fns i).change = Param then Printf.sprintf "f%d(n, 1)" i else Printf.sprintf "f%d(n)" i in
    Printf.sprintf "%s  fn f%d(n : Int%s) : Int do\n    %s\n  end\n"
      (if change = Comment then "  -- a comment\n\n  doc \"Text.\"\n" else "") f.id
      (if change = Param then ", m : Int" else "")
      (String.concat " + " ((match change with Body -> "n * 2" | Param -> "n + m" | _ -> "n") :: List.map call f.calls))
  in
  "mod Pack do\n" ^ String.concat "" (List.map one shown) ^ "end\n"

let user_source users =
  let one u =
    Printf.sprintf "  fn u%d(n : Int) : Int do\n    %s\n  end\n" u.uid
      (String.concat " + "
         ("n" :: List.map (Printf.sprintf "Pack.f%d(n)") u.lib @ List.map (Printf.sprintf "u%d(n)") u.own))
  in
  "mod Shop do\n" ^ String.concat "" (List.map one users) ^ "end\n"

(* Does [f]'s code change?  A caller of a function with a new parameter has to
   be rewritten, too. *)
let rewritten fns f =
  match f.change with
  | Body | Param | Gone -> true
  | Same | Comment -> List.exists (fun i -> (find fns i).change = Param) f.calls

let rec touches fns i =
  let f = find fns i in
  rewritten fns f || List.exists (touches fns) f.calls

let sorted xs = List.sort_uniq compare xs

type answer = { breaks : string list; runs : (string * string) list; unused : string list }

let expected (fns, users) =
  let bad i = match (find fns i).change with Param | Gone -> true | _ -> false in
  let u x = Printf.sprintf "Shop.u%d" x and p x = Printf.sprintf "Pack.f%d" x in
  let breaks = List.filter (fun x -> List.exists bad x.lib) users in
  { breaks = sorted (List.map (fun x -> u x.uid) breaks);
    runs =
      sorted (List.concat_map (fun x ->
          if List.memq x breaks then []
          else List.filter_map (fun i -> if touches fns i then Some (u x.uid, p i) else None) x.lib) users);
    unused =
      sorted (List.filter_map (fun f ->
          if bad f.id && not (List.exists (fun x -> List.mem f.id x.lib) users) then Some (p f.id) else None) fns) }

(* The report, read back by its sections. *)
let answer text =
  let section = ref "" and breaks = ref [] and runs = ref [] and unused = ref [] in
  let is p l = String.starts_with ~prefix:p l in
  let word l = List.hd (String.split_on_char ' ' (String.trim l)) in
  let two l = is "  " l && not (is "   " l) in
  List.iter (fun l ->
      if l <> "" && l.[0] <> ' ' then section := l
      else if two l then
        if has !section "would stop compiling" then breaks := word l :: !breaks
        else if is "Compiles as before" !section then
          (match String.split_on_char '>' l with
           | a :: b :: _ -> runs := (word a, word b) :: !runs
           | _ -> ())
        else if is "Changes your code does not use" !section then unused := word l :: !unused)
    (String.split_on_char '\n' text);
  { breaks = sorted !breaks; runs = sorted !runs; unused = sorted !unused }

let show a =
  Printf.sprintf "breaks: %s\nruns: %s\nunused: %s" (String.concat " " a.breaks)
    (String.concat " " (List.map (fun (f, g) -> f ^ ">" ^ g) a.runs)) (String.concat " " a.unused)

let write_case dir (fns, users) =
  mk dir "v1/forge.toml" (toml "pack" "1.0.0" "lib" "");
  mk dir "v2/forge.toml" (toml "pack" "2.0.0" "lib" "");
  mk dir "v1/lib/pack.march" (lib_source ~after:false fns);
  mk dir "v2/lib/pack.march" (lib_source ~after:true fns);
  mk dir "shop/forge.toml" (toml "shop" "0.1.0" "lib" "pack = { path = \"../v1\" }\n");
  mk dir "shop/lib/shop.march" (user_source users);
  (* The same project with the new version really installed. *)
  mk dir "after/forge.toml" (toml "shop" "0.1.0" "lib" "pack = { path = \"../v2\" }\n");
  mk dir "after/lib/shop.march" (user_source users)

(* Every chain printed under "runs" is a path of calls that ends in a function
   whose code changed. *)
let check_chains (fns, _) text =
  List.iter (fun l ->
      if has l " -> " && String.starts_with ~prefix:"  Shop" l then begin
        let steps = List.map String.trim (Str.split (Str.regexp_string " -> ") l) in
        let ids = List.filter_map (fun s -> Scanf.sscanf_opt s "Pack.f%d%!" Fun.id) steps in
        let rec ok = function
          | [ i ] -> rewritten fns (find fns i)
          | i :: (j :: _ as rest) -> List.mem j (find fns i).calls && ok rest
          | [] -> false in
        if not (ok ids) then Alcotest.failf "not a chain to changed code: %s" l
      end) (String.split_on_char '\n' text)

let cases = 12

let test_generated () =
  let made = List.init cases (fun k ->
      let c = generate () in
      let dir = Filename.concat (Lazy.force work) (Printf.sprintf "g%d" k) in
      write_case dir c;
      (c, dir)) in
  let jobs =
    List.concat_map (fun (_, d) ->
        [ cmd (d ^ "/shop") "impact pack --path ../v2 --all" (d ^ "/impact.txt");
          cmd (d ^ "/after") "check" (d ^ "/check.txt") ]) made in
  let script = Filename.concat (Lazy.force work) "jobs.sh" in
  (* Four at a time. *)
  Out_channel.with_open_bin script (fun oc ->
      List.iteri (fun i j -> Printf.fprintf oc "%s &\n%s" j (if i mod 4 = 3 then "wait\n" else "")) jobs;
      output_string oc "wait\n");
  sh "sh %s" script;
  let seen_breaks = ref 0 and seen_runs = ref 0 and seen_unused = ref 0 in
  List.iter (fun (((fns, users) as c), d) ->
      let text = read (d ^ "/impact.txt") in
      let want = expected c in
      seen_breaks := !seen_breaks + List.length want.breaks;
      seen_runs := !seen_runs + List.length want.runs;
      seen_unused := !seen_unused + List.length want.unused;
      Alcotest.(check string) (d ^ "\n" ^ text) (show want) (show (answer text));
      check_chains c text;
      Alcotest.(check bool) "exit status" (want.breaks <> []) (has text "\nexit 1\n");
      (* The compiler, with the version installed: an error in each function
         named, and in no other. *)
      let real = read (d ^ "/check.txt") in
      Alcotest.(check bool) ("the compiler agrees\n" ^ real) (want.breaks <> []) (not (has real "\nexit 0\n" || real = "exit 0\n"));
      let lines = String.split_on_char '\n' (user_source users) in
      let owner n =
        (* the last `fn uK` at or above line n *)
        List.fold_left (fun acc l -> match Scanf.sscanf_opt l "  fn u%d(" Fun.id with Some u -> u | None -> acc) (-1)
          (List.filteri (fun i _ -> i < n) lines) in
      let re = Str.regexp "shop\\.march:\\([0-9]+\\)" in
      let rec at i acc =
        match Str.search_forward re real i with
        | exception Not_found -> acc
        | _ -> let n = int_of_string (Str.matched_group 1 real) in at (Str.match_end ()) (n :: acc) in
      Alcotest.(check (list string)) ("where the compiler stops\n" ^ real) want.breaks
        (sorted (List.map (fun n -> Printf.sprintf "Shop.u%d" (owner n)) (at 0 [])));
      ignore fns) made;
  (* The generator has to reach every kind of answer. *)
  if !seen_breaks < 5 || !seen_runs < 5 || !seen_unused < 3 then
    Alcotest.failf "the cases are too easy: %d breaks, %d runs, %d unused" !seen_breaks !seen_runs !seen_unused

(* ── Fixed cases ─────────────────────────────────────────────────────── *)

let fixed name ?(deps = "") ?(dep = "pack = { path = \"../v1\" }\n") v1 v2 shop =
  let d = Filename.concat (Lazy.force work) name in
  mk d "v1/forge.toml" (toml "pack" "1.0.0" "lib" "");
  mk d "v2/forge.toml" (toml "pack" "2.0.0" "lib" deps);
  mk d "v1/lib/pack.march" ("mod Pack do\n" ^ v1 ^ "\nend\n");
  mk d "v2/lib/pack.march" ("mod Pack do\n" ^ v2 ^ "\nend\n");
  mk d "shop/forge.toml" (toml "shop" "0.1.0" "lib" dep);
  mk d "shop/lib/shop.march" ("mod Shop do\n" ^ shop ^ "\nend\n");
  d

let expect text parts =
  List.iter (fun p -> if not (has text p) then Alcotest.failf "no `%s` in:\n%s" p text) parts
let refuse text parts =
  List.iter (fun p -> if has text p then Alcotest.failf "`%s` should not be in:\n%s" p text) parts

let impact d = run (d ^ "/shop") "impact pack --path ../v2"

let test_types () =
  let d = fixed "types"
      "  type Status = Up | Down(Int)\n  type Quote = { price : Int, note : String }\n\
      \  fn parse(s : String) : Status do if s == \"\" do Down(0) else Up end end\n\
      \  fn quote(s : String) : Quote do { price: 1, note: s } end\n\
      \  fn twice(n) do n end"
      "  type Status = Up | Down(Int) | Retry\n  type Quote = { cost : Int, note : String }\n\
      \  fn parse(s : String) : Status do if s == \"\" do Down(0) else Up end end\n\
      \  fn quote(s : String) : Quote do { cost: 1, note: s } end\n\
      \  fn twice(n) do n + 1 end"
      "  fn show(s : String) : Int do\n    match Pack.parse(s) do\n      Pack.Up -> 1\n      Pack.Down(n) -> n\n    end\n  end\n\
      \  fn price(s : String) : Int do\n    let q = Pack.quote(s)\n    q.price\n  end\n\
      \  pfn hold(s : String) do Pack.quote(s) end\n\
      \  fn later(s : String) : Int do\n    let q = hold(s)\n    q.price\n  end\n\
      \  fn double(n : Int) : Int do Pack.twice(n) end\n\
      \  fn text(s : String) : String do Pack.twice(s) end" in
  let t = impact d in
  expect t
    [ "pack 1.0.0 -> 2.0.0"; "exit 1"; "3 places in your code would stop compiling.";
      "Shop.price (lib/shop.march:"; "was  { price : Int, note : String }"; "now  { cost : Int, note : String }";
      (* Not a use of its own: the change comes through `hold`. *)
      "Shop.later (lib/shop.march:";
      (* An inferred type, written nowhere. *)
      "Shop.text (lib/shop.march:"; "was  (a) -> a"; "now  (Int) -> Int";
      "New warnings:\n  Shop.show"; "now  Up | Down(Int) | Retry"; "used by  Shop.double" ]

(* A function that takes any record with the fields it uses: the fields are
   in its type, by name, whatever order the body uses them in. *)
let test_fields () =
  let d = fixed "fields"
      "  fn mark(r) do { r with b: 1 } end\n  fn peek({ b: _, c: _ }) do 1 end"
      "  fn mark(r) do { r with b: 1, c: 2 } end\n  fn peek({ c: _, b: _ }) do 1 end"
      "  fn some(n : Int) : Int do\n    let r = Pack.mark({ a: n, b: 2 })\n    r.a\n  end\n\
      \  fn all(n : Int) : Int do\n    let r = Pack.mark({ a: n, b: 2, c: 3 })\n    r.a\n  end\n\
      \  fn look(n : Int) : Int do Pack.peek({ b: n, c: \"\" }) end" in
  let t = impact d in
  expect t
    [ "exit 1"; "1 place in your code would stop compiling."; "Shop.some (lib/shop.march:";
      "was  (a) -> a when a.b : Int"; "now  (a) -> a when a.b : Int, a.c : Int" ];
  refuse t [ "  Shop.all (lib/shop.march:"; "a.b : b, a.c : c"; "a.b : c" ]

let test_contract () =
  let d = fixed "contract"
      "  fn part(a : Int, b : {Int | _ != 0}) : Int do a / b end"
      "  fn part(a : Int, b : {Int | _ > 0}) : Int do a / b end"
      "  fn half(n : Int) : Int do Pack.part(n, 2) end\n  fn flip(n : Int) : Int do Pack.part(n, -1) end" in
  let t = impact d in
  expect t [ "Shop.flip (lib/shop.march:"; "now  (Int, { Int | _ > 0 }) -> Int"; "exit 1" ];
  refuse t [ "  Shop.half (" ]

let test_quiet () =
  (* Only layout, comments and docs differ. *)
  let d = fixed "quiet" "  fn one(n : Int) : Int do n + 1 end"
      "  -- new\n  doc \"One more.\"\n  fn one(n : Int) : Int do\n\n    n  +  1 -- here\n  end"
      "  fn go(n : Int) : Int do Pack.one(n) end" in
  let t = impact d in
  expect t [ "Your code still compiles."; "exit 0" ];
  refuse t [ "runs changed code"; "Changed"; "other change" ]

let test_values () =
  (* A module value, an impl method and a function passed as a value. *)
  let v1 = "  let rate = 3\n  interface Area(a) do\n    fn area : a -> Int\n  end\n  type Sq = Sq(Int)\n\
           \  impl Area(Sq) do\n    fn area(v) do match v do Sq(n) -> n end end\n  end\n\
           \  fn cost(n : Int) : Int do n * rate end\n  fn size(n : Int) : Int do area(Sq(n)) end\n  fn step(n : Int) : Int do n end" in
  let swap a b s = Str.global_replace (Str.regexp_string a) b s in
  let v2 = v1 |> swap "rate = 3" "rate = 4" |> swap "Sq(n) -> n end" "Sq(n) -> n * n end" |> swap "step(n : Int) : Int do n end" "step(n : Int) : Int do n + 1 end" in
  let d = fixed "values" v1 v2
      "  fn a(n : Int) : Int do Pack.cost(n) end\n  fn b(n : Int) : Int do Pack.size(n) end\n\
      \  fn c(xs : List(Int)) : List(Int) do List.map(xs, Pack.step) end" in
  expect (impact d)
    [ "Your code still compiles."; "Shop.a -> Pack.cost -> Pack.rate"; "Shop.b -> Pack.size -> Pack.area -> Pack.Area$Sq.area";
      "Shop.c -> Pack.step"; "exit 0" ]

let test_git () =
  let d = fixed "git" "  fn one(n : Int) : Int do n end" "  fn one(n : Int, m : Int) : Int do n + m end"
      ~dep:"pack = { git = \"REPO\", tag = \"v1.0.0\" }\n" "  fn go(n : Int) : Int do Pack.one(n) end" in
  let git = Printf.sprintf "git -C %s/repo -c user.name=t -c user.email=t@example.invalid" d in
  sh "cp -r %s/v1 %s/repo && git init -q %s/repo && %s add . && %s commit -qm one && %s tag v1.0.0" d d d git git git;
  sh "cp %s/v2/forge.toml %s/repo/ && cp %s/v2/lib/pack.march %s/repo/lib/ && %s commit -qam two && %s tag v2.0.0" d d d d git git;
  let f = d ^ "/shop/forge.toml" in
  let text = Str.global_replace (Str.regexp_string "REPO") ("file://" ^ d ^ "/repo") (read f) in
  mk d "shop/forge.toml" text;
  expect (run (d ^ "/shop") "deps") [ "exit 0" ];
  let lock = read (d ^ "/shop/forge.lock") in
  expect (run (d ^ "/shop") "impact pack") [ "--to TAG"; "exit 1" ];
  expect (run (d ^ "/shop") "impact pack --to v9") [ "no tag, branch or commit `v9`"; "exit 1" ];
  expect (run (d ^ "/shop") "--offline impact pack --to v2.0.0") [ "--path DIR"; "exit 1" ];
  expect (run (d ^ "/shop") "impact pack --to v2.0.0") [ "pack 1.0.0 -> 2.0.0"; "Shop.go (lib/shop.march:"; "exit 1" ];
  (* Nothing of the project moved. *)
  Alcotest.(check string) "forge.toml" text (read f);
  Alcotest.(check string) "forge.lock" lock (read (d ^ "/shop/forge.lock"));
  expect (run (d ^ "/shop") "check") [ "exit 0" ]

let test_no_answer () =
  let one = "  fn one(n : Int) : Int do n end" and go = "  fn go(n : Int) : Int do Pack.one(n) end" in
  let d = fixed "refusals" one one go in
  expect (run (d ^ "/shop") "impact other --path ../v2") [ "not a dependency"; "exit 1" ];
  expect (run (d ^ "/shop") "impact pack") [ "path dependency"; "exit 1" ];
  expect (run (d ^ "/shop") "impact pack --path ../shop") [ "holds the package `shop`"; "exit 1" ];
  let d = fixed "broken-now" one one "  fn go(n : Int) : Int do Pack.none(n) end" in
  expect (impact d) [ "does not compile with the installed pack"; "exit 1" ];
  let d = fixed "broken-new" one "  fn one(n : Int) : Int do \"x\" end" go in
  expect (impact d) [ "pack 2.0.0 does not compile here"; "pack.march:2"; "exit 1" ];
  let d = fixed "needs-more" ~deps:"extra = { path = \"../extra\" }\n" one "  fn one(n : Int) : Int do Extra.two(n) end" go in
  expect (impact d) [ "needs extra, which this project does not have installed"; "exit 1" ]

let () =
  Alcotest.run "forge-impact"
    [ ("forge impact",
       [ Alcotest.test_case "generated upgrades match a plain reference and the compiler" `Slow test_generated;
         Alcotest.test_case "types, constructors, fields and inferred types" `Quick test_types;
         Alcotest.test_case "a function that needs one more field of a record" `Quick test_fields;
         Alcotest.test_case "a stronger contract breaks the caller that misses it" `Quick test_contract;
         Alcotest.test_case "comments, docs and layout are no change" `Quick test_quiet;
         Alcotest.test_case "values, impl methods and functions passed on" `Quick test_values;
         Alcotest.test_case "a git dependency, and nothing on disk changes" `Quick test_git;
         Alcotest.test_case "questions without an answer say so" `Quick test_no_answer ]) ]
