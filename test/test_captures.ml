(* ocap phase 8a (specs/plans/2026-11-24-ocap-p8a-capture-sets-plan.md, Tasks
   2 to 5): capture inference, through `march --dump-captures`.

   Each case writes a program, runs the real compiler on it and reads the
   report: one line per function value (`L:C  lambda in `f`  needs S`), one
   per binding that holds a set (`L:C  let x : T`), one per function
   (`fn f : T`).  Positions are found from a needle in the source, so a case
   names the code it is about. *)

let exe_dir = Filename.dirname Sys.executable_name
let compiler_exe = Filename.concat exe_dir "../bin/main.exe"

let work_dir =
  lazy
    (let d = Filename.temp_file "march_captures" "" in
     Sys.remove d;
     Sys.mkdir d 0o755;
     Sys.mkdir (Filename.concat d "home") 0o755;
     d)

let counter = ref 0

(* The report for [src] (the body of a module), and the source as written. *)
let dump ?(needs = "IO") ?(flags = "") (body : string) : string * string list =
  let d = Lazy.force work_dir in
  incr counter;
  let src = Printf.sprintf "mod T%d do\n  needs %s\n%s\nend\n" !counter needs body in
  let file = Filename.concat d (Printf.sprintf "t%d.march" !counter) in
  Out_channel.with_open_bin file (fun oc -> output_string oc src);
  let out = file ^ ".out" in
  let rc =
    Sys.command
      (Printf.sprintf "cd %s && HOME=%s %s --dump-captures %s %s > %s 2>&1" (Filename.quote d)
         (Filename.quote (Filename.concat d "home")) (Filename.quote compiler_exe) flags (Filename.quote file)
         (Filename.quote out))
  in
  let text = In_channel.with_open_bin out In_channel.input_all in
  if rc <> 0 then Alcotest.failf "the program was rejected (exit %d):\n%s\n-- source --\n%s" rc text src;
  (src, String.split_on_char '\n' text)

(* Run the compiler with [flags] on [body] (a module body); exit code and output. *)
let march ?(needs = "IO") ?(flags = "--check") ?(env = "") (body : string) : int * string =
  let d = Lazy.force work_dir in
  incr counter;
  let src = Printf.sprintf "mod T%d do\n  needs %s\n%s\nend\n" !counter needs body in
  let file = Filename.concat d (Printf.sprintf "t%d.march" !counter) in
  Out_channel.with_open_bin file (fun oc -> output_string oc src);
  let out = file ^ ".out" in
  let rc =
    Sys.command
      (Printf.sprintf "cd %s && HOME=%s %s %s %s %s > %s 2>&1" (Filename.quote d)
         (Filename.quote (Filename.concat d "home")) env (Filename.quote compiler_exe) flags (Filename.quote file)
         (Filename.quote out))
  in
  (rc, In_channel.with_open_bin out In_channel.input_all)

(* "L:C" of the first occurrence of [needle] in [src], as the report prints
   it (1-based line, 0-based column). *)
let pos_of (src : string) (needle : string) : string =
  let n = String.length needle in
  let rec find i =
    if i + n > String.length src then Alcotest.failf "needle %S is not in the source" needle
    else if String.sub src i n = needle then i
    else find (i + 1)
  in
  let off = find 0 in
  let line = ref 1 and col = ref 0 in
  String.iteri (fun i ch -> if i < off then if ch = '\n' then (incr line; col := 0) else incr col) src;
  Printf.sprintf "%d:%d" !line !col

let starts_with ~prefix s = String.length s >= String.length prefix && String.sub s 0 (String.length prefix) = prefix

let after (line : string) (marker : string) : string option =
  let n = String.length marker in
  let rec go i =
    if i + n > String.length line then None
    else if String.sub line i n = marker then Some (String.sub line (i + n) (String.length line - i - n))
    else go (i + 1)
  in
  go 0

(* The set of the function value that starts at [needle]: "" for one that
   captures nothing. *)
let set_at ((src, lines) : string * string list) (needle : string) : string =
  let p = pos_of src needle ^ " " in
  match
    List.find_opt
      (fun l -> starts_with ~prefix:p l && after l " let " = None)
      lines
  with
  | None -> Alcotest.failf "no function value at %s (%S) in:\n%s" p needle (String.concat "\n" lines)
  | Some l -> (
    match after l "  needs " with
    | Some s -> s
    | None -> if after l "captures nothing" <> None then "" else Alcotest.failf "unreadable line %S" l)

(* The annotated type of the binding [name]. *)
let let_ty ((_, lines) : string * string list) (name : string) : string =
  match List.find_map (fun l -> after l (Printf.sprintf " let %s : " name)) lines with
  | Some t -> t
  | None -> "<plain>"

let fn_ty ((_, lines) : string * string list) (name : string) : string =
  match List.find_map (fun l -> if starts_with ~prefix:(Printf.sprintf "fn %s : " name) l then after l " : " else None) lines with
  | Some t -> t
  | None -> Alcotest.failf "no `fn %s` line in:\n%s" name (String.concat "\n" lines)

let reason_of ((src, lines) : string * string list) (needle : string) : string =
  let p = pos_of src needle ^ " " in
  let rec go = function
    | l :: rest when starts_with ~prefix:p l && after l " let " = None ->
      String.concat "\n" (List.filter (fun x -> starts_with ~prefix:"         " x)
        (let rec take = function x :: xs when starts_with ~prefix:"         " x -> x :: take xs | _ -> [] in take rest))
    | _ :: rest -> go rest
    | [] -> ""
  in
  go lines

let str = Alcotest.(check string)
let contains hay needle = after hay needle <> None

(* ── lambdas (Task 3) ───────────────────────────────────────────────────── *)

let test_lam_pure () =
  let r = dump "  fn main() do\n    let f = fn x -> x + 1\n    f(1)\n  end" in
  str "captures nothing" "" (set_at r "fn x ->");
  str "no annotation on the binding" "<plain>" (let_ty r "f")

let test_lam_own_op () =
  let r = dump "  fn main() do\n    let f = fn s -> println(s)\n    f(\"a\")\n  end" in
  str "kind" "IO.Console" (set_at r "fn s ->");
  Alcotest.(check bool) "reason names the call" true (contains (reason_of r "fn s ->") "calls `println`")

let test_lam_literal_and_computed_path () =
  let r =
    dump
      "  fn main() do\n    let a = fn () -> File.read(\"/srv/data/a.txt\")\n    let b = fn p -> File.read(p)\n    (a, b)\n  end"
  in
  str "literal path" "IO.FileRead(\"/srv/data/a.txt\")" (set_at r "fn () ->");
  str "computed path" "IO.FileRead" (set_at r "fn p ->")

let test_lam_captures_closure () =
  let r =
    dump
      "  fn main() do\n    let g = fn s -> println(s)\n    let w = fn x -> g(x)\n    let u = fn () -> g\n    (w, u)\n  end"
  in
  str "calls what it captured" "IO.Console" (set_at r "fn x ->");
  str "captured but not called" "IO.Console" (set_at r "fn () ->");
  Alcotest.(check bool) "reason" true (contains (reason_of r "fn () ->") "captures `g`")

let test_lam_creates_closure () =
  let r = dump "  fn main() do\n    let mk = fn () -> fn s -> println(s)\n    mk\n  end" in
  str "inner" "IO.Console" (set_at r "fn s ->");
  str "outer" "IO.Console" (set_at r "fn () ->")

let test_lam_calls_param () =
  let r = dump "  fn main() do\n    let hof = fn f -> f()\n    hof\n  end" in
  str "set is the parameter's variable" "c1" (set_at r "fn f ->");
  Alcotest.(check bool) "type" true (contains (let_ty r "hof") "needs c1) -> ");
  Alcotest.(check bool) "reason" true (contains (reason_of r "fn f ->") "calls `f`")

let test_local_let_no_generalise () =
  let r =
    dump
      "  fn main() do\n    let run = fn f -> f(1)\n    let a = run(fn x -> Authority.ignore(println(int_to_string(x))))\n    let b = run(fn y -> ())\n    (a, b)\n  end"
  in
  (* One local value has one set: the union of its uses' (design §5). *)
  str "the local's set" "IO.Console" (set_at r "fn f ->")

let test_data_build_and_read () =
  let r =
    dump
      "  type Client = Client(String -> Result((), CapError))\n  type Job = { name : String, run : () -> Result((), CapError) }\n  fn main() do\n    let c = Client(fn s -> println(s))\n    let j = { name: \"a\", run: fn -> println(\"x\") }\n    let run = j.run\n    (c, run)\n  end"
  in
  Alcotest.(check bool) "the value's type carries the set" true (contains (let_ty r "c") "Client needs IO.Console");
  Alcotest.(check bool) "a field read carries it" true (contains (let_ty r "run") "needs IO.Console")

let test_data_pattern () =
  let r =
    dump
      "  type Client = Client(String -> Result((), CapError))\n  type Pair = Pair(Client, Int)\n  fn main() do\n    let c = Client(fn s -> println(s))\n    let f1 = match c do Client(f) -> f end\n    let f2 = match (c, 1) do (Client(g), _) -> g end\n    let f3 = match Pair(c, 2) do Pair(Client(h), _) -> h end\n    let f4 = match c do Client(_) as whole -> whole end\n    (f1, f2, f3, f4)\n  end"
  in
  List.iter
    (fun n -> Alcotest.(check bool) n true (contains (let_ty r n) "needs IO.Console"))
    [ "f1"; "f2"; "f3"; "f4" ]

let test_data_list_option () =
  let r =
    dump
      "  type Client = Client(String -> Result((), CapError))\n  fn main() do\n    let g = fn s -> println(s)\n    let h = fn s -> File.read(s)\n    let l = [g]\n    let o = Some(Client(g))\n    (l, o, h)\n  end"
  in
  Alcotest.(check bool) "list element type" true (contains (let_ty r "l") "List(");
  Alcotest.(check bool) "list element set" true (contains (let_ty r "l") "needs IO.Console)");
  Alcotest.(check bool) "option of a client" true (contains (let_ty r "o") "Client needs IO.Console)")

let test_branch_union () =
  let r =
    dump
      "  fn pick(b : Bool) do\n    let f = if b do fn s -> Authority.ignore(println(s)) else fn s -> Authority.ignore(File.read(s)) end\n    f\n  end\n  fn main() do pick(true) end"
  in
  Alcotest.(check bool) "union of the branches" true (contains (let_ty r "f") "needs IO.Console, IO.FileRead")

let test_local_fn_site () =
  let r = dump "  fn main() do\n    fn go(n : Int) : Result((), CapError) do println(int_to_string(n)) end\n    go(1)\n  end" in
  str "a local fn is a function value" "IO.Console" (set_at r "go(n")

(* ── named functions (Task 4) ───────────────────────────────────────────── *)

let test_named_as_value () =
  let r = dump "  fn main() do\n    List.map([\"a\"], File.read)\n  end" in
  str "its reach" "IO.FileRead" (set_at r "File.read)")

let test_named_clause_narrows_value () =
  let r =
    dump
      "  fn f(p : String) needs IO.FileRead(\"/srv/\") do File.read(p) end\n  fn main() do\n    let v = f\n    v\n  end"
  in
  str "narrowed by its clause" "IO.FileRead(\"/srv/\")" (set_at r "f\n    v")

let test_hof_polymorphic () =
  let r =
    dump
      "  pfn apply(f, x) do f(x) end\n  fn main() do\n    let a = fn u -> apply(fn s -> println(s), u)\n    let b = fn u -> apply(fn n -> n + 1, u)\n    (a, b)\n  end"
  in
  str "apply's type" "(a -> b needs c1, a) -> b needs c1" (fn_ty r "apply");
  str "with a printing closure" "IO.Console" (set_at r "fn u -> apply(fn s");
  str "with a pure closure" "" (set_at r "fn u -> apply(fn n")

let test_returns_capturing_value () =
  let r =
    dump
      "  type Client = Client(String -> Result(String, String))\n  fn new() do\n    Client(fn city ->\n      match HttpClient.get(HttpClient.new_client(), \"https://api.weather.com/v1/\" ++ city) do\n        Ok(_) -> Ok(\"sunny\")\n        Err(_) -> Err(\"no\")\n      end)\n  end\n  fn main() do\n    let c = new()\n    let d = restrict IO.NetConnect(\"api.weather.com\", methods(get)) do new() end\n    (c, d)\n  end"
  in
  Alcotest.(check bool) "the function's result type" true
    (contains (fn_ty r "new") "Client needs IO.NetConnect(\"api.weather.com/v1/\"))");
  Alcotest.(check bool) "the value" true (contains (let_ty r "c") "Client needs IO.NetConnect(\"api.weather.com/v1/\")");
  (* Design §6.2: a value a call returns is not narrowed at the call site. *)
  str "same type inside a restrict" (let_ty r "c") (let_ty r "d")

let test_launder () =
  let r =
    dump
      "  pfn id(x) do x end\n  fn main() do\n    let g = fn s -> println(s)\n    let a = id(g)\n    let b = g |> id\n    let c = Option.map(Some(g), fn f -> f)\n    let d = List.head([g])\n    let p = (g, 1)\n    let m = match p do (f, _) -> id(f) end\n    (a, b, c, d, m)\n  end"
  in
  List.iter
    (fun n -> Alcotest.(check bool) n true (contains (let_ty r n) "needs IO.Console"))
    [ "a"; "b"; "c"; "d"; "m" ]

let test_recursion () =
  let t0 = Unix.gettimeofday () in
  let r =
    dump
      "  pfn each(xs, f) do\n    match xs do\n      Nil -> ()\n      Cons(h, t) ->\n        f(h)\n        each(t, f)\n    end\n  end\n  mod A do\n    fn ping(n, f) do if n == 0 do f() else T_B.pong(n - 1, f) end end\n  end\n  mod T_B do\n    fn pong(n, f) do A.ping(n, f) end\n  end\n  fn main() do\n    let g = fn s -> println(s)\n    let w = fn () -> each([\"a\"], g)\n    fn go(n : Int) : Result((), CapError) do if n == 0 do g(\"x\") else go(n - 1) end end\n    let v = fn () -> A.ping(3, fn () -> g(\"y\"))\n    (w, go, v)\n  end"
  in
  str "a self-recursive higher-order function" "IO.Console" (set_at r "fn () -> each");
  str "a local recursive fn that captures" "IO.Console" (set_at r "go(n : Int)");
  str "mutual recursion across modules" "IO.Console" (set_at r "fn () -> A.ping");
  Alcotest.(check bool) "terminates quickly" true (Unix.gettimeofday () -. t0 < 20.0)

let test_iface_union () =
  let r =
    dump
      "  type Loud = Loud(Int)\n  interface Speak(a) do\n    fn speak : a -> Result((), CapError)\n  end\n  impl Speak(Loud) do\n    fn speak(x) do println(\"loud\") end\n  end\n  fn main() do\n    let f = fn v -> speak(v)\n    f(Loud(1))\n  end"
  in
  str "any impl may run" "IO.Console" (set_at r "fn v ->")

let test_toplevel_let_closure () =
  let r = dump "  let h = fn s -> println(s)\n  fn main() do\n    let w = fn () -> h(\"a\")\n    w\n  end" in
  str "the module-level closure" "IO.Console" (set_at r "fn s ->");
  str "a closure that calls it" "IO.Console" (set_at r "fn () ->")

let test_vault_invariant () =
  let r =
    dump
      "  fn main() do\n    let v = Authority.must(Vault.new(\"capt_t\"))\n    let g = fn s -> Authority.ignore(println(s))\n    let h = fn s -> Authority.ignore(File.read(s))\n    Vault.set(v, \"a\", g)\n    Vault.set(v, \"b\", h)\n    let back = Vault.get(v, \"a\")\n    back\n  end"
  in
  Alcotest.(check bool) "what is read back has every stored closure's set" true
    (contains (let_ty r "back") "Option((String -> () needs IO.Console, IO.FileRead))");
  let lookup =
    dump
      "  fn lookup() do\n    let existing : Vault(String -> Unit) = Authority.must(Vault.open(\"capt_existing\"))\n    let found = Vault.get(existing, \"a\")\n    found\n  end"
  in
  Alcotest.(check bool) "a named open may return closures with unknown captures" true
    (contains (let_ty lookup "found") "String -> () needs ?");
  (* The stdlib's own opens too.  User code may not name them (the report is
     printed all the same), so the exit code is not checked. *)
  List.iter
    (fun (call, unwrap) ->
       let _, out =
         march ~flags:"--dump-captures"
           (Printf.sprintf
              "  fn lookup() do\n    let existing : Vault(String -> Unit) = %s\n    let found = Vault.get(existing, \"a\")\n    found\n  end\n  fn main() do () end"
              (if unwrap then Printf.sprintf "Option.unwrap(Authority.must(%s(\"t\")))" call
               else Printf.sprintf "Authority.must(%s(\"t\"))" call))
       in
       Alcotest.(check bool) (call ^ " may return closures with unknown captures") true
         (contains (let_ty ("", String.split_on_char '\n' out) "found") "String -> () needs ?"))
    [ ("Vault.reserved_open", false); ("Vault.reserved_whereis", true) ]

