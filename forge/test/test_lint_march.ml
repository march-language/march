(* `forge lint` in OCaml (lib/lint/lint.ml, forge/lib/cmd_lint.ml) against the
   forge-march program (forge/march/lint.march, lint_rules.march).

   Both forges run on the same project directories, and what they print, on
   both streams, and the exit status must be the same.  The projects are
   written here (one with every rule in it), generated, and made of March
   files the repository has.  Some expected findings are written out, so a
   rule that both sides lost would show too. *)

let resolve env_var =
  match Sys.getenv_opt env_var with
  | None | Some "" ->
    Printf.eprintf "test_lint_march: %s is not set. The dune rule must pass it (see forge/test/dune).\n" env_var;
    exit 2
  | Some rel -> if Filename.is_relative rel then Filename.concat (Sys.getcwd ()) rel else rel

let forge = lazy (resolve "MARCH_TEST_FORGE_BIN")
let read path = In_channel.with_open_bin path In_channel.input_all
let sh fmt = Printf.ksprintf (fun c -> if Sys.command c <> 0 then Alcotest.failf "failed: %s" c) fmt

(* A directory with the just-built march on PATH, a home, and the projects. *)
let top =
  lazy
    (let t = Filename.temp_dir "forge_lint_march" "" in
     at_exit (fun () -> ignore (Sys.command ("rm -rf " ^ Filename.quote t)));
     sh "mkdir -p %s/bin %s/home %s/old" t t t;
     Unix.symlink (resolve "MARCH_TEST_BIN") (t ^ "/bin/march");
     (* A toolchain from before `march lint-types`. *)
     Out_channel.with_open_bin (t ^ "/old/march") (fun oc ->
         output_string oc "#!/bin/sh\necho \"march: $1: No such file or directory\" >&2\nexit 1\n");
     Unix.chmod (t ^ "/old/march") 0o755;
     t)

let manifest = "[package]\nname = \"p\"\nversion = \"0.1.0\"\n"

let project name files =
  let dir = Filename.concat (Lazy.force top) name in
  sh "rm -rf %s && mkdir -p %s" (Filename.quote dir) (Filename.quote dir);
  List.iter
    (fun (path, text) ->
      let path = Filename.concat dir path in
      sh "mkdir -p %s" (Filename.quote (Filename.dirname path));
      Out_channel.with_open_bin path (fun oc -> output_string oc text))
    (("forge.toml", manifest) :: files);
  dir

(* Start forge in [dir]; the result waits for it. *)
let start ?(env = "") ?(bin = "bin") ~tag dir args =
  let t = Lazy.force top in
  let out = Filename.concat t ("out_" ^ tag) in
  let cmd =
    Printf.sprintf "cd %s && env HOME=%s PATH=%s:$PATH MARCH_STDLIB=%s %s %s %s > %s 2> %s.err" (Filename.quote dir)
      (Filename.quote (t ^ "/home")) (Filename.quote (t ^ "/" ^ bin)) (Filename.quote (resolve "MARCH_TEST_STDLIB_DIR")) env
      (Filename.quote (Lazy.force forge)) args (Filename.quote out) (Filename.quote out)
  in
  let pid = Unix.create_process "sh" [| "sh"; "-c"; cmd |] Unix.stdin Unix.stdout Unix.stderr in
  fun () ->
    match snd (Unix.waitpid [] pid) with
    | Unix.WEXITED n -> (n, read out, read (out ^ ".err"))
    | _ -> Alcotest.failf "forge was killed: %s" cmd

let check_same where (s1, o1, e1) (s2, o2, e2) =
  Alcotest.(check string) (where ^ ": what it prints") o1 o2;
  Alcotest.(check string) (where ^ ": stderr") e1 e2;
  Alcotest.(check int) (where ^ ": exit status") s1 s2

