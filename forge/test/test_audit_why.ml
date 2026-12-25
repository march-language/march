(* `forge audit --why CAPABILITY`: forge reads each dependency's capability
   set and the compiler's capability lattice, and the forge-march program
   answers with Datalog rules (forge/march/capgraph.march, cmd_audit.march).

   The rules have no OCaml twin, so this test is the reference.  For each
   generated project on disk it works the answer out the plain way (a
   closure over the generated edges, [Cap_lattice.cap_subsumes] for the
   lattice, [Deptree.why] for the paths), renders it, and requires the real
   `forge audit --why` to print exactly that.

   Each dependency's capability strings are taken from [Cmd_audit.caps_of_dir],
   the extraction forge already had: it is not what is under test here.

   `--explain` prints whichever proof the engine kept, so that output is
   checked for what must hold of any proof: the answers are the same, each
   proof ends in the fact asked for, and its `depends` steps are real edges
   that lead from the project to the package. *)

open March_forge
module L = March_caps.Cap_lattice

let resolve env_var =
  match Sys.getenv_opt env_var with
  | None | Some "" ->
    Printf.eprintf "test_audit_why: %s is not set. The dune rule must pass it (see forge/test/dune).\n" env_var;
    exit 2
  | Some rel -> if Filename.is_relative rel then Filename.concat (Sys.getcwd ()) rel else rel

let forge = lazy (resolve "MARCH_TEST_FORGE_BIN")
let work = lazy (Filename.temp_dir "forge_audit_why" "")
let read file = In_channel.with_open_bin file In_channel.input_all
let write file text = Out_channel.with_open_bin file (fun oc -> output_string oc text)

let mk root rel text =
  let file = Filename.concat root rel in
  ignore (Sys.command (Printf.sprintf "mkdir -p %s" (Filename.quote (Filename.dirname file))));
  write file text

(* Run forge in [dir] with only [env] set: status, stdout, stderr. *)
let run ?(env = "") dir args =
  let t = Lazy.force work in
  let out = Filename.concat t "out.txt" and err = Filename.concat t "err.txt" in
  let status =
    Sys.command
      (Printf.sprintf "cd %s && env -i PATH=/usr/bin:/bin HOME=%s %s %s %s > %s 2> %s" (Filename.quote dir)
         (Filename.quote (Filename.concat t "home")) env (Filename.quote (Lazy.force forge)) args (Filename.quote out)
         (Filename.quote err))
  in
  (status, read out, read err)

(* ── Projects ─────────────────────────────────────────────────────────── *)

