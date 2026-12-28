(* `forge audit --paths` (forge/march/paths.march, Datalog rules over `forge
   facts`) against a plain reference.

   Each generated case is a project with two packages under it, written to
   disk twice: the version that is recorded with `forge audit --record`, and a
   version after an upgrade.  The reference knows the call graph it wrote, so
   it works out with an ordinary graph search which calls reach what.  The
   real forge must record exactly those calls, and must report exactly the
   calls that reach more, the calls that are new, and the code that uses a
   gained capability out of the project's reach.  Which of several chains is
   printed is the engine's choice, so a chain is checked for being one.

   Fixed cases cover what the generator does not: a lock file without the
   section, a value whose origin is unknown, and `forge deps` explaining a
   refusal and accepting it. *)

let env_path v =
  match Sys.getenv_opt v with
  | None | Some "" -> Printf.eprintf "test_audit_paths: %s is not set (see forge/test/dune).\n" v; exit 2
  | Some p -> if Filename.is_relative p then Filename.concat (Sys.getcwd ()) p else p

let forge = lazy (env_path "MARCH_TEST_FORGE_BIN")
let march = lazy (env_path "MARCH_TEST_BIN")
let stdlib = lazy (env_path "MARCH_TEST_STDLIB_DIR")
let work = lazy (Filename.temp_dir "forge_audit_paths" "")

let read f = In_channel.with_open_bin f In_channel.input_all
let mk root rel text =
  let f = Filename.concat root rel in
  ignore (Sys.command ("mkdir -p " ^ Filename.quote (Filename.dirname f)));
  Out_channel.with_open_bin f (fun oc -> output_string oc text)

let bin = lazy (
  let d = Filename.concat (Lazy.force work) "bin" in
  ignore (Sys.command ("mkdir -p " ^ d));
  Unix.symlink (Lazy.force march) (Filename.concat d "march");
  d)

(* The shell text of one forge run in [dir], its output kept in [out]. *)
let cmd ~home dir args out =
  Printf.sprintf "(cd %s && env -i PATH=%s:/usr/bin:/bin HOME=%s MARCH_STDLIB=%s %s %s > %s 2>&1; echo \"exit $?\" >> %s)"
    dir (Lazy.force bin) home (Lazy.force stdlib) (Lazy.force forge) args out out

let run ~home dir args =
  let out = Filename.temp_file ~temp_dir:(Lazy.force work) "out" ".txt" in
  ignore (Sys.command (cmd ~home dir args out));
  read out

(* ── A generated project ─────────────────────────────────────────────── *)

(* What a function calls to use a capability, and that capability. *)
let leaves = [ ("Socket.connect", "IO.NetConnect"); ("File.read", "IO.FileRead"); ("System.now", "IO.Clock") ]

type fn = { name : string; calls : string list; uses : string list }   (* calls: functions; uses: leaves *)
type version = { shop : fn list; da : fn list; db : fn list }

let all v = v.shop @ v.da @ v.db
let package f = match f.[0] with 'S' -> "shop" | 'A' -> "da" | _ -> "db"
let find v n = List.find (fun f -> f.name = n) (all v)

let rng = Random.State.make [| 20261228 |]
let pick n = Random.State.int rng n
let choose xs = List.nth xs (pick (List.length xs))

(* Up to [k] of [xs]. *)
let some k xs = if xs = [] then [] else List.sort_uniq compare (List.init (pick (k + 1)) (fun _ -> choose xs))

let names m n = List.init n (fun i -> Printf.sprintf "%s.f%d" m i)

let version () =
  let s = "Shop.main" :: names "Shop" 3 and a = names "Aa" 5 and b = names "Bb" 4 in
  (* shop calls all, da calls itself and db, db calls itself. *)
  let mk pool leafy n =
    { name = n; calls = List.filter (fun c -> c <> "Shop.main") (some 3 pool);
      uses = (if leafy && pick 3 = 0 then [ fst (choose leaves) ] else []) }
  in
  { shop = List.map (mk (s @ a @ b) false) s; da = List.map (mk (a @ b) true) a; db = List.map (mk b true) b }

