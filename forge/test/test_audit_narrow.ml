(* `forge audit --narrow`: the smallest grant for each dependency
   (`march caps --reach` in lib/typecheck/typecheck.ml, the report in
   forge/march/narrow.march).

   Generated projects, each a small graph of packages.  For every one:
   - the proposals equal a plain reference: what the functions called from
     outside a package reach in the generated call graph;
   - safe: with every proposal written into forge.toml, `forge check` accepts
     the project;
   - tight: with one capability taken out of one proposal, it refuses.

   The last two ask the real grant check, so they hold the reference to the
   compiler as well as the report to the reference.  Then one fixed project
   for each rule the generator does not reach.

   `--apply` is held to the same reference: from grants that are wide enough
   it must leave exactly the reference in forge.toml.  Its text edits are also
   compared byte for byte, one case per form of a dependency. *)

let resolve env_var =
  match Sys.getenv_opt env_var with
  | None | Some "" ->
    Printf.eprintf "test_audit_narrow: %s is not set. The dune rule must pass it (see forge/test/dune).\n" env_var;
    exit 2
  | Some rel -> if Filename.is_relative rel then Filename.concat (Sys.getcwd ()) rel else rel

let forge = lazy (resolve "MARCH_TEST_FORGE_BIN")
let march = lazy (resolve "MARCH_TEST_BIN")
let stdlib = lazy (resolve "MARCH_TEST_STDLIB_DIR")
let forge_march = lazy (resolve "MARCH_TEST_FORGE_MARCH_DIR")
let read file = In_channel.with_open_bin file In_channel.input_all
let write file text = Out_channel.with_open_bin file (fun oc -> output_string oc text)

(* A scratch tree with a private HOME and a bin/ whose `march` is the compiler
   under test. *)
let work =
  lazy
    (let t = Filename.temp_dir "forge_narrow" "" in
     let t = try Unix.realpath t with _ -> t in
     Unix.mkdir (Filename.concat t "home") 0o755;
     Unix.mkdir (Filename.concat t "bin") 0o755;
     Unix.symlink (Lazy.force march) (Filename.concat (Filename.concat t "bin") "march");
     t)

let mk root rel text =
  let file = Filename.concat root rel in
  ignore (Sys.command (Printf.sprintf "mkdir -p %s" (Filename.quote (Filename.dirname file))));
  write file text

(* Run forge in [dir] with a fixed environment: status, stdout, stderr. *)
let run ?(env = "") dir args =
  let t = Lazy.force work in
  let out = Filename.concat t "out.txt" and err = Filename.concat t "err.txt" in
  let status =
    Sys.command
      (Printf.sprintf "cd %s && env -i PATH=%s:/usr/bin:/bin HOME=%s MARCH_STDLIB=%s %s %s %s > %s 2> %s" (Filename.quote dir)
         (Filename.quote (Filename.concat t "bin")) (Filename.quote (Filename.concat t "home"))
         (Filename.quote (Lazy.force stdlib)) env (Filename.quote (Lazy.force forge)) args (Filename.quote out)
         (Filename.quote err))
  in
  (status, read out, read err)

let contains s sub =
  let n = String.length sub in
  let rec at i = i + n <= String.length s && (String.sub s i n = sub || at (i + 1)) in
  at 0

let has what text sub =
  if not (contains text sub) then Alcotest.failf "%s: no %S in\n%s" what sub text

let hasn't what text sub =
  if contains text sub then Alcotest.failf "%s: unwanted %S in\n%s" what sub text

(* ── Projects on disk ─────────────────────────────────────────────────── *)

type dep = { d_name : string; d_grant : string list option }

let toml_grant g = "grant = [" ^ String.concat ", " (List.map (Printf.sprintf "%S") g) ^ "]"

let table name deps =
  if deps = [] then ""
  else
    Printf.sprintf "\n[%s]\n%s" name
      (String.concat ""
         (List.map (fun d ->
              Printf.sprintf "%s = { path = \"../%s\"%s }\n" d.d_name d.d_name
                (match d.d_grant with None -> "" | Some g -> ", " ^ toml_grant g))
             deps))

let manifest ?(kind = "lib") ?(test_deps = []) name deps =
  Printf.sprintf "[package]\nname = %S\nversion = \"0.1.0\"\ntype = %S\n" name kind
  ^ table "deps" deps ^ table "test-deps" test_deps

