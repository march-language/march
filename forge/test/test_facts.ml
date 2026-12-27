(* `march facts`, `forge facts`, and the rules that run over them.

   The test writes forge projects to disk from a model it draws at random:
   modules, functions, which function refers to which, and which capability
   operation each calls.  Then, with the real march, forge and forge-march:

   1. the facts about the user's code equal the model (functions, references,
      capabilities, the one function that calls a value of unknown origin,
      declaration lines, modules, packages);
   2. the capabilities in the facts, summed the way `march caps` sums them,
      equal what `march caps` prints for the same files;
   3. `forge facts --why-cap` prints what a plain breadth-first walk over the
      facts gives, and each chain it prints is a real chain of references of
      the shortest length;
   4. `forge facts --rules` answers a closure rule as a plain closure does,
      and refuses a relation nothing defines;
   5. `forge check` finds exactly the violations of a layering rule in
      rules.dl that a plain walk finds, and never skips rules in silence;
   6. `--obligations` prints what `--refine-report` counts, each under the
      function that holds it, and rules that read it get it unasked.

   Case 3 reads the graph from the facts, which case 1 has held to the model,
   because the stdlib's part of the graph is not in the model. *)

module L = March_caps.Cap_lattice

let resolve env_var =
  match Sys.getenv_opt env_var with
  | None | Some "" ->
    Printf.eprintf "test_facts: %s is not set. The dune rule must pass it (see forge/test/dune).\n" env_var;
    exit 2
  | Some rel -> if Filename.is_relative rel then Filename.concat (Sys.getcwd ()) rel else rel

let forge = lazy (resolve "MARCH_TEST_FORGE_BIN")
let march = lazy (resolve "MARCH_TEST_BIN")
let stdlib = lazy (resolve "MARCH_TEST_STDLIB_DIR")
let forge_march = lazy (Filename.concat (Filename.dirname (Lazy.force forge)) "forge-march")
let read file = In_channel.with_open_bin file In_channel.input_all
let write file text = Out_channel.with_open_bin file (fun oc -> output_string oc text)

(* A scratch tree with a private HOME and a bin/ whose `march` is the compiler
   under test: forge runs whichever `march` is first on PATH. *)
let work =
  lazy
    (let t = Filename.temp_dir "forge_facts" "" in
     let t = try Unix.realpath t with _ -> t in
     Unix.mkdir (Filename.concat t "home") 0o755;
     Unix.mkdir (Filename.concat t "bin") 0o755;
     Unix.symlink (Lazy.force march) (Filename.concat (Filename.concat t "bin") "march");
     t)

let mk root rel text =
  let file = Filename.concat root rel in
  ignore (Sys.command (Printf.sprintf "mkdir -p %s" (Filename.quote (Filename.dirname file))));
  write file text

(* The solver the test process finds, passed on: the fixed PATH may lack it. *)
let z3_env =
  lazy
    (let ic = Unix.open_process_in "command -v z3" in
     let p = try input_line ic with End_of_file -> "" in
     ignore (Unix.close_process_in ic);
     if p = "" then "" else "MARCH_Z3=" ^ Filename.quote p)

(* Run a command in [dir] with a fixed environment: status, stdout, stderr. *)
let run_cmd dir cmd =
  let t = Lazy.force work in
  let out = Filename.concat t "out.txt" and err = Filename.concat t "err.txt" in
  let status =
    Sys.command
      (Printf.sprintf "cd %s && env -i PATH=%s:/usr/bin:/bin %s HOME=%s MARCH_STDLIB=%s %s > %s 2> %s" (Filename.quote dir)
         (Filename.quote (Filename.concat t "bin")) (Lazy.force z3_env) (Filename.quote (Filename.concat t "home"))
         (Filename.quote (Lazy.force stdlib)) cmd (Filename.quote out) (Filename.quote err))
  in
  (status, read out, read err)

let run_forge dir args = run_cmd dir (Filename.quote (Lazy.force forge) ^ " " ^ args)
let run_program dir args = run_cmd dir (Filename.quote (Lazy.force forge_march) ^ " " ^ args)

(* ── The model ────────────────────────────────────────────────────────── *)

type fn = {
  key : string;             (* Mod.fn *)
  modl : string;
  line : int;               (* of its `fn` *)
  ops : string list;        (* capabilities its own body calls for *)
  refs : string list;       (* user functions its body names *)
  blind : bool;             (* calls a value of unknown origin *)
}

