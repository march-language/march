(* `forge audit` exists twice: forge/lib/cmd_audit.ml and
   forge/march/audit.march (the forge-march program, which asks the compiler
   for the two answers that take its parser: `march caps --declared` and
   `march caps --grant-diff`).  This test holds the two equal.

   It generates projects from a fixed seed: a few packages that depend on each
   other by path, each declaring some `needs`, with grants in the project's
   and in the packages' manifests.  A scenario is a project, optionally a
   recorded baseline, then an edited project and one `forge audit` command.
   The command is run twice on fresh copies at the same path, once with
   FORGE_MARCH_BIN=off (the OCaml code) and once handed to forge-march, and
   the two must agree on stdout, stderr, the exit status and forge.caps.lock.

   FORGE_MARCH_TRACE=1 makes forge say on stderr when it runs the program and
   when the program hands the audit back (a toolchain without
   `march caps --declared`), so the test knows which code answered. *)

let resolve env_var =
  match Sys.getenv_opt env_var with
  | None | Some "" ->
    Printf.eprintf "test_audit_march: %s is not set. The dune rule must pass it (see forge/test/dune).\n" env_var;
    exit 2
  | Some rel -> if Filename.is_relative rel then Filename.concat (Sys.getcwd ()) rel else rel

let rng = Random.State.make [| 20261227 |]
let pick n = Random.State.int rng n
let any xs = List.nth xs (pick (List.length xs))
let chance n = pick n = 0

(* ── Projects ─────────────────────────────────────────────────────────── *)

type pkg = {
  name : string;
  dir : string;  (* beside the project; some hold a space and a quote *)
  needs : string list;  (* as written after `needs` *)
  deps : (string * string list option) list;  (* dependency, the grant written for it *)
  installed : bool;
  unparsable : bool;  (* also ships a file the parser rejects *)
}

type world = { pkgs : pkg list; app : (string * string list option) list }

let needs_pool =
  [ "IO.Console"; "IO.FileRead"; "IO.FileWrite"; "IO.Network"; "IO.NetConnect"; "IO.Clock"; "IO.Process";
    "IO.FileRead(\"/etc\")"; "IO.NetConnect(\"a.test\")"; "IO.FileWrite(\"/var/log\")" ]

(* Grant entries: plain, scoped, one inside another, and one that is not
   `needs` syntax (compared as text). *)
let grant_pool =
  [ "IO.Network"; "IO.NetConnect(\"a.test\")"; "IO.NetConnect(\"b.test\")"; "IO.FileRead"; "IO.FileRead(\"/etc\")";
    "IO.FileRead(\"/etc/app\")"; "IO.FileRead(\"/etc/\")"; "IO.Console"; "IO"; "IO.FileWrite(\"/var/log\")" ]

let some_of pool = List.sort_uniq compare (List.init (pick 4) (fun _ -> any pool))
let random_grant () = if chance 2 then Some (if chance 6 then [] else List.sort_uniq compare (any grant_pool :: some_of grant_pool)) else None

let random_world () : world =
  let n = 1 + pick 5 in
  let name i = Printf.sprintf "p%d" i in
  let dep_list ~self =
    List.sort_uniq compare (List.init (pick 3) (fun _ -> name (pick n)))
    |> List.filter (fun d -> d <> self || chance 3)
    |> List.map (fun d -> (d, random_grant ()))
  in
  let pkgs =
    List.init n (fun i ->
        { name = name i;
          dir = (if chance 4 then name i ^ " d'ir" else name i);
          needs = some_of needs_pool;
          deps = dep_list ~self:(name i);
          installed = not (chance 25);
          unparsable = chance 8 })
  in
  let app = List.sort_uniq compare (List.init (1 + pick 3) (fun _ -> name (pick n))) |> List.map (fun d -> (d, random_grant ())) in
  { pkgs; app = (if chance 20 then app @ [ ("ghost", None) ] else app) }