(* Both forges on [dir]; the output both gave. *)
let compare_on ?(args = "lint --all") where dir =
  let ocaml = start ~env:"FORGE_MARCH_BIN=off" ~tag:"ocaml" dir args in
  let march = start ~env:"FORGE_MARCH_TRACE=1" ~tag:"march" dir args in
  let ocaml = ocaml () and status, out, err = march () in
  (* The trace shows that the program ran, and that it answered. *)
  let traces, err = List.partition (String.starts_with ~prefix:"forge: ") (String.split_on_char '\n' err) in
  if not (List.exists (String.starts_with ~prefix:"forge: running ") traces) then
    Alcotest.failf "%s: forge did not run forge-march" where;
  if List.exists (String.starts_with ~prefix:"forge: the toolchain") traces then
    Alcotest.failf "%s: forge-march did not answer" where;
  let march = (status, out, String.concat "\n" err) in
  check_same where ocaml march;
  march

(* ── Every rule ───────────────────────────────────────────────────────── *)

(* The parser refuses a module, a type or a constructor that starts with a
   small letter, so a `'` is the one way to break those rules. *)
let naming = {|mod Bad' do
  type Lower' = LowerCtor' | Fine | Fine'(Int)
  type Alias = Int
  always_linear type Token' = Token'(Int)
  fn camelCase(x : Int) : Int do x end
  pfn _Ok2Go() : Int do 1 end
  fn _fine_2() : Int do 1 end
  mod Inner' do
    fn xMLParse() : Int do 2 end
    type Inner = Inner'
  end
  actor Worker' do
    state { n : Int }
    init { n: 0 }
    on Inc() do { state with n: state.n + 1 } end
  end
end
|}

let style = {|mod Style do
  fn f(x) do x end
  doc "Documented."
  fn g(x : Int) : Int do
    if x == 1 do 1 else if x == 2 do 2 else if x == 3 do 3 else 4 end end end
  end
  fn h(a : Bool, b : Bool) : Bool do
    let p = !(a && b)
    let q = !(a || b)
    let r = !a && !b
    let s = !a || !b
    let t = a == true
    let u = false != b
    let v = (a == true, [b == false])
    p || q || r || s || t || u
  end
  fn nest(x : Int) : Int do f(f(f(x))) end
  fn two(x : Int) : Int do f(f(x)) end
  fn sums(x : Int) : Int do x + x * x - f(x) end
  fn chain(s : String) : String do "a" ++ s ++ "b" ++ s ++ "c" ++ s end
  fn chain2(s : String) : String do "a" ++ f(f(s)) ++ "b" end
  fn chain3(s : String) : String do f("a" ++ (s ++ f(f(f(s))))) end
  fn text(s : String) : String do "a ${s} b ${f(f(f(s)))} c" end
  fn piped(x : Int) : Int do x |> f |> f |> f |> f end
  fn piped2(x : Int) : Int do f(f(f(x))) |> f end
  fn arms(x : Option(Int)) : Int do
    match x do
      Some(1) -> match x do
        Some(y) -> y
        None -> 0
      end
      Some(2) ->
        let a = 1
        let b = 2
        let c = 3
        a + b + c
      Some(3) ->
        let a = 1
        let b = 2
        let c = 3
        let d = 4
        a + b + c + d
      Some(n) when n > 9 -> if n > 10 do 1 else 2 end
      Some(n) ->
        if n > 5 do
          let z = n
          z
        else
          let w = n
          w
        end
      None -> 0
    end
  end
  fn many(0) do 0 end
  fn many(1) do if true do 1 else 2 end end
  fn many(n) when n > 3 do many(n - 1) end
  fn defaulted(x : Int, y : Int \\ 3) : Int do x + y end
  fn cond_(x : Int) : Int do
    match do
      x > 1 -> f(f(f(x)))
      _ -> 2
    end
  end
  fn lambda(xs : List(Int)) : List(Int) do List.map(xs, fn x -> f(f(f(x)))) end
end
|}