let counter = ref 0
let fresh () =
  incr counter;
  Filename.concat (Lazy.force work) (Printf.sprintf "p%d" !counter)

(* The report as (package, first line, proposal). *)
let proposals (out : string) : (string * string list) list =
  let rec go name = function
    | [] -> []
    | l :: rest when String.starts_with ~prefix:"  propose: grant = [" l ->
      let inner = String.sub l 20 (String.length l - 21) in
      let caps =
        if inner = "" then []
        else List.map (fun s -> Scanf.sscanf (String.trim s) "%S" Fun.id) (String.split_on_char ',' inner) in
      (name, caps) :: go name rest
    | l :: rest when l <> "" && l.[0] <> ' ' ->
      go (match String.index_opt l ':' with Some i -> String.sub l 0 i | None -> l) rest
    | _ :: rest -> go name rest
  in
  go "" (String.split_on_char '\n' out)

(* A dependency's grant on the report's line for it. *)
let grant_shown (out : string) name : string list =
  let pre = name ^ ": grant = [" in
  match List.find_opt (String.starts_with ~prefix:pre) (String.split_on_char '\n' out) with
  | None -> Alcotest.failf "no grant shown for %s in\n%s" name out
  | Some l ->
    let from = String.length pre in
    (match String.sub l from (String.index_from l from ']' - from) with
     | "" -> []
     | inner -> List.map (fun s -> Scanf.sscanf (String.trim s) "%S" Fun.id) (String.split_on_char ',' inner))

let apply ?env dir = run ?env dir "audit --narrow --apply"
let applied dir =
  match apply dir with
  | 0, out, _ -> out
  | st, out, err -> Alcotest.failf "forge audit --narrow --apply exited %d\n%s%s" st out err

let narrow dir =
  match run dir "audit --narrow" with
  | 0, out, _ -> out
  | st, out, err -> Alcotest.failf "forge audit --narrow exited %d\n%s%s" st out err

(* ── Generated projects ───────────────────────────────────────────────── *)

let rng = Random.State.make [| 20261227 |]
let pick n = Random.State.int rng n
let chance n = pick n = 0

let ops =
  [ ("IO.Console", "println(\"x\")"); ("IO.FileRead", "File.read(\"/x\")");
    ("IO.FileWrite", "File.write(\"/x\", \"y\")"); ("IO.Clock", "System.now_ms()");
    ("IO.Random", "Crypto.random_bytes(4)"); ("IO.Process", "Process.env(\"X\")") ]

type fn = { pkg : string; name : string; uses : string list; calls : (string * string) list }

let modl pkg = "M" ^ pkg
let body f =
  List.map (fun c -> Printf.sprintf "    let _ = %s\n" (List.assoc c ops)) f.uses
  @ List.map (fun (p, g) ->
      Printf.sprintf "    let _ = %s(1)\n" (if p = f.pkg then g else modl p ^ "." ^ g)) f.calls
  |> String.concat ""

let gen_fns ~pkg ~callable =
  let rec go i acc =
    if i = 0 then List.rev acc
    else
      let own = List.map (fun f -> (f.pkg, f.name)) acc in
      let calls = List.filter (fun _ -> chance 3) (own @ callable) in
      let uses = List.filter (fun _ -> chance 5) (List.map fst ops) in
      go (i - 1) ({ pkg; name = Printf.sprintf "f%d" (List.length acc); uses; calls } :: acc)
  in
  go (2 + pick 3) []

let source f_pkg needs fns =
  Printf.sprintf "mod %s do\n%s\n%send\n" (modl f_pkg)
    (String.concat "" (List.map (Printf.sprintf "  needs %s\n") needs))
    (String.concat "\n"
       (List.map (fun f -> Printf.sprintf "  fn %s(n : Int) : Int do\n%s    n\n  end\n" f.name (body f)) fns))

let sorted = List.sort_uniq String.compare