let toml_string s =
  let b = Buffer.create (String.length s + 2) in
  Buffer.add_char b '"';
  String.iter (function '"' -> Buffer.add_string b "\\\"" | '\\' -> Buffer.add_string b "\\\\" | c -> Buffer.add_char b c) s;
  Buffer.add_char b '"';
  Buffer.contents b

let dir_of (w : world) name = match List.find_opt (fun p -> p.name = name) w.pkgs with Some p -> p.dir | None -> name

let deps_toml (w : world) deps =
  "[deps]\n"
  ^ String.concat ""
      (List.map
         (fun (d, grant) ->
           Printf.sprintf "%s = { path = %s%s }\n" d
             (toml_string ("../" ^ dir_of w d))
             (match grant with None -> "" | Some g -> ", grant = [" ^ String.concat ", " (List.map toml_string g) ^ "]"))
         deps)

let split_at k xs = (List.filteri (fun i _ -> i < k) xs, List.filteri (fun i _ -> i >= k) xs)

(* The files of a world, by path under its root.  A package's `needs` are
   split over a top-level module, a nested one and a second file; a `.git`
   and a `.march` directory hold declarations the audit must not read. *)
let files (w : world) : (string * string) list =
  let modname p = "Cap" ^ String.capitalize_ascii p.name in
  let needs_lines ns = String.concat "" (List.map (fun n -> "  needs " ^ n ^ "\n") ns) in
  let pkg_files p =
    if not p.installed then []
    else begin
      let top, rest = split_at ((List.length p.needs + 1) / 2) p.needs in
      let nested, other = split_at ((List.length rest + 1) / 2) rest in
      [ (p.dir ^ "/forge.toml", Printf.sprintf "[package]\nname = \"%s\"\nversion = \"0.1.0\"\ntype = \"lib\"\n\n%s" p.name (deps_toml w p.deps));
        (p.dir ^ "/lib/" ^ p.name ^ ".march",
         Printf.sprintf "mod %s do\n%s  mod Inner do\n%s    fn g() : Int do 2 end\n  end\n  fn f() : Int do 1 end\nend\n" (modname p)
           (needs_lines top) (needs_lines nested));
        (p.dir ^ "/lib/sub/more.march", Printf.sprintf "mod %sMore do\n%s  fn h() : Int do 3 end\nend\n" (modname p) (needs_lines other));
        (p.dir ^ "/.git/hidden.march", "mod Hidden do\n  needs IO\nend\n");
        (p.dir ^ "/.march/cache.march", "mod Cached do\n  needs IO.Signal\nend\n") ]
      @ (if p.unparsable then [ (p.dir ^ "/lib/broken.march", "mod Broken do\n  needs IO.Random\n  fn (\n") ] else [])
    end
  in
  ("app/forge.toml", "[package]\nname = \"app\"\nversion = \"0.1.0\"\ntype = \"app\"\n\n" ^ deps_toml w w.app)
  :: ("app/lib/app.march", "mod App do\n  fn main() : Int do 0 end\nend\n")
  :: List.concat_map pkg_files w.pkgs

(* ── Edits between the recorded baseline and the audit ────────────────── *)

let edit_pkg (w : world) f =
  let target = (any w.pkgs).name in
  { w with pkgs = List.map (fun p -> if p.name = target then f p else p) w.pkgs }