(* An upgrade: some functions of the packages, and now and then one of the
   project's, get new bodies. *)
let upgrade v =
  let w = version () in
  let swap odds old fresh = List.map2 (fun o n -> if pick odds = 0 then n else o) old fresh in
  { shop = swap 6 v.shop w.shop; da = swap 3 v.da w.da; db = swap 3 v.db w.db }

let closure v start =
  let rec go seen = function
    | [] -> seen
    | n :: rest -> if List.mem n seen then go seen rest else go (n :: seen) ((find v n).calls @ rest)
  in
  go [] start

let sorted xs = List.sort_uniq compare xs
let caps_of v n = sorted (List.concat_map (fun f -> List.map (fun u -> List.assoc u leaves) (find v f).uses) (closure v [ n ]))
let entries v =
  sorted (List.concat_map (fun f -> List.filter (fun c -> package c <> "shop") f.calls) v.shop)
let declared v fns = sorted (List.concat_map (fun f -> caps_of v f.name) fns)

let source v m fns =
  let caps = (if m = "Shop" then [ "IO.Console" ] else []) @ declared v fns in
  let use = function
    | "Socket.connect" -> "(match Socket.connect(\"h\", 80) do\n      Ok(Ok(s)) -> Socket.close(s)\n        1\n      _ -> 0\n    end)"
    | "File.read" -> "(match File.read(\"p\") do\n      Ok(Ok(t)) -> string_byte_length(t)\n      _ -> 0\n    end)"
    | _ -> "(match System.now() do\n      Ok(_) -> 1\n      _ -> 0\n    end)"
  in
  let body f = String.concat " + " ("1" :: List.map (fun c -> c ^ "()") f.calls @ List.map use f.uses) in
  let short n = List.nth (String.split_on_char '.' n) 1 in
  Printf.sprintf "mod %s do\n%s%send\n" m
    (String.concat "" (List.map (Printf.sprintf "  needs %s\n") caps))
    (String.concat ""
       (List.map
          (fun f ->
             if short f.name = "main" then Printf.sprintf "  @[no_warn_recursion]\n  fn main() do\n    let n = %s\n    println(int_to_string(n))\n  end\n" (body f)
             else Printf.sprintf "  @[no_warn_recursion]\n  fn %s() : Int do\n    %s\n  end\n" (short f.name) (body f))
          fns))

let toml name kind deps =
  Printf.sprintf "[package]\nname = \"%s\"\nversion = \"0.1.0\"\ntype = \"%s\"\n%s\n[deps]\n%s" name kind
    (if kind = "app" then "entrypoint = \"src/shop.march\"\n" else "")
    (String.concat "" (List.map (fun d -> Printf.sprintf "%s = { path = \"../%s\" }\n" d d) deps))

let write dir v =
  mk dir "shop/forge.toml" (toml "shop" "app" [ "da"; "db" ]);
  mk dir "da/forge.toml" (toml "da" "lib" [ "db" ]);
  mk dir "db/forge.toml" (toml "db" "lib" []);
  mk dir "shop/src/shop.march" (source v "Shop" v.shop);
  mk dir "da/lib/aa.march" (source v "Aa" v.da);
  mk dir "db/lib/bb.march" (source v "Bb" v.db)

(* ── The reference ───────────────────────────────────────────────────── *)

type said = Now of string * string | New_call of string * string | Idle of string * string * string   (* pkg, cap, fn *)

let expected old v =
  let was = entries old and is = entries v in
  let per_entry =
    List.concat_map
      (fun f ->
         let caps = caps_of v f in
         if List.mem f was then
           List.filter_map (fun c -> if List.mem c (caps_of old f) then None else Some (Now (f, c))) caps
         else List.map (fun c -> New_call (f, c)) caps)
      is
  in
  let used = closure v is in
  let idle (pkg, before, after) =
    let gained = List.filter (fun c -> not (List.mem c (declared old before))) (declared v after) in
    List.concat_map
      (fun c ->
         List.filter_map
           (fun f ->
              if List.exists (fun u -> List.assoc u leaves = c) f.uses && not (List.mem f.name used)
              then Some (Idle (pkg, c, f.name)) else None)
           after)
      gained
  in
  sorted (per_entry @ idle ("da", old.da, v.da) @ idle ("db", old.db, v.db))

let show = function
  | Now (f, c) -> Printf.sprintf "%s now reaches %s" f c
  | New_call (f, c) -> Printf.sprintf "%s is a new call: %s" f c
  | Idle (p, c, f) -> Printf.sprintf "%s: %s uses %s out of reach" p f c

let words l = List.filter (( <> ) "") (String.split_on_char ' ' l)

(* The report back as data, with the chain printed under each answer. *)
let parse out =
  let rec go pkg idle acc = function
    | [] -> List.rev acc
    | l :: rest ->
      match words l, rest with
      | [ f; "now"; "reaches"; c ], chain :: rest -> go pkg None ((Now (f, c), Some chain) :: acc) rest
      | [ f; "is"; "a"; "new"; "call,"; "and"; "reaches"; c ], chain :: rest -> go pkg None ((New_call (f, c), Some chain) :: acc) rest
      | "it" :: "also" :: "uses" :: c :: _, _ -> go pkg (Some c) acc rest
      | [ w ], _ when l.[0] <> ' ' -> go w None acc rest
      | [ f ], _ -> (match idle with Some c -> go pkg idle ((Idle (pkg, c, f), None) :: acc) rest | None -> go pkg None acc rest)
      | _ -> go pkg None acc rest
  in
  go "" None [] (String.split_on_char '\n' out)

(* A chain starts in the project, at `main` when `main` gets to the call
   without leaving the project, takes only real calls, passes the function it
   explains as the first one outside, visits nothing twice, and ends where
   the capability is used. *)
let check_chain v f cap chain =
  let steps = List.map String.trim (Str.split (Str.regexp_string " -> ") (String.trim chain)) in
  let fail why = Alcotest.failf "%s reaches %s: %s: %s" f cap why chain in
  if List.length (sorted steps) <> List.length steps then fail "a step is there twice";
  let holds n = List.exists (fun u -> List.assoc u leaves = cap) (find v n).uses in
  (* The compiler counts some leaves against their caller, so the chain ends
     at either. *)
  let rec walk = function
    | [ last ] when not (List.mem_assoc last leaves) -> if not (holds last) then fail "it does not end in the capability"
    | a :: [ leaf ] when List.mem_assoc leaf leaves ->
      if not (List.mem leaf (find v a).uses && List.assoc leaf leaves = cap) then fail "it does not end in the capability"
    | a :: (b :: _ as rest) -> if not (List.mem b (find v a).calls) then fail "a step is not a call"; walk rest
    | _ -> fail "it is too short"
  in
  walk steps;
  (match List.find_opt (fun s -> package s <> "shop") steps with
   | Some g when g = f -> ()
   | _ -> fail "it enters the packages somewhere else");
  let rec home seen = function
    | [] -> seen
    | n :: rest ->
      if List.mem n seen || package n <> "shop" then home seen rest else home (n :: seen) ((find v n).calls @ rest)
  in
  let from_main = List.exists (fun n -> List.mem f (find v n).calls) (home [] [ "Shop.main" ]) in
  if from_main && List.hd steps <> "Shop.main" then fail "main gets there, and it does not start at main"

(* The [[call]] tables of a lock file. *)
let recorded text =
  let quoted l = List.filteri (fun i _ -> i mod 2 = 1) (String.split_on_char '"' l) in
  let rec go acc = function
    | "[[call]]" :: f :: p :: r :: rest ->
      go ((List.hd (quoted f), List.hd (quoted p), quoted r) :: acc) rest
    | _ :: rest -> go acc rest
    | [] -> List.rev acc
  in
  go [] (String.split_on_char '\n' text)

let has text part = try ignore (Str.search_forward (Str.regexp_string part) text 0); true with Not_found -> false
let must text part = if not (has text part) then Alcotest.failf "expected %S in:\n%s" part text
let must_not text part = if has text part then Alcotest.failf "did not expect %S in:\n%s" part text

let cases = 16

(* All cases are run by one shell, four at a time. *)
let test_generated () =
  let root = Lazy.force work in
  let plan =
    List.init cases (fun i ->
        let old = version () in
        let v = upgrade old in
        let dir = Filename.concat root (Printf.sprintf "case%d" i) in
        write dir old;
        let after = Filename.concat dir "after" in
        write after v;
        (dir, old, v))
  in
  let job (dir, _, _) =
    let shop = Filename.concat dir "shop" and home = Filename.concat dir "home" in
    Printf.sprintf "mkdir -p %s; %s; cp %s/forge.caps.lock %s/lock; for p in shop da db; do cp -r %s/after/$p %s/; done; %s" home
      (cmd ~home shop "audit --record" (dir ^ "/record.txt")) shop dir dir dir
      (cmd ~home shop "audit --paths" (dir ^ "/paths.txt"))
  in
  let script = Filename.concat root "run.sh" in
  Out_channel.with_open_bin script (fun oc ->
      List.iteri
        (fun i p -> Printf.fprintf oc "{ %s; } &\n%s" (job p) (if i mod 4 = 3 then "wait\n" else ""))
        plan;
      output_string oc "wait\n");
  ignore (Sys.command ("sh " ^ script));
  let now = ref 0 and fresh = ref 0 and idle = ref 0 in
  List.iter
    (fun (dir, old, v) ->
       let record = read (dir ^ "/record.txt") and out = read (dir ^ "/paths.txt") in
       must record "exit 0";
       must_not record "not recorded";
       must out "exit 0";
       let want = List.map (fun f -> (f, package f, caps_of old f)) (entries old) in
       Alcotest.(check (list (triple string string (list string)))) (dir ^ ": recorded calls") want (recorded (read (dir ^ "/lock")));
       let got = parse out in
       List.iter (fun (a, _) -> incr (match a with Now _ -> now | New_call _ -> fresh | Idle _ -> idle)) got;
       Alcotest.(check (list string)) (dir ^ ": the report") (List.map show (expected old v)) (List.map show (sorted (List.map fst got)));
       List.iter
         (function
           | (Now (f, c) | New_call (f, c)), Some chain -> check_chain v f c chain
           | _ -> ())
         got)
    plan;
  if min !now (min !fresh !idle) < 3 then
    Alcotest.failf "too few answers to trust: %d now, %d new calls, %d idle" !now !fresh !idle

(* ── Fixed cases ─────────────────────────────────────────────────────── *)

let fixed name =
  let dir = Filename.concat (Lazy.force work) name in
  let home = Filename.concat dir "home" in
  ignore (Sys.command ("mkdir -p " ^ home));
  mk dir "shop/forge.toml" (toml "shop" "app" [ "da" ]);
  mk dir "da/forge.toml" (toml "da" "lib" []);
  mk dir "shop/src/shop.march"
    "mod Shop do\n  needs IO.Console, IO.FileRead\n  fn main() do\n    println(int_to_string(Aa.size(\"p\")))\n  end\nend\n";
  (dir, fun args -> run ~home (Filename.concat dir "shop") args)

let plain = "mod Aa do\n  fn size(p : String) : Int do string_byte_length(p) end\nend\n"
let reads =
  "mod Aa do\n  needs IO.FileRead\n  fn size(p : String) : Int do\n    match File.read(p) do\n      Ok(Ok(t)) -> string_byte_length(t)\n      _ -> 0\n    end\n  end\nend\n"

let without_calls text = Str.string_before text (Str.search_forward (Str.regexp_string "[calls]") text 0)

let test_old_lock () =
  let dir, forge = fixed "old_lock" in
  mk dir "da/lib/aa.march" reads;
  let lock = Filename.concat dir "shop/forge.caps.lock" in
  must (forge "audit --record") "exit 0";
  let full = read lock in
  Out_channel.with_open_bin lock (fun oc -> output_string oc (without_calls full));
  let out = forge "audit --paths" in
  must out "has no recorded calls";
  must out "  Aa.size reaches IO.FileRead\n    Shop.main -> Aa.size";
  must_not out "new call";
  (* The rest of the audit reads either file, and recording is stable. *)
  must (forge "audit") "capabilities unchanged";
  must (forge "audit --record") "exit 0";
  Alcotest.(check string) "recorded again" full (read lock);
  (* A recorded capability covers its parts. *)
  Out_channel.with_open_bin lock (fun oc ->
      output_string oc (Str.global_replace (Str.regexp_string "reaches = [\"IO.FileRead\"]") "reaches = [\"IO\"]" full));
  must (forge "audit --paths") "no call into a dependency reaches a capability that was not recorded"

let test_unknown_value () =
  let dir, forge = fixed "unknown" in
  mk dir "da/lib/aa.march"
    "mod Aa do\n  type AaBox = AaBox(String -> Int)\n  fn run(b : AaBox, p : String) : Int do\n    match b do AaBox(f) -> f(p) end\n  end\n  fn size(p : String) : Int do run(AaBox(fn s -> string_byte_length(s)), p) end\nend\n";
  must (forge "audit --record") "exit 0";
  let out = forge "audit --paths" in
  must out "This may not be everything";
  must out "  Aa.run"

let test_deps_gate () =
  let dir, forge = fixed "gate" in
  let shop = Filename.concat dir "shop" in
  mk dir "da/lib/aa.march" plain;
  must (forge "deps") "exit 0";
  must (forge "audit --record") "exit 0";
  mk dir "da/lib/aa.march" reads;
  let lock = Filename.concat shop "forge.caps.lock" in
  let before = read lock in
  (* The hash of a path dependency is in forge.lock, so `forge deps` sees it move. *)
  let out = forge "deps" in
  must out "exit 1";
  must out "now ALSO needs: IO.FileRead";
  must out "da\n  Aa.size now reaches IO.FileRead\n    Shop.main -> Aa.size";
  Alcotest.(check string) "a refusal leaves the file alone" before (read lock);
  must (forge "deps --accept-caps") "exit 0";
  Alcotest.(check (list (triple string string (list string)))) "accepted calls" [ ("Aa.size", "da", [ "IO.FileRead" ]) ] (recorded (read lock));
  must (forge "audit --paths") "no call into a dependency reaches a capability that was not recorded"

let test_flags () =
  let _, forge = fixed "flags" in
  List.iter (fun f -> must (forge ("audit --paths " ^ f)) "cannot be combined")
    [ "--record"; "--inferred"; "--narrow"; "--why IO" ]

let () =
  Alcotest.run "audit_paths"
    [ ("generated", [ Alcotest.test_case "recorded and reported as a graph search says" `Quick test_generated ]);
      ("fixed",
       [ Alcotest.test_case "a lock file without the calls" `Quick test_old_lock;
         Alcotest.test_case "a value of unknown origin is said" `Quick test_unknown_value;
         Alcotest.test_case "forge deps explains a refusal, and accepts" `Quick test_deps_gate;
         Alcotest.test_case "it does not combine with other reports" `Quick test_flags ]) ]