let test_toplevel_restrict_not_narrowed () =
  (* Found by the soundness oracle (restrict_module_level_closure_captures_nothing):
     a module-level closure captures nothing at run time, so a module-level
     restrict around it bounds nothing. *)
  let r =
    dump
      "  let top = restrict IO.FileRead(\"/srv/\") do\n    fn p -> File.read(p)\n  end\n  let made_later = fn () -> restrict IO.FileRead(\"/srv/\") do fn q -> File.read(q) end\n  fn main() do (top, made_later) end"
  in
  str "made by module-level code" "IO.FileRead" (set_at r "fn p ->");
  str "made when a module-level closure runs" "IO.FileRead(\"/srv/\")" (set_at r "fn q ->")

let test_authority_check_kinds () =
  let r =
    dump
      "  pfn probe(kind : String, target : String) do Authority.check(kind, target) end\n  pfn pick() do \"IO.\" ++ \"Clock\" end\n  fn main() do\n    let lit = fn () -> Authority.check(\"IO.FileRead\", \"/srv/x\")\n    let through = fn () -> probe(\"IO.Console\", \"\")\n    let computed = fn () -> Authority.check(pick(), \"\")\n    (lit, through, computed)\n  end"
  in
  str "a literal kind" "IO.FileRead" (set_at r "fn () -> Authority.check(\"IO.FileRead");
  (* A helper that passes its parameter on as the kind: its callers name it. *)
  str "a kind named by the caller" "IO.Console" (set_at r "fn () -> probe");
  str "a computed kind is not tracked" "?" (set_at r "fn () -> Authority.check(pick");
  let _, lines = r in
  Alcotest.(check bool) "the report says where and why" true
    (List.exists (fun l -> contains l "not tracked: an authority check of a computed kind") lines);
  Alcotest.(check bool) "and counts it" true (List.exists (fun l -> contains l "3 function values, 1 not tracked") lines)

let test_unmodelled_is_unknown_not_smaller () =
  (* A function value read back from a table opened by name: nothing the
     pass can see put it there, so it may do anything. *)
  let r =
    dump
      "  fn main() do\n    let t = Authority.must(Vault.open(\"capt_unknown\"))\n    let stored = Vault.get(t, \"k\")\n    let call = fn () ->\n      match stored do\n        Some(f) -> f(\"x\")\n        None -> ()\n      end\n    call\n  end"
  in
  str "the closure that calls it" "?" (set_at r "fn () ->")

(* ── found by the whole-branch review: each was an inferred set too small ── *)

let test_review_local_fn_recursion () =
  let r =
    dump
      "  fn mk() do fn x -> println(\"hi\") end\n  fn run(n : Int) do\n    fn go(f, k : Int) do\n      if k == 0 do f(1) else go(mk(), k - 1) end\n    end\n    let quiet = fn x -> Ok(())\n    let r = fn () -> go(quiet, n)\n    r\n  end\n  fn main() do run(1) end"
  in
  (* `go` calls itself with a printing closure: whoever calls `go` may print. *)
  str "the closure that starts the recursion" "IO.Console" (set_at r "fn () -> go")

let test_review_mutual_types () =
  let r =
    dump
      "  type A = A(B, Int -> Int)\n  type B = B(A) | BEnd\n  fn aaa(a : A needs c) needs c do\n    match a do\n      A(_, f) -> f(1)\n    end\n  end\n  fn zrunb(b : B needs c) needs c do\n    match b do\n      B(A(_, f)) -> f(1)\n      BEnd -> 0\n    end\n  end\n  fn main() do\n    let w = fn x -> match println(\"x\") do _ -> 1 end\n    let b = B(A(BEnd, w))\n    let r = fn () -> zrunb(b)\n    (r, aaa)\n  end"
  in
  str "through the second of two mutually recursive types" "IO.Console" (set_at r "fn () -> zrunb")

let test_review_or_pattern () =
  let r =
    dump
      "  fn pick(t : (Int -> Int, Int -> Int) needs c, k : Int) needs c do\n    match (t, k) do\n      ((f, _), 0) | ((_, f), 1) -> f(1)\n      _ -> 0\n    end\n  end\n  fn mkpair() do (fn x -> x, fn x -> match println(\"x\") do _ -> 1 end) end\n  fn main() do\n    let r = fn () -> pick(mkpair(), 1)\n    r\n  end"
  in
  str "the binder of the second alternative" "IO.Console" (set_at r "fn () -> pick")

let test_review_same_named_types () =
  let r =
    dump
      "  mod M2 do\n    needs IO.Console\n    type T = A(Int -> Int)\n    fn run(t : T needs c) needs c do\n      match t do\n        A(f) -> f(1)\n      end\n    end\n    fn mkp(u : Int) do\n      let l = fn (x : Int) -> match println(\"x\") do _ -> u + x end\n      A(l)\n    end\n  end\n  mod M3 do\n    type T = A(Int)\n    fn m3() do A(2) end\n  end\n  fn main() do\n    let r = fn () -> M2.run(M2.mkp(1))\n    (r, M3.m3())\n  end"
  in
  str "a constructor shared by two types of one name" "IO.Console" (set_at r "fn () -> M2.run")

let test_review_logger_dispatch () =
  (* A callback registered with the logger runs inside whoever logs: the
     pass cannot see which, so the logging closure is not tracked. *)
  let r = dump "  fn main() do\n    let r = fn () -> Logger.info(\"hello\")\n    r\n  end" in
  str "a closure that logs" "?" (set_at r "fn () -> Logger.info")

(* ── static authority (Task 5) ──────────────────────────────────────────── *)

let test_restrict () =
  let r =
    dump
      "  fn main() do\n    let outside = fn s -> println(s)\n    let a = restrict IO.FileRead(\"/srv/data/\") do fn p -> File.read(p) end\n    let b = restrict IO.FileSystem(\"/srv/\") do fn q -> File.read(q) end\n    let sc = IO.FileRead(\"/srv/\" ++ \"x/\")\n    let c = match sc do\n      Ok(sv) -> restrict sv do fn z -> File.read(z) end\n      Err(_) -> fn z -> File.read(z)\n    end\n    let d = restrict IO.FileRead(\"/srv/data/\"), IO.Console do fn m -> outside(m) end\n    let e = restrict IO.FileRead(\"/srv/data/\") do\n      restrict IO.FileRead(\"/srv/data/in/\") do fn n -> File.read(n) end\n    end\n    (a, b, c, d, e)\n  end"
  in
  str "created inside a literal restrict" "IO.FileRead(\"/srv/data/\")" (set_at r "fn p ->");
  str "an ancestor kind's scope" "IO.FileRead(\"/srv/\")" (set_at r "fn q ->");
  str "a computed restrict narrows nothing" "IO.FileRead" (set_at r "fn z -> File.read(z) end\n      Err");
  (* The closure made outside keeps its authority (parent design §5). *)
  str "an outside closure's set arrives whole" "IO.Console" (set_at r "fn m ->");
  str "nested restricts: the innermost" "IO.FileRead(\"/srv/data/in/\")" (set_at r "fn n ->")

let test_clause_narrows_lambda () =
  let r =
    dump
      "  fn f() needs IO.FileRead(\"/srv/\") do\n    let l = fn p -> File.read(p)\n    l\n  end\n  fn main() do f() end"
  in
  str "narrowed by the enclosing clause" "IO.FileRead(\"/srv/\")" (set_at r "fn p ->")

let test_restrict_named_value () =
  let r =
    dump
      "  pfn reader(p) do File.read(p) end\n  fn main() do\n    let v = restrict IO.FileRead(\"/srv/\") do reader end\n    v\n  end"
  in
  str "a named function as a value, inside a restrict" "IO.FileRead(\"/srv/\")" (set_at r "reader end")

let test_spawn_charged () =
  let r =
    dump
      "  actor Logger do\n    state { n : Int }\n    init { n: 0 }\n    on Log(s) do\n      println(s)\n      { state with n: state.n + 1 }\n    end\n  end\n  fn main() do\n    let mk = fn () -> spawn(Logger)\n    let t = fn () -> Task.async(fn () -> println(\"t\"))\n    (mk, t)\n  end"
  in
  str "spawning an actor" "IO.Console" (set_at r "fn () -> spawn");
  Alcotest.(check bool) "spawning a task" true (contains (set_at r "fn () -> Task.async") "IO.Console");
  (* The task holds the function it runs (design §9.2). *)
  Alcotest.(check bool) "the task value carries the set" true (contains (let_ty r "t") "Result((Task(Result((), CapError)) needs IO.Console), CapError)")

(* ocap phase 7: inside a `mock` body an operation may run a handler function
   instead, and a closure created there keeps the mock.  The pass does not
   model the dispatch, so such a closure is "not tracked", never a set that
   leaves the handler out. *)
let test_mock_not_tracked () =
  let r =
    dump ~flags:"--test"
      "  fn main() do\n    mock IO.Console with { print_line: Some(fn s -> Authority.ignore(IO.write(s))) } do\n      let g = fn x -> x + 1\n      g(1)\n    end\n  end"
  in
  str "created inside the mock" "?" (set_at r "fn x ->")

(* ── ocap phase 8b (specs/plans/2026-11-25-ocap-p8b-scoped-escape-plan.md) ── *)

let test_scoped_parses () =
  let rc, out =
    march
      "  fn w(p : String, f : scoped File.Handle -> a) : Result(Result(a, File.FileError), CapError) do\n\
      \    File.with_open(p, f)\n\
      \  end\n\
      \  fn main() do\n\
      \    let _ = w(\"x\", fn h -> File.read_line(h))\n\
      \    ()\n\
      \  end"
  in
  Alcotest.(check int) ("checks clean:\n" ^ out) 0 rc;
  Alcotest.(check bool) "no warning about the marker" false (contains out "scoped")