let test_generated () =
  let safe = ref 0 and tight = ref 0 and narrowed = ref 0 in
  for _ = 1 to 4 do
    let base = fresh () in
    let names = List.init (2 + pick 3) (Printf.sprintf "d%d") in
    (* Each package may call the ones before it. *)
    let pkgs =
      List.fold_left (fun acc n ->
          let below = List.filter (fun _ -> not (chance 3)) (List.map fst acc) in
          let callable =
            List.concat_map (fun (p, fs) -> if List.mem p below then List.map (fun f -> (p, f.name)) fs else []) acc in
          acc @ [ (n, gen_fns ~pkg:n ~callable) ])
        [] names
    in
    let all = List.concat_map snd pkgs in
    let everything = List.map (fun f -> (f.pkg, f.name)) all in
    let app = gen_fns ~pkg:"app" ~callable:everything in
    let test_calls = List.filter (fun _ -> chance 6) everything in
    let fns = app @ all in
    let find (p, n) = List.find (fun f -> f.pkg = p && f.name = n) fns in
    let rec reach seen k =
      if List.mem k seen then seen else List.fold_left reach (k :: seen) (find k).calls in
    let caps_of k = sorted (List.concat_map (fun k -> (find k).uses) (reach [] k)) in
    (* A package's code runs when something outside it is called; only the
       modules the project refers to, directly or not, are in the program. *)
    let loaded =
      let start = List.map fst (List.concat_map (fun f -> f.calls) app @ test_calls) in
      let rec grow seen = function
        | [] -> seen
        | p :: rest when List.mem p seen -> grow seen rest
        | p :: rest ->
          grow (p :: seen)
            (List.concat_map (fun f -> List.map fst f.calls) (List.filter (fun f -> f.pkg = p) all) @ rest)
      in
      grow [ "app" ] start
    in
    let want ~tests p =
      List.concat_map (fun f -> if f.pkg <> p && List.mem f.pkg loaded then f.calls else []) fns
      @ (if tests then test_calls else [])
      |> List.filter (fun (q, _) -> q = p)
      |> List.concat_map caps_of |> sorted
    in
    let pool = [ "IO"; "IO.FileSystem"; "IO.Network" ] @ List.map fst ops in
    let grants =
      List.map (fun n -> { d_name = n; d_grant = (if chance 2 then None else Some (List.filter (fun _ -> chance 3) pool)) })
        names in
    List.iter (fun (p, fs) ->
        let below = sorted (List.concat_map (fun f -> List.map fst f.calls) fs) |> List.filter (( <> ) p) in
        mk base (p ^ "/forge.toml") (manifest p (List.map (fun d -> { d_name = d; d_grant = None }) below));
        mk base (p ^ "/lib/" ^ p ^ ".march") (source p (List.map fst ops) fs))
      pkgs;
    let dir = Filename.concat base "app" in
    let project deps = mk base "app/forge.toml" (manifest "app" deps) in
    project grants;
    mk base "app/lib/app.march" (source "app" (List.map fst ops) app);
    mk base "app/test/test_app.march"
      (Printf.sprintf "mod TestApp do\n%s\n  test \"calls\" do\n%s    assert true\n  end\nend\n"
         (String.concat "" (List.map (fun (c, _) -> "  needs " ^ c ^ "\n") ops))
         (String.concat "" (List.map (fun (p, g) -> Printf.sprintf "    let _ = %s.%s(1)\n" (modl p) g) test_calls)));
    let out = narrow dir in
    let got = proposals out in
    let final =
      List.map (fun d ->
          let want = want ~tests:true d.d_name in
          (match List.assoc_opt d.d_name got, d.d_grant with
           | Some g, _ ->
             Alcotest.(check (list string)) (d.d_name ^ ": proposed grant\n" ^ out) want (sorted g);
             incr narrowed
           | None, Some g ->
             Alcotest.(check (list string)) (d.d_name ^ ": a grant kept as it is\n" ^ out) want (sorted g)
           | None, None -> Alcotest.failf "%s has no grant and no proposal\n%s" d.d_name out);
          { d with d_grant = Some want })
        grants
    in
    (* --apply, from grants that hold at least what is needed. *)
    project
      (List.map (fun d ->
           { d with d_grant = Option.map (fun g -> List.sort_uniq String.compare (g @ want ~tests:true d.d_name)) d.d_grant })
          grants);
    ignore (applied dir);
    let after = narrow dir in
    has "nothing is left to narrow" after ", 0 proposals\n";
    List.iter (fun d ->
        Alcotest.(check (list string)) (d.d_name ^ ": applied grant\n" ^ after) (Option.get d.d_grant)
          (sorted (grant_shown after d.d_name)))
      final;
    project final;
    (match run dir "check" with
     | 0, _, _ -> incr safe
     | _, o, e -> Alcotest.failf "the proposals do not pass forge check\n%s%s\n%s" o e out);
    let droppable =
      List.concat_map (fun d -> List.map (fun c -> (d.d_name, c)) (want ~tests:false d.d_name)) final in
    match droppable with
    | [] -> ()
    | _ ->
      let name, cap = List.nth droppable (pick (List.length droppable)) in
      project
        (List.map (fun d ->
             if d.d_name <> name then d
             else { d with d_grant = Option.map (List.filter (( <> ) cap)) d.d_grant }) final);
      let st, _, err = run dir "check" in
      if st = 0 then Alcotest.failf "`%s` without `%s` still passes forge check\n%s" name cap out;
      has "the refusal" err "dep_grant_exceeded";
      incr tight
  done;
  (* The cases must be reached for the comparison to mean anything. *)
  if !safe < 4 || !tight < 3 || !narrowed < 6 then
    Alcotest.failf "too few cases: %d safe, %d tight, %d proposals" !safe !tight !narrowed