let safety = {|mod Safety do
  pfn save(x : Int) : Result(Int, String) do if x > 0 do Ok(x) else Err("no") end end
  pfn inferred(x) do save(x) end
  pfn boom() : Never do panic("x") end
  fn a(x : Int) : Int do
    save(x)
    inferred(x)
    Ok(1)
    let _ = save(x)
    println("hi")
    1
  end
  fn last(x : Int) : Result(Int, String) do
    println("hi")
    save(x)
  end
  fn b() : Int do
    boom()
    println("never")
    2
  end
  fn c() : Int do
    panic("a")
    panic(b())
    3
  end
  fn d(x : Option(Int)) : Int do
    let n = 1
    let (Some(m), _) = (x, 1)
    let (k, _) = (n, 2)
    m + k
  end
  fn e(x : Int) : Result(Int, String) do
    let? y = save(x)
    save(y)
    Ok(y)
  end
  fn g(x : Int) : Int do
    if x > 0 do
      save(x)
      1
    else
      boom()
      2
    end
  end
end
|}

let dead = {|mod Dead do
  pfn never_called() : Int do 1 end
  pfn itself(n : Int) : Int do itself(n) end
  pfn ping(n : Int) : Int do pong(n) end
  pfn pong(n : Int) : Int do ping(n) end
  pfn chained(n : Int) : Int do deeper(n) end
  pfn deeper(n : Int) : Int do n end
  pfn as_value(n : Int) : Int do n end
  pfn in_pipe(n : Int) : Int do n end
  pfn in_guard(n : Int) : Bool do n > 0 end
  pfn in_arm_guard(n : Int) : Bool do n > 0 end
  pfn in_default() : Int do 4 end
  pfn by_path(n : Int) : Int do n end
  pfn in_test() : Bool do true end
  pfn in_setup() : Int do 1 end
  pfn in_let() : Int do 5 end
  pfn in_init() : Int do 0 end
  pfn in_handler(n : Int) : Int do n end
  pfn in_text() : String do "t" end
  let top = in_let()
  fn f(n : Int, d : Int \\ in_default()) : Int do n |> in_pipe |> chained end
  fn g(n : Int) : Int when in_guard(n) do List.length(List.map([n], as_value)) end
  fn h(n : Int) : Int do
    match n do
      x when in_arm_guard(x) -> Dead.by_path(x)
      _ -> 0
    end
  end
  fn i() : String do "x ${in_text()}" end
  mod Nested do
    pfn helper(x : Int) : Int do x end
    pfn unused_inside(x : Int) : Int do x end
    fn api(x : Int) : Int do helper(x) end
  end
  type CounterMsg = Inc
  actor Counter do
    state { n : Int }
    init { n: in_init() }
    on Inc() do { state with n: in_handler(state.n) } end
  end
  setup do in_setup() end
  describe "group" do
    test "t" do assert(in_test()) end
  end
end
|}

let actors = {|mod Actors do
  actor Worker do
    state { n : Int }
    init { n: 0 }
    on Inc() do { state with n: state.n + 1 } end
    on Start() do
      spawn(Helper)
      state
    end
    on Big(x : Int) do
      match x do
        1 -> state
        _ -> { state with n: x }
      end
    end
  end
  type HelperMsg = A | B
  fn between() : Int do 1 end
  fn between2() : Int do 1 end
  actor Helper do
    state { n : Int }
    init { n: 0 }
    on A() do state end
    on B() do state end
  end
  actor FourAway do
    state { n : Int }
    init { n: 0 }
    on A() do state end
    on B() do state end
  end
  actor Alone do
    state { n : Int }
    init { n: 0 }
    on A() do state end
  end
  actor Far do
    state { n : Int }
    init { n: 0 }
    on A() do state end
    on B() do state end
  end
end
|}

let broken =
  [ ("lib/broken.march", "mod Broken do\n  fn f(x) do x +\nend\n"); ("lib/stuck.march", "mod S do\n  fn f() do 1 ) 2 end\nend\n");
    ("lib/string.march", "mod T do\n  fn f() do \"abc end\nend\n"); ("lib/empty.march", ""); ("lib/semi.march", "mod U do\n  fn f() do 1; 2 end\nend\n") ]