(* Phase 8c: capture sets written in types, and capture variables in a
   function's clause. *)
let signature_forms =
  "  type Sink = Sink(String -> Result((), CapError) needs IO.Console)\n\
  \  type Box = Box(String -> Int needs (c, IO.Console), Int)\n\
  \  fn each(xs : List(a), f : a -> b needs c) : () needs c do\n\
  \    let _ = List.map(xs, f)\n\
  \    ()\n\
  \  end\n\
  \  fn compose(f : b -> d needs p, g : a -> b needs q) : (a -> d needs (p, q)) do\n\
  \    fn x -> f(g(x))\n\
  \  end\n\
  \  fn mk() : (Sink needs IO.Console) do Sink(fn s -> println(s)) end\n\
  \  fn pure(f : Int -> Int needs c) : Int needs (), c do f(1) end\n\
  \  fn curried() : (Int -> Int -> Int needs ()) do fn x -> fn y -> x + y end\n\
  \  fn tup(p : (Int, (Int -> Int needs ()))) : Int do 1 end\n\
  \  fn lst(xs : List((Int -> Int needs IO.Console))) : Int do 1 end\n"

let test_signature_forms_parse () =
  let rc, out = march (signature_forms ^ "  fn main() do () end") in
  Alcotest.(check int) ("checks clean:\n" ^ out) 0 rc;
  Alcotest.(check bool) ("no attribute warning:\n" ^ out) false (contains out "needs_var")

(* `needs c` alone is no run-time limit: the function may still print. *)
let test_clause_of_variables_sets_no_limit () =
  let rc, out =
    march ~needs:"IO.Console" ~flags:""
      "  fn apply(f : Int -> Int needs c, x : Int) : Int needs c do\n\
      \    let _ = println(\"applying\")\n\
      \    f(x)\n\
      \  end\n\
      \  fn main() do\n\
      \    println(int_to_string(apply(fn n -> n + 1, 41)))\n\
      \  end"
  in
  Alcotest.(check int) ("runs:\n" ^ out) 0 rc;
  Alcotest.(check bool) ("prints both lines:\n" ^ out) true (contains out "applying" && contains out "42")

let test_signature_forms_format () =
  let d = Lazy.force work_dir in
  let file = Filename.concat d "fmt_sets.march" in
  let src = "mod FmtSets do\n  needs IO\n" ^ signature_forms ^ "end\n" in
  Out_channel.with_open_bin file (fun oc -> output_string oc src);
  let log = file ^ ".fmt.log" in
  let once () =
    let rc =
      Sys.command (Printf.sprintf "cd %s && HOME=%s %s --fmt --check %s > %s 2>&1" (Filename.quote d)
        (Filename.quote (Filename.concat d "home")) (Filename.quote compiler_exe) (Filename.quote file) (Filename.quote log))
    in
    let out = In_channel.with_open_bin log In_channel.input_all in
    (* A formatter that refuses leaves the file as it was: that must fail. *)
    Alcotest.(check bool) ("the formatter accepts every form:\n" ^ out) true
      (rc = 0 && not (contains out "does not parse" || contains out "different program"));
    In_channel.with_open_bin file In_channel.input_all
  in
  let a = once () in
  let b = once () in
  Alcotest.(check string) "the formatter is idempotent" a b;
  List.iter
    (fun frag -> Alcotest.(check bool) (Printf.sprintf "keeps %S:\n%s" frag a) true (contains a frag))
    [ "f : a -> b needs c) : () needs c do"; ": (a -> d needs (p, q)) do"; ": (Sink needs IO.Console) do";
      "needs (), c do"; "Box(String -> Int needs (c, IO.Console), Int)";
      ": (Int -> Int -> Int needs ()) do"; "p : (Int, (Int -> Int needs ()))"; "List((Int -> Int needs IO.Console))" ]

let test_scoped_is_still_a_name () =
  let rc, out =
    march ~flags:""
      "  fn scoped(scoped : Bool) : Bool do scoped end\n\
      \  fn main() do\n\
      \    let scoped = scoped(true)\n\
      \    println(to_string(scoped))\n\
      \  end"
  in
  Alcotest.(check int) ("runs:\n" ^ out) 0 rc;
  Alcotest.(check string) "prints" "true\n" out

let test_scoped_misplaced () =
  let rc, out = march "  fn bad(x : scoped Int) : Int do x end\n  fn main() do println(to_string(bad(1))) end" in
  Alcotest.(check int) "rejected" 1 rc;
  Alcotest.(check bool) ("names the slug:\n" ^ out) true (contains out "[scoped_misplaced]")

(* `scoped` and `affine` together, in either order (todo 2026-12-16-scoped-
   and-affine-callback-param): before, both spellings were parse errors, and
   `scoped` alone dropped the affinity.  The handle wraps a socket so the
   escape check has something to track; sending it to an actor is a way out
   the affine rules allow (the constructor takes it once) and `scoped`
   refuses. *)
let scoped_affine_prog (marker : string) (callback : string) : string =
  Printf.sprintf
    "  type Sess = Sess(Socket, Int)\n\
    \  actor Keeper do\n\
    \    state { n : Int }\n\
    \    init { n: 0 }\n\
    \    on Keep(c : Sess) do\n\
    \      state\n\
    \    end\n\
    \  end\n\
    \  fn peek(t : Sess) : Int do match t do Sess(_, n) -> n end end\n\
    \  fn with_sess(s : Socket, f : %s Sess -> r) : r do f(Sess(s, 1)) end\n\
    \  fn main() do\n\
    \    let keeper = spawn(Keeper)\n\
    \    let _ = Socket.with_connection(\"example.com\", 80, fn s -> Ok(with_sess(s, %s)))\n\
    \    ()\n\
    \  end"
    marker callback

let test_scoped_affine () =
  List.iter
    (fun marker ->
      let rc, out = march (scoped_affine_prog marker "fn t -> peek(t)") in
      Alcotest.(check int) (Printf.sprintf "`%s`: one use checks clean:\n%s" marker out) 0 rc;
      let rc, out = march (scoped_affine_prog marker "fn t -> peek(t) + peek(t)") in
      Alcotest.(check int) (Printf.sprintf "`%s`: two uses rejected:\n%s" marker out) 1 rc;
      Alcotest.(check bool) (Printf.sprintf "`%s`: linear_used_twice:\n%s" marker out) true
        (contains out "[linear_used_twice]");
      let rc, out = march (scoped_affine_prog marker "fn t -> send(keeper, Keep(t))") in
      Alcotest.(check int) (Printf.sprintf "`%s`: sent to an actor, rejected:\n%s" marker out) 1 rc;
      Alcotest.(check bool) (Printf.sprintf "`%s`: capture_escape:\n%s" marker out) true
        (contains out "[capture_escape]"))
    [ "scoped affine"; "affine scoped"; "scoped linear" ]

(* A function with a `scoped` callback parameter of the test's own, so these
   cases do not depend on which stdlib functions carry the marker. *)
let opener =
  "  fn opening(p : String, body : scoped File.Handle -> a needs c) : Result(Result(a, File.FileError), CapError) needs c do\n\
  \    File.with_open(p, body)\n\
  \  end\n"

(* [body] is rejected with `capture_escape`, and the message has each of [has]. *)
let escapes ?(flags = "--check") (body : string) (has : string list) () =
  let rc, out = march ~flags (opener ^ body) in
  Alcotest.(check int) ("rejected:\n" ^ out) 1 rc;
  List.iter
    (fun frag -> Alcotest.(check bool) (Printf.sprintf "the message has %S:\n%s" frag out) true (contains out frag))
    ("[capture_escape]" :: "`h` cannot leave the `opening` callback" :: has)

let accepted (body : string) () =
  let rc, out = march (opener ^ body) in
  Alcotest.(check int) ("accepted:\n" ^ out) 0 rc

let main_of (stmts : string) : string = "  fn main() do\n" ^ stmts ^ "\n    ()\n  end"

let escape_cases =
  [ ( "the handle is returned",
      escapes (main_of "    let _ = opening(\"x\", fn h -> h)") [ "but it is returned" ] );
    ( "a closure that captures it is returned",
      escapes
        (main_of "    let _ = opening(\"x\", fn h -> fn () -> File.read_line(h))")
        [ "this function captures it and is returned"; "captures `h`" ] );
    ( "a record that holds it is returned",
      escapes (main_of "    let _ = opening(\"x\", fn h -> { handle: h, n: 1 })") [ "is returned" ] );
    ( "a tuple inside a Result is returned",
      escapes (main_of "    let _ = opening(\"x\", fn h -> Ok((1, h)))") [ "is returned" ] );
    ( "it is stored in a table",
      escapes
        (main_of
           "    let t : Vault(File.Handle) = Authority.must(Vault.new(\"handles\"))\n\
           \    let _ = opening(\"x\", fn h -> Vault.put(t, \"k\", h))")
        [ "is stored in a table" ] );
    ( "it is sent to an actor",
      escapes
        ("  actor Keeper do\n\
         \    state { n : Int }\n\
         \    init { n: 0 }\n\
         \    on Keep(h : File.Handle) do\n\
         \      state\n\
         \    end\n\
         \  end\n"
         ^ main_of "    let k = spawn(Keeper)\n    let _ = opening(\"x\", fn h -> send(k, Keep(h)))")
        [ "is sent to an actor" ] );
    ( "a task that holds it is returned",
      escapes
        (main_of "    let _ = opening(\"x\", fn h -> Task.async(fn () -> File.read_line(h)))")
        [ "is returned" ] );
    ( "it is kept by a registry builtin",
      escapes
        (main_of
           "    let _ = opening(\"x\", fn h ->\n\
           \      Signal.watch(Signal.Term, fn () ->\n\
           \        let _ = File.read_line(h)\n\
           \        ()))")
        [ "it is kept by `signal_watch`"; "calls `Signal.watch`" ] );
    ( "a helper two calls away stores it",
      escapes
        ("  type Wrapped = Wrapped(File.Handle)\n\
         \  pfn wrap(h : File.Handle) : Wrapped do Wrapped(h) end\n\
         \  pfn keep(t : Vault(Wrapped), w : Wrapped) do Vault.put(t, \"k\", w) end\n"
         ^ main_of
             "    let t : Vault(Wrapped) = Authority.must(Vault.new(\"wrapped\"))\n\
             \    let _ = opening(\"x\", fn h -> keep(t, wrap(h)))")
        [ "is stored in a table" ] );
    ( "it is passed to a function value the compiler cannot follow",
      escapes
        (main_of
           "    let found : Option(Vault(File.Handle -> Int)) = Authority.must(Vault.whereis(\"fns\"))\n\
           \    let _ = opening(\"x\", fn h ->\n\
           \      match found do\n\
           \        Some(t) ->\n\
           \          match Vault.get(t, \"k\") do\n\
           \            Some(f) -> f(h)\n\
           \            None -> 0\n\
           \          end\n\
           \        None -> 0\n\
           \      end)")
        [ "is passed to code the compiler cannot follow" ] );
    ( "the scoped function is used as a value first",
      fun () ->
        let rc, out = march (opener ^ main_of "    let w = opening\n    let _ = w(\"x\", fn h -> h)") in
        Alcotest.(check int) ("rejected:\n" ^ out) 1 rc;
        Alcotest.(check bool) ("the message:\n" ^ out) true
          (contains out "The handle cannot leave the `opening` callback" && contains out "is returned") );
    ( "the callback is a named function",
      fun () ->
        let rc, out =
          march
            (opener ^ "  pfn leak(file : File.Handle) : File.Handle do file end\n"
             ^ main_of "    let _ = opening(\"x\", leak)")
        in
        Alcotest.(check int) ("rejected:\n" ^ out) 1 rc;
        Alcotest.(check bool) ("names the parameter:\n" ^ out) true
          (contains out "`file` cannot leave the `opening` callback") );
    ( "nested: only the inner handle is reported",
      fun () ->
        let rc, out =
          march
            (opener
             ^ main_of
                 "    let _ = opening(\"x\", fn outer ->\n\
                 \      let got = opening(\"y\", fn inner -> inner)\n\
                 \      File.read_line(outer))")
        in
        Alcotest.(check int) ("rejected:\n" ^ out) 1 rc;
        Alcotest.(check bool) ("inner:\n" ^ out) true (contains out "`inner` cannot leave");
        Alcotest.(check bool) ("not outer:\n" ^ out) false (contains out "`outer` cannot leave") ) ]

let accepted_cases =
  [ ("reading inside", accepted (main_of "    let _ = opening(\"x\", fn h -> File.read_line(h))"));
    ( "returning data read from it, in a tuple",
      accepted (main_of "    let _ = opening(\"x\", fn h -> (File.read_line(h), 1))") );
    ( "a local closure over it, called inside",
      accepted
        (main_of
           "    let _ = opening(\"x\", fn h ->\n\
           \      let next = fn () -> File.read_line(h)\n\
           \      let a = next()\n\
           \      next())") );
    ( "a local record around it, used inside",
      accepted
        (main_of
           "    let _ = opening(\"x\", fn h ->\n\
           \      let r = { handle: h, n: 1 }\n\
           \      File.read_line(r.handle))") );
    ( "a task over it, awaited inside",
      accepted
        (main_of
           "    let _ = opening(\"x\", fn h ->\n\
           \      let t = Authority.must(Task.async(fn () -> File.read_line(h)))\n\
           \      Task.await(t))") );
    ( "a helper that only reads",
      accepted
        ("  pfn first(file : File.Handle) : Result(Option(String), File.FileError) do File.read_line(file) end\n"
         ^ main_of "    let _ = opening(\"x\", fn h -> first(h))") );
    ( "a list of handles used inside",
      accepted
        (main_of "    let _ = opening(\"x\", fn h -> List.length(List.map([h, h], fn x -> File.read_line(x))))") );
    ( "an ordinary handle goes anywhere",
      accepted
        (main_of
           "    let t : Vault(File.Handle) = Authority.must(Vault.new(\"handles\"))\n\
           \    let _ = match File.open(\"x\") do\n\
           \      Ok(Ok(h)) -> Vault.put(t, \"k\", h)\n\
           \      _ -> ()\n\
           \    end") ) ]

(* The pass does not run for a program that names no function with a
   `scoped` parameter, and a crash in it is never a silent accept. *)
let test_pass_skipped () =
  let rc, out = march ~flags:"--check --timings" ~env:"MARCH_CAPTURE_FAULT=1" "  fn main() do println(\"hi\") end" in
  Alcotest.(check int) ("checks clean, the pass never started:\n" ^ out) 0 rc

let test_pass_crash_is_an_ice () =
  let rc, out =
    march ~env:"MARCH_CAPTURE_FAULT=1" (main_of "    let _ = File.with_open(\"x\", fn h -> File.read_line(h))")
  in
  Alcotest.(check bool) ("not a clean check:\n" ^ out) true (rc <> 0);
  Alcotest.(check bool) ("an internal compiler error:\n" ^ out) true (contains out "internal compiler error")

(* An impl method is a body like any other. *)
let test_escape_in_impl_method () =
  let rc, out =
    march
      "  type Doc = Doc(String)\n\
      \  interface Opens(a) do\n\
      \    fn grab : a -> Result(Result(File.Handle, File.FileError), CapError)\n\
      \  end\n\
      \  impl Opens(Doc) do\n\
      \    fn grab(d) do\n\
      \      match d do\n\
      \        Doc(p) -> File.with_open(p, fn h -> h)\n\
      \      end\n\
      \    end\n\
      \  end\n\
      \  fn main() do\n\
      \    let _ = grab(Doc(\"x\"))\n\
      \    ()\n\
      \  end"
  in
  Alcotest.(check int) ("rejected:\n" ^ out) 1 rc;
  Alcotest.(check bool) ("with capture_escape:\n" ^ out) true (contains out "[capture_escape]")

(* Whole-branch review findings: each of these was accepted. *)
let rejects (body : string) (has : string list) () =
  let rc, out = march body in
  Alcotest.(check int) ("rejected:\n" ^ out) 1 rc;
  List.iter
    (fun frag -> Alcotest.(check bool) (Printf.sprintf "the message has %S:\n%s" frag out) true (contains out frag))
    has

let stash =
  "    let t : Vault(File.Handle) = Authority.must(Vault.new(\"hs\"))\n\
  \    let _ = Vault.put(t, \"k\", h)\n\
  \    2\n"

let review_cases =
  [ ( "the opening function named through an alias",
      rejects
        ("  alias File as F\n" ^ main_of "    let _ = F.with_open(\"x\", fn h -> h)")
        [ "[capture_escape]"; "`h` cannot leave the `F.with_open` callback" ] );
    ( "the opening function imported",
      rejects
        ("  import File\n" ^ main_of "    let _ = with_open(\"x\", fn h -> h)")
        [ "[capture_escape]"; "`h` cannot leave the `with_open` callback" ] );
    ( "the opening function brought in by `use`",
      rejects
        ("  use File.*\n" ^ main_of "    let _ = with_open(\"x\", fn h -> h)")
        [ "[capture_escape]" ] );
    ( "a table named through an alias",
      rejects
        ("  alias Vault as V\n"
         ^ main_of
             "    let t : Vault(File.Handle) = Authority.must(V.new(\"hs\"))\n\
             \    let _ = File.with_open(\"x\", fn h -> V.put(t, \"k\", h))")
        [ "[capture_escape]"; "is stored in a table" ] );
    ( "a function of several clauses stores it",
      rejects
        ("  fn keep(0, h) do 1 end\n  fn keep(n, h) do\n" ^ stash ^ "  end\n"
         ^ main_of "    let _ = File.with_open(\"x\", fn h -> keep(1, h))")
        [ "[capture_escape]"; "is stored in a table" ] );
    ( "an interface method stores it",
      rejects
        ("  type B = B(Int)\n\
         \  interface Peek(a) do\n\
         \    fn peek : a -> File.Handle -> Int\n\
         \  end\n\
         \  impl Peek(B) do\n\
         \    fn peek(_, h) do\n" ^ stash ^ "    end\n  end\n"
         ^ main_of "    let _ = File.with_open(\"x\", fn h -> peek(B(1), h))")
        [ "[capture_escape]"; "is stored in a table"; "calls `peek`" ] );
    ( "a builtin nobody listed is handed a function that captures it",
      rejects
        (main_of
           "    let _ = File.with_open_write(\"x\", File.Append, fn h ->\n\
           \      Logger.add_appender(Logger.appender_callback(\"file\", fn e ->\n\
           \        let _ = File.write_to(h, \"line\")\n\
           \        ())))")
        [ "[capture_escape]"; "is kept by `logger_register_appender`" ] );
    ( "`scoped` on an impl method's parameter is an error",
      rejects
        "  type D = D(Int)\n\
        \  interface Opens(a) do\n\
        \    fn using : a -> (File.Handle -> Int) -> Int\n\
        \  end\n\
        \  impl Opens(D) do\n\
        \    fn using(d, f : scoped File.Handle -> Int) do 1 end\n\
        \  end\n\
        \  fn main() do () end"
        [ "[scoped_misplaced]" ] );
    ( "`scoped` in a record field is an error",
      rejects "  type R = { cb : scoped File.Handle -> Int }\n  fn main() do () end" [ "[scoped_misplaced]" ] );
    ( "`scoped` in a constructor argument is an error",
      rejects "  type V = V(scoped File.Handle -> Int)\n  fn main() do () end" [ "[scoped_misplaced]" ] );
    ( "reading through an alias is allowed",
      fun () ->
        let rc, out = march ("  alias File as F\n" ^ main_of "    let _ = F.with_open(\"x\", fn h -> File.read_line(h))") in
        Alcotest.(check int) ("accepted:\n" ^ out) 0 rc ) ]

(* Phase 8c-1: a written signature is checked where it is written. *)
let finds ?(warning = false) (body : string) (code : string) (has : string list) () =
  let rc, out = march body in
  Alcotest.(check int) ((if warning then "a warning only:\n" else "rejected:\n") ^ out) (if warning then 0 else 1) rc;
  List.iter
    (fun frag -> Alcotest.(check bool) (Printf.sprintf "the message has %S:\n%s" frag out) true (contains out frag))
    (("[" ^ code ^ "]") :: has)

let clean (body : string) () =
  let rc, out = march body in
  Alcotest.(check int) ("checks clean:\n" ^ out) 0 rc;
  Alcotest.(check bool) ("no capture diagnostic:\n" ^ out) false (contains out "[capture_")

let reads_a_file =
  "  pfn report(c : String) : Result(String, String) do\n\
  \    match Authority.must(File.read(c)) do\n\
  \      Ok(s) -> Ok(s)\n\
  \      Err(_) -> Err(\"no\")\n\
  \    end\n\
  \  end\n"

let actor_call_closure (body : string) : string =
  "  actor IdCounter do\n\
  \    state { n : Int }\n\
  \    init { n: 0 }\n\
  \    on NextId(reply_to : Reply(Int)) do\n\
  \      Actor.reply(reply_to, state.n)\n\
  \      { state with n: state.n + 1 }\n\
  \    end\n\
  \  end\n\
  \  pfn next_id(counter) : Int do\n\
  \    match Actor.call(counter, NextId, 1000) do\n\
  \      Ok(n) -> n\n\
  \      Err(_) -> 0\n\
  \    end\n\
  \  end\n\
  \  fn wrap(counter) : ((Int needs c) -> (Int needs c) needs c) do\n\
  \    fn x -> " ^ body ^ "\n\
  \  end\n\
  \  fn main() do\n\
  \    let f = wrap(spawn(IdCounter))\n\
  \    let _ = f(1)\n\
  \    ()\n\
  \  end"

let signature_cases =
  [ ( "a result that reaches more than its written set",
      finds
        ("  type Client = Client(String -> Result(String, String))\n" ^ reads_a_file
         ^ "  fn new() : (Client needs IO.Console) do Client(fn c -> report(c)) end\n  fn main() do () end")
        "capture_exceeds_signature"
        [ "`new` says its result captures `IO.Console`, but the value it returns reaches `IO.FileRead`" ] );
    ( "a result written wide enough",
      clean
        ("  type Client = Client(String -> Result(String, String))\n" ^ reads_a_file
         ^ "  fn new() : (Client needs IO.FileRead) do Client(fn c -> report(c)) end\n  fn main() do () end") );
    ( "a result that runs a parameter its set does not name",
      finds
        "  fn compose(f : b -> d needs p, g : a -> b needs q) : (a -> d needs p) do\n\
        \    fn x -> f(g(x))\n\
        \  end\n\
        \  fn main() do () end"
        "capture_exceeds_signature"
        [ "also runs what `g` carries"; "Add `g`'s variable `q`" ] );
    ( "a result that names every parameter it runs",
      clean
        "  fn compose(f : b -> d needs p, g : a -> b needs q) : (a -> d needs (p, q)) do\n\
        \    fn x -> f(g(x))\n\
        \  end\n\
        \  fn main() do () end" );
    ( "an argument wider than the parameter's written scopes",
      finds
        (reads_a_file
         ^ "  fn apply(f : Int -> Int needs IO.Console, x : Int) : Int do f(x) end\n\
           \  fn main() do\n\
           \    let _ = apply(fn n -> match report(\"x\") do\n\
           \      Ok(_) -> n\n\
           \      Err(_) -> 0\n\
           \    end, 1)\n\
           \    ()\n\
           \  end")
        "capture_exceeds_param"
        [ "`f` of `apply` takes a function that captures at most `IO.Console`, but this one captures `IO.FileRead`" ] );
    ( "an argument inside the parameter's written scopes",
      clean
        "  fn apply(f : Int -> Int needs IO.Console, x : Int) : Int do f(x) end\n\
        \  fn main() do\n\
        \    let _ = apply(fn n -> n + 1, 1)\n\
        \    ()\n\
        \  end" );
    ( "a value wider than a field's written set",
      finds
        (reads_a_file
         ^ "  type Sink = Sink(String -> Int needs IO.Console)\n\
           \  fn main() do\n\
           \    let _ = Sink(fn s -> match report(s) do\n\
           \      Ok(_) -> 1\n\
           \      Err(_) -> 0\n\
           \    end)\n\
           \    ()\n\
           \  end")
        "capture_exceeds_param"
        [ "`Sink`'s field 1 holds a value that captures at most `IO.Console`" ] );
    ( "a public function returning its handle parameter (a warning)",
      finds ~warning:true
        "  type Wrap = Wrap(File.Handle)\n  fn wrap(h : File.Handle) : Wrap do Wrap(h) end\n  fn main() do () end"
        "capture_borrow_escape"
        [ "`wrap` returns a value that holds its handle parameter `h`"; "`(Wrap needs h)`" ] );
    ( "a public function storing its handle parameter (a warning)",
      finds ~warning:true
        "  fn stash(h : File.Handle) : Int do\n\
        \    let t : Vault(File.Handle) = Authority.must(Vault.new(\"hs\"))\n\
        \    let _ = Vault.put(t, \"k\", h)\n\
        \    1\n\
        \  end\n\
        \  fn main() do () end"
        "capture_borrow_escape"
        [ "`stash` keeps its handle parameter `h` (it is stored in a table)" ] );
    ( "a result type that names the handle parameter",
      clean "  type Wrap = Wrap(File.Handle)\n  fn wrap(h : File.Handle) : (Wrap needs h) do Wrap(h) end\n  fn main() do () end" );
    ( "a public function that only reads its handle",
      clean
        "  fn first(h : File.Handle) : Result(Option(String), File.FileError) do File.read_line(h) end\n\
        \  fn main() do () end" );
    ( "a set in a private signature",
      finds "  pfn twice(f : Int -> Int needs c, x : Int) : Int do f(f(x)) end\n  fn main() do\n    let _ = twice(fn n -> n, 1)\n    ()\n  end"
        "capture_set_misplaced" [ "a private function's signature" ] );
    ( "a set in a let annotation",
      finds "  fn main() do\n    let g : (Int -> Int needs IO.Console) = fn x -> x\n    let _ = g(1)\n    ()\n  end"
        "capture_set_misplaced" [ "a `let` annotation" ] );
    (* Whole-branch review of 8c-1: each of these was missed or wrong. *)
    ( "review: a non-function result holds more than its written set",
      finds "  fn opt(f : Int -> Int needs c) : (Option(Int -> Int) needs ()) do Some(f) end\n  fn main() do () end"
        "capture_exceeds_signature" [ "`opt` says its result captures `()`" ] );
    ( "review: a set written on an inner arrow of the result",
      finds
        (reads_a_file
         ^ "  fn add() : (Int -> Int -> Int needs IO.Console) do\n\
           \    fn x -> fn y -> match report(\"x\") do\n\
           \      Ok(_) -> x + y\n\
           \      Err(_) -> 0\n\
           \    end\n\
           \  end\n\
           \  fn main() do () end")
        "capture_exceeds_signature" [ "reaches `IO.FileRead`" ] );
    ( "review: a set written on a list element of the result",
      finds
        (reads_a_file
         ^ "  fn fs() : List((Int -> Int needs IO.Console)) do\n\
           \    [fn x -> match report(\"x\") do\n\
           \      Ok(_) -> x\n\
           \      Err(_) -> 0\n\
           \    end]\n\
           \  end\n\
           \  fn main() do () end")
        "capture_exceeds_signature" [ "reaches `IO.FileRead`" ] );
    ( "review: a record literal's field bounds what is put in it",
      finds
        "  type Box = { f : Int -> Int needs (), n : Int }\n\
        \  fn main() do\n\
        \    let b : Box = { f: fn x -> do\n\
        \      let _ = println(\"y\")\n\
        \      x\n\
        \    end, n: 2 }\n\
        \    ()\n\
        \  end"
        "capture_exceeds_param" [ "`Box`'s field `f` holds a value that captures at most `()`" ] );
    ( "review: a record update's field bounds what is put in it",
      finds
        "  type Box = { f : Int -> Int needs (), n : Int }\n\
        \  fn main() do\n\
        \    let b : Box = { f: fn x -> x, n: 2 }\n\
        \    let c = { b with f: fn x -> do\n\
        \      let _ = println(\"y\")\n\
        \      x\n\
        \    end }\n\
        \    ()\n\
        \  end"
        "capture_exceeds_param" [ "`Box`'s field `f`" ] );
    ( "review: a function used as a value keeps its parameter's bound",
      finds
        "  fn apply(f : Int -> Int needs (), x : Int) : Int do f(x) end\n\
        \  fn main() do\n\
        \    let g = apply\n\
        \    let _ = g(fn x -> do\n\
        \      let _ = println(\"y\")\n\
        \      x\n\
        \    end, 1)\n\
        \    ()\n\
        \  end"
        "capture_exceeds_param" [ "`f` of `apply`" ] );
    ( "review: two modules' constructors of one name are told apart",
      clean
        "  mod B do\n\
        \    type W = W(Int -> Int)\n\
        \  end\n\
        \  mod A do\n\
        \    type W = W(Int -> Int needs ())\n\
        \  end\n\
        \  fn main() do\n\
        \    let _ = B.W.W(fn x -> do\n\
        \      let _ = println(\"y\")\n\
        \      x\n\
        \    end)\n\
        \    ()\n\
        \  end" );
    ( "review: a lower-case word in a clause that no parameter carries",
      finds "  fn d() : Int needs console do 1 end\n  fn main() do () end"
        "capture_set_misplaced" [ "`console` in the clause of `d` is a capture variable, but no parameter" ] );
    ( "review: a capture variable in a private function's clause",
      finds "  pfn q(f : Int -> Int) : Int needs c do f(1) end\n  fn main() do\n    let _ = q(fn x -> x)\n    ()\n  end"
        "capture_set_misplaced" [ "`c` in the clause of `q`" ] );
    ( "review: a set on an impl method's parameter",
      finds
        "  type D = D(Int)\n\
        \  interface Run(a) do\n\
        \    fn run : a -> (Int -> Int) -> Int\n\
        \  end\n\
        \  impl Run(D) do\n\
        \    fn run(d, f : Int -> Int needs c) do f(1) end\n\
        \  end\n\
        \  fn main() do () end"
        "capture_set_misplaced" [ "an impl method's signature" ] );
    ( "review: a set in an interface method's type",
      finds
        "  interface Run(a) do\n\
        \    fn run : a -> (Int -> Int needs c) -> Int\n\
        \  end\n\
        \  fn main() do () end"
        "capture_set_misplaced" [ "an interface method's type" ] );
    ( "a public function named like a prelude function is checked",
      finds
        "  fn compose(f : b -> d needs p, g : a -> b needs q) : (a -> d needs p) do\n\
        \    fn x -> f(g(x))\n\
        \  end\n\
        \  fn main() do () end"
        "capture_exceeds_signature" [ "`compose`" ] );
    (* A typed `Actor.call` takes a `Request(m, a)` whose solved type is plain.
       Its type variables were left unbound at the call, read as opaque, and
       the builtin's argument-to-argument flow carried that into the pid: a
       capability-generic closure calling it "reached `IO`". *)
    ( "a closure that makes a typed actor call fits a capture variable",
      clean (actor_call_closure "x + next_id(counter)") );
    ( "a closure that makes a typed actor call still names what else it reaches",
      finds
        (actor_call_closure "match println(\"x\") do _ -> x + next_id(counter) end")
        "capture_exceeds_signature" [ "reaches `IO.Console`" ] ) ]


(* Phase 8c-2: a bare position in a public signature captures nothing, and a
   public function lists in its clause every variable whose value it runs. *)
let forge_exe = Filename.concat exe_dir "../forge/bin/main.exe"

(* [forge fix] on [body], then [march --check] on what it wrote: the fixed
   source and the check's exit code and output. *)
let fixed (body : string) : string * int * string =
  let d = Lazy.force work_dir in
  incr counter;
  let src = Printf.sprintf "mod T%d do\n  needs IO\n%s\nend\n" !counter body in
  let sub = Filename.concat d (Printf.sprintf "fix%d" !counter) in
  Sys.mkdir sub 0o755;
  let file = Filename.concat sub "m.march" in
  Out_channel.with_open_bin file (fun oc -> output_string oc src);
  let home = Filename.quote (Filename.concat d "home") in
  ignore
    (Sys.command
       (Printf.sprintf "cd %s && HOME=%s MARCH_BIN=%s %s fix %s > %s 2>&1" (Filename.quote sub) home
          (Filename.quote compiler_exe) (Filename.quote forge_exe) (Filename.quote sub)
          (Filename.quote (file ^ ".fix"))));
  let after = In_channel.with_open_bin file In_channel.input_all in
  let out = file ^ ".out" in
  let rc =
    Sys.command
      (Printf.sprintf "cd %s && HOME=%s %s --check %s > %s 2>&1" (Filename.quote sub) home
         (Filename.quote compiler_exe) (Filename.quote file) (Filename.quote out))
  in
  (after, rc, In_channel.with_open_bin out In_channel.input_all)

let fixes_to (body : string) (want : string list) () =
  let after, rc, out = fixed body in
  List.iter
    (fun frag -> Alcotest.(check bool) (Printf.sprintf "the fixed source has %S:\n%s" frag after) true (contains after frag))
    want;
  Alcotest.(check int) ("the fixed source checks clean:\n" ^ out ^ "\n-- source --\n" ^ after) 0 rc

let reads_in (n : string) = "match report(\"x\") do\n      Ok(_) -> " ^ n ^ "\n      Err(_) -> 0\n    end"

(* A plug over a type with a function-typed field (bastion's `Static.serve`
   shape): [serve] is its written result type. *)
let plug_conn = "  type Conn = Conn(Int, List(Int -> Int))\n"

let plug_halt =
  "  fn halt(conn : Conn) : Conn do\n\
  \    match conn do\n\
  \      Conn(_, bs) -> Conn(500, bs)\n\
  \    end\n\
  \  end\n"

let plug_program ~(serve : string) =
  plug_conn ^ reads_a_file ^ plug_halt
  ^ "  pfn handle(cfg : String, conn : Conn) : Conn do\n\
    \    match report(cfg) do\n\
    \      Ok(_) -> conn\n\
    \      Err(_) -> halt(conn)\n\
    \    end\n\
    \  end\n\
    \  fn serve(cfg : String) : " ^ serve ^ " do\n\
    \    fn conn -> handle(cfg, conn)\n\
    \  end\n\
    \  fn pipeline(conn : Conn) : Conn do\n\
    \    let plug = serve(\"x\")\n\
    \    halt(plug(halt(conn)))\n\
    \  end\n\
    \  fn main() do () end"

(* Two packages, each with its own forge.toml: [dep] on MARCH_LIB_PATH and
   [app] the entry.  The exit code and output of checking the entry. *)
let two_packages ?(cmd = "--check") ~(dep : string) ~(app : string) () : int * string =
  let d = Lazy.force work_dir in
  incr counter;
  let root = Filename.concat d (Printf.sprintf "pkgs%d" !counter) in
  let mk p = Sys.mkdir p 0o755 in
  let write f text = Out_channel.with_open_bin f (fun oc -> output_string oc text) in
  mk root;
  List.iter (fun x -> mk (Filename.concat root x)) [ "dep"; "dep/lib"; "app" ];
  write (Filename.concat root "dep/forge.toml") "[package]\nname = \"dep\"\n";
  write (Filename.concat root "app/forge.toml") "[package]\nname = \"app\"\n";
  write (Filename.concat root "dep/lib/dep.march") dep;
  let main = Filename.concat root "app/main.march" in
  write main app;
  let out = main ^ ".out" in
  let rc =
    Sys.command
      (Printf.sprintf "cd %s && HOME=%s MARCH_LIB_PATH=%s %s %s %s > %s 2>&1" (Filename.quote root)
         (Filename.quote (Filename.concat d "home")) (Filename.quote (Filename.concat root "dep/lib"))
         (Filename.quote compiler_exe) cmd (Filename.quote main) (Filename.quote out))
  in
  (rc, In_channel.with_open_bin out In_channel.input_all)

(* Callers of a public function see the capture scheme its signature writes,
   not the one inferred from its body: two bodies that both stay inside one
   signature give every caller the same verdict.  [variants] are the callee's
   bodies; [program] puts one in place of BODY. *)
let same_verdict (program : string) (variants : string list) (code : string) (has : string list) () =
  List.iter
    (fun v ->
       let at = String.length (Option.get (after program "BODY")) in
       let n = String.length program in
       let body = String.sub program 0 (n - at - 4) ^ v ^ String.sub program (n - at) at in
       finds body code has ())
    variants

let println_lam = "fn z -> do\n      let _ = println(\"y\")\n      z\n    end"

let written_scheme_cases =
  [ ( "a result's written variable carries the argument out",
      same_verdict
        ("  fn make(f : Int -> Int needs c) : (Int -> Int needs c) do\n\
         \    let _ = f\n\
         \    BODY\n\
         \  end\n\
         \  fn apply(g : Int -> Int, x : Int) : Int do g(x) end\n\
         \  fn main() do\n\
         \    let h = make(" ^ println_lam ^ ")\n\
         \    let _ = apply(h, 1)\n\
         \    ()\n\
         \  end")
        [ "fn x -> x"; "fn x -> f(x)" ] "capture_into_pure" [ "`g` of `apply`"; "captures `IO.Console`" ] );
    ( "a result's written scopes are what it captures",
      same_verdict
        ("  fn mk() : (Int -> Int needs IO.Console) do\n\
         \    BODY\n\
         \  end\n\
         \  fn apply(g : Int -> Int, x : Int) : Int do g(x) end\n\
         \  fn main() do\n\
         \    let _ = apply(mk(), 1)\n\
         \    ()\n\
         \  end")
        [ "fn x -> x"; println_lam ] "capture_into_pure" [ "`g` of `apply`"; "captures `IO.Console`" ] );
    ( "a clause's written variable runs the argument",
      same_verdict
        "  fn run(f : Int -> Int needs c, x : Int) : Int needs c do\n\
        \    let _ = f\n\
        \    BODY\n\
        \  end\n\
        \  fn caller(p : Int -> Int needs d, x : Int) : Int do run(p, x) end\n\
        \  fn main() do println(int_to_string(caller(fn z -> z, 1))) end"
        [ "x + 0"; "f(x)" ] "capture_unlisted_call" [ "`caller` runs `p`" ] );
    ( "an unwritten result keeps the inferred scheme",
      clean
        "  fn make(f : Int -> Int needs c) do\n\
        \    let _ = f\n\
        \    fn x -> x\n\
        \  end\n\
        \  fn apply(g : Int -> Int, x : Int) : Int do g(x) end\n\
        \  fn main() do\n\
        \    let h = make(fn z -> do\n\
        \      let _ = println(\"y\")\n\
        \      z\n\
        \    end)\n\
        \    let _ = apply(h, 1)\n\
        \    ()\n\
        \  end" );
    ( "a written type variable stays parametric",
      clean
        "  fn first(x : a, y : b) : a do\n\
        \    let _ = y\n\
        \    x\n\
        \  end\n\
        \  fn apply(g : Int -> Int, x : Int) : Int do g(x) end\n\
        \  fn main() do\n\
        \    let h = first(fn x -> x, fn z -> do\n\
        \      let _ = println(\"y\")\n\
        \      z\n\
        \    end)\n\
        \    let _ = apply(h, 1)\n\
        \    ()\n\
        \  end" ) ]

let dep_lib =
  "mod Dep do\n\
  \  needs IO\n\
  \  fn each(f : Int -> Int needs c, x : Int) : Int do f(x) end\n\
  \  fn apply(f : Int -> Int, x : Int) : Int do f(x) end\n\
  \  fn run() : Int do apply(fn n -> do\n\
  \    println(\"x\")\n\
  \    n\n\
  \  end, 1) end\n\
  end\n"

let dep_app = "mod Main do\n  needs IO\n  fn main() do\n    println(int_to_string(Dep.run()))\n  end\nend\n"

(* The 8c-2 rules hold in a dependency's code exactly as in the entry
   package's: an error, with the same message and machine fix. *)
let errors_with (out : string) (frags : string list) =
  List.iter
    (fun frag -> Alcotest.(check bool) (Printf.sprintf "the output has %S:\n%s" frag out) true (contains out frag))
    frags;
  Alcotest.(check bool) ("no finding is demoted to a warning:\n" ^ out) false (contains out "WARNING")

let test_dependency_errors () =
  let rc, out = two_packages ~dep:dep_lib ~app:dep_app () in
  Alcotest.(check int) ("a dependency's findings fail the build:\n" ^ out) 1 rc;
  errors_with out [ "[capture_unlisted_call]"; "[capture_into_pure]" ]

let test_call_into_dependency_errors () =
  (* `Dep.apply`'s bare parameter captures nothing: the call in the entry
     package that passes it a capturing function is an error. *)
  let rc, out =
    two_packages ~dep:dep_lib
      ~app:
        "mod Main do\n\
        \  needs IO\n\
        \  fn main() do\n\
        \    println(int_to_string(Dep.apply(fn n -> do\n\
        \      println(\"y\")\n\
        \      n\n\
        \    end, 1)))\n\
        \  end\n\
        end\n" ()
  in
  Alcotest.(check int) ("a call held to a dependency's signature fails the build:\n" ^ out) 1 rc;
  errors_with out [ "`f` of `Dep.apply` takes a function that captures nothing" ]

let test_dependency_errors_under_check () =
  let rc, out = two_packages ~cmd:"check" ~dep:dep_lib ~app:dep_app () in
  Alcotest.(check int) ("`march check`: a dependency's findings fail it:\n" ^ out) 1 rc;
  errors_with out [ "[capture_into_pure]" ]

(* A dependency's body is judged once, against its own signatures: what a
   caller passes to a position the signature writes is held to that set at
   the caller, and never reaches the dependency's body (bastion's island
   plugs, 0.9.0: the app's IO-capturing Conn was reported inside
   `IslandAssets.plug`'s returned lambda). *)
let dep_plugs =
  "mod Dep do\n\
  \  needs IO\n\
  \  type Box = Box(Int -> Int)\n\
  \  fn assets(_n : Int) : ((Box needs ()) -> (Box needs ())) do\n\
  \    fn b -> serve(b)\n\
  \  end\n\
  \  fn socket(_n : Int) : ((Box needs ()) -> Box needs IO) do\n\
  \    fn _b -> Box(fn x -> do\n\
  \      println(\"x\")\n\
  \      x\n\
  \    end)\n\
  \  end\n\
  \  fn pass(b : Box) : Box do serve(b) end\n\
  \  fn serve(b : Box) : Box do b end\n\
  end\n"

let plugs_app (body : string) =
  "mod Main do\n  needs IO\n  fn main() do\n" ^ body
  ^ "\n    match b do\n    Dep.Box(f) -> println(int_to_string(f(1)))\n    end\n  end\nend\n"

(* No diagnostic is located in the dependency (a header `-- ... dep.march`
   or a `dep.march:LINE:` position).  A caller's capture fix may still name
   the file it would edit ("possible fix ..., in dep/lib/dep.march:"). *)
let no_finding_in_dep (out : string) =
  let located l =
    contains l "dep.march"
    && ((String.length l >= 3 && String.sub l 0 3 = "-- ") || contains l "dep.march:")
    && not (contains l "possible fix") && not (contains l "fix (") in
  Alcotest.(check bool) ("nothing is reported inside the dependency's body:\n" ^ out) false
    (List.exists located (String.split_on_char '\n' out))

let test_dependency_returned_param_at_caller () =
  let rc, out =
    two_packages ~dep:dep_plugs
      ~app:(plugs_app "    let ws = Dep.socket(1)\n    let assets = Dep.assets(2)\n    let b = assets(ws(Dep.Box(fn x -> x)))")
      ()
  in
  Alcotest.(check int) ("passing more than the returned function's written parameter set fails:\n" ^ out) 1 rc;
  errors_with out
    [ "[capture_exceeds_param]"; "`Dep.assets` returns a function that takes a `Box` that captures at most `()`";
      "let assets = Dep.assets(2)" ];
  no_finding_in_dep out

let test_dependency_returned_param_clean () =
  let rc, out =
    two_packages ~dep:dep_plugs
      ~app:(plugs_app "    let assets = Dep.assets(2)\n    let b = assets(Dep.Box(fn x -> x))") ()
  in
  Alcotest.(check int) ("a pure value for the returned function's pure parameter is clean:\n" ^ out) 0 rc

let test_dependency_param_at_caller_only () =
  let rc, out =
    two_packages ~dep:dep_plugs
      ~app:(plugs_app "    let b = Dep.pass(Dep.Box(fn x -> do\n      println(\"y\")\n      x\n    end))") ()
  in
  Alcotest.(check int) ("a capturing value for a bare parameter fails at the caller:\n" ^ out) 1 rc;
  errors_with out [ "[capture_into_pure]"; "`b` of `Dep.pass` takes a `Box` that captures nothing" ];
  no_finding_in_dep out

(* The other half: a written input's scopes are what the body sees, so the
   dependency's own check reports what any caller could trigger there. *)
let test_dependency_written_input_seeds_body () =
  let dep =
    "mod Dep do\n\
    \  needs IO\n\
    \  type Box = Box(Int -> Int)\n\
    \  fn plug(_n : Int) : ((Box needs IO.Console) -> (Box needs IO.Console)) do\n\
    \    fn b -> serve(b)\n\
    \  end\n\
    \  fn serve(b : Box) : Box do b end\n\
    end\n"
  in
  let rc, out =
    two_packages ~dep ~app:(plugs_app "    let p = Dep.plug(1)\n    let b = p(Dep.Box(fn x -> x))") ()
  in
  Alcotest.(check int) ("the dependency's body fails on its own, whatever the caller passes:\n" ^ out) 1 rc;
  errors_with out [ "[capture_into_pure]"; "dep.march"; "`b` of `serve` takes a `Box` that captures nothing, but this one captures `IO.Console`" ]

(* A dependency whose only finding is a bare result arrow returning a
   capturing closure: an error that carries the machine fix, and `forge fix`
   run on the dependency makes the entry check clean. *)
let dep_bare_result =
  "mod Dep do\n\
  \  needs IO\n\
  \  fn loud() : Int -> Int do\n\
  \    fn n -> do\n\
  \      println(\"x\")\n\
  \      n\n\
  \    end\n\
  \  end\n\
  end\n"

let dep_bare_result_app =
  "mod Main do\n  needs IO\n  fn main() do\n    let f = Dep.loud()\n    println(int_to_string(f(1)))\n  end\nend\n"

let test_dependency_bare_arrow_errors () =
  let rc, out = two_packages ~dep:dep_bare_result ~app:dep_bare_result_app () in
  Alcotest.(check int) ("a dependency's bare-arrow violation fails the build:\n" ^ out) 1 rc;
  errors_with out [ "[capture_exceeds_signature]"; "dep.march"; "fn loud() : (Int -> Int needs IO.Console) do" ]

let test_dependency_forge_fix () =
  let d = Lazy.force work_dir in
  let _ = two_packages ~dep:dep_bare_result ~app:dep_bare_result_app () in
  let root = Filename.concat d (Printf.sprintf "pkgs%d" !counter) in
  let dep_dir = Filename.concat root "dep" in
  let home = Filename.quote (Filename.concat d "home") in
  ignore
    (Sys.command
       (Printf.sprintf "cd %s && HOME=%s MARCH_BIN=%s %s fix %s > %s 2>&1" (Filename.quote dep_dir) home
          (Filename.quote compiler_exe) (Filename.quote forge_exe) (Filename.quote dep_dir)
          (Filename.quote (Filename.concat root "fix.out"))));
  let dep_src = In_channel.with_open_bin (Filename.concat dep_dir "lib/dep.march") In_channel.input_all in
  Alcotest.(check bool) ("`forge fix` wrote a set on the dependency's result:\n" ^ dep_src) true
    (contains dep_src "needs");
  let out = Filename.concat root "after.out" in
  let main = Filename.concat root "app/main.march" in
  let rc =
    Sys.command
      (Printf.sprintf "cd %s && HOME=%s MARCH_LIB_PATH=%s %s --check %s > %s 2>&1" (Filename.quote root) home
         (Filename.quote (Filename.concat dep_dir "lib")) (Filename.quote compiler_exe) (Filename.quote main)
         (Filename.quote out))
  in
  Alcotest.(check int)
    ("after `forge fix` on the dependency the entry checks clean:\n" ^ In_channel.with_open_bin out In_channel.input_all
   ^ "\n-- dep --\n" ^ dep_src)
    0 rc

(* A topology program's generated work-entry adapters
   (`__offer_work_start_<Role>`, file `<work-entry>`) have bare parameter
   types the program never wrote: they are not held to rule 2 (two-node CI,
   2026-12-01). *)
(* A seed env shared by many checks (the LSP's cached stdlib env, a test
   harness) must not collect each check's function bodies: [fn_row_bodies]
   appends per name, and the capture pass walks every body it holds, so each
   check of the same file grew slower than the last (property tests went from
   4 s to over 20 minutes once 8c-2 ran the pass on every bare arrow). *)
let test_seed_env_keeps_no_bodies () =
  let module Tc = March_typecheck.Typecheck in
  let seed_src = "mod Seed do\n  fn twice(n : Int) : Int do n + n end\nend" in
  let (_, _, seed) = Tc.check_module_full (Test_helpers.parse_and_desugar seed_src) in
  let seed_bodies = Hashtbl.length seed.Tc.fn_row_bodies in
  let src =
    "mod Main do\n  fn make_adder(base : Int) : Int -> Int do\n    fn x -> x + base\n  end\n  fn main() do\n    let f = make_adder(1)\n    f(2)\n  end\nend"
  in
  let bodies () =
    let (_, _, env) = Tc.check_module_full ~seed_env:seed (Test_helpers.parse_and_desugar src) in
    Hashtbl.fold (fun _ bs n -> n + List.length bs) env.Tc.fn_row_bodies 0
  in
  let first = bodies () in
  let _ = bodies () in
  let third = bodies () in
  Alcotest.(check int) "the third check holds as many bodies as the first" first third;
  Alcotest.(check int) "the seed's own table is untouched" seed_bodies (Hashtbl.length seed.Tc.fn_row_bodies)

let test_generated_work_entry_exempt () =
  let d = Lazy.force work_dir in
  incr counter;
  let sub = Filename.concat d (Printf.sprintf "topo%d" !counter) in
  Sys.mkdir sub 0o755;
  let topo = Filename.concat sub "topology.json" in
  Out_channel.with_open_bin topo (fun oc ->
      output_string oc
        {|{ "version": 1, "env": null, "sources": ["topology.toml"], "roles": [],
  "pools": [ { "name": "main", "start": "CtlApp.start", "serves": [], "serves_all": false, "initiates": null,
               "caps": null, "isolate": false, "public": [], "main": null, "replicas": null, "hosts": [] } ],
  "drain": { "soft_ms": 2000, "hard_ms": 5000 }, "backend": null,
  "control": { "candidates": "control", "port": 7947 } }|});
  let app = Filename.concat sub "ctl_app.march" in
  (* Beside the executable when dune staged it, else in the source tree
     (scripts/run-tests.sh runs the executable from the repo root). *)
  let fixture =
    List.find Sys.file_exists
      [ Filename.concat exe_dir "two_node/control_plane/app.march";
        Filename.concat exe_dir "../../../test/two_node/control_plane/app.march" ]
  in
  let src = In_channel.with_open_bin fixture In_channel.input_all in
  Out_channel.with_open_bin app (fun oc -> output_string oc src);
  let out = app ^ ".out" in
  let rc =
    Sys.command
      (Printf.sprintf "cd %s && HOME=%s %s --check --topology %s ctl_app.march > %s 2>&1" (Filename.quote sub)
         (Filename.quote (Filename.concat d "home")) (Filename.quote compiler_exe) (Filename.quote topo)
         (Filename.quote out))
  in
  let out = In_channel.with_open_bin out In_channel.input_all in
  Alcotest.(check int) ("the control-plane app checks clean:\n" ^ out) 0 rc;
  Alcotest.(check bool) ("no capture finding:\n" ^ out) false (contains out "[capture_")

let test_entry_package_errors () =
  let rc, out =
    two_packages ~dep:"mod Dep do\n  fn one() : Int do 1 end\nend\n"
      ~app:
        "mod Main do\n\
        \  needs IO\n\
        \  fn each(f : Int -> Int needs c, x : Int) : Int do f(x) end\n\
        \  fn main() do\n\
        \    println(int_to_string(each(fn n -> n + Dep.one(), 1)))\n\
        \  end\n\
        end\n" ()
  in
  Alcotest.(check int) ("the entry package's own finding is an error:\n" ^ out) 1 rc;
  Alcotest.(check bool) ("the output has the slug:\n" ^ out) true (contains out "[capture_unlisted_call]")

let bare_cases =
  [ (* #1703: a record value's type is structural, and a bare record type bounded nothing in it. *)
    ( "a bare record parameter takes a record whose function captures nothing",
      finds
        "  type Plugin = { run : Int -> Int }\n\
        \  fn reads(n : Int) : Int do\n\
        \    let _ = File.read(\"x.txt\")\n\
        \    n\n\
        \  end\n\
        \  fn go(p : Plugin) : Int do p.run(1) end\n\
        \  fn main() do\n\
        \    let _ = go({ run: reads })\n\
        \    ()\n\
        \  end"
        "capture_into_pure" [ "`p` of `go` takes a `Plugin` that captures nothing, but this one captures `IO.FileRead" ] );
    ( "a bare record parameter takes a pure record",
      clean
        "  type Plugin = { run : Int -> Int }\n\
        \  fn reads(n : Int) : Int do\n\
        \    let _ = File.read(\"x.txt\")\n\
        \    n\n\
        \  end\n\
        \  fn go(p : Plugin) : Int do p.run(1) end\n\
        \  fn main() do\n\
        \    let _ = go({ run: fn n -> n + 1 })\n\
        \    ()\n\
        \  end" );
    ( "a record type written out in the parameter",
      finds
        "  type Plugin = { run : Int -> Int }\n\
        \  fn reads(n : Int) : Int do\n\
        \    let _ = File.read(\"x.txt\")\n\
        \    n\n\
        \  end\n\
        \  fn go(p : { run : Int -> Int }) : Int do p.run(1) end\n\
        \  fn main() do\n\
        \    let _ = go({ run: reads })\n\
        \    ()\n\
        \  end"
        "capture_into_pure" [ "`p` of `go`" ] );
    ( "a record inside a bare list",
      finds
        "  type Plugin = { run : Int -> Int }\n\
        \  fn reads(n : Int) : Int do\n\
        \    let _ = File.read(\"x.txt\")\n\
        \    n\n\
        \  end\n\
        \  fn go(ps : List(Plugin)) : Int do List.length(ps) end\n\
        \  fn main() do\n\
        \    let _ = go([{ run: reads }])\n\
        \    ()\n\
        \  end"
        "capture_into_pure" [ "`ps` of `go`" ] );
    ( "a record inside a bare record",
      finds
        "  type Outer = { inner : Plugin, k : Int }\n\
        \  type Plugin = { run : Int -> Int }\n\
        \  fn reads(n : Int) : Int do\n\
        \    let _ = File.read(\"x.txt\")\n\
        \    n\n\
        \  end\n\
        \  fn go(o : Outer) : Int do o.inner.run(1) end\n\
        \  fn main() do\n\
        \    let _ = go({ inner: { run: reads }, k: 1 })\n\
        \    ()\n\
        \  end"
        "capture_into_pure" [ "`o` of `go` takes a `Outer`" ] );
    ( "a record parameter with a capture variable",
      clean
        "  type Plugin = { run : Int -> Int }\n\
        \  fn reads(n : Int) : Int do\n\
        \    let _ = File.read(\"x.txt\")\n\
        \    n\n\
        \  end\n\
        \  fn go(p : Plugin needs c) : Int needs c do p.run(1) end\n\
        \  fn main() do\n\
        \    let _ = go({ run: reads })\n\
        \    ()\n\
        \  end" );
    ( "running a record's function lists its capture variable",
      finds
        "  type Plugin = { run : Int -> Int }\n\
        \  fn reads(n : Int) : Int do\n\
        \    let _ = File.read(\"x.txt\")\n\
        \    n\n\
        \  end\n\
        \  fn go(p : Plugin needs c) : Int do p.run(1) end\n\
        \  fn main() do\n\
        \    let _ = go({ run: reads })\n\
        \    ()\n\
        \  end"
        "capture_unlisted_call" [ "`go` runs `p`" ] );
    ( "a record field that writes a set keeps it in a bare record",
      clean
        "  type Sink = { run : Int -> Int needs IO.FileRead }\n\
        \  fn reads(n : Int) : Int do\n\
        \    let _ = File.read(\"x.txt\")\n\
        \    n\n\
        \  end\n\
        \  fn go(p : Sink) : Int do p.run(1) end\n\
        \  fn main() do\n\
        \    let _ = go({ run: reads })\n\
        \    ()\n\
        \  end" );
    ( "a record's type variable holds what the caller's type holds",
      clean
        "  type Box(a) = { v : a, f : Int -> Int }\n\
        \  fn reads(n : Int) : Int do\n\
        \    let _ = File.read(\"x.txt\")\n\
        \    n\n\
        \  end\n\
        \  fn go(p : Box(a)) : a do p.v end\n\
        \  fn main() do\n\
        \    let _ = go({ v: reads, f: fn n -> n })\n\
        \    ()\n\
        \  end" );
    ( "a record's own function beside a type variable",
      finds
        "  type Box(a) = { v : a, f : Int -> Int }\n\
        \  fn reads(n : Int) : Int do\n\
        \    let _ = File.read(\"x.txt\")\n\
        \    n\n\
        \  end\n\
        \  fn go(p : Box(a)) : a do p.v end\n\
        \  fn main() do\n\
        \    let _ = go({ v: 1, f: reads })\n\
        \    ()\n\
        \  end"
        "capture_into_pure" [ "`p` of `go`" ] );
    ( "a function written as a record's type argument",
      finds
        "  type Box(a) = { v : a }\n\
        \  fn reads(n : Int) : Int do\n\
        \    let _ = File.read(\"x.txt\")\n\
        \    n\n\
        \  end\n\
        \  fn go(p : Box(Int -> Int)) : Int do p.v(1) end\n\
        \  fn main() do\n\
        \    let _ = go({ v: reads })\n\
        \    ()\n\
        \  end"
        "capture_into_pure" [ "`p` of `go`" ] );
    ( "a record's callback is not charged with what the callee hands it",
      clean
        "  type Hook = { on : (Int -> Int) -> Int }\n\
        \  fn reads(n : Int) : Int do\n\
        \    let _ = File.read(\"x.txt\")\n\
        \    n\n\
        \  end\n\
        \  fn go(h : Hook) : Int do h.on(reads) end\n\
        \  fn main() do\n\
        \    let _ = go({ on: fn f -> f(1) })\n\
        \    ()\n\
        \  end" );
    ( "two modules' records of one name: the one that writes a set",
      clean
        "  fn reads(n : Int) : Int do\n\
        \    let _ = File.read(\"x.txt\")\n\
        \    n\n\
        \  end\n\
        \  mod A do\n\
        \    type Cfg = { f : Int -> Int }\n\
        \    fn go(p : Cfg) : Int do p.f(1) end\n\
        \  end\n\
        \  mod B do\n\
        \    type Cfg = { f : Int -> Int needs IO.FileRead }\n\
        \    fn go(p : Cfg) : Int do p.f(1) end\n\
        \  end\n\
        \  fn main() do\n\
        \    let _ = B.go({ f: reads })\n\
        \    ()\n\
        \  end" );
    ( "two modules' records of one name: the bare one",
      finds
        "  fn reads(n : Int) : Int do\n\
        \    let _ = File.read(\"x.txt\")\n\
        \    n\n\
        \  end\n\
        \  mod A do\n\
        \    type Cfg = { f : Int -> Int }\n\
        \    fn go(p : Cfg) : Int do p.f(1) end\n\
        \  end\n\
        \  mod B do\n\
        \    type Cfg = { f : Int -> Int needs IO.FileRead }\n\
        \    fn go(p : Cfg) : Int do p.f(1) end\n\
        \  end\n\
        \  fn main() do\n\
        \    let _ = A.go({ f: reads })\n\
        \    ()\n\
        \  end"
        "capture_into_pure" [ "`p` of `A.go`" ] );
    ( "a capturing closure into a bare parameter",
      finds
        (reads_a_file
         ^ "  fn apply(f : Int -> Int, x : Int) : Int do f(x) end\n"
         ^ main_of ("    let _ = apply(fn n -> " ^ reads_in "n" ^ ", 1)"))
        "capture_into_pure"
        [ "`f` of `apply` takes a function that captures nothing, but this one captures `IO.FileRead`";
          "calls `report`"; "fn apply(f : Int -> Int needs c, x : Int)" ] );
    ( "a pure closure into a bare parameter",
      clean
        ("  fn apply(f : Int -> Int, x : Int) : Int do f(x) end\n"
         ^ main_of "    let k = 3\n    let _ = apply(fn n -> n + k, 1)") );
    ( "a capturing value into a bare data-type parameter",
      finds
        ("  type Client = Client(String -> Result(String, String))\n" ^ reads_a_file
         ^ "  fn size(c : Client) : Int do 1 end\n"
         ^ main_of "    let _ = size(Client(fn c -> report(c)))")
        "capture_into_pure"
        [ "`c` of `size` takes a `Client` that captures nothing, but this one captures `IO.FileRead`" ] );
    ( "a bare arrow inside a type argument",
      finds
        (reads_a_file
         ^ "  fn run_all(fs : List(Int -> Int)) : Int do 0 end\n"
         ^ main_of ("    let _ = run_all([fn n -> " ^ reads_in "n" ^ "])"))
        "capture_into_pure" [ "`fs` of `run_all`" ] );
    ( "a type-variable parameter stays parametric",
      clean
        (reads_a_file
         ^ "  fn keep(x : a) : a do x end\n"
         ^ main_of ("    let g = keep(fn n -> " ^ reads_in "n" ^ ")\n    let _ = g(1)")) );
    ( "an unannotated public parameter stays inferred",
      clean
        (reads_a_file
         ^ "  fn apply(f, x : Int) : Int do f(x) end\n"
         ^ main_of ("    let _ = apply(fn n -> " ^ reads_in "n" ^ ", 1)")) );
    ( "a capture variable accepts a capturing closure",
      clean
        (reads_a_file
         ^ "  fn apply(f : Int -> Int needs c, x : Int) : Int needs c do f(x) end\n"
         ^ main_of ("    let _ = apply(fn n -> " ^ reads_in "n" ^ ", 1)")) );
    ( "a bare result type captures nothing",
      finds
        ("  type Client = Client(String -> Result(String, String))\n" ^ reads_a_file
         ^ "  fn new() : Client do Client(fn c -> report(c)) end\n  fn main() do () end")
        "capture_exceeds_signature"
        [ "`new`'s result type `Client` means a `Client` that captures nothing, but the value it returns reaches `IO.FileRead`";
          "write `(Client needs IO.FileRead)`" ] );
    ( "a bare arrow result that captures a parameter",
      finds
        "  fn twice(f : Int -> Int needs c) : Int -> Int do fn x -> f(f(x)) end\n  fn main() do () end"
        "capture_exceeds_signature" [ "also runs what `f` carries" ] );
    ( "a bare result that captures nothing",
      clean "  fn inc() : Int -> Int do fn x -> x + 1 end\n  fn main() do () end" );
    ( "a function that runs a variable its clause does not list",
      finds
        "  fn each(f : Int -> Int needs c, x : Int) : Int do f(x) end\n  fn main() do () end"
        "capture_unlisted_call"
        [ "`each` runs `f`, which may use what `c` stands for, but `each`'s needs clause does not list `c`" ] );
    ( "a clause that lists it",
      clean "  fn each(f : Int -> Int needs c, x : Int) : Int needs c do f(x) end\n  fn main() do () end" );
    ( "a clause with scopes and the variable",
      clean
        "  fn each(f : Int -> Int needs c, x : Int) : Int needs IO.Console, c do\n\
        \    println(\"x\")\n\
        \    f(x)\n\
        \  end\n\
        \  fn main() do () end" );
    ( "forwarding the parameter runs it too",
      finds
        "  fn each(xs : List(Int), f : Int -> Int needs c) : List(Int) do List.map(xs, f) end\n  fn main() do () end"
        "capture_unlisted_call" [ "`each` runs `f`" ] );
    ( "forwarding with the variable listed",
      clean
        "  fn each(xs : List(Int), f : Int -> Int needs c) : List(Int) needs c do List.map(xs, f) end\n  fn main() do () end" );
    ( "returning the parameter is not running it",
      clean "  fn id_fn(f : Int -> Int needs c) : (Int -> Int needs c) do f end\n  fn main() do () end" );
    ( "a scoped callback with a capture variable",
      clean
        "  fn opening(p : String, body : scoped File.Handle -> a needs c) : Result(Result(a, File.FileError), CapError) needs c do\n\
        \    File.with_open(p, body)\n\
        \  end\n\
        \  fn main() do\n\
        \    let _ = opening(\"x\", fn h ->\n\
        \      let t = Authority.must(Task.async(fn () -> File.read_line(h)))\n\
        \      Task.await(t))\n\
        \    ()\n\
        \  end" );
    ( "a two-argument callback's set covers the whole chain",
      clean
        "  fn fold(f : Int -> Int -> Int needs c, x : Int) : Int needs c do f(x, x) end\n\
        \  fn main() do\n\
        \    let _ = fold(fn (a, b) -> do\n\
        \      println(\"x\")\n\
        \      a + b\n\
        \    end, 1)\n\
        \    ()\n\
        \  end" );
    ( "a private function is inferred",
      clean
        (reads_a_file
         ^ "  pfn apply(f, x : Int) : Int do f(x) end\n"
         ^ main_of ("    let _ = apply(fn n -> " ^ reads_in "n" ^ ", 1)")) );
    ( "forge fix adds a variable to the parameter and the clause",
      fixes_to
        (reads_a_file
         ^ "  fn apply(f : Int -> Int, x : Int) : Int do f(x) end\n"
         ^ main_of ("    let _ = apply(fn n -> " ^ reads_in "n" ^ ", 1)"))
        [ "fn apply(f : Int -> Int needs c, x : Int) : Int needs c do" ] );
    ( "forge fix adds the variable to an existing clause",
      fixes_to
        "  fn each(f : Int -> Int needs c, x : Int) : Int needs IO.Console do\n\
        \    println(\"x\")\n\
        \    f(x)\n\
        \  end\n\
        \  fn main() do () end"
        [ ": Int needs IO.Console, c do" ] );
    ( "forge fix writes the result's set",
      fixes_to
        ("  type Client = Client(String -> Result(String, String))\n" ^ reads_a_file
         ^ "  fn new() : Client do Client(fn c -> report(c)) end\n  fn main() do () end")
        [ "fn new() : (Client needs IO.FileRead) do" ] );
    ( "forge fix names a parameter's variable in the result",
      fixes_to
        "  fn twice(f : Int -> Int needs c) : Int -> Int do fn x -> f(f(x)) end\n  fn main() do () end"
        [ "fn twice(f : Int -> Int needs c) : (Int -> Int needs c) do" ] );
    ( "forge fix picks a fresh name per parameter",
      fixes_to
        (reads_a_file
         ^ "  fn both(f : Int -> Int, g : Int -> Int, x : Int) : Int do f(g(x)) end\n"
         ^ main_of ("    let _ = both(fn n -> " ^ reads_in "n" ^ ", fn n -> " ^ reads_in "n" ^ ", 1)"))
        [ "fn both(f : Int -> Int needs c, g : Int -> Int needs c2, x : Int) : Int needs c, c2 do" ] );
    ( "no result fix while the value runs an unannotated parameter",
      fun () ->
        (* `f` has no written type, so no set can name it: a fix writing only
           `IO.FileRead` would still be rejected (test/session's `mailbox`). *)
        let rc, out =
          march
            (reads_a_file
             ^ "  fn wrap(f) : Int -> Int do\n\
               \    fn x ->\n\
               \      let _ = report(\"a\")\n\
               \      f(x)\n\
               \  end\n\
               \  fn main() do () end")
        in
        Alcotest.(check int) ("rejected:\n" ^ out) 1 rc;
        Alcotest.(check bool) ("names the parameter:\n" ^ out) true
          (contains out "Give `f` a capture variable");
        Alcotest.(check bool) ("offers no machine fix:\n" ^ out) false (contains out "`forge fix` applies it") );
    ( "forge fix writes a set of several scopes in parentheses",
      fixes_to
        (reads_a_file
         ^ "  fn mk() : Int -> Int do\n\
           \    fn x ->\n\
           \      let _ = println(\"x\")\n\
           \      " ^ reads_in "x" ^ "\n\
           \  end\n\
           \  fn main() do () end")
        [ "fn mk() : (Int -> Int needs (IO.Console, IO.FileRead)) do" ] );
    (* A set written on an arrow is the nearest one above the `Conn`s inside
       it: `(Conn -> Conn needs IO.FileRead)` would make the plug's result
       capture `IO.FileRead` too, and `halt` (bare: captures nothing) refuse
       it.  The fix writes `needs ()` on them instead. *)
    ( "the arrow-only set form makes a caller refuse the plug's result",
      finds (plug_program ~serve:"(Conn -> Conn needs IO.FileRead)") "capture_into_pure"
        [ "`conn` of `halt` takes a `Conn` that captures nothing, but this one captures `IO.FileRead`." ] );
    ( "forge fix keeps the positions inside a plug's set pure",
      fixes_to (plug_program ~serve:"Conn -> Conn")
        [ "fn serve(cfg : String) : ((Conn needs ()) -> (Conn needs ()) needs IO.FileRead) do" ] );
    ( "forge fix leaves the set on a plug's result when the result reaches it",
      fixes_to
        (plug_conn ^ reads_a_file
         ^ "  pfn hook(cfg : String, conn : Conn) : Conn do\n\
           \    match conn do\n\
           \      Conn(s, _) -> Conn(s, [fn x -> " ^ reads_in "x" ^ "])\n\
           \    end\n\
           \  end\n\
           \  fn socket(cfg : String) : Conn -> Conn do\n\
           \    fn conn -> hook(cfg, conn)\n\
           \  end\n\
           \  fn main() do () end")
        [ "fn socket(cfg : String) : ((Conn needs ()) -> Conn needs IO.FileRead) do" ] );
    ( "forge fix carries a plug's result fix to the wrappers that return it",
      (* bastion's `Static.serve*`: fixing the plug alone moves the error onto
         its wrappers, so the fix writes the set on them too *)
      fixes_to
        (plug_conn ^ reads_a_file ^ plug_halt
         ^ "  pfn handle(cfg : String, conn : Conn) : Conn do\n\
           \    match report(cfg) do\n\
           \      Ok(_) -> conn\n\
           \      Err(_) -> halt(conn)\n\
           \    end\n\
           \  end\n\
           \  fn serve_with_config(cfg : String) : Conn -> Conn do\n\
           \    fn conn -> handle(cfg, conn)\n\
           \  end\n\
           \  fn serve() : Conn -> Conn do\n\
           \    serve_with_config(\"x\")\n\
           \  end\n\
           \  fn serve_with_prefix(p : String) : Conn -> Conn do\n\
           \    let plug = serve_with_config(p)\n\
           \    fn conn -> plug(conn)\n\
           \  end\n\
           \  fn serve_default() : Conn -> Conn do\n\
           \    serve()\n\
           \  end\n\
           \  fn pipeline(conn : Conn) : Conn do\n\
           \    let plug = serve_default()\n\
           \    halt(plug(halt(conn)))\n\
           \  end\n\
           \  fn main() do () end")
        [ "fn serve_with_config(cfg : String) : ((Conn needs ()) -> (Conn needs ()) needs IO.FileRead) do";
          "fn serve() : ((Conn needs ()) -> (Conn needs ()) needs IO.FileRead) do";
          "fn serve_with_prefix(p : String) : ((Conn needs ()) -> (Conn needs ()) needs IO.FileRead) do";
          "fn serve_default() : ((Conn needs ()) -> (Conn needs ()) needs IO.FileRead) do" ] );
    ( "forge fix keeps the positions inside a plug parameter's variable pure",
      fixes_to
        (plug_conn ^ reads_a_file ^ plug_halt
         ^ "  fn run(p : Conn -> Conn, conn : Conn) : Conn do\n\
           \    halt(p(halt(conn)))\n\
           \  end\n"
         ^ main_of
             "    let _ = run(fn conn -> match report(\"x\") do\n\
             \      Ok(_) -> conn\n\
             \      Err(_) -> halt(conn)\n\
             \    end, Conn(0, []))")
        [ "fn run(p : (Conn needs ()) -> (Conn needs ()) needs c, conn : Conn) : Conn needs c do" ] ) ]

(* Where a fix's edits land: never in another declaration, and inside the
   parameter's type (whole-branch review, 2026-12-01). *)
let placement_cases =
  [ ( "a guarded function's fix does not edit the next function",
      fun () ->
        let after, _, _ =
          fixed
            "  fn greeter(n : Int) : Int -> Int when n > 0 do\n\
            \    fn x ->\n\
            \      let _ = println(\"hi\")\n\
            \      x + n\n\
            \  end\n\
            \  fn twice(x : Int) : Int do\n\
            \    x * 2\n\
            \  end\n\
            \  fn main() do () end"
        in
        Alcotest.(check bool) ("`twice` is untouched:\n" ^ after) true (contains after "  fn twice(x : Int) : Int do\n") );
    ( "a default-argument function's fix does not edit the next function",
      fun () ->
        let after, _, _ =
          fixed
            "  fn each_one(xs : List(Int), f : Int -> Int needs c, k : Int \\\\ 1) : Int do\n\
            \    List.length(List.map(xs, f)) + k\n\
            \  end\n\
            \  fn helper(x : Int) : Int do\n\
            \    x\n\
            \  end\n\
            \  fn main() do () end"
        in
        Alcotest.(check bool) ("`helper` is untouched:\n" ^ after) true (contains after "  fn helper(x : Int) : Int do\n") );
    ( "a trailing comment after the type",
      fixes_to
        (reads_a_file
         ^ "  fn apply(\n    f : Int -> Int -- the callback\n  ) : Int do f(1) end\n"
         ^ main_of ("    let _ = apply(fn n -> " ^ reads_in "n" ^ ")"))
        [ "f : Int -> Int needs c -- the callback" ] ) ]

(* ── `--library`: capture_bare_callback ─────────────────────────────────── *)

(* A library package's public function with a bare callback parameter: its
   callers would get `capture_into_pure` at their own call for any capturing
   callback, an error they cannot fix in the library.  `--library` (forge
   passes it for `type = "lib"`) reports it at the definition, with the
   parameter edit `forge fix` applies. *)
let lib_body =
  "  type Box = Box(Int -> Int)\n\
  \  fn apply(f : Int -> Int, x : Int) : Int do\n\
  \    f(x)\n\
  \  end\n\
  \  fn register(name : String, on : String -> Unit, render : Int -> String) : String do\n\
  \    on(name)\n\
  \    render(1)\n\
  \  end\n\
  \  fn boxed(b : Box, x : Int) : Int do\n\
  \    match b do\n\
  \      Box(f) -> f(x)\n\
  \    end\n\
  \  end\n\
  \  fn pure_on_purpose(f : Int -> Int needs (), x : Int) : Int do\n\
  \    f(x)\n\
  \  end\n\
  \  fn already(f : Int -> Int needs c, x : Int) : Int needs c do\n\
  \    f(x)\n\
  \  end\n\
  \  fn generic(f : a, x : Int) : (a, Int) do\n\
  \    (f, x)\n\
  \  end\n\
  \  pfn hidden(f : Int -> Int) : Int do\n\
  \    f(1)\n\
  \  end\n\
  \  fn compose(f : Int -> Int, g : Int -> Int) : Int -> Int do\n\
  \    fn x -> g(f(x))\n\
  \  end\n"

let count_of hay needle =
  let n = String.length needle in
  let rec go i acc =
    if i + n > String.length hay then acc
    else if String.sub hay i n = needle then go (i + n) (acc + 1)
    else go (i + 1) acc
  in
  go 0 0

let test_library_warns () =
  let rc, out = march ~flags:"--check --library" lib_body in
  Alcotest.(check int) ("a warning, not an error:\n" ^ out) 0 rc;
  List.iter
    (fun frag -> Alcotest.(check bool) (Printf.sprintf "the output has %S:\n%s" frag out) true (contains out frag))
    [ "`apply`'s parameter `f` takes a function that captures nothing";
      "fn apply(f : Int -> Int needs c, x : Int) : Int needs c do";
      "`register`'s parameters `on` and `render` take functions that capture nothing";
      "on : String -> Unit needs c, render : Int -> String needs c2) : String needs c, c2 do";
      "`boxed`'s parameter `b` has type `Box`, whose functions capture nothing";
      "`compose`'s parameters `f` and `g`" ];
  (* apply, register, boxed, compose: not `needs ()`, `needs c`, a type
     variable or a pfn. *)
  Alcotest.(check int) ("four functions are reported:\n" ^ out) 4 (count_of out "[capture_bare_callback]")

let test_library_off_by_default () =
  let rc, out = march lib_body in
  Alcotest.(check int) ("clean:\n" ^ out) 0 rc;
  Alcotest.(check bool) ("no capture_bare_callback without --library:\n" ^ out) false
    (contains out "capture_bare_callback")

(* A function returning what its callback carries needs the variable on its
   result too, which the fix does not write: offered, never applied unasked. *)
let test_library_fix_tiers () =
  let _, out = march ~flags:"--check-json --library" lib_body in
  let lines = List.filter (fun l -> contains l "\"code\":\"capture_bare_callback\"") (String.split_on_char '\n' out) in
  let tier fn =
    match List.find_opt (fun l -> contains l (Printf.sprintf "`%s`'s" fn)) lines with
    | Some l when contains l "machine-applicable" -> "machine-applicable"
    | Some l when contains l "maybe-incorrect" -> "maybe-incorrect"
    | Some _ -> "other"
    | None -> "none"
  in
  Alcotest.(check string) ("apply's fix is applied:\n" ^ out) "machine-applicable" (tier "apply");
  Alcotest.(check string) ("compose's fix is only offered:\n" ^ out) "maybe-incorrect" (tier "compose")

(* `march check --library FILES` (what `forge build` runs for a library):
   the listed package's functions are reported, a dependency's are not. *)
let test_library_not_dependency () =
  let rc, out =
    two_packages ~cmd:"check --library"
      ~dep:"mod Dep do\n  fn apply(f : Int -> Int, x : Int) : Int do f(x) end\nend\n"
      ~app:"mod Main do\n  fn twice(f : Int -> Int, x : Int) : Int do f(f(x)) end\n  fn main() do\n    let _ = Dep.apply(fn x -> x, twice(fn x -> x, 1))\n    ()\n  end\nend\n" ()
  in
  Alcotest.(check int) ("clean:\n" ^ out) 0 rc;
  Alcotest.(check bool) ("the listed file's `twice` is reported:\n" ^ out) true (contains out "`twice`'s parameter `f`");
  Alcotest.(check bool) ("the dependency's `apply` is not:\n" ^ out) false (contains out "`apply`'s parameter")

(* Two modules declaring one type name: the one holding no function is not
   reported because the other's holds one (bastion's IslandSocket.SocketConfig
   against the stdlib's ChannelSocket.SocketConfig). *)
let test_library_same_type_name () =
  let rc, out =
    two_packages ~cmd:"check --library"
      ~dep:"mod Dep do\n  type Cfg = Cfg(Int -> Int)\n  fn run(c : Cfg needs c) : Int needs c do\n    match c do\n      Cfg(f) -> f(1)\n    end\n  end\nend\n"
      ~app:
        "mod Main do\n\
        \  type Cfg = Cfg(String)\n\
        \  type Box = Box(Int -> Int)\n\
        \  fn path(c : Cfg) : String do\n\
        \    match c do\n\
        \      Cfg(p) -> p\n\
        \    end\n\
        \  end\n\
        \  fn open(b : Box) : Int do\n\
        \    match b do\n\
        \      Box(f) -> f(1)\n\
        \    end\n\
        \  end\n\
        \  fn main() do\n\
        \    let _ = Dep.run(Dep.Cfg(fn x -> x))\n\
        \    let _ = open(Box(fn x -> x))\n\
        \    let _ = path(Cfg(\"x\"))\n\
        \    ()\n\
        \  end\n\
         end\n" ()
  in
  Alcotest.(check int) ("clean:\n" ^ out) 0 rc;
  Alcotest.(check bool) ("`open`, whose Box holds a function, is reported:\n" ^ out) true
    (contains out "`open`'s parameter `b`");
  Alcotest.(check bool) ("`path`, whose Cfg holds none, is not:\n" ^ out) false (contains out "`path`'s parameter")

(* A local helper that only wraps its parameter's function in a new closure
   does not make its parent "run" the parameter (bastion's `Cmd.map`); one
   that calls it still does. *)
let local_helper body =
  Printf.sprintf
    "mod M do\n\
    \  type Cmd(m) = CNone | CGet(String -> m)\n\
    \  fn map(cmd : Cmd(a) needs c2, f : a -> b needs c) : (Cmd(b) needs (c, c2)) needs c do\n\
    \    fn go(x : Cmd(a) needs c2) : (Cmd(b) needs (c, c2)) do\n\
    \      match x do\n\
    \      CNone -> CNone\n\
    \      CGet(h) -> %s\n\
    \      end\n\
    \    end\n\
    \    go(cmd)\n\
    \  end\n\
     end\n" body

let test_local_helper_wraps () =
  let rc, out = march ~flags:"--check --library" (local_helper "CGet(fn s -> f(h(s)))") in
  Alcotest.(check int) ("clean:\n" ^ out) 0 rc;
  Alcotest.(check bool) ("no capture_unlisted_call:\n" ^ out) false (contains out "capture_unlisted_call")

let test_local_helper_runs () =
  let _, out =
    march ~flags:"--check --library"
      (local_helper "let _ = h(\"x\")\n        CGet(fn s -> f(h(s)))")
  in
  Alcotest.(check bool) ("`map` runs `cmd`:\n" ^ out) true
    (contains out "capture_unlisted_call" && contains out "`map` runs `cmd`")

let library_cases =
  [ Alcotest.test_case "a local helper that only wraps a parameter" `Quick test_local_helper_wraps;
    Alcotest.test_case "a local helper that runs a parameter" `Quick test_local_helper_runs;
Alcotest.test_case "a bare callback parameter is reported, with its fix" `Quick test_library_warns;
    Alcotest.test_case "another module's type of the same name" `Quick test_library_same_type_name;
    Alcotest.test_case "off without --library" `Quick test_library_off_by_default;
    Alcotest.test_case "a fix that misses the result is only offered" `Quick test_library_fix_tiers;
    Alcotest.test_case "a dependency's functions are not reported" `Quick test_library_not_dependency ]

let tests =
  [ ( "captures",
      [ Alcotest.test_case "a pure lambda" `Quick test_lam_pure;
        Alcotest.test_case "a lambda's own operation" `Quick test_lam_own_op;
        Alcotest.test_case "literal and computed targets" `Quick test_lam_literal_and_computed_path;
        Alcotest.test_case "a closure that captures a closure" `Quick test_lam_captures_closure;
        Alcotest.test_case "a closure that creates a closure" `Quick test_lam_creates_closure;
        Alcotest.test_case "a lambda that calls its parameter" `Quick test_lam_calls_param;
        Alcotest.test_case "a local let does not generalise" `Quick test_local_let_no_generalise;
        Alcotest.test_case "data built and read" `Quick test_data_build_and_read;
        Alcotest.test_case "a closure taken out by a pattern" `Quick test_data_pattern;
        Alcotest.test_case "lists and options" `Quick test_data_list_option;
        Alcotest.test_case "branches join" `Quick test_branch_union;
        Alcotest.test_case "a local fn is a site" `Quick test_local_fn_site;
        Alcotest.test_case "a named function as a value" `Quick test_named_as_value;
        Alcotest.test_case "a clause narrows the function as a value" `Quick test_named_clause_narrows_value;
        Alcotest.test_case "a private higher-order function generalises" `Quick test_hof_polymorphic;
        Alcotest.test_case "a function that returns a capturing value" `Quick test_returns_capturing_value;
        Alcotest.test_case "laundering through polymorphic code" `Quick test_launder;
        Alcotest.test_case "recursion" `Quick test_recursion;
        Alcotest.test_case "interface methods: any impl" `Quick test_iface_union;
        Alcotest.test_case "a top-level let closure" `Quick test_toplevel_let_closure;
        Alcotest.test_case "a module-level restrict narrows nothing" `Quick test_toplevel_restrict_not_narrowed;
        Alcotest.test_case "a vault is invariant" `Quick test_vault_invariant;
        Alcotest.test_case "authority checks: literal, named by the caller, computed" `Quick test_authority_check_kinds;
        Alcotest.test_case "what is not modelled is not tracked, never smaller" `Quick
          test_unmodelled_is_unknown_not_smaller;
        Alcotest.test_case "review: a local fn that calls itself" `Quick test_review_local_fn_recursion;
        Alcotest.test_case "review: mutually recursive declared types" `Quick test_review_mutual_types;
        Alcotest.test_case "review: an or-pattern binding different parts" `Quick test_review_or_pattern;
        Alcotest.test_case "review: one constructor name in two same-named types" `Quick test_review_same_named_types;
        Alcotest.test_case "review: a builtin that runs registered callbacks" `Quick test_review_logger_dispatch;
        Alcotest.test_case "restrict" `Quick test_restrict;
        Alcotest.test_case "a clause narrows a lambda" `Quick test_clause_narrows_lambda;
        Alcotest.test_case "a named value inside a restrict" `Quick test_restrict_named_value;
        Alcotest.test_case "spawns are charged" `Quick test_spawn_charged;
        Alcotest.test_case "a function value created inside a mock is not tracked" `Quick test_mock_not_tracked ] );
    ( "scoped",
      [ Alcotest.test_case "the marker parses in a callback type" `Quick test_scoped_parses;
        Alcotest.test_case "scoped is still an ordinary name" `Quick test_scoped_is_still_a_name;
        Alcotest.test_case "the marker anywhere else is an error" `Quick test_scoped_misplaced;
        Alcotest.test_case "scoped with affine or linear, either order" `Quick test_scoped_affine ] );
    ( "signature syntax",
      [ Alcotest.test_case "every written form parses" `Quick test_signature_forms_parse;
        Alcotest.test_case "a clause of variables sets no limit" `Quick test_clause_of_variables_sets_no_limit;
        Alcotest.test_case "the formatter keeps every form" `Quick test_signature_forms_format ] );
    ("escape", List.map (fun (n, f) -> Alcotest.test_case n `Quick f) escape_cases);
    ("no escape", List.map (fun (n, f) -> Alcotest.test_case n `Quick f) accepted_cases);
    ( "the escape check",
      [ Alcotest.test_case "does not run when no scoped function is named" `Quick test_pass_skipped;
        Alcotest.test_case "a crash in the pass is an internal compiler error" `Quick test_pass_crash_is_an_ice;
        Alcotest.test_case "an impl method is checked" `Quick test_escape_in_impl_method ] );
    ("review", List.map (fun (n, f) -> Alcotest.test_case n `Quick f) review_cases);
    ("written signatures", List.map (fun (n, f) -> Alcotest.test_case n `Quick f) signature_cases);
    ("bare signatures", List.map (fun (n, f) -> Alcotest.test_case n `Quick f) bare_cases);
    ("callers see the written scheme", List.map (fun (n, f) -> Alcotest.test_case n `Quick f) written_scheme_cases);
    ( "dependency code",
      [ Alcotest.test_case "a dependency's findings are errors" `Quick test_dependency_errors;
        Alcotest.test_case "a call held to a dependency's signature errors" `Quick test_call_into_dependency_errors;
        Alcotest.test_case "the entry package's are errors" `Quick test_entry_package_errors;
        Alcotest.test_case "a dependency errors under `march check`" `Quick test_dependency_errors_under_check;
        Alcotest.test_case "a returned function's written parameter is checked at the caller" `Quick
          test_dependency_returned_param_at_caller;
        Alcotest.test_case "a returned function's written parameter: a pure value is clean" `Quick
          test_dependency_returned_param_clean;
        Alcotest.test_case "a bare parameter is checked at the caller, not in the body" `Quick
          test_dependency_param_at_caller_only;
        Alcotest.test_case "a written input's scopes seed the dependency's body" `Quick
          test_dependency_written_input_seeds_body;
        Alcotest.test_case "a dependency's bare result arrow is an error" `Quick test_dependency_bare_arrow_errors;
        Alcotest.test_case "`forge fix` fixes a dependency's bare arrow" `Quick test_dependency_forge_fix;
        Alcotest.test_case "a topology's generated work-entry adapters are exempt" `Quick
          test_generated_work_entry_exempt;
        Alcotest.test_case "a shared seed env collects no earlier check's bodies" `Quick
          test_seed_env_keeps_no_bodies ] );
    ("fix placement", List.map (fun (n, f) -> Alcotest.test_case n `Quick f) placement_cases);
    ("library lint (--library)", library_cases) ]