(* ── Fixed projects ───────────────────────────────────────────────────── *)

(* One dependency, one app module, perhaps one test file. *)
let simple ?grant ?(test_dep = false) ?test ~dep ~app () =
  let base = fresh () in
  let deps = [ { d_name = "sys"; d_grant = grant } ] in
  mk base "sys/forge.toml" (manifest "sys" []);
  mk base "sys/lib/sys.march" dep;
  mk base "app/forge.toml" (if test_dep then manifest ~test_deps:deps "app" [] else manifest "app" deps);
  mk base "app/lib/app.march" app;
  Option.iter (mk base "app/test/test_app.march") test;
  Filename.concat base "app"

let sys_files =
  "mod Sys do\n  needs IO\n  fn load(p : String) : Int do\n    let _ = File.read(p)\n    1\n  end\n\
   \  fn save(p : String) : Int do\n    let _ = File.write(p, \"x\")\n    1\n  end\n\
   \  fn pure(n : Int) : Int do n + 1 end\nend\n"
let app_calls f = Printf.sprintf "mod App do\n  needs IO.FileRead\n  needs IO.FileWrite\n  fn go() : Int do %s end\nend\n" f

let test_report_text () =
  let out = narrow (simple ~grant:[ "IO.FileSystem"; "IO.Clock" ] ~dep:sys_files ~app:(app_calls "Sys.load(\"a\")") ()) in
  Alcotest.(check string) "the whole report"
    "narrow: 1 dependency, 1 proposal\n\n\
     sys: grant = [\"IO.FileSystem\", \"IO.Clock\"]\n\
    \  propose: grant = [\"IO.FileRead\"]\n\
    \  IO.FileSystem: only IO.FileRead is needed\n\
    \  IO.Clock: nothing the project reaches needs it\n\
    \    IO.FileRead  App.go → Sys.load\n\n\
     note: read from the code as it is now, the project's tests included. Each line\n\
    \      after a proposal is one call chain that needs the capability. A grant a\n\
    \      dependency writes for its own dependencies is not judged.\n"
    out;
  let kept = narrow (simple ~grant:[ "IO.FileRead" ] ~dep:sys_files ~app:(app_calls "Sys.load(\"a\")") ()) in
  has "a grant that fits" kept "sys: grant = [\"IO.FileRead\"], as small as it can be";
  has "a grant that fits" kept "0 proposals";
  let short = narrow (simple ~grant:[ "IO.FileRead" ] ~dep:sys_files ~app:(app_calls "Sys.save(\"a\")") ()) in
  has "a grant that is too small" short "  IO.FileWrite: needed, and not granted"

let test_unused_and_pure () =
  let unused = narrow (simple ~dep:sys_files ~app:"mod App do\n  fn go() : Int do 1 end\nend\n" ()) in
  has "unused" unused "  propose: grant = []\n  nothing outside the package uses it";
  let pure = narrow (simple ~dep:sys_files ~app:"mod App do\n  fn go() : Int do Sys.pure(1) end\nend\n" ()) in
  has "pure" pure "sys: no grant\n  propose: grant = []\n";
  hasn't "pure" pure "nothing outside"