type project = {
  dir : string;                           (* holds one directory per package *)
  adj : (string * string list) list;      (* package -> direct dependencies *)
  missing : string list;                  (* named as a dependency, not on disk *)
  grants : (string * string list) list;   (* the root's grants *)
}

let root = "app"

(* What a package may write after `needs`, and the kind of each. *)
let kinds = List.map fst L.hierarchy @ [ "LibC" ]
let written =
  List.map (fun k -> (k, k)) kinds
  @ [ ("IO.NetConnect(\"a.test\")", "IO.NetConnect"); ("IO.FileRead(\"/etc/app\")", "IO.FileRead") ]

let rng = Random.State.make [| 20261225 |]
let pick n = Random.State.int rng n
let some xs = List.filter (fun _ -> pick 3 = 0) xs

let module_name pkg = "M" ^ String.capitalize_ascii pkg

let manifest ~name ~deps ~grants =
  let dep d =
    match List.assoc_opt d grants with
    | Some g ->
      Printf.sprintf "%s = { path = \"../%s\", grant = [%s] }\n" d d
        (String.concat ", " (List.map (Printf.sprintf "\"%s\"") g))
    | None -> Printf.sprintf "%s = { path = \"../%s\" }\n" d d
  in
  Printf.sprintf "[package]\nname = \"%s\"\nversion = \"0.1.0\"\n\n[deps]\n%s" name (String.concat "" (List.map dep deps))

let source pkg caps =
  Printf.sprintf "mod %s do\n%s  fn f() do 1 end\nend\n" (module_name pkg)
    (String.concat "" (List.map (Printf.sprintf "  needs %s\n") caps))

let build ~id ~adj ~missing ~grants ~caps : project =
  let dir = Filename.concat (Lazy.force work) (Printf.sprintf "case%d" id) in
  List.iter
    (fun (name, deps) ->
       if not (List.mem name missing) then begin
         mk dir (name ^ "/forge.toml") (manifest ~name ~deps ~grants:(if name = root then grants else []));
         mk dir (Printf.sprintf "%s/lib/%s.march" name name)
           (source name (Option.value ~default:[] (List.assoc_opt name caps)))
       end)
    adj;
  { dir; adj; missing; grants }

let random_project id : project =
  let n = 3 + pick 6 in
  let pkgs = List.init n (Printf.sprintf "p%d") in
  let missing = List.filter (fun _ -> pick 8 = 0) pkgs in
  let deps_for name =
    (* A missing package has no manifest, so no dependencies of its own. *)
    if List.mem name missing then []
    else
      let ds = some (List.filter (fun p -> p <> name) pkgs) in
      if pick 12 = 0 then root :: ds else ds
  in
  let root_deps = match some pkgs with [] -> [ List.hd pkgs ] | ds -> ds in
  let adj = (root, root_deps) :: List.map (fun p -> (p, deps_for p)) pkgs in
  let caps =
    List.map
      (fun (name, _) -> (name, List.sort_uniq compare (List.init (pick 4) (fun _ -> fst (List.nth written (pick (List.length written)))))))
      adj
  in
  let grants = List.map (fun d -> (d, List.sort_uniq compare (List.init (1 + pick 2) (fun _ -> List.nth kinds (pick 6))))) (some root_deps) in
  build ~id ~adj ~missing ~grants ~caps

(* Written by hand: a diamond, a cycle through the project itself, a
   grandparent in the lattice, a scoped need, a wider need, a missing
   dependency, a grant, and a package that nothing reaches. *)
let fixed () : project =
  build ~id:0
    ~adj:[ (root, [ "web"; "sys"; "http"; "gone" ]); ("web", [ "http"; "dns"; "pure" ]); ("http", []); ("sys", []);
           ("dns", [ "web"; root ]); ("pure", []); ("gone", []); ("island", [ "http" ]) ]
    ~missing:[ "gone" ]
    ~grants:[ ("web", [ "IO.Network" ]); ("http", [ "IO.Clock"; "IO.NetConnect" ]) ]
    ~caps:[ (root, [ "IO.Console" ]); ("http", [ "IO.NetConnect.TLS"; "IO.Database" ]); ("sys", [ "IO" ]);
            ("dns", [ "IO.NetConnect(\"a.test\")"; "IO.Clock"; "LibC" ]); ("island", [ "IO.Network" ]) ]

(* ── The reference ────────────────────────────────────────────────────── *)

let deps_of p name = Option.value ~default:[] (List.assoc_opt name p.adj)

(* Every package the project reaches through at least one edge. *)
let reached p =
  let rec go seen = function
    | [] -> seen
    | x :: rest -> if List.mem x seen then go seen rest else go (x :: seen) (deps_of p x @ rest)
  in
  List.sort compare (go [] (deps_of p root))

type rel = Exact | Wider | Part

(* (package, capability as audited, relation) for every reached, installed
   package, sorted by package then capability. *)
let holders p asked =
  List.concat_map
    (fun pkg ->
       if List.mem pkg p.missing then []
       else
         List.filter_map
           (fun cap ->
              (* The kind, worked out here: not with forge's own [kind_of]. *)
              let k = List.hd (String.split_on_char '(' cap) in
              if k = asked then Some (pkg, cap, Exact)
              else if L.cap_subsumes k asked then Some (pkg, cap, Wider)
              else if L.cap_subsumes asked k then Some (pkg, cap, Part)
              else None)
           (Cmd_audit.caps_of_dir (Filename.concat p.dir pkg)))
    (reached p)

let count n = if n = 1 then "1 dependency" else Printf.sprintf "%d dependencies" n

let describe asked (pkg, cap, rel) =
  match rel with
  | Exact -> Printf.sprintf "%s needs %s" pkg cap
  | Wider -> Printf.sprintf "%s needs %s, which contains %s" pkg cap asked
  | Part -> Printf.sprintf "%s needs %s, a part of %s" pkg cap asked

let grant_line p pkg =
  match List.assoc_opt pkg p.grants with
  | Some g -> "grant: " ^ String.concat ", " g
  | None -> "no grant"

let group p asked hs =
  let pkgs = List.sort_uniq compare (List.map (fun (pkg, _, _) -> pkg) hs) in
  List.concat_map
    (fun pkg ->
       List.map (fun h -> "  " ^ describe asked h) (List.filter (fun (q, _, _) -> q = pkg) hs)
       @ [ "    " ^ grant_line p pkg ]
       @ List.map
           (fun path -> "    " ^ String.concat " -> " path)
           (List.sort_uniq compare (Deptree.why ~root ~deps_of:(deps_of p) ~target:pkg)))
    pkgs

let pkg_count hs = List.length (List.sort_uniq compare (List.map (fun (pkg, _, _) -> pkg) hs))

let answer p asked =
  let hs = holders p asked in
  let whole = List.filter (fun (_, _, r) -> r <> Part) hs and parts = List.filter (fun (_, _, r) -> r = Part) hs in
  (if whole = [] then [ asked ^ ": no dependency needs it" ]
   else [ Printf.sprintf "%s: held by %s" asked (count (pkg_count whole)); "" ] @ group p asked whole)
  @ (if parts = [] then []
     else [ ""; Printf.sprintf "A part of %s is held by %s" asked (count (pkg_count parts)); "" ] @ group p asked parts)

let tail p =
  let gone = List.filter (fun pkg -> List.mem pkg p.missing) (reached p) in
  [ "" ]
  @ (if gone = [] then []
     else
       [ Printf.sprintf "%d dependenc%s not installed, capability set unknown (run `forge deps`): %s" (List.length gone)
           (if List.length gone = 1 then "y is" else "ies are")
           (String.concat ", " gone);
         "" ])
  @ [ Cmd_audit.scope_note ~inferred:false ]

let expected p asked = String.concat "\n" (answer p asked @ tail p) ^ "\n"

(* ── Cases ────────────────────────────────────────────────────────────── *)

let projects = lazy (fixed () :: List.init 30 (fun i -> random_project (i + 1)))

let questions (p : project) =
  if p.dir = (List.hd (Lazy.force projects)).dir then kinds
  else List.sort_uniq compare ("IO" :: List.init 4 (fun _ -> List.nth kinds (pick (List.length kinds))))

let test_answers () =
  let runs = ref 0 and nonempty = ref 0 and parts = ref 0 and wider = ref 0 and multi = ref 0 in
  List.iter
    (fun p ->
       List.iter
         (fun asked ->
            incr runs;
            let hs = holders p asked in
            if hs <> [] then incr nonempty;
            if List.exists (fun (_, _, r) -> r = Part) hs then incr parts;
            if List.exists (fun (_, _, r) -> r = Wider) hs then incr wider;
            if List.exists (fun (pkg, _, _) -> List.length (Deptree.why ~root ~deps_of:(deps_of p) ~target:pkg) > 1) hs
            then incr multi;
            let status, out, err = run (Filename.concat p.dir root) ("audit --why " ^ asked) in
            Alcotest.(check string) (Printf.sprintf "%s: --why %s" p.dir asked) (expected p asked) out;
            Alcotest.(check string) "nothing on stderr" "" err;
            Alcotest.(check int) "exit status" 0 status)
         (questions p))
    (Lazy.force projects);
  (* The comparison means something only if the cases have answers. *)
  Alcotest.(check bool) (Printf.sprintf "at least 100 questions (%d)" !runs) true (!runs >= 100);
  Alcotest.(check bool) (Printf.sprintf "at least 60 with an answer (%d)" !nonempty) true (!nonempty >= 60);
  Alcotest.(check bool) (Printf.sprintf "at least 20 with a part (%d)" !parts) true (!parts >= 20);
  Alcotest.(check bool) (Printf.sprintf "at least 20 with a wider need (%d)" !wider) true (!wider >= 20);
  Alcotest.(check bool) (Printf.sprintf "at least 20 with more than one path (%d)" !multi) true (!multi >= 20)

(* ── --explain ────────────────────────────────────────────────────────── *)

let starts_with ~prefix s = String.length s >= String.length prefix && String.sub s 0 (String.length prefix) = prefix
let indent s = let rec go i = if i < String.length s && s.[i] = ' ' then go (i + 1) else i in go 0

(* `depends(a, b)` on a proof line: the edge. *)
let edge_of line =
  let l = String.trim line in
  if starts_with ~prefix:"depends(" l then
    match String.split_on_char ',' (String.sub l 8 (String.length l - 9)) with
    | [ a; b ] -> Some (String.trim a, String.trim b)
    | _ -> None
  else None

let test_explain () =
  let proofs = ref 0 in
  List.iter
    (fun p ->
       List.iter
         (fun asked ->
            let status, out, err = run (Filename.concat p.dir root) ("audit --why " ^ asked ^ " --explain") in
            Alcotest.(check int) "exit status" 0 status;
            Alcotest.(check string) "nothing on stderr" "" err;
            let lines = String.split_on_char '\n' out in
            (* Without the proof lines (indented by six or more) and the
               paths, both outputs name the same answers. *)
            let heads text =
              List.filter (fun l -> indent l = 2 || (indent l = 0 && l <> "")) (String.split_on_char '\n' text)
            in
            Alcotest.(check (list string)) (Printf.sprintf "%s: same answers for %s" p.dir asked) (heads (expected p asked))
              (heads out);
            (* Each answer is followed by a proof that ends in its fact, and
               whose `depends` steps lead from the project to the package. *)
            let rec walk = function
              | [] -> ()
              | head :: rest when indent head = 2 ->
                let pkg = List.hd (String.split_on_char ' ' (String.trim head)) in
                let proof, after =
                  let rec take acc = function
                    | l :: more when indent l >= 6 -> take (l :: acc) more
                    | more -> (List.rev acc, more)
                  in
                  take [] rest
                in
                incr proofs;
                (match proof with
                 | first :: _ ->
                   let f = String.trim first in
                   Alcotest.(check bool) (Printf.sprintf "proof of %S starts with its fact: %s" head f) true
                     (List.exists (fun pred -> starts_with ~prefix:(pred ^ "(" ^ pkg ^ ", ") f) [ "exact"; "wider"; "part" ])
                 | [] -> Alcotest.failf "%s: no proof under %S" p.dir head);
                let edges = List.filter_map edge_of proof in
                List.iter
                  (fun (a, b) ->
                     Alcotest.(check bool) (Printf.sprintf "%s -> %s is an edge" a b) true (List.mem b (deps_of p a)))
                  edges;
                let last = List.fold_left (fun at (a, b) -> if a = at then b else "<broken at " ^ a ^ ">") root edges in
                Alcotest.(check string) (Printf.sprintf "the proof under %S leads to the package" head) pkg last;
                walk after
              | _ :: rest -> walk rest
            in
            walk lines)
         (questions p))
    (List.filteri (fun i _ -> i < 8) (Lazy.force projects));
  Alcotest.(check bool) (Printf.sprintf "at least 40 proofs checked (%d)" !proofs) true (!proofs >= 40)

(* ── What forge hands over, and what it refuses ───────────────────────── *)

let contains s sub =
  let n = String.length sub in
  let rec go i = i + n <= String.length s && (String.sub s i n = sub || go (i + 1)) in
  go 0

let test_facts_file () =
  let dep name caps grant : Cmd_audit.dep_caps =
    { dc_name = name; dc_caps = caps; dc_installed = true; dc_grant = grant; dc_nested_grants = [] }
  in
  let facts =
    Cmd_audit.why_facts ~asked:"IO.Clock"
      [ dep "a" [ "IO.FileRead(/x\ty\\z)"; "IO" ] (Some [ "IO.Clock"; "IO.Mut" ]); dep "b" [] None;
        { (dep "c" [ "IO" ] None) with dc_installed = false } ]
  in
  let lines = String.split_on_char '\n' facts in
  let has l = Alcotest.(check bool) (Printf.sprintf "has line %S" l) true (List.mem l lines) in
  has "asked\tIO.Clock";
  has "pkg\ta";
  has "pkg\tb";
  has "needs\ta\tIO.FileRead(/x\\ty\\\\z)\tIO.FileRead";
  has "needs\ta\tIO\tIO";
  has "grant\ta\tIO.Clock, IO.Mut";
  Alcotest.(check bool) "a dependency that is not installed is left out" false (contains facts "\tc");
  (* The whole lattice goes over: one line per capability that has a parent. *)
  List.iter (fun (k, parent) -> Option.iter (fun par -> has (Printf.sprintf "parent\t%s\t%s" k par)) parent) L.hierarchy;
  Alcotest.(check int) "and no other parent line"
    (List.length (List.filter (fun (_, par) -> par <> None) L.hierarchy))
    (List.length (List.filter (starts_with ~prefix:"parent\t") lines))

let test_refusals () =
  let p = List.hd (Lazy.force projects) in
  let dir = Filename.concat p.dir root in
  let refused ?env args fragment =
    let status, out, err = run ?env dir args in
    Alcotest.(check int) (args ^ ": exit status") 1 status;
    Alcotest.(check string) (args ^ ": nothing on stdout") "" out;
    Alcotest.(check bool) (Printf.sprintf "%s: stderr mentions %S, got %S" args fragment err) true (contains err fragment)
  in
  refused "audit --why IO.Netwrk" "Did you mean `IO.Network`";
  refused "audit --why 'IO.Network(x)'" "without a scope";
  refused "audit --why ''" "needs a capability";
  refused "audit --explain" "--explain only applies with --why";
  refused "audit --why IO --record" "cannot be combined";
  refused "audit --why IO --laws" "cannot be combined";
  refused "audit --why IO --release a@1" "--release cannot be combined";
  refused ~env:"FORGE_MARCH_BIN=off" "audit --why IO" "forge-march";
  (* The program itself: a facts file it cannot read, and one that names a
     package the dependency graph does not have. *)
  let march = Filename.concat (Filename.dirname (Lazy.force forge)) "forge-march" in
  let facts name text =
    let file = Filename.concat (Lazy.force work) name in
    write file text;
    file
  in
  let program file fragment =
    let t = Lazy.force work in
    let status =
      Sys.command
        (Printf.sprintf "cd %s && env -i PATH=/usr/bin:/bin HOME=%s %s audit-why %s > %s/o.txt 2> %s/e.txt" (Filename.quote dir)
           (Filename.quote (Filename.concat t "home")) (Filename.quote march) (Filename.quote file) (Filename.quote t)
           (Filename.quote t))
    in
    Alcotest.(check int) (fragment ^ ": exit status") 1 status;
    Alcotest.(check string) (fragment ^ ": nothing on stdout") "" (read (Filename.concat t "o.txt"));
    let err = read (Filename.concat t "e.txt") in
    Alcotest.(check bool) (Printf.sprintf "stderr mentions %S, got %S" fragment err) true (contains err fragment)
  in
  (* An escaped field comes out as the text it stands for. *)
  let t = Lazy.force work in
  let file = facts "escaped" "asked\tIO\nparent\tIO.Mut\tIO\npkg\thttp\nneeds\thttp\tIO.Mut(a\\tb\\\\c\\nd)\tIO.Mut\ngrant\thttp\tIO.Mut\n" in
  let status =
    Sys.command
      (Printf.sprintf "cd %s && env -i PATH=/usr/bin:/bin HOME=%s %s audit-why %s > %s/o.txt 2> %s/e.txt" (Filename.quote dir)
         (Filename.quote (Filename.concat t "home")) (Filename.quote march) (Filename.quote file) (Filename.quote t)
         (Filename.quote t))
  in
  Alcotest.(check int) "escaped: exit status" 0 status;
  Alcotest.(check string) "escaped: the fields are unescaped"
    "IO: no dependency needs it\n\nA part of IO is held by 1 dependency\n\n  http needs IO.Mut(a\tb\\c\nd), a part of IO\n    grant: IO.Mut\n    app -> http\n    app -> web -> http\n"
    (read (Filename.concat t "o.txt"));
  program (facts "bad1" "asked\tIO\nwhat\tis\tthis\n") "facts line 2 is not understood";
  program (facts "bad2" "pkg\thttp\n") "names no capability";
  program (facts "bad3" "asked\tIO\nasked\tIO.Clock\n") "given twice";
  program (facts "bad4" "asked\tIO\npkg\tnowhere\n") "no package `nowhere`";
  program (Filename.concat (Lazy.force work) "absent.facts") "cannot read the facts file"

let () =
  Alcotest.run "forge audit --why"
    [ ( "audit-why",
        [ Alcotest.test_case "answers equal the reference" `Quick test_answers;
          Alcotest.test_case "--explain: same answers, valid proofs" `Quick test_explain;
          Alcotest.test_case "the facts file" `Quick test_facts_file;
          Alcotest.test_case "what is refused" `Quick test_refusals ] ) ]