let all_rules =
  [ ("lib/naming.march", naming); ("lib/style.march", style); ("lib/sub/safety.march", safety); ("lib/dead.march", dead);
    ("lib/a.march", actors); ("lib/a/actors.march", actors);
    (* The same panics where they are allowed. *)
    ("test/safety.march", safety); ("lib/x_test.march", safety); ("lib/main.march", safety); ("lib/tests/p.march", safety);
    ("lib/notes.txt", "not March\n"); ("other/skipped.march", naming) ]
  @ broken

let configs =
  [ ("no configuration", None);
    ( "every kind of value",
      Some
        "[rules]\n\"naming/snake-case-functions\" = \"error\"\n\"style/prefer-pipe\" = \"warning\"\n\"dead-code/unused-private-fn\" = \"off\"\n\
         \"safety/discard-result\" = \"hint\"\n\"actors/no-spawn-in-handler\" = \"loud\"\n\"style/de-morgan\" = true\n\"made/up\" = \"error\"\n\
         \"style/prefer-match\" = 3\n\"naming/pascal-case-types\" = \"off\"\n\"naming/pascal-case-types\" = \"hint\"\n" );
    ("the rules that need types are off", Some "[rules]\n\"safety/discard-result\" = \"off\"\n\"dead-code/unreachable-after-diverge\" = \"off\"\n");
    ("another section only", Some "[lint]\n\"style/prefer-pipe\" = \"error\"\n");
    ("not TOML", Some "[rules]\n\"style/prefer-pipe\" = \n") ]

let contains text part =
  let n = String.length part in
  let rec go i = i + n <= String.length text && (String.sub text i n = part || go (i + 1)) in
  go 0

let test_every_rule () =
  let dir = project "rules" all_rules in
  let _, out, _ = compare_on "every rule" dir in
  List.iter
    (fun (rule, _) ->
      (* The parser refuses what these two look for: a state field without a
         type, and `let Some(x) = e`. *)
      if not (List.mem rule [ "actors/annotate-state-fields"; "safety/partial-let-pattern" ]) && not (contains out ("[" ^ rule ^ "]")) then Alcotest.failf "no finding of %s" rule)
    March_lint.Lint.default_rules;
  let line path n rest = Printf.sprintf "%s/%s:%d:%s" dir path n rest in
  List.iter
    (fun expected -> if not (contains out expected) then Alcotest.failf "missing: %s\nin:\n%s" expected out)
    [ line "lib/naming.march" 5 "5: warning [naming/snake-case-functions] function `camelCase` should be snake_case; rename to `camel_case`";
      line "lib/style.march" 19 "28: hint [style/prefer-pipe]"; line "lib/sub/safety.march" 6 "4: warning [safety/discard-result]";
      line "lib/sub/safety.march" 7 "4: warning [safety/discard-result]";
      line "lib/sub/safety.march" 19 "4: warning [dead-code/unreachable-after-diverge]";
      line "lib/stuck.march" 1 "0: error [parse/error]" ];
  (* Exactly these private functions are never called: not one used through a
     guard, a default argument, a qualified name or a nested module. *)
  let unused =
    List.filter_map
      (fun l ->
        if contains l "dead.march" && contains l "is never called" then
          match String.split_on_char '`' l with _ :: name :: _ -> Some name | _ -> None
        else None)
      (String.split_on_char '\n' out)
  in
  Alcotest.(check (list string)) "unused private functions" [ "never_called"; "itself"; "ping"; "pong"; "unused_inside" ] unused;
  List.iter
    (fun path -> if contains out (path ^ ":4:26: warning [safety/no-panic-in-lib]") then Alcotest.failf "a panic was reported in %s" path)
    [ "test/safety.march"; "lib/x_test.march"; "lib/main.march"; "lib/tests/p.march" ]