let test_scope_kept () =
  let dir =
    simple ~grant:[ "IO.FileRead(\"/etc\")"; "IO.FileWrite"; "IO.Clock" ] ~dep:sys_files
      ~app:(app_calls "Sys.load(\"/etc/a\")") () in
  let out = narrow dir in
  has "scoped" out "  propose: grant = [\"IO.FileRead(\\\"/etc\\\")\"]\n";
  has "scoped" out "entries with a scope are kept as written"

(* Only a test calls it: the report counts it, and `forge test` needs it. *)
let test_from_tests () =
  let test = "mod TestApp do\n  needs IO.FileRead\n  test \"loads\" do\n    assert Sys.load(\"a\") == 1\n  end\nend\n" in
  let dir = simple ~test_dep:true ~test ~dep:sys_files ~app:"mod App do\n  fn go() : Int do 1 end\nend\n" () in
  let out = narrow dir in
  has "test-only" out "  propose: grant = [\"IO.FileRead\"]";
  has "test-only" out "TestApp.test \"loads\" (line 3) → Sys.load"

(* A call through a function in a record cannot be traced. *)
let test_untraced () =
  let dep =
    "mod Sys do\n  needs IO.Clock\n  type Hook = { run : Int -> Int }\n\
    \  fn hooked(h : Hook) : Int do\n    let _ = System.now_ms()\n    h.run(1)\n  end\nend\n" in
  let out = narrow (simple ~dep ~app:"mod App do\n  fn go() : Int do Sys.hooked({ run: fn x -> x }) end\nend\n" ()) in
  has "untraced" out "no proposal: what this call does is not known: App.go → Sys.hooked";
  has "untraced" out "  what is known so far:\n    IO.Clock  App.go → Sys.hooked";
  hasn't "untraced" out "propose:"

(* C code counts for the whole package, called or not, as the check has it. *)
let test_foreign () =
  let dep =
    "mod Sys do\n  needs LibC, IO.Foreign\n  extern \"libc\" : Cap(LibC) do\n    fn labs(n : Int) : Int\n  end\n\
    \  fn magnitude(n : Int) : Int do labs(n) end\n  fn pure(n : Int) : Int do n + 1 end\nend\n" in
  let app = "mod App do\n  fn go() : Int do Sys.pure(1) end\nend\n" in
  let out = narrow (simple ~dep ~app ()) in
  has "extern" out "  propose: grant = [\"IO.Foreign\"]";
  let status g = let st, _, _ = run (simple ~grant:g ~dep ~app ()) "check" in st in
  Alcotest.(check int) "the proposal passes" 0 (status [ "IO.Foreign" ]);
  Alcotest.(check bool) "an empty grant does not" true (status [] <> 0)

(* A module-level binding runs whether or not anything names it. *)
let test_module_let () =
  let dep = "mod Sys do\n  needs IO.Clock\n  let started = System.now_ms()\n  fn pure(n : Int) : Int do n end\nend\n" in
  let out = narrow (simple ~dep ~app:"mod App do\n  fn go() : Int do Sys.pure(1) end\nend\n" ()) in
  has "module let" out "  propose: grant = [\"IO.Clock\"]"

let test_own_modules () =
  let app = "mod App do\n  needs IO.FileSystem\n  fn go() : Int do Sys.load(\"a\") end\nend\n" in
  let out = narrow (simple ~dep:sys_files ~app ()) in
  has "own module" out "The project's own modules:\n  lib/app.march:2: Module `App` declares `needs IO.FileSystem`, which is wider";
  has "own module" out "help: declare `needs IO.FileRead` instead.";
  (* The dependency's own `needs IO` is its author's to change. *)
  hasn't "own module" out "sys.march"

let test_refusals () =
  let dir = simple ~dep:sys_files ~app:(app_calls "Sys.load(\"a\")") () in
  let fails ?env args want =
    let st, out, err = run ?env dir args in
    Alcotest.(check bool) (args ^ " fails") true (st <> 0);
    has args err want;
    hasn't args out "propose"
  in
  fails "audit --narrow --record" "--narrow is a report of its own";
  fails "audit --apply" "--apply needs --narrow";
  fails "audit --narrow --release a@1.0.0" "--release cannot be combined";
  fails ~env:"FORGE_MARCH_BIN=off" "audit --narrow" "forge-march program, which was not found";
  mk dir "test/test_a.march" "mod Same do\n  test \"a\" do\n    assert true\n  end\nend\n";
  mk dir "test/test_b.march" "mod Same do\n  test \"b\" do\n    assert true\n  end\nend\n";
  fails "audit --narrow" "both declare module `Same`";
  Sys.remove (Filename.concat dir "test/test_b.march");
  mk dir "lib/app.march" "mod App do\n  fn go() : Int do \"no\" end\nend\n";
  fails "audit --narrow" "the project must typecheck before its grants can be narrowed";
  mk dir "forge.toml" (manifest "app" [ { d_name = "gone"; d_grant = None } ]);
  fails "audit --narrow" "dependency 'gone' is not installed"