let edit (w : world) : world =
  match pick 13 with
  | 0 | 9 -> edit_pkg w (fun p -> { p with needs = List.sort_uniq compare (any needs_pool :: p.needs) })
  | 1 -> edit_pkg w (fun p -> { p with needs = (match p.needs with [] -> [] | _ :: rest -> rest) })
  | 2 | 10 -> { w with app = List.map (fun (d, _) -> (d, Some (List.sort_uniq compare (any grant_pool :: some_of grant_pool)))) w.app }
  | 3 -> { w with app = List.map (fun (d, _) -> (d, None)) w.app }
  | 11 -> { w with app = List.map (fun (d, g) -> (d, match g with Some (_ :: rest) -> Some rest | g -> g)) w.app }
  | 4 -> { w with app = (match w.app with [] | [ _ ] -> w.app | _ :: rest -> rest) }
  | 5 ->
    (* A package nothing depended on before. *)
    let name = Printf.sprintf "q%d" (List.length w.pkgs) in
    if List.exists (fun p -> p.name = name) w.pkgs then w
    else
      { pkgs = w.pkgs @ [ { name; dir = name; needs = some_of needs_pool; deps = []; installed = true; unparsable = false } ];
        app = w.app @ [ (name, random_grant ()) ] }
  | 6 -> edit_pkg w (fun p -> { p with installed = not p.installed })
  | 7 -> edit_pkg w (fun p -> { p with deps = List.map (fun (d, _) -> (d, random_grant ())) p.deps })
  | _ ->
    (* Same grants, written another way: an entry moved inside one that is
       kept.  Only a comparison by scope sees no change here. *)
    { w with
      app =
        List.map
          (fun (d, g) ->
            match g with
            | Some g when List.mem "IO.Network" g -> (d, Some (g @ [ "IO.NetConnect(\"c.test\")" ]))
            | Some g when List.mem "IO.FileRead" g -> (d, Some (List.rev (g @ [ "IO.FileRead(\"/srv\")" ])))
            | g -> (d, g))
          w.app }

let rec edits k w = if k = 0 then w else edits (k - 1) (edit w)

(* ── Running forge ────────────────────────────────────────────────────── *)

let read file = try In_channel.with_open_bin file In_channel.input_all with Sys_error _ -> "<no file>"
let write file text = Out_channel.with_open_bin file (fun oc -> output_string oc text)
let sh fmt = Printf.ksprintf Sys.command fmt
let q = Filename.quote

let write_world root (w : world) =
  List.iter
    (fun (rel, text) ->
      let file = Filename.concat root rel in
      ignore (sh "mkdir -p %s" (q (Filename.dirname file)));
      write file text)
    (files w)

type scenario = {
  before : world option;  (* recorded with `forge audit --record [flags]` first *)
  record_flags : string;
  damage : string option;  (* text appended to the recorded forge.caps.lock *)
  after : world;
  command : string;
}

type side = Ocaml | Handed

type outcome = { status : int; out : string; err : string; lock : string; ran_program : bool; handed_back : bool }

let has ~sub text =
  let n = String.length sub and m = String.length text in
  let rec go i = i + n <= m && (String.sub text i n = sub || go (i + 1)) in
  go 0

let drop_trace err =
  String.split_on_char '\n' err
  |> List.filter (fun l -> not (String.starts_with ~prefix:"forge: " l || String.starts_with ~prefix:"note: calls into" l))
  |> String.concat "\n"

(* The calls that `--record` adds at the end of the file are only written with
   the program, which is not what is compared here (test_audit_paths.ml). *)
let without_calls text =
  let rec before = function l :: rest when l <> "[calls]" -> l :: before rest | [] | _ :: _ -> [] in
  let lines = String.split_on_char '\n' text in
  if List.mem "[calls]" lines then String.concat "\n" (before lines @ [ "" ]) else text