type project = {
  dir : string;                        (* the app; a dependency sits beside it *)
  fns : fn list;
  modules : (string * string * string) list;  (* module, file, package *)
  dep : bool;                          (* whether the first module is a dependency's *)
}

let all_ops = [ "IO.Clock"; "IO.Console"; "IO.FileRead" ]
let rng = Random.State.make [| 20261225 |]
let pick n = Random.State.int rng n
let some xs = List.filter (fun _ -> pick 3 = 0) xs

let header m = [ "mod " ^ m ^ " do"; "  needs IO.Console"; "  needs IO.FileRead"; "  needs IO.Clock"; "" ]

(* The lines of one function and its model.  [callable] is every function it
   may name: its own module's (all of them: recursion is fine) and those of
   earlier modules. *)
let gen_fn ~modl ~name ~line ~(callable : string list) ~via_box : string list * fn =
  let ops = some all_ops in
  let short k =
    let pre = modl ^ "." in
    let n = String.length pre in
    if String.length k > n && String.sub k 0 n = pre then String.sub k n (String.length k - n) else k
  in
  let called = some callable and passed = if pick 3 = 0 then some callable else [] in
  let boxed = via_box <> None && pick 5 = 0 in
  let ap = "Fx0.ap" in
  let terms =
    [ "n" ]
    @ List.map (fun k -> short k ^ "(n)") called
    @ List.map (fun k -> short ap ^ "(" ^ short k ^ ", n)") passed
    @ (if boxed then [ short (Option.get via_box) ^ "({ run: fn x -> x + 1 }, n)" ] else [])
    @ (if List.mem "IO.Clock" ops then [ "t" ] else [])
    @ (if List.mem "IO.FileRead" ops then [ "r" ] else [])
  in
  let body =
    (if List.mem "IO.Console" ops then [ "    println(\"x\")" ] else [])
    @ (if List.mem "IO.Clock" ops then [ "    let t = Authority.must(System.now_ms())" ] else [])
    @ (if List.mem "IO.FileRead" ops then
         [ "    let r = match Authority.must(File.read(\"p\")) do"; "      Ok(_) -> 1"; "      Err(_) -> 0"; "    end" ]
       else [])
    @ [ "    " ^ String.concat " + " terms ]
  in
  let refs =
    called @ passed @ (if passed <> [] then [ ap ] else []) @ (if boxed then [ Option.get via_box ] else [])
    |> List.sort_uniq String.compare
  in
  ( [ "  fn " ^ name ^ "(n : Int) : Int do" ] @ body @ [ "  end"; "" ],
    { key = modl ^ "." ^ name; modl; line; ops; refs; blind = false } )

let gen_module ~(index : int) ~(earlier : string list) : string * string list * fn list =
  let modl = Printf.sprintf "Fx%d" index in
  let lines = ref (header modl) and fns = ref [] in
  let add ls = lines := !lines @ ls in
  let here () = List.length !lines + 1 in
  let fixed name text ~blind =
    let line = here () in
    add text;
    fns := !fns @ [ { key = modl ^ "." ^ name; modl; line; ops = []; refs = []; blind } ]
  in
  if index = 0 then begin
    add [ "  type FxBox = { run : Int -> Int }"; "" ];
    fixed "ap" [ "  fn ap(f : Int -> Int needs c, n : Int) : Int needs c do f(n) end"; "" ] ~blind:false;
    fixed "via_box" [ "  fn via_box(b : FxBox, n : Int) : Int do"; "    let h = b.run"; "    h(n)"; "  end"; "" ] ~blind:true
  end;
  let names = List.init (2 + pick 4) (fun i -> Printf.sprintf "f%d" i) in
  let own = List.map (fun n -> modl ^ "." ^ n) names in
  List.iter
    (fun name ->
       let ls, f = gen_fn ~modl ~name ~line:(here ()) ~callable:(own @ earlier) ~via_box:(Some "Fx0.via_box") in
       add ls;
       fns := !fns @ [ f ])
    names;
  add [ "end" ];
  (modl, !lines, !fns)

let manifest ~name ~kind ~deps =
  Printf.sprintf "[package]\nname = \"%s\"\nversion = \"0.1.0\"\ntype = \"%s\"\n%s\n[deps]\n%s" name kind
    (if kind = "app" then "entrypoint = \"src/fx_app.march\"\n" else "")
    (String.concat "" (List.map (fun (d, path) -> Printf.sprintf "%s = { path = \"%s\" }\n" d path) deps))

(* [nested]: the dependency sits inside the app's own directory, so the app's
   root is a prefix of the dependency's files too. *)
let gen_project (n : int) ~(dep : bool) ~(nested : bool) : project =
  let dir = Filename.concat (Lazy.force work) (Printf.sprintf "p%d" n) in
  let app = Filename.concat dir "app" in
  let dep_path = if nested then "vendor/fxdep" else "../fxdep" in
  let lib = Filename.concat app dep_path in
  let fns = ref [] and modules = ref [] and earlier = ref [] in
  for index = 0 to 1 + pick 2 do
    let modl, lines, fs = gen_module ~index ~earlier:!earlier in
    let in_dep = dep && index = 0 in
    let root = if in_dep then lib else app in
    let rel = Printf.sprintf "lib/fx%d.march" index in
    mk root rel (String.concat "\n" lines ^ "\n");
    fns := !fns @ fs;
    modules := !modules @ [ (modl, Filename.concat root rel, if in_dep then "fxdep" else "app") ];
    (* [ap] and [via_box] are reached through the generator's own forms only. *)
    earlier := !earlier @ List.filter_map (fun f -> if f.key = "Fx0.ap" || f.key = "Fx0.via_box" then None else Some f.key) fs
  done;
  let called = match some !earlier with [] -> [ List.hd !earlier ] | xs -> xs in
  let entry =
    header "FxApp"
    @ [ "  fn main() do"; "    println(int_to_string(" ^ String.concat " + " (List.map (fun k -> k ^ "(1)") called) ^ "))"; "  end"; "end" ]
  in
  mk app "src/fx_app.march" (String.concat "\n" entry ^ "\n");
  mk app "forge.toml" (manifest ~name:"app" ~kind:"app" ~deps:(if dep then [ ("fxdep", dep_path) ] else []));
  if dep then mk lib "forge.toml" (manifest ~name:"fxdep" ~kind:"lib" ~deps:[]);
  let main = { key = "FxApp.main"; modl = "FxApp"; line = 6; ops = [ "IO.Console" ]; refs = called; blind = false } in
  { dir = app; fns = !fns @ [ main ]; dep;
    modules = !modules @ [ ("FxApp", Filename.concat app "src/fx_app.march", "app") ] }

let projects = lazy (List.init 10 (fun n -> gen_project n ~dep:(n mod 2 = 1) ~nested:(n mod 4 = 3)))

(* ── Facts, read back ─────────────────────────────────────────────────── *)

let fields_of = March_forge.Cmd_facts.fields_of

(* The facts of a project: the text forge printed, and each line's fields. *)
let facts_memo : (string, string * string list list) Hashtbl.t = Hashtbl.create 16

let facts_of (p : project) : string * string list list =
  match Hashtbl.find_opt facts_memo p.dir with
  | Some r -> r
  | None ->
    let status, out, err = run_forge p.dir "facts" in
    if status <> 0 then Alcotest.failf "forge facts in %s exited %d:\n%s" p.dir status err;
    let lines = List.filter (fun l -> l <> "") (String.split_on_char '\n' out) in
    let r = (out, List.map fields_of lines) in
    Hashtbl.replace facts_memo p.dir r;
    r

let rel name (rows : string list list) : string list list =
  List.filter_map (function r :: args when r = name -> Some args | _ -> None) rows

let sorted xs = List.sort_uniq compare xs
let show rows = String.concat "\n" (List.map (String.concat " | ") rows)
let check_rows what expected actual = Alcotest.(check string) what (show (sorted expected)) (show (sorted actual))

(* ── 1. The facts equal the model ─────────────────────────────────────── *)

let test_model () =
  List.iter
    (fun p ->
       let text, rows = facts_of p in
       let at what = Printf.sprintf "%s: %s" p.dir what in
       Alcotest.(check (list string)) (at "the first line is the schema") [ "schema"; "1" ] (List.hd rows);
       let body = List.tl (List.filter (fun l -> l <> "") (String.split_on_char '\n' text)) in
       Alcotest.(check (list string)) (at "lines are sorted and distinct") (List.sort_uniq String.compare body) body;
       let user = List.filter_map (function [ f; "user"; _ ] -> Some f | _ -> None) (rel "fn" rows) in
       let is_user f = List.mem f user in
       check_rows (at "user functions")
         (List.map (fun f -> [ f.key; "user"; f.modl ]) p.fns)
         (List.filter (function [ _; "user"; _ ] -> true | _ -> false) (rel "fn" rows));
       let others = List.filter (function [ _; "user"; _ ] -> false | _ -> true) (rel "fn" rows) in
       List.iter
         (function
           | [ _; ("stdlib" | "synthetic"); _ ] -> ()
           | row -> Alcotest.failf "%s: fn %s has no known origin" p.dir (String.concat " " row))
         others;
       (* [main] prints: a stdlib function declared in a file, and through it
          the dispatch node of a prelude interface, which no file declares. *)
       Alcotest.(check bool) (at "println is a stdlib function") true (List.mem [ "println"; "stdlib"; "" ] others);
       Alcotest.(check bool) (at "show's dispatch node is synthetic") true (List.mem [ "show"; "synthetic"; "" ] others);
       check_rows (at "references between user functions")
         (List.concat_map (fun f -> List.map (fun g -> [ f.key; g ]) f.refs) p.fns)
         (List.filter (function [ f; g ] -> is_user f && is_user g | _ -> false) (rel "refs" rows));
       check_rows (at "capabilities of user functions")
         (List.concat_map (fun f -> List.map (fun c -> [ f.key; c ]) f.ops) p.fns)
         (List.filter (function [ f; _ ] -> is_user f | _ -> false) (rel "cap" rows));
       check_rows (at "functions that call a value of unknown origin")
         (List.filter_map (fun f -> if f.blind then Some [ f.key ] else None) p.fns)
         (List.filter (function [ f ] -> is_user f | _ -> false) (rel "unknown" rows));
       let real f = try Unix.realpath f with _ -> f in
       check_rows (at "where each function is declared")
         (List.map
            (fun f ->
               let _, file, _ = List.find (fun (m, _, _) -> m = f.modl) p.modules in
               [ f.key; real file; string_of_int f.line ])
            p.fns)
         (List.map (function [ f; file; ln ] -> [ f; real file; ln ] | r -> r) (rel "at" rows));
       check_rows (at "modules")
         (List.map (fun (m, file, _) -> [ m; real file ]) p.modules)
         (List.map (function [ m; file ] -> [ m; real file ] | r -> r) (rel "module" rows));
       check_rows (at "module needs")
         (List.concat_map (fun (m, _, _) -> List.map (fun c -> [ m; c ]) all_ops) p.modules)
         (rel "module_needs" rows);
       check_rows (at "the package of each module") (List.map (fun (m, _, pkg) -> [ m; pkg ]) p.modules) (rel "module_pkg" rows);
       check_rows (at "packages") ([ [ "app" ] ] @ if p.dep then [ [ "fxdep" ] ] else []) (rel "pkg" rows);
       check_rows (at "package dependencies") (if p.dep then [ [ "app"; "fxdep" ] ] else []) (rel "depends" rows);
       check_rows (at "the capability lattice")
         (List.filter_map (function k, Some parent -> Some [ k; parent ] | _, None -> None) L.hierarchy)
         (rel "cap_parent" rows);
       (* Every name a fact uses is a function the facts declare. *)
       let declared = List.map List.hd (rel "fn" rows) in
       List.iter
         (function
           | [ f; g ] ->
             if not (List.mem f declared && List.mem g declared) then Alcotest.failf "%s: refs %s %s names no fn" p.dir f g
           | _ -> ())
         (rel "refs" rows))
    (Lazy.force projects)

(* `march facts` itself, without forge (which sorts again): sorted, and the
   same bytes on a second run. *)
let test_march_facts () =
  List.iteri
    (fun i p ->
       if (not p.dep) && i < 5 then begin
         let files = List.rev_map (fun (_, file, _) -> Filename.quote file) p.modules in
         let cmd =
           Printf.sprintf "MARCH_LIB_PATH=%s %s facts %s" (Filename.quote (Filename.concat p.dir "lib"))
             (Filename.quote (Lazy.force march)) (String.concat " " files)
         in
         let status, out, err = run_cmd p.dir cmd in
         if status <> 0 then Alcotest.failf "march facts in %s exited %d:\n%s" p.dir status err;
         let lines = List.filter (fun l -> l <> "") (String.split_on_char '\n' out) in
         Alcotest.(check string) "the first line" "schema\t1" (List.hd lines);
         Alcotest.(check (list string)) (p.dir ^ ": march facts is sorted and distinct")
           (List.sort_uniq String.compare (List.tl lines)) (List.tl lines);
         let _, again, _ = run_cmd p.dir cmd in
         Alcotest.(check string) (p.dir ^ ": a second run prints the same") out again;
         (* forge prints these lines and its own, nothing else. *)
         let _, rows = facts_of p in
         let mine = List.filter (function ("pkg" | "depends" | "module_pkg") :: _ -> false | _ -> true) rows in
         check_rows (p.dir ^ ": forge facts carries march facts") (List.map fields_of lines) mine
       end)
    (Lazy.force projects);
  let status, _, err = run_cmd (Lazy.force work) (Filename.quote (Lazy.force march) ^ " facts /nonexistent.march") in
  Alcotest.(check bool) "a missing file is refused" true (status <> 0 && err <> "")

(* ── 2. The capabilities sum to what `march caps` prints ──────────────── *)

let caps_json text =
  match Yojson.Safe.from_string (String.trim text) with
  | `Assoc [ ("caps", `List cs) ] -> List.map (function `String s -> s | _ -> Alcotest.fail "caps: not a string") cs
  | _ -> Alcotest.failf "march caps printed %S" text

let test_caps_parity () =
  List.iter
    (fun p ->
       if not p.dep then begin
         let _, rows = facts_of p in
         let files = List.map (fun (_, file, _) -> Filename.quote file) p.modules in
         let status, out, err =
           run_cmd p.dir
             (Printf.sprintf "MARCH_LIB_PATH=%s %s caps %s" (Filename.quote (Filename.concat p.dir "lib"))
                (Filename.quote (Lazy.force march)) (String.concat " " files))
         in
         if status <> 0 then Alcotest.failf "march caps in %s exited %d:\n%s" p.dir status err;
         let origin = Hashtbl.create 64 in
         List.iter (function [ f; o; _ ] -> Hashtbl.replace origin f o | _ -> ()) (rel "fn" rows);
         let refs f = List.filter_map (function [ a; g ] when a = f -> Some g | _ -> None) (rel "refs" rows) in
         let caps f = List.filter_map (function [ a; c ] when a = f -> Some c | _ -> None) (rel "cap" rows) in
         let is_stdlib f = Hashtbl.find_opt origin f = Some "stdlib" in
         (* What a stdlib function reaches through stdlib functions only. *)
         let seen = Hashtbl.create 64 in
         let rec below f = if Hashtbl.mem seen f then [] else (Hashtbl.replace seen f (); caps f @ List.concat_map below (List.filter is_stdlib (refs f))) in
         let own = List.filter (fun f -> Hashtbl.find_opt origin f = Some "user") (List.map List.hd (rel "fn" rows)) in
         let summed =
           List.concat_map
             (fun f ->
                Hashtbl.reset seen;
                caps f @ List.concat_map below (List.filter is_stdlib (refs f)))
             own
           |> List.sort_uniq String.compare |> L.normalize |> List.sort String.compare
         in
         Alcotest.(check (list string)) (p.dir ^ ": summed capabilities") (caps_json out) summed
       end)
    (Lazy.force projects)

(* ── 3. --why-cap against a plain walk ────────────────────────────────── *)

type graph = {
  g_refs : (string, string list) Hashtbl.t;
  g_caps : (string, string list) Hashtbl.t;
  g_origin : (string, string) Hashtbl.t;
  g_at : (string, string * string) Hashtbl.t;
  g_blind : (string, unit) Hashtbl.t;
  g_parent : (string * string) list;
}

let graph_of rows =
  let g =
    { g_refs = Hashtbl.create 64; g_caps = Hashtbl.create 64; g_origin = Hashtbl.create 64; g_at = Hashtbl.create 64;
      g_blind = Hashtbl.create 8;
      g_parent = List.filter_map (function [ k; p ] -> Some (k, p) | _ -> None) (rel "cap_parent" rows) }
  in
  let push t k v = Hashtbl.replace t k (Option.value ~default:[] (Hashtbl.find_opt t k) @ [ v ]) in
  List.iter (function [ f; h ] -> push g.g_refs f h | _ -> ()) (rel "refs" rows);
  List.iter (function [ f; c ] -> push g.g_caps f c | _ -> ()) (rel "cap" rows);
  List.iter (function [ f; o; _ ] -> Hashtbl.replace g.g_origin f o | _ -> ()) (rel "fn" rows);
  List.iter (function [ f; file; ln ] -> Hashtbl.replace g.g_at f (file, ln) | _ -> ()) (rel "at" rows);
  List.iter (function [ f ] -> Hashtbl.replace g.g_blind f () | _ -> ()) (rel "unknown" rows);
  g

(* Distance from [start] to everything it reaches. *)
let distances g start =
  let dist = Hashtbl.create 64 in
  let q = Queue.create () in
  Hashtbl.replace dist start 0;
  Queue.push start q;
  while not (Queue.is_empty q) do
    let f = Queue.pop q in
    List.iter
      (fun h ->
         if not (Hashtbl.mem dist h) then begin
           Hashtbl.replace dist h (Hashtbl.find dist f + 1);
           Queue.push h q
         end)
      (Option.value ~default:[] (Hashtbl.find_opt g.g_refs f))
  done;
  dist

let rec above g k = match List.assoc_opt k g.g_parent with Some p -> p :: above g p | None -> []

let count n = if n = 1 then "1 function" else Printf.sprintf "%d functions" n

(* What --why-cap must print, with [None] where it prints a chain: the chain
   is checked on its own, since any shortest one is right. *)
let expected g ~start ~asked ~all : (string option * string) list =
  let dist = distances g start in
  let reached = List.sort String.compare (Hashtbl.fold (fun f _ acc -> f :: acc) dist []) in
  let holders pred =
    List.concat_map
      (fun f ->
         List.filter_map (fun c -> if pred c then Some (f, c) else None)
           (List.sort String.compare (Option.value ~default:[] (Hashtbl.find_opt g.g_caps f))))
      reached
  in
  let exact = holders (fun c -> c = asked)
  and wider = holders (fun c -> List.mem c (above g asked))
  and part = holders (fun c -> List.mem asked (above g c)) in
  let user (f, _) = Hashtbl.find_opt g.g_origin f = Some "user" in
  let shown xs = if all || not (List.exists user xs) then xs else List.filter user xs in
  let place f =
    match Hashtbl.find_opt g.g_at f with Some (file, ln) -> Printf.sprintf "  (%s:%s)" file ln | None -> ""
  in
  let group describe xs =
    List.concat_map (fun (f, c) -> [ (None, "  " ^ describe f c ^ place f); (Some f, "") ]) (shown xs)
  in
  let note xs =
    let n = List.length xs - List.length (shown xs) in
    if n = 0 then []
    else [ (None, ""); (None, Printf.sprintf "  and %s of the stdlib below these (--all lists them)" (count n)) ]
  in
  let plain f c = Printf.sprintf "%s needs %s" f c in
  let whole_rows =
    List.map (fun h -> (h, plain)) exact
    @ List.map (fun h -> (h, fun f c -> Printf.sprintf "%s needs %s, which contains %s" f c asked)) wider
  in
  let whole = List.map fst whole_rows in
  let first =
    if whole = [] then [ (None, Printf.sprintf "%s: nothing that %s reaches needs it" asked start) ]
    else
      let vis = shown whole in
      let n = List.length vis in
      [ (None, Printf.sprintf "%s: %s reaches %s that %s it" asked start (count n) (if n = 1 then "needs" else "need"));
        (None, "") ]
      @ List.concat_map
          (fun h ->
             let describe = List.assoc h whole_rows in
             group describe [ h ] |> fun ls -> if List.mem h vis then ls else [])
          whole
      @ note whole
  in
  let second =
    if part = [] then []
    else
      [ (None, ""); (None, Printf.sprintf "A part of %s is needed by %s" asked (count (List.length (shown part)))); (None, "") ]
      @ group (fun f c -> Printf.sprintf "%s needs %s, a part of %s" f c asked) part
      @ note part
  in
  let blind = List.filter (fun f -> Hashtbl.mem g.g_blind f) reached in
  let third =
    if blind = [] then []
    else
      [ (None, "");
        (None, Printf.sprintf "This may not be everything: %s on the way call a value whose origin is not known" (count (List.length blind)));
        (None, "") ]
      @ List.map (fun f -> (None, "  " ^ f)) blind
  in
  first @ second @ third

let split_on sep s =
  let n = String.length sep in
  let rec go acc i j =
    if j + n > String.length s then List.rev (String.sub s i (String.length s - i) :: acc)
    else if String.sub s j n = sep then go (String.sub s i (j - i) :: acc) (j + n) (j + n)
    else go acc i (j + 1)
  in
  go [] 0 0

let check_why g ~what ~start ~asked ~all out =
  let dist = distances g start in
  let want = expected g ~start ~asked ~all in
  let got = match List.rev (String.split_on_char '\n' out) with "" :: rest -> List.rev rest | ls -> List.rev ls in
  if List.length want <> List.length got then
    Alcotest.failf "%s: expected %d lines, got %d:\n%s\n--- expected (chains elided)\n%s" what (List.length want)
      (List.length got) out
      (String.concat "\n" (List.map (function None, l -> l | Some f, _ -> "    <chain to " ^ f ^ ">") want));
  List.iter2
    (fun w line ->
       match w with
       | None, l -> Alcotest.(check string) what l line
       | Some f, _ ->
         let chain = split_on " -> " (String.trim line) in
         Alcotest.(check string) (what ^ ": the chain starts at the start function") start (List.hd chain);
         Alcotest.(check string) (what ^ ": the chain ends at the function") f (List.nth chain (List.length chain - 1));
         let rec steps = function
           | a :: (b :: _ as rest) ->
             if not (List.mem b (Option.value ~default:[] (Hashtbl.find_opt g.g_refs a))) then
               Alcotest.failf "%s: %s does not refer to %s" what a b;
             steps rest
           | _ -> ()
         in
         steps chain;
         Alcotest.(check int) (what ^ ": the chain to " ^ f ^ " is a shortest one") (Hashtbl.find dist f + 1) (List.length chain))
    want got

let asks = [ "IO.Console"; "IO.FileRead"; "IO.FileSystem"; "IO"; "IO.Clock"; "IO.Network" ]

let test_why_cap () =
  let facts_file = Filename.concat (Lazy.force work) "why.facts" in
  List.iteri
    (fun i p ->
       let text, rows = facts_of p in
       let g = graph_of rows in
       write facts_file text;
       let other = (List.nth p.fns (pick (List.length p.fns))).key in
       List.iter
         (fun asked ->
            List.iter
              (fun (start, from) ->
                 List.iter
                   (fun all ->
                      let args =
                        Printf.sprintf "facts-why %s%s %s %s" (if all then "--all " else "") from (Filename.quote facts_file) asked
                      in
                      let status, out, err = run_program p.dir args in
                      let what = Printf.sprintf "%s: %s" p.dir args in
                      if status <> 0 then Alcotest.failf "%s exited %d:\n%s" what status err;
                      check_why g ~what ~start ~asked ~all out)
                   [ false; true ])
              [ ("FxApp.main", ""); (other, "--from " ^ Filename.quote other) ])
         asks;
       (* Through forge itself, which collects the facts again. *)
       if i < 2 then begin
         let status, out, err = run_forge p.dir "facts --why-cap IO.FileRead" in
         if status <> 0 then Alcotest.failf "%s: forge facts --why-cap exited %d:\n%s" p.dir status err;
         check_why g ~what:(p.dir ^ ": forge facts --why-cap IO.FileRead") ~start:"FxApp.main" ~asked:"IO.FileRead" ~all:false out;
         let status, out, _ = run_forge p.dir "facts --why-cap IO.Console --explain" in
         Alcotest.(check int) "--explain exits 0" 0 status;
         let has needle = List.exists (fun l -> String.trim l = needle) (String.split_on_char '\n' out) in
         Alcotest.(check bool) "--explain prints a proof down to the question" true
           (has "asked(\"IO.Console\")" && has "from(\"FxApp.main\")")
       end)
    (Lazy.force projects)

(* ── 4. --rules ───────────────────────────────────────────────────────── *)

let closure_rules =
  "% what a function reaches\n\
   reaches(F, G) :- refs(F, G).\n\
   [step] reaches(F, H) :- refs(F, G), reaches(G, H).\n\
   dead(F) :- fn(F, user, _), not live(F).\n\
   live(\"FxApp.main\").\n\
   live(F) :- reaches(\"FxApp.main\", F).\n\
   foreign(F, P) :- live(F), fn(F, user, M), module_pkg(M, P), P != app.\n"

(* A symbol as the engine prints it: bare when it reads back as one. *)
let dl_sym (x : string) : string =
  let plain c = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c = '_' in
  if x <> "" && x.[0] >= 'a' && x.[0] <= 'z' && String.for_all plain x then x else Printf.sprintf "%S" x

let lines_of out = List.filter (fun l -> l <> "") (String.split_on_char '\n' out)

let test_rules () =
  let rules = Filename.concat (Lazy.force work) "closure.dl" in
  write rules closure_rules;
  let bad = Filename.concat (Lazy.force work) "bad.dl" in
  write bad "reaches(F, G) :- ref(F, G).\n";
  List.iteri
    (fun i p ->
       if i < 4 then begin
         let _, rows = facts_of p in
         let g = graph_of rows in
         let dist = distances g "FxApp.main" in
         let status, out, err = run_forge p.dir (Printf.sprintf "facts --rules %s 'dead(F)'" (Filename.quote rules)) in
         if status <> 0 then Alcotest.failf "%s: forge facts --rules exited %d:\n%s" p.dir status err;
         let dead = List.filter (fun f -> not (Hashtbl.mem dist f.key)) p.fns in
         Alcotest.(check (list string)) (p.dir ^ ": dead functions")
           (List.sort String.compare (List.map (fun f -> Printf.sprintf "dead(%S)" f.key) dead))
           (lines_of out);
         if dead = [] then Alcotest.(check string) "an empty answer says so on stderr" "no answers\n" err;
         let status, out, _ = run_forge p.dir (Printf.sprintf "facts --rules %s 'foreign(F, P)'" (Filename.quote rules)) in
         Alcotest.(check int) "foreign exits 0" 0 status;
         Alcotest.(check (list string)) (p.dir ^ ": reached functions of another package")
           (List.sort String.compare
              (List.filter_map
                 (fun f ->
                    let _, _, pkg = List.find (fun (m, _, _) -> m = f.modl) p.modules in
                    if pkg <> "app" && Hashtbl.mem dist f.key then Some (Printf.sprintf "foreign(%S, %s)" f.key pkg) else None)
                 p.fns))
           (lines_of out);
         let reached = Hashtbl.fold (fun f d acc -> if d > 0 then f :: acc else acc) dist [] in
         let status, out, _ =
           run_forge p.dir (Printf.sprintf "facts --rules %s 'reaches(\"FxApp.main\", X)'" (Filename.quote rules))
         in
         Alcotest.(check int) "reaches exits 0" 0 status;
         (* [main] reaches itself only through a cycle, which the model has none of. *)
         Alcotest.(check (list string)) (p.dir ^ ": everything main reaches")
           (List.sort String.compare (List.map (fun f -> Printf.sprintf "reaches(\"FxApp.main\", %s)" (dl_sym f)) reached))
           (lines_of out)
       end)
    (Lazy.force projects);
  let p = List.hd (Lazy.force projects) in
  let refused args needle =
    let status, _, err = run_forge p.dir args in
    Alcotest.(check int) (args ^ ": exit") 1 status;
    let has =
      let n = String.length needle in
      let rec at i = i + n <= String.length err && (String.sub err i n = needle || at (i + 1)) in
      at 0
    in
    if not has then Alcotest.failf "%s: stderr lacks %S:\n%s" args needle err
  in
  refused (Printf.sprintf "facts --rules %s 'reaches(F, G)'" (Filename.quote bad)) "`ref` is read but never defined";
  refused (Printf.sprintf "facts --rules %s 'nope(X)'" (Filename.quote rules)) "`nope` is read but never defined";
  refused (Printf.sprintf "facts --rules %s 'dead(F'" (Filename.quote rules)) "the goal";
  refused (Printf.sprintf "facts --rules %s" (Filename.quote rules)) "--rules needs a goal";
  refused "facts --rules /nonexistent/x.dl 'a(X)'" "no rules file";
  refused "facts --explain" "need --rules or --why-cap";
  refused (Printf.sprintf "facts --rules %s --why-cap IO 'dead(F)'" (Filename.quote rules)) "one at a time";
  refused "facts --why-cap 'IO.FileRead(x)'" "without a scope";
  refused "facts --why-cap IO.FileRaed" "Did you mean `IO.FileRead`?";
  refused "facts --why-cap IO --from Fx0.nope" "no function `Fx0.nope`";
  (* The program's own refusals: a facts file of another schema, or broken. *)
  let file = Filename.concat (Lazy.force work) "odd.facts" in
  let program text needle =
    write file text;
    let status, _, err = run_program p.dir (Printf.sprintf "facts-why %s IO" (Filename.quote file)) in
    Alcotest.(check int) ("facts-why on " ^ String.escaped text) 1 status;
    if not (String.length err >= String.length needle && (let n = String.length needle in
                                                        let rec at i = i + n <= String.length err && (String.sub err i n = needle || at (i + 1)) in
                                                        at 0)) then
      Alcotest.failf "stderr lacks %S:\n%s" needle err
  in
  program "schema\t2\n" "facts schema 2 is not understood";
  program "fn\ta\tuser\tA\n" "do not start with a `schema` line";
  program "schema\t1\nfn\ta\tuser\n" "`fn` takes 3 fields";
  program "schema\t1\nfun\ta\n" "no relation `fun`";
  program "schema\t1\nfn\ta\tuser\tA\n" "has no `main`"

(* ── 5. Project rules in `forge check` ────────────────────────────────── *)

let contains s needle =
  let n = String.length needle in
  let rec at i = i + n <= String.length s && (String.sub s i n = needle || at (i + 1)) in
  at 0

(* No function of module Fx1 may reach code that needs IO.FileRead. *)
let layer_rules =
  "reaches(F, F) :- fn(F, user, _).\n\
   reaches(F, H) :- reaches(F, G), refs(G, H).\n\
   violation_layer(F, G) :- fn(F, user, \"Fx1\"), reaches(F, G), fn(G, user, _), cap(G, \"IO.FileRead\").\n"

let test_project_rules () =
  let ps = List.filteri (fun i _ -> i < 5) (Lazy.force projects) in
  let check_with p rules = write (Filename.concat p.dir "rules.dl") rules; run_forge p.dir "check" in
  let broken = ref 0 in
  List.iter
    (fun p ->
       let _, rows = facts_of p in
       let g = graph_of rows in
       let user f = Hashtbl.find_opt g.g_origin f = Some "user" in
       let needs f = List.mem "IO.FileRead" (Option.value ~default:[] (Hashtbl.find_opt g.g_caps f)) in
       let want =
         List.concat_map
           (fun f ->
              if f.modl <> "Fx1" then []
              else
                Hashtbl.fold
                  (fun h _ acc -> if user h && needs h then Printf.sprintf "  violation_layer(%S, %S)" f.key h :: acc else acc)
                  (distances g f.key) [])
           p.fns
         |> List.sort String.compare
       in
       let status, out, err = check_with p layer_rules in
       let what = p.dir ^ ": forge check with rules.dl" in
       let got = List.filter (fun l -> String.length l > 2 && String.sub l 0 3 = "  v") (lines_of out) in
       Alcotest.(check (list string)) (what ^ ": the violations") want got;
       Alcotest.(check int) (what ^ ": exit") (if want = [] then 0 else 1) status;
       if want = [] then Alcotest.(check bool) (what ^ ": says so") true (contains out "project rules hold")
       else begin
         incr broken;
         Alcotest.(check bool) (what ^ ": the proof goes down to the capability") true
           (List.exists (fun l -> contains l "    " && contains l "cap(" && contains l "IO.FileRead") (lines_of out));
         Alcotest.(check bool) (what ^ ": fails as the project's rules") true (contains err "project rules failed")
       end;
       let blind = List.filter (fun f -> f.blind) p.fns in
       Alcotest.(check bool) (what ^ ": names what the rules cannot see through") (blind <> [])
         (contains out "the project rules cannot see through"))
    ps;
  Alcotest.(check bool) "some generated project breaks the rule" true (!broken > 0);
  let p = List.hd ps in
  let refused rules needle =
    let status, _, err = check_with p rules in
    Alcotest.(check int) (needle ^ ": exit") 1 status;
    if not (contains err needle) then Alcotest.failf "stderr lacks %S:\n%s" needle err
  in
  refused "violation(F) :- ref(F, _).\n" "`ref` is read but never defined";
  refused "bad(F) :- unknown(F).\n" "they check nothing";
  refused "violation(F) :- fn(F, user).\n" "`fn` takes 3 fields";
  refused "violation(F) :- fn(F, user\n" "the project rules";
  let status, out, _ = check_with p "violation(F) :- fn(F, user, \"Nowhere\").\n" in
  Alcotest.(check int) "a rule that holds: exit" 0 status;
  Alcotest.(check bool) "a rule that holds: says so" true (contains out "project rules hold");
  (* `cap` is exact: naming a capability with parts misses the parts. *)
  let narrow = "violation(F) :- fn(F, user, _), cap(F, \"IO.FileSystem\").\n" in
  let _, out, _ = check_with p narrow in
  Alcotest.(check bool) "a capability with parts: a note" true (contains out "only a part of IO.FileSystem");
  let _, out, _ = check_with p (narrow ^ "up(C, P) :- cap_parent(C, P).\n") in
  Alcotest.(check bool) "with cap_parent: no note" false (contains out "only a part of");
  (* Without the program that runs them, the rules are not silently skipped. *)
  let status, _, err =
    run_cmd p.dir ("FORGE_MARCH_BIN=off " ^ Filename.quote (Lazy.force forge) ^ " check") in
  Alcotest.(check int) "no forge-march: exit" 1 status;
  Alcotest.(check bool) "no forge-march: says the rules did not run" true (contains err "project rules not checked");
  List.iter (fun p -> Sys.remove (Filename.concat p.dir "rules.dl")) ps;
  let status, out, _ = run_forge p.dir "check" in
  Alcotest.(check int) "no rules.dl: exit" 0 status;
  Alcotest.(check bool) "no rules.dl: nothing about rules" false (contains out "project rules")

(* ── 6. Obligations and lemmas ────────────────────────────────────────── *)

(* The line of the first source line that holds [needle]. *)
let contracts =
  [ "mod Con do";
    "  needs IO.Console";
    "";
    "  interface Sized(a) do";
    "    fn size: a -> Int";
    "  end";
    "  type Box = { n : Int }";
    "  fn at_least(n : {Int | _ > 0}) : Int do n end";
    "  fn proved() : Int do at_least(3) end";
    "  fn unproved(k : Int) : Int do at_least(string_byte_length(int_to_string(k)) - 5) end";
    "  fn outer(k : Int) : Int do unproved(k) end";
    "  fn clean(k : Int) : Int do k end";
    "  fn grows(k : {Int | _ > 1}) : {Int | _ > 2} do k + 1 end";
    "  impl Sized(Box) do";
    "    fn size(b : Box) : Int do at_least(b.n) end";
    "  end";
    "  @[lemma]";
    "  fn plus_zero(k : Int) : {Unit | k + 0 == k} do () end";
    "";
    "  fn main() do println(int_to_string(proved() + outer(4) + clean(1) + grows(2) + size({ n: 1 }))) end";
    "end"; "" ]

let line_of needle =
  let rec go i = function
    | [] -> Alcotest.failf "no line holds %S" needle
    | l :: rest -> if contains l needle then i else go (i + 1) rest
  in
  go 1 contracts

let test_obligations () =
  if Lazy.force z3_env = "" then Alcotest.fail "this test needs z3 on PATH";
  let dir = Filename.concat (Lazy.force work) "con" in
  mk dir "src/con.march" (String.concat "\n" contracts);
  mk dir "forge.toml" (manifest ~name:"con" ~kind:"app" ~deps:[] |> fun m ->
                       Str.global_replace (Str.regexp_string "src/fx_app.march") "src/con.march" m);
  let file = Filename.quote (Filename.concat dir "src/con.march") in
  let march_ args =
    let status, out, err = run_cmd dir (Filename.quote (Lazy.force march) ^ " " ^ args) in
    if status <> 0 then Alcotest.failf "march %s exited %d:\n%s" args status err;
    (out, err)
  in
  let rows_of text = List.map fields_of (lines_of text) in
  let with_, _ = march_ ("facts --obligations " ^ file) in
  let without, _ = march_ ("facts " ^ file) in
  let rows = rows_of with_ in
  let obs = rel "obligation" rows in
  check_rows "without the flag: the same facts and no obligations"
    (List.filter (fun r -> List.hd r <> "obligation") rows) (rows_of without);
  Alcotest.(check bool) "the program has obligations" true (List.length obs >= 4);
  check_rows "lemmas" [ [ "Con.plus_zero" ] ]
    (List.map (function [ f ] when f = "plus_zero" -> [ "Con.plus_zero" ] | r -> r) (rel "lemma" rows));
  (* The totals of `--refine-report`, over the user's code. *)
  let _, report = march_ ("--check --refine-report " ^ file) in
  let head = List.find (fun l -> contains l "refinement obligations (user code)") (lines_of report) in
  let count v = List.length (List.filter (function [ _; _; _; w; _ ] -> w = v | _ -> false) obs) in
  Alcotest.(check string) "totals per verdict"
    head
    (Printf.sprintf "refinement obligations (user code): %d proved, %d violated, %d trusted, %d skipped"
       (count "proved") (count "violated") (count "trusted") (count "skipped"));
  let verdicts name needle =
    List.sort_uniq compare
      (List.filter_map
         (function
           | [ _; f; _; v; ln ] when contains f name ->
             Alcotest.(check string) (name ^ ": line") (string_of_int (line_of needle)) ln; Some v
           | _ -> None) obs)
  in
  Alcotest.(check (list string)) "a call the checker proves" [ "proved" ] (verdicts ".proved" "fn proved(");
  Alcotest.(check (list string)) "a call it cannot decide" [ "skipped" ] (verdicts "unproved" "fn unproved(");
  Alcotest.(check bool) "an impl method owns its obligation" true (verdicts "Sized$Box.size" "at_least(b.n)" <> []);
  Alcotest.(check bool) "every obligation has a function the facts declare" true
    (let fns = List.map List.hd (rel "fn" rows) in
     List.for_all (function _ :: f :: _ -> List.mem f fns | _ -> false) obs);
  (* A rule that reads `obligation` gets them without asking. *)
  write (Filename.concat dir "rules.dl")
    "reaches(F, F) :- fn(F, user, _).\n\
     reaches(F, H) :- reaches(F, G), refs(G, H).\n\
     violation(F, G) :- reaches(F, G), obligation(_, G, _, skipped, _).\n";
  let status, out, err = run_forge dir "check" in
  Alcotest.(check int) "forge check with an obligation rule: exit" 1 status;
  if not (contains out "violation(" && contains out "outer") then
    Alcotest.failf "forge check did not report outer:\n%s%s" out err;
  let status, out, err = run_forge dir "facts --rules rules.dl 'violation(F, G)'" in
  Alcotest.(check int) "forge facts --rules: exit" 0 status;
  if not (contains out "unproved") then Alcotest.failf "no answer:\n%s%s" out err;
  (* No solver: refused, not reported as skipped. *)
  let status, _, err =
    run_cmd dir ("MARCH_Z3=/nonexistent/z3 " ^ Filename.quote (Lazy.force march) ^ " facts --obligations " ^ file) in
  Alcotest.(check bool) "without z3: refused" true (status <> 0 && contains err "needs z3")

(* ── actors ──────────────────────────────────────────────────────────── *)

(* A generated program of actors: actor [i] has a call `Ask<i>` and a message
   `Tell<i>`, whose handlers use helpers, and a helper calls, sends to, spawns
   or calls another helper.  The model keeps who does what; plain closures
   over it give the facts and the report's three answers. *)
type use = Calls of int | Sends of int | Holds of int | Spawns of int | Helper of int

let actors_n = 5
let helpers_n = 7

let uses_of st ~helpers =
  let pick n = Random.State.int st n in
  List.init (pick 3) (fun _ ->
      match pick (if helpers > 0 then 8 else 5) with
      | 0 -> Calls (pick actors_n) | 1 -> Sends (pick actors_n) | 2 -> Holds (pick actors_n)
      | 3 | 4 -> Spawns (pick actors_n) | _ -> Helper (pick helpers))

let test_actors seed () =
  let st = Random.State.make [| 20261227; seed |] in
  let helper = Array.init helpers_n (fun i -> uses_of st ~helpers:i) in
  let ask = Array.init actors_n (fun _ -> uses_of st ~helpers:helpers_n) in
  let tell = Array.init actors_n (fun _ -> uses_of st ~helpers:helpers_n) in
  let init_uses = Array.init actors_n (fun _ -> if Random.State.int st 3 = 0 then Some (Random.State.int st helpers_n) else None) in
  let entry = [ Helper 0; Helper (helpers_n - 1) ] in
  let b = Buffer.create 4096 in
  let pr fmt = Printf.bprintf b fmt in
  let pid = "Pid({ n : Int })" in
  let stmts uses =
    List.iter (function
        | Calls i -> pr "      let _ = Actor.call(p, Ask%d(p), 10)\n" i
        | Sends i -> pr "      let _ = send(p, Tell%d(p))\n" i
        | Holds i -> pr "      let m = Tell%d(p)\n      let _ = Actor.cast(p, m)\n" i
        | Spawns i -> pr "      let _ = spawn(Act%d, p)\n" i
        | Helper i -> pr "      let _ = h%d(p)\n" i) uses in
  pr "mod Fx do\n  needs IO.Spawn\n";
  Array.iteri (fun i us ->
      pr "  actor Act%d do\n    state { n : Int }\n    init(p : %s) { n: %s }\n" i pid
        (match init_uses.(i) with Some h -> Printf.sprintf "h%d(p)" h | None -> "0");
      pr "    on Ask%d(reply_to : Reply(Int), p : %s) do\n" i pid;
      stmts us;
      pr "      Actor.reply(reply_to, 1)\n      state\n    end\n    on Tell%d(p : %s) do\n" i pid;
      stmts tell.(i);
      pr "      state\n    end\n  end\n") ask;
  Array.iteri (fun i us -> pr "  fn h%d(p : %s) : Int do\n" i pid; stmts us; pr "      %d\n  end\n" i) helper;
  pr "  fn go(p : %s) : Int do\n" pid;
  stmts entry;
  pr "      0\n  end\nend\n";
  let dir = Filename.concat (Lazy.force work) (Printf.sprintf "actors%d" seed) in
  mk dir "fx.march" (Buffer.contents b);
  let status, out, err = run_cmd dir (Filename.quote (Lazy.force march) ^ " facts fx.march") in
  if status <> 0 then Alcotest.failf "march facts:\n%s\n%s" err (Buffer.contents b);
  let rows = List.map (String.split_on_char '\t') (String.split_on_char '\n' out) in
  let rel name = List.filter_map (function r :: xs when r = name -> Some xs | _ -> None) rows |> List.sort compare in
  (* Every body of the program, under its key. *)
  let act i = Printf.sprintf "Fx.Act%d" i in
  let msg k i = Printf.sprintf "%s%d" k i in
  let bodies =
    [ "Fx.go", entry ]
    @ List.init helpers_n (fun i -> Printf.sprintf "Fx.h%d" i, helper.(i))
    @ List.concat (List.init actors_n (fun i ->
        [ act i, (match init_uses.(i) with Some h -> [ Helper h ] | None -> []);
          act i ^ "_" ^ msg "Ask" i, ask.(i); act i ^ "_" ^ msg "Tell" i, tell.(i) ])) in
  let expect f = List.sort_uniq compare (List.concat_map (fun (k, us) -> List.concat_map (f k) us) bodies) in
  let check name want = Alcotest.(check (list (list string))) name want (rel name) in
  check "calls" (expect (fun k -> function Calls i -> [ [ k; act i; msg "Ask" i ] ] | _ -> []));
  check "sends" (expect (fun k -> function
      | Sends i -> [ [ k; act i; msg "Tell" i ] ] | Holds i -> [ [ k; act i; "?" ] ] | _ -> []));
  let makes = expect (fun k -> function
      | Calls i -> [ [ k; act i; msg "Ask" i ] ] | Sends i | Holds i -> [ [ k; act i; msg "Tell" i ] ] | _ -> []) in
  check "makes" makes;
  let spawns = expect (fun k -> function Spawns i -> [ [ k; act i ] ] | _ -> []) in
  check "spawns" spawns;
  check "handler" (List.sort compare (List.concat (List.init actors_n (fun i ->
      [ [ act i; msg "Ask" i; act i ^ "_" ^ msg "Ask" i; "call" ];
        [ act i; msg "Tell" i; act i ^ "_" ^ msg "Tell" i; "message" ] ]))));
  (* Which actors a handler may wait for: a spawn runs `init` here, and the
     new actor's handlers elsewhere. *)
  let waits = Array.make_matrix actors_n actors_n false in
  for a = 0 to actors_n - 1 do
    let seen = Hashtbl.create 16 in
    let rec run key =
      if not (Hashtbl.mem seen key) then begin
        Hashtbl.replace seen key ();
        List.iter (function
            | Calls i -> waits.(a).(i) <- true
            | Spawns i -> run (act i)
            | Helper i -> run (Printf.sprintf "Fx.h%d" i)
            | Sends _ | Holds _ -> ()) (List.assoc key bodies)
      end in
    run (act a ^ "_" ^ msg "Ask" a);
    run (act a ^ "_" ^ msg "Tell" a)
  done;
  let far = Array.map Array.copy waits in
  for k = 0 to actors_n - 1 do
    for i = 0 to actors_n - 1 do
      for j = 0 to actors_n - 1 do
        if far.(i).(k) && far.(k).(j) then far.(i).(j) <- true
      done
    done
  done;
  let all = List.init actors_n Fun.id in
  write (Filename.concat dir "f.facts") out;
  let status, out, err = run_program dir "facts-actors f.facts" in
  Alcotest.(check int) ("the report: exit " ^ err) 0 status;
  let lines = String.split_on_char '\n' out in
  let section title =
    let rec find = function
      | l :: rest when l = title ->
        let rec take = function "" :: _ | [] -> [] | l :: r -> l :: take r in take rest
      | _ :: rest -> find rest
      | [] -> [] in
    find lines in
  let is_cycle l = String.length l > 2 && String.sub l 0 2 = "  " && l.[2] <> ' ' in
  let split_arrow l = List.map String.trim (Str.split (Str.regexp_string " -> ") l) in
  let cycles = List.map split_arrow (List.filter is_cycle (section "these may wait for each other until a call times out:")) in
  let number a = int_of_string (String.sub a 6 (String.length a - 6)) in
  List.iter (fun c ->
      let rec legs = function
        | a :: (b :: _ as r) ->
          if not waits.(number a).(number b) then Alcotest.failf "the report invents %s -> %s" a b;
          legs r
        | _ -> () in
      Alcotest.(check string) "a cycle ends where it starts" (List.hd c) (List.nth c (List.length c - 1));
      legs c) cycles;
  Alcotest.(check (list string)) "every actor on a cycle is shown, and no other"
    (List.filter_map (fun i -> if far.(i).(i) then Some (act i) else None) all)
    (List.sort_uniq compare (List.concat cycles));
  let made = List.map (function [ _; a; m ] -> a ^ "." ^ m | _ -> "") makes in
  Alcotest.(check (list string)) "messages no code makes"
    (List.sort compare (List.concat_map (fun i ->
         List.filter (fun m -> not (List.mem m made)) [ act i ^ "." ^ msg "Ask" i; act i ^ "." ^ msg "Tell" i ]) all))
    (List.map (fun l -> List.hd (String.split_on_char ' ' (String.trim l))) (section "no code makes these messages:")
     |> List.sort compare);
  let started = List.map (fun r -> List.nth r 1) spawns in
  Alcotest.(check (list string)) "actors no code starts"
    (List.filter (fun a -> not (List.mem a started)) (List.map act all))
    (List.map String.trim (section "no code starts these actors:"))

(* What the generator leaves out: an actor name two files share, a generic
   sender, a supervisor's child, `on_stop`, and an imported `call`. *)
let test_actor_cases () =
  let dir = Filename.concat (Lazy.force work) "actorcases" in
  let twin m n other = Printf.sprintf {|mod %s do
  needs IO.Spawn
  actor Twin do
    state { n : Int }
    init { n: 0 }
    on Ask%d(reply_to : Reply(Int)) do
      Actor.reply(reply_to, 1)
      state
    end
  end
  fn start() : Pid({ n : Int }) do spawn(Twin) end
%s
end
|} m n other in
  mk dir "left.march" (twin "Left" 0 "");
  mk dir "right.march" (twin "Right" 1 {|  fn cross(p : Pid({ n : Int })) : () do
    let _ = Actor.call(p, Left.Twin.Ask0(), 10)
    ()
  end|});
  mk dir "top.march" {|mod Top do
  needs IO.Spawn
  import Actor
  actor Kid do
    state { n : Int }
    init { n: 0 }
    on Poke() do state end
    on_stop do
      let _ = tell_all([], 1)
      ()
    end
  end
  actor Boss do
    state { kid : Int }
    init { kid: 0 }
    supervise do
      strategy one_for_one
      max_restarts 3 within 5
      Kid kid
    end
  end
  fn tell_all(ps : List(Pid(s)), m : msg) : () do
    List.each(ps, fn p ->
      let _ = send(p, m)
      ())
  end
  fn main() do
    let b = spawn(Boss)
    let l = Left.start()
    let _ = call(l, Left.Twin.Ask0(), 10)
    ()
  end
end
|};
  let status, out, err =
    run_cmd dir ("MARCH_LIB_PATH=. " ^ Filename.quote (Lazy.force march) ^ " facts top.march left.march right.march") in
  if status <> 0 then Alcotest.failf "march facts:\n%s" err;
  let has l = List.mem (String.concat "\t" l) (String.split_on_char '\n' out) in
  let yes l = if not (has l) then
      Alcotest.failf "missing: %s\n%s" (String.concat " " l)
        (String.concat "\n" (List.filter (fun x -> contains x "Twin" || contains x "Top.") (String.split_on_char '\n' out))) in
  let no l = if has l then Alcotest.failf "should not be there: %s" (String.concat " " l) in
  yes [ "calls"; "Right.cross"; "Left.Twin"; "Ask0" ];
  no [ "calls"; "Right.cross"; "Right.Twin"; "Ask0" ];
  yes [ "calls"; "Top.main"; "Left.Twin"; "Ask0" ];
  yes [ "spawns"; "Right.start"; "Right.Twin" ];
  no [ "spawns"; "Right.start"; "Left.Twin" ];
  yes [ "supervises"; "Top.Boss"; "Top.Kid" ];
  yes [ "sends"; "Top.tell_all"; "?"; "?" ];
  yes [ "handler"; "Top.Kid"; "on_stop"; "Top.Kid_on_stop"; "stop" ];
  (* An `app` starts its actors through a spec. *)
  mk dir "demo.march" {|mod Demo do
  needs IO.Spawn
  actor Wk do
    state { n : Int }
    init { n: 0 }
    on Go() do state end
  end
  app Main do
    Supervisor.spec(:one_for_one, [worker(Wk)])
  end
end
|};
  let status, out, err = run_cmd dir (Filename.quote (Lazy.force march) ^ " facts demo.march") in
  if status <> 0 then Alcotest.failf "march facts demo:\n%s" err;
  Alcotest.(check bool) "an app's worker is a start" true (contains out "\tDemo.Wk\n" && contains out "spawns\t")

let () =
  Alcotest.run "facts"
    [ ( "facts",
        [ Alcotest.test_case "the facts equal the generated model" `Slow test_model;
          Alcotest.test_case "march facts is sorted and repeatable" `Slow test_march_facts;
          Alcotest.test_case "capabilities sum to what march caps prints" `Slow test_caps_parity;
          Alcotest.test_case "--why-cap prints what a plain walk gives" `Slow test_why_cap;
          Alcotest.test_case "--rules answers as a plain closure does, and refuses what is undefined" `Slow test_rules;
          Alcotest.test_case "forge check runs the project's rules" `Slow test_project_rules;
          Alcotest.test_case "generated actors: the facts and the report equal the model" `Slow (fun () ->
              List.iter (fun seed -> test_actors seed ()) [ 1; 2; 3; 4; 5; 6; 7; 8 ]);
          Alcotest.test_case "actors: a shared name, a generic sender, a supervisor, an import" `Slow test_actor_cases;
          Alcotest.test_case "obligations sum to what --refine-report prints" `Slow test_obligations ] ) ]