(* ── --apply ──────────────────────────────────────────────────────────── *)

(* `ForgeEdit.set_grant`, run by the interpreter: (name, line, before, after). *)
let toml_forms =
  let a = "[deps]\n" in
  [ ("inline, no grant", 2, a ^ "x = { path = \"../x\" }\ny = \"1\"\n", a ^ "x = { path = \"../x\", grant = [G] }\ny = \"1\"\n");
    ("inline, a grant in the middle", 2, a ^ "x = { path = \"x\", grant = [ \"IO\" ], version = \"1\" } # why\n",
     a ^ "x = { path = \"x\", grant = [G], version = \"1\" } # why\n");
    ("inline, a grant first, a bracket in a string", 2, a ^ "x = {grant=['IO.FileRead(\"/a]\")'],path='x'}\n",
     a ^ "x = {grant=[G],path='x'}\n");
    ("inline, a trailing comma", 2, a ^ "x = { path = \"x\", }\n", a ^ "x = { path = \"x\", grant = [G] }\n");
    ("inline, over several lines with a comment", 2, a ^ "x = {\n  path = \"x}\" # a } b\n}\n",
     a ^ "x = {\n  path = \"x}\", grant = [G] # a } b\n}\n");
    ("inline, a value called grant", 2, a ^ "x = { path = \"grant = [1]\" }\n", a ^ "x = { path = \"grant = [1]\", grant = [G] }\n");
    ("a dependency called grant", 2, a ^ "grant = { path = \"x\" }\n", a ^ "grant = { path = \"x\", grant = [G] }\n");
    ("a quoted key", 2, a ^ "\"x\" = { \"path\" = \"x\", \"grant\" = [] }\n", a ^ "\"x\" = { \"path\" = \"x\", \"grant\" = [G] }\n");
    ("a version", 2, a ^ "x = \"~> 1.0\" # pin\n", a ^ "x = { version = \"~> 1.0\", grant = [G] } # pin\n");
    ("a section, no grant", 1, "[deps.x]\npath = \"x\"\n", "[deps.x]\ngrant = [G]\npath = \"x\"\n");
    ("a section with a grant over lines", 3, "[deps.x]\npath = \"x\"\ngrant = [\n  \"IO\",\n]\n[test-deps]\n",
     "[deps.x]\npath = \"x\"\ngrant = [G]\n[test-deps]\n");
    ("CRLF", 1, "[deps.x]\r\npath = \"x\"\r\n", "[deps.x]\r\ngrant = [G]\r\npath = \"x\"\r\n");
    ("a comment in the grant", 2, "[deps.x]\ngrant = [ # keep\n  \"IO\" ]\n", "error: its grant holds a comment, which would be lost") ]

let test_toml_forms () =
  let t = Lazy.force work in
  let src =
    "mod Forms do\n  needs IO.Console\n  pfn show(r : Result(String, String)) : Unit do\n    match r do\n\
    \      Ok(s) -> println(s ++ \"@@\")\n      Err(e) -> println(\"error: \" ++ e ++ \"@@\")\n    end\n    ()\n  end\n\
    \  fn main() : Unit do\n"
    ^ String.concat ""
        (List.map (fun (_, line, before, _) -> Printf.sprintf "    show(ForgeEdit.set_grant(%S, %d, \"[G]\"))\n" before line) toml_forms)
    ^ "  end\nend\n" in
  mk t "forms/forms.march" src;
  let out = Filename.concat t "forms.out" in
  let st =
    Sys.command
      (Printf.sprintf "cd %s && env -i PATH=/usr/bin:/bin HOME=%s MARCH_STDLIB=%s MARCH_LIB_PATH=%s %s forms.march > %s 2>&1"
         (Filename.quote (Filename.concat t "forms")) (Filename.quote (Filename.concat t "home"))
         (Filename.quote (Lazy.force stdlib)) (Filename.quote (Lazy.force forge_march)) (Filename.quote (Lazy.force march))
         (Filename.quote out)) in
  if st <> 0 then Alcotest.failf "the forms program failed\n%s" (read out);
  let rec split s =
    match Str.search_forward (Str.regexp_string "@@\n") s 0 with
    | i -> String.sub s 0 i :: split (String.sub s (i + 3) (String.length s - i - 3))
    | exception Not_found -> [] in
  let got = split (read out) in
  Alcotest.(check int) "one answer per form" (List.length toml_forms) (List.length got);
  List.iter2 (fun (name, _, _, want) got -> Alcotest.(check string) name want got) toml_forms got