(* One run of [sc] in a fresh copy at [t]/w, the same path for both sides. *)
let run_scenario ~t ~bin ~forge ~march_forge ~stdlib (sc : scenario) (side : side) : outcome =
  let root = Filename.concat t "w" in
  let app = Filename.concat root "app" in
  let env program =
    Printf.sprintf "env -i PATH=%s:/usr/bin:/bin HOME=%s MARCH_STDLIB=%s FORGE_MARCH_TRACE=1 FORGE_MARCH_BIN=%s" (q bin)
      (q (Filename.concat t "home")) (q stdlib) program
  in
  ignore (sh "rm -rf %s && mkdir -p %s %s" (q root) (q app) (q (Filename.concat t "home")));
  let lock = Filename.concat app "forge.caps.lock" in
  let recorded =
    match sc.before with
    | None -> None
    | Some w ->
      write_world root w;
      (* The baseline is always the OCaml code's, so both sides start from the same file. *)
      ignore (sh "cd %s && %s %s audit --record %s > /dev/null 2>&1" (q app) (env "off") (q forge) sc.record_flags);
      let text = if Sys.file_exists lock then Some (read lock) else None in
      ignore (sh "rm -rf %s && mkdir -p %s" (q root) (q app));
      text
  in
  write_world root sc.after;
  (match recorded with
   | Some text -> write lock (text ^ Option.value ~default:"" sc.damage)
   | None -> ());
  let out = Filename.concat t "out.txt" and err = Filename.concat t "err.txt" in
  let status =
    sh "cd %s && %s %s %s > %s 2> %s" (q app) (env (match side with Ocaml -> "off" | Handed -> q march_forge)) (q forge) sc.command (q out) (q err)
  in
  let err_text = read err in
  { status; out = read out; err = drop_trace err_text; lock = without_calls (read lock);
    ran_program = has ~sub:"forge: running " err_text; handed_back = has ~sub:"forge: the toolchain cannot answer" err_text }

let describe (sc : scenario) =
  Printf.sprintf "`forge %s`%s%s on:\n%s" sc.command
    (match sc.before with None -> "" | Some _ -> ", after `forge audit --record " ^ sc.record_flags ^ "` on an earlier project")
    (match sc.damage with None -> "" | Some d -> Printf.sprintf ", baseline then given %S" d)
    (String.concat "" (List.map (fun (f, text) -> Printf.sprintf "--- %s\n%s" f text) (files sc.after)))

let compare_sides ~t ~bin ~forge ~march_forge ~stdlib ?(expect_handed_back = false) (sc : scenario) : outcome =
  let ocaml = run_scenario ~t ~bin ~forge ~march_forge ~stdlib sc Ocaml in
  let handed = run_scenario ~t ~bin ~forge ~march_forge ~stdlib sc Handed in
  let where = describe sc in
  if ocaml.ran_program then Alcotest.failf "FORGE_MARCH_BIN=off still ran the program: %s" where;
  if not handed.ran_program then Alcotest.failf "forge did not run the forge-march program: %s" where;
  if handed.handed_back <> expect_handed_back then
    Alcotest.failf "the program %s the audit back to OCaml: %s" (if handed.handed_back then "handed" else "did not hand") where;
  Alcotest.(check string) ("stdout of " ^ where) ocaml.out handed.out;
  Alcotest.(check int) ("exit status of " ^ where) ocaml.status handed.status;
  Alcotest.(check string) ("stderr of " ^ where) ocaml.err handed.err;
  Alcotest.(check string) ("forge.caps.lock after " ^ where) ocaml.lock handed.lock;
  handed

let with_tools f =
  let forge = resolve "MARCH_TEST_FORGE_BIN" in
  let march = resolve "MARCH_TEST_BIN" in
  let stdlib = resolve "MARCH_TEST_STDLIB_DIR" in
  let march_forge = Filename.concat (Filename.dirname forge) "forge-march" in
  let t = Filename.temp_dir "forge_audit_march" "" in
  let bin = Filename.concat t "bin" in
  ignore (sh "mkdir -p %s && ln -s %s %s/march" (q bin) (q march) (q bin));
  Fun.protect ~finally:(fun () -> ignore (sh "rm -rf %s" (q t))) (fun () -> f ~t ~bin ~forge ~march_forge ~stdlib ~march)

(* ── Declared mode: generated projects ────────────────────────────────── *)

let damages = [ None; None; None; None; None; None; None; None; None; None; None; None; Some "grant = [oops\n"; Some "\n[[package]]\nname = \"gone\"\ncaps = [\"IO.Network\", \"IO.Console\"]\ngrant = [\"IO\"]\n" ]

let random_scenario () : scenario =
  let w = random_world () in
  match pick 10 with
  | 0 -> { before = None; record_flags = ""; damage = None; after = w; command = "audit" }
  | 1 -> { before = None; record_flags = ""; damage = None; after = w; command = "audit --record" }
  | 2 -> { before = Some w; record_flags = ""; damage = None; after = edits (1 + pick 2) w; command = "audit --record" }
  | 3 -> { before = None; record_flags = ""; damage = None; after = w; command = any [ "audit --allow-unanalyzable"; "audit --record --allow-unanalyzable" ] }
  | 4 -> { before = Some w; record_flags = ""; damage = any damages; after = w; command = "audit" }
  | _ -> { before = Some w; record_flags = ""; damage = any damages; after = edits (1 + pick 3) w; command = "audit" }

let scenarios = List.init 160 (fun _ -> random_scenario ())

let test_declared_agrees () =
  with_tools (fun ~t ~bin ~forge ~march_forge ~stdlib ~march:_ ->
      let results = List.map (fun sc -> (sc, compare_sides ~t ~bin ~forge ~march_forge ~stdlib sc)) scenarios in
      let count p = List.length (List.filter (fun (sc, o) -> p sc o) results) in
      let says sub _ (o : outcome) = has ~sub o.out in
      List.iter
        (fun (what, n, at_least) ->
          if Sys.getenv_opt "AUDIT_MARCH_COUNTS" = Some "1" then Printf.printf "%4d (at least %d) %s\n%!" n at_least what
          else if n < at_least then Alcotest.failf "only %d %s, expected at least %d" n what at_least)
        [ ("audits that fail", count (fun _ o -> o.status = 1), 25);
          ("audits that pass", count (fun sc o -> o.status = 0 && sc.command = "audit"), 25);
          ("audits with nothing changed", count (says "capabilities unchanged across"), 8);
          ("dependencies that ask for more", count (says "now ALSO needs:"), 5);
          ("dependencies that ask for less", count (says "no longer needs:"), 5);
          ("new dependencies", count (says "new dependency, declares"), 5);
          ("dependencies removed", count (says "dependency removed"), 5);
          ("grants widened", count (says "its grant now ALSO allows:"), 5);
          ("grants narrowed", count (says "its grant no longer allows:"), 3);
          ("grants removed", count (says "its grant was REMOVED"), 3);
          ("grants added", count (says "now granted:"), 3);
          ("grants written by another package", count (says "'s forge.toml applied ("), 3);
          ("dependencies not installed", count (says "not installed (run `forge deps`)"), 3);
          ("baselines that cannot be recorded", count (fun _ o -> has ~sub:"cannot record a baseline while" o.err), 2);
          ("baselines recorded", count (says "recorded "), 12);
          ("baselines whose grants cannot be read", count (fun _ o -> has ~sub:"cannot read the recorded grants" o.err), 3);
          ("scoped capabilities reported", count (says "IO.FileRead(/etc)"), 5);
          ("refused flag combinations", count (fun _ o -> has ~sub:"--allow-unanalyzable only applies with --inferred" o.err), 3) ])

(* A grant rewritten so that every new entry is inside an old one is no
   change.  Comparing the entries as text would report one, so this is the
   case that shows the program asked the compiler. *)
let test_grant_compared_by_scope () =
  with_tools (fun ~t ~bin ~forge ~march_forge ~stdlib ~march:_ ->
      let pkg = { name = "p0"; dir = "p0"; needs = [ "IO.NetConnect" ]; deps = []; installed = true; unparsable = false } in
      let world grant = { pkgs = [ pkg ]; app = [ ("p0", Some grant) ] } in
      let sc after = { before = Some (world [ "IO.Network"; "IO.FileRead(\"/etc\")" ]); record_flags = ""; damage = None; after = world after; command = "audit" } in
      let same = compare_sides ~t ~bin ~forge ~march_forge ~stdlib (sc [ "IO.FileRead(\"/etc/\")"; "IO.Network"; "IO.NetConnect(\"a.test\")" ]) in
      Alcotest.(check string) "an entry inside a recorded one is no change" "capabilities unchanged across 1 dependency\n" same.out;
      let wider = compare_sides ~t ~bin ~forge ~march_forge ~stdlib (sc [ "IO.NetConnect(\"a.test\")"; "IO.FileRead" ]) in
      Alcotest.(check int) "a wider entry fails the audit" 1 wider.status;
      if not (has ~sub:"its grant now ALSO allows: IO.FileRead\n" wider.out && has ~sub:"its grant no longer allows: IO.Network\n" wider.out) then
        Alcotest.failf "expected IO.FileRead gained and only IO.Network lost, got:\n%s" wider.out)

(* ── Several packages grant the same dependency ───────────────────────── *)

(* Three packages each write a grant for `s` in their own forge.toml.  The
   audit lists them by the granting package's name, whatever order the walk
   met them in.  The generated projects rarely have two such grants for one
   package, so the order is pinned here. *)
let test_nested_grants_in_order () =
  with_tools (fun ~t ~bin ~forge ~march_forge ~stdlib ~march:_ ->
      let p name deps = { name; dir = name; needs = []; deps; installed = true; unparsable = false } in
      let s = { (p "s" []) with needs = [ "IO.Console" ] } in
      let w =
        { pkgs =
            [ p "pz" [ ("s", Some [ "IO.Console" ]) ]; p "pa" [ ("s", Some [ "IO.Network" ]) ];
              p "pm" [ ("s", Some []) ]; s ];
          app = [ ("pz", None); ("pm", None); ("pa", None) ] }
      in
      let o = compare_sides ~t ~bin ~forge ~march_forge ~stdlib { before = None; record_flags = ""; damage = None; after = w; command = "audit" } in
      let want =
        "; grant from pa's forge.toml applied (IO.Network); grant from pm's forge.toml applied (()); grant from pz's \
         forge.toml applied (IO.Console)\n"
      in
      if not (has ~sub:want o.out) then Alcotest.failf "expected the three grants for `s` in name order, got:\n%s" o.out)

(* ── Which version is read ────────────────────────────────────────────── *)

(* The cache holds every version of a package that any project uses, so after
   an upgrade the old one is still there.  The audit must read the version
   forge.lock names, and through it the packages only that version brings in:
   it used to stop at the directory that holds them all, and `web`'s new
   dependency `evil`, with its IO.Network, passed. *)
let test_locked_version () =
  with_tools (fun ~t ~bin ~forge ~march_forge ~stdlib ~march:_ ->
      let app = Filename.concat t "app" and cas = Filename.concat t "home/.march/cas/deps" in
      let put file text = ignore (sh "mkdir -p %s" (q (Filename.dirname file))); write file text in
      let install name coord ?(deps = "") needs =
        let dir = Filename.concat (Filename.concat cas name) coord in
        put (Filename.concat dir "forge.toml") (Printf.sprintf "[package]\nname = \"%s\"\nversion = \"1.0.0\"\n%s" name deps);
        put (Filename.concat dir ("lib/" ^ name ^ ".march"))
          (Printf.sprintf "mod %s do\n%s  fn f() : Int do 1 end\nend\n" (String.capitalize_ascii name) needs) in
      let entry name commit = Printf.sprintf "\n[[package]]\nname = \"%s\"\nsource = \"git:u\"\ncommit = \"%s\"\nhash = \"x\"\n" name commit in
      let lock entries = write (Filename.concat app "forge.lock") (String.concat "" entries) in
      install "web" "old1" ""; install "web" "new2" ~deps:"[deps]\nevil = { git = \"u\", branch = \"main\" }\n" "";
      install "evil" "aaaa" "  needs IO.Network\n"; install "evil" "bbbb" "";
      put (Filename.concat app "forge.toml") "[package]\nname = \"app\"\n[deps]\nweb = { git = \"u\", tag = \"v2\" }\n";
      let run command program =
        write (Filename.concat app "forge.caps.lock") "mode = \"declared\"\n\n[[package]]\nname = \"web\"\ncaps = []\n";
        let out = Filename.concat t "out.txt" in
        let status =
          sh "cd %s && env -i PATH=%s:/usr/bin:/bin HOME=%s MARCH_STDLIB=%s FORGE_MARCH_BIN=%s %s %s > %s 2>&1" (q app) (q bin)
            (q (Filename.concat t "home")) (q stdlib) program (q forge) command (q out) in
        (status, read out) in
      let both what command =
        let ((status, out) as ocaml) = run command "off" in
        Alcotest.(check (pair int string)) (what ^ ", `forge " ^ command ^ "`") ocaml (run command (q march_forge));
        (status, out) in
      let expect what command status subs =
        let got, out = both what command in
        Alcotest.(check int) (what ^ ", `forge " ^ command ^ "`: exit status") status got;
        List.iter (fun sub -> if not (has ~sub out) then Alcotest.failf "%s, `forge %s`: no %S in:\n%s" what command sub out) subs in
      lock [ entry "web" "new2"; entry "evil" "aaaa" ];
      expect "the new version" "audit" 1 [ "evil"; "IO.Network" ];
      expect "the new version" "tree" 0 [ "web\n"; "evil" ];
      expect "the new version" "licenses" 0 [ "evil" ];
      expect "the new version" "why evil" 0 [ "web" ];
      lock [ entry "web" "new2"; entry "evil" "bbbb" ];
      expect "a version of evil that asks for nothing" "audit" 0 [ "evil" ];
      lock [ entry "web" "old1" ];
      expect "the old version" "audit" 0 [ "capabilities unchanged across 1 dependency" ];
      (* A version that is not there is not another one. *)
      lock [ entry "web" "gone"; entry "evil" "aaaa" ];
      expect "a version that is not in the cache" "audit --record" 1 [ "not installed (web)" ];
      ignore (sh "rm -r %s/web/old1" (q cas));
      expect "a version that is not in the cache, and one other that is" "audit --record" 1 [ "not installed (web)" ];
      install "web" "old1" "";
      ignore (sh "rm %s" (q (Filename.concat app "forge.lock")));
      expect "two versions and no lockfile" "audit --record" 1 [ "not installed (web)" ];
      ignore (sh "rm -r %s/web/old1" (q cas));
      expect "one version and no lockfile" "tree" 0 [ "web\n" ])

(* ── A toolchain that cannot answer ───────────────────────────────────── *)

(* A `march` from before `march caps --declared`: the program must hand the
   audit back, and forge must then print what the OCaml code prints. *)
let test_old_toolchain () =
  with_tools (fun ~t ~bin:_ ~forge ~march_forge ~stdlib ~march ->
      let old = Filename.concat t "oldbin" in
      ignore (sh "mkdir -p %s" (q old));
      write (Filename.concat old "march")
        (Printf.sprintf
           "#!/bin/sh\nif [ \"$1\" = caps ] && { [ \"$2\" = --declared ] || [ \"$2\" = --grant-diff ]; }; then echo 'error: file not found' >&2; exit 1; fi\nexec %s \"$@\"\n"
           (q march));
      ignore (sh "chmod +x %s" (q (Filename.concat old "march")));
      let w = random_world () in
      List.iter
        (fun sc -> ignore (compare_sides ~t ~bin:old ~forge ~march_forge ~stdlib ~expect_handed_back:true sc))
        [ { before = None; record_flags = ""; damage = None; after = w; command = "audit" };
          { before = Some w; record_flags = ""; damage = None; after = edits 2 w; command = "audit" };
          { before = None; record_flags = ""; damage = None; after = w; command = "audit --record" } ];
      (* No `march` at all is the same case. *)
      let empty = Filename.concat t "nobin" in
      ignore (sh "mkdir -p %s" (q empty));
      ignore
        (compare_sides ~t ~bin:empty ~forge ~march_forge ~stdlib ~expect_handed_back:true
           { before = None; record_flags = ""; damage = None; after = w; command = "audit" }))

(* ── Inferred mode ────────────────────────────────────────────────────── *)

(* `march caps` loads the stdlib for each dependency, so these are few: a
   project of two packages, one of which can be made not to typecheck. *)
let inferred_world ~broken : world =
  let p name needs deps = { name; dir = name; needs; deps; installed = true; unparsable = false } in
  let w = { pkgs = [ p "p0" [ "IO.Console" ] [ ("p1", Some [ "IO.Console" ]) ]; p "p1" [] [] ]; app = [ ("p0", None) ] } in
  if broken then { w with pkgs = List.map (fun p -> if p.name = "p1" then { p with needs = [ "IO.NoSuchCapability" ] } else p) w.pkgs } else w

let test_inferred_agrees () =
  with_tools (fun ~t ~bin ~forge ~march_forge ~stdlib ~march:_ ->
      let ok = inferred_world ~broken:false and broken = inferred_world ~broken:true in
      let run sc = compare_sides ~t ~bin ~forge ~march_forge ~stdlib sc in
      let fresh = run { before = None; record_flags = ""; damage = None; after = ok; command = "audit --inferred" } in
      if not (has ~sub:"note: inferred from each package's own code" fresh.out) then Alcotest.failf "not an inferred report:\n%s" fresh.out;
      let unchanged = run { before = Some ok; record_flags = "--inferred"; damage = None; after = ok; command = "audit --inferred" } in
      Alcotest.(check string) "an inferred audit of what was recorded" "capabilities unchanged across 2 dependencies\n" unchanged.out;
      let mixed = run { before = Some ok; record_flags = "--inferred"; damage = None; after = ok; command = "audit" } in
      if not (has ~sub:"was recorded with --inferred" mixed.out) then Alcotest.failf "no warning for a baseline of the other mode:\n%s" mixed.out;
      let failing = run { before = Some ok; record_flags = "--inferred"; damage = None; after = broken; command = "audit --inferred" } in
      Alcotest.(check int) "a dependency that cannot be analyzed fails the audit" 1 failing.status;
      if not (has ~sub:"? p1 — NOT ANALYZABLE" failing.out) then Alcotest.failf "p1 is not listed as unanalyzable:\n%s" failing.out;
      let allowed =
        run { before = Some ok; record_flags = "--inferred"; damage = None; after = broken; command = "audit --inferred --record --allow-unanalyzable" }
      in
      if not (has ~sub:"(1 previously recorded set kept as-is)" allowed.out) then Alcotest.failf "the recorded set of p1 was not kept:\n%s" allowed.out)

let () =
  Alcotest.run "forge audit: OCaml and March"
    [ ( "audit",
        [ Alcotest.test_case "generated projects, declared mode" `Quick test_declared_agrees;
          Alcotest.test_case "grants are compared by scope" `Quick test_grant_compared_by_scope;
          Alcotest.test_case "several packages grant one dependency" `Quick test_nested_grants_in_order;
          Alcotest.test_case "the version forge.lock names is the one read" `Quick test_locked_version;
          Alcotest.test_case "a toolchain that cannot answer" `Quick test_old_toolchain;
          Alcotest.test_case "inferred mode" `Slow test_inferred_agrees ] ) ]