let test_configurations () =
  let files = List.filter (fun (p, _) -> not (List.mem_assoc p broken)) all_rules in
  let statuses =
    List.concat_map
      (fun (name, config) ->
        let dir = project "config" (files @ match config with Some c -> [ (".march-lint.toml", c) ] | None -> []) in
        List.map
          (fun args ->
            let status, _, _ = compare_on ~args (Printf.sprintf "%s, `forge %s`" name args) dir in
            status)
          (if config = None then [ "lint"; "lint --strict"; "lint --all"; "lint --strict --all" ] else [ "lint"; "lint --strict --all" ]))
      configs
  in
  if not (List.mem 0 statuses && List.mem 1 statuses) then Alcotest.fail "every run ended with the same status"

let test_projects () =
  let same ?args name files = ignore (compare_on ?args name (project "small" files)) in
  same "no files" [];
  same "no lib, tests only" [ ("test/a.march", "mod A do\n  fn f() do 1 end\nend\n") ];
  same "no issues" ~args:"lint" [ ("lib/a.march", "mod A do\n  fn f() do 1 end\nend\n") ];
  same "an unknown manifest key" [ ("forge.toml", manifest ^ "nmae = \"x\"\n"); ("lib/a.march", naming) ];
  let dir = project "links" [ ("lib/a.march", naming); ("lib/sub/b.march", style) ] in
  Unix.symlink "/nonexistent.march" (dir ^ "/lib/dangling.march");
  Unix.symlink ".." (dir ^ "/lib/sub/up");
  Unix.symlink "sub" (dir ^ "/lib/twice");
  Unix.mkdir (dir ^ "/lib/dir.march") 0o755;
  ignore (compare_on "links that dangle, go back up and name a directory twice" dir);
  ignore (compare_on "from a directory inside" (dir ^ "/lib/sub"));
  let ws = project "ws" [] in
  Out_channel.with_open_bin (ws ^ "/forge.toml") (fun oc -> output_string oc "[workspace]\nmembers = [\"one\", \"two\"]\n");
  List.iter
    (fun (m, text) ->
      sh "mkdir -p %s/%s/lib" ws m;
      Out_channel.with_open_bin (Printf.sprintf "%s/%s/forge.toml" ws m) (fun oc -> output_string oc manifest);
      Out_channel.with_open_bin (Printf.sprintf "%s/%s/lib/a.march" ws m) (fun oc -> output_string oc text))
    [ ("one", naming); ("two", "mod A do\n  fn f() do 1 end\nend\n") ];
  ignore (compare_on ~args:"lint --strict" "a workspace" ws);
  ignore (compare_on ~args:"lint --strict -p two" "one member" ws)

(* A toolchain without `march lint-types`: forge runs its own rules, says
   nothing about it, and gives the same report. *)
let test_old_toolchain () =
  let dir = project "old_toolchain" all_rules in
  let expected = start ~env:"FORGE_MARCH_BIN=off" ~tag:"expected" dir "lint --all" in
  let got = start ~bin:"old" ~tag:"old" dir "lint --all" in
  check_same "an old toolchain" (expected ()) (got ())

(* March files of the repository, among them one for each error the compiler
   reports.  All of the repository's files take minutes; they were compared by
   hand when the command moved. *)
let test_repository () =
  let root = resolve "MARCH_TEST_ROOT" in
  let dir = project "repo" [] in
  sh "mkdir -p %s/lib && cp -L %s/stdlib/[i-z]*.march %s/test/errors/*_1.march %s/lib/ && chmod -R u+w %s/lib" dir (Filename.dirname (resolve "MARCH_TEST_STDLIB_DIR")) root dir dir;
  let _, out, _ = compare_on "the repository's files" dir in
  let n = List.length (String.split_on_char '\n' out) in
  if n < 1500 then Alcotest.failf "only %d lines of findings were compared" n

let () =
  Alcotest.run "forge lint in March"
    [ ( "lint",
        [ Alcotest.test_case "every rule gives the same findings, and the expected ones" `Slow test_every_rule;
          Alcotest.test_case "configurations and options" `Slow test_configurations;
          Alcotest.test_case "project shapes" `Slow test_projects;
          Alcotest.test_case "a toolchain without `march lint-types`" `Slow test_old_toolchain;
          Alcotest.test_case "the repository's own files" `Slow test_repository ] ) ]