(* The whole output, both files, and a second run that finds nothing. *)
let test_apply_text () =
  let dir = simple ~grant:[ "IO.FileSystem"; "IO.Clock" ] ~dep:sys_files
      ~app:"mod App do\n  needs IO -- all of it\n  fn go() : Int do Sys.load(\"a\") end\nend\n" () in
  let out = applied dir in
  has "apply" out
    "narrow: 2 changes\n  forge.toml: sys: grant = [\"IO.FileSystem\", \"IO.Clock\"] -> grant = [\"IO.FileRead\"]\n\
    \  lib/app.march:2: needs IO -> needs IO.FileRead\n";
  has "forge.toml" (read (Filename.concat dir "forge.toml")) "sys = { path = \"../sys\", grant = [\"IO.FileRead\"] }\n";
  has "the module keeps its comment" (read (Filename.concat dir "lib/app.march")) "mod App do\n  needs IO.FileRead -- all of it\n";
  has "the dependency is not touched" (read (Filename.concat dir "../sys/lib/sys.march")) "  needs IO\n";
  Alcotest.(check string) "a second run" "narrow: nothing to change\n" (applied dir)

(* Two entries of one line are both wide: one edit rewrites the whole line,
   so it takes two rounds. *)
let test_apply_two_entries () =
  let app =
    "mod App do\n  needs IO.FileSystem, IO.Network\n  fn go() : Int do\n    let _ = Socket.connect(\"a\", 1)\n    Sys.load(\"a\")\n  end\nend\n" in
  let dir = simple ~grant:[ "IO.FileRead" ] ~dep:sys_files ~app () in
  let before = narrow dir in
  has "both are wide" before "declares `needs IO.FileSystem`";
  has "both are wide" before "declares `needs IO.Network`";
  ignore (applied dir);
  hasn't "none is left" (narrow dir) "The project's own modules:"

(* Never wider: a grant that is too small stays, and a call that cannot be
   traced leaves its grant alone. *)
let test_apply_never_widens () =
  let test = "mod TestApp do\n  needs IO.FileWrite\n  test \"saves\" do\n    assert Sys.save(\"a\") == 1\n  end\nend\n" in
  let dir = simple ~grant:[ "IO.FileRead" ] ~test ~dep:sys_files ~app:"mod App do\n  needs IO.FileRead\n  fn go() : Int do Sys.load(\"a\") end\nend\n" () in
  let toml = read (Filename.concat dir "forge.toml") in
  let out = applied dir in
  has "too small" out "sys: its grant is too small already, and this only narrows";
  has "too small" out "IO.FileWrite: needed, and not granted";
  Alcotest.(check string) "too small: forge.toml" toml (read (Filename.concat dir "forge.toml"));
  let hooked =
    "mod Sys do\n  needs IO.Clock\n  type Hook = { run : Int -> Int }\n\
    \  fn hooked(h : Hook) : Int do\n    let _ = System.now_ms()\n    h.run(1)\n  end\nend\n" in
  let dir = simple ~dep:hooked ~app:"mod App do\n  fn go() : Int do Sys.hooked({ run: fn x -> x }) end\nend\n" () in
  let toml = read (Filename.concat dir "forge.toml") in
  has "untraced" (applied dir) "sys: what this call does is not known: App.go → Sys.hooked";
  Alcotest.(check string) "untraced: forge.toml" toml (read (Filename.concat dir "forge.toml"))

(* A compiler that refuses the narrowed project: every file is put back. *)
let test_apply_puts_back () =
  let t = Lazy.force work in
  let dir = simple ~grant:[ "IO.FileSystem" ] ~dep:sys_files
      ~app:"mod App do\n  needs IO\n  fn go() : Int do Sys.load(\"a\") end\nend\n" () in
  let files () = (read (Filename.concat dir "forge.toml"), read (Filename.concat dir "lib/app.march")) in
  let before = files () in
  mk t "picky/march"
    (Printf.sprintf "#!/bin/sh\nif [ \"$1\" = check ] && grep -q 'needs IO.FileRead' lib/app.march; then echo no >&2; exit 1; fi\nexec %s \"$@\"\n"
       (Filename.quote (Lazy.force march)));
  Unix.chmod (Filename.concat t "picky/march") 0o755;
  let st, _, err = apply ~env:(Printf.sprintf "PATH=%s:/usr/bin:/bin" (Filename.quote (Filename.concat t "picky"))) dir in
  Alcotest.(check bool) "it fails" true (st <> 0);
  has "it says so" err "the narrowed project does not pass `forge check`";
  has "it says so" err "Nothing was changed";
  Alcotest.(check (pair string string)) "both files are as they were" before (files ());
  (* A project that does not pass to begin with is not touched. *)
  let small = simple ~grant:[] ~dep:sys_files ~app:"mod App do\n  needs IO\n  fn go() : Int do Sys.load(\"a\") end\nend\n" () in
  let app = read (Filename.concat small "lib/app.march") in
  let st, _, err = apply small in
  Alcotest.(check bool) "a failing project is refused" true (st <> 0);
  has "a failing project" err "the project must pass `forge check` before it can be narrowed";
  Alcotest.(check string) "a failing project is not changed" app (read (Filename.concat small "lib/app.march"))

(* A package only a dependency lists is not the project's: neither reported
   as its module nor edited. *)
let test_not_own () =
  let base = fresh () in
  mk base "low/forge.toml" (manifest "low" []);
  mk base "low/lib/low.march" "mod Low do\n  needs IO\n  fn r() : Int do\n    let _ = File.read(\"a\")\n    1\n  end\nend\n";
  mk base "sys/forge.toml" (manifest "sys" [ { d_name = "low"; d_grant = None } ]);
  mk base "sys/lib/sys.march" "mod Sys do\n  needs IO\n  fn r() : Int do Low.r() end\nend\n";
  mk base "app/forge.toml" (manifest "app" [ { d_name = "sys"; d_grant = None } ]);
  mk base "app/lib/app.march" "mod App do\n  needs IO\n  fn r() : Int do Sys.r() end\nend\n";
  let dir = Filename.concat base "app" in
  let out = narrow dir in
  has "the project's module" out "lib/app.march:2: Module `App`";
  hasn't "a dependency's dependency" out "Module `Low`";
  has "applied" (applied dir) "narrow: 2 changes\n";
  has "low is not touched" (read (Filename.concat base "low/lib/low.march")) "  needs IO\n"

let () =
  Alcotest.run "audit_narrow"
    [ ("generated", [ Alcotest.test_case "the reference, safe and tight" `Quick test_generated ]);
      ( "rules",
        [ Alcotest.test_case "the report's text" `Quick test_report_text;
          Alcotest.test_case "unused and pure dependencies" `Quick test_unused_and_pure;
          Alcotest.test_case "scoped entries are kept" `Quick test_scope_kept;
          Alcotest.test_case "what only a test calls" `Quick test_from_tests;
          Alcotest.test_case "a call that cannot be traced" `Quick test_untraced;
          Alcotest.test_case "C code counts package-wide" `Quick test_foreign;
          Alcotest.test_case "module-level bindings" `Quick test_module_let;
          Alcotest.test_case "the project's own modules" `Quick test_own_modules;
          Alcotest.test_case "a dependency's dependency" `Quick test_not_own;
          Alcotest.test_case "what it refuses" `Quick test_refusals ] );
      ( "apply",
        [ Alcotest.test_case "each form of a dependency" `Quick test_toml_forms;
          Alcotest.test_case "the output and the files" `Quick test_apply_text;
          Alcotest.test_case "two entries on one line" `Quick test_apply_two_entries;
          Alcotest.test_case "it never widens" `Quick test_apply_never_widens;
          Alcotest.test_case "it puts files back" `Quick test_apply_puts_back ] ) ]
