(* forge is moving from OCaml to March, one module at a time
   (forge/march/README.md).  A module that exists in both languages is held
   equal here.

   The test builds dependency graphs from a fixed random seed, asks the OCaml
   modules every question they answer to get a transcript (lines of text),
   writes a March program that asks the March modules the same questions,
   compiles and runs it, and compares line by line.

   Held equal so far:
     forge/lib/deptree.ml   and forge/march/deptree.march   (ForgeDeptree)
     forge/lib/toml.ml      and forge/march/toml.march      (ForgeToml)
     forge/lib/project.ml   and forge/march/project.march   (ForgeProject; the
                            part the moved commands need: name, version,
                            license, [deps], every check that rejects a
                            manifest, paths)
     forge/lib/cmd_licenses.ml and forge/march/cmd_licenses.march
                            (ForgeCmdLicenses; the table and the JSON for
                            generated rows, and their order)
     forge/lib/cmd_clean.ml and forge/march/cmd_clean.march (ForgeCmdClean):
                            both forges are run on copies of the same trees
                            and must leave the same files
     forge/lib/cmd_tree.ml, cmd_licenses.ml and forge/march/cmd_tree.march,
                            cmd_licenses.march, forge.march: the two forge
                            programs are run on the same projects and must
                            print the same thing

   The manifests are a set written by hand plus a few hundred damaged copies
   of them (one character removed, added or changed), so most error paths of
   the reader are reached.  A few hold text outside ASCII, two of them where
   an error message quotes one byte of it.

   forge/march/depgraph.march (ForgeDepgraph) has no OCaml twin: it asks the
   Datalog engine, which is a March module.  Its answers are checked against
   a plain closure written here (`Closure`), and `forge tree --cycles` and
   `forge why --explain` against output recorded while an OCaml version of
   them still existed (forge_march/datalog_commands.expected).

   Not compared in the transcript: which proof `explain` prints.  It says
   only whether there is a proof, and the March side checks that the proof it
   got ends in the fact that was asked for. *)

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

(* What the Datalog rules of forge/march/depgraph.march mean, computed with
   no Datalog: `depends` is every edge that can be reached from the root,
   `reaches` its transitive closure, `cyclic(x)` is `reaches(x, x)`. *)
module Closure = struct
  let nodes ~root ~deps_of =
    let rec visit seen name = if List.mem name seen then seen else List.fold_left visit (name :: seen) (deps_of name) in
    visit [] root

  (* Every package [from] reaches in one step or more, sorted. *)
  let reaches ~deps_of from =
    let rec grow seen = function
      | [] -> seen
      | x :: rest -> if List.mem x seen then grow seen rest else grow (x :: seen) (deps_of x @ rest)
    in
    List.sort_uniq compare (grow [] (deps_of from))

  let reachable ~root ~deps_of = reaches ~deps_of root
  let cyclic ~root ~deps_of = List.sort compare (List.filter (fun x -> List.mem x (reaches ~deps_of x)) (nodes ~root ~deps_of))
end

let expected g =
  let root = fst (List.hd g.adj) in
  let deps_of name = Option.value ~default:[] (List.assoc_opt name g.adj) in
  [ "== graph " ^ root;
    line "tree" (List.map (fun l -> "[" ^ l ^ "]") (Deptree.render_tree ~root ~deps_of));
    line "reachable" (Closure.reachable ~root ~deps_of);
    line "cyclic" (Closure.cyclic ~root ~deps_of) ]
  @ List.concat_map
      (fun target ->
        [ line ("walk " ^ target) (List.map path (Deptree.why ~root ~deps_of ~target));
          (* The Datalog `why` is the same set of paths as the walk, sorted. *)
          line ("why " ^ target) (List.map path (List.sort_uniq compare (Deptree.why ~root ~deps_of ~target)));
          line ("explain " ^ target) [ (if List.mem target (Closure.reachable ~root ~deps_of) then "proved" else "none") ] ])
      g.targets

(* ── Manifests ────────────────────────────────────────────────────────── *)

let manifests =
  [ "";
    "[package]\nname = \"app\"\nversion = \"0.1.0\"\ntype = \"app\"\n\n[deps]\njson = \"1.2.0\"\nhttp = { git = \"https://example.com/http\", tag = \"v1\" }\nlocal = { path = \"../local\" }\n";
    "[project]\nname = 'lib one'\ntype = \"lib\"\n[deps]\na = { registry = \"forge\", version = \"~> 1.0\" }\nb = { version = \"2\" }\nc = { tag = \"v1\" }\nd = true\ne = [\"x\"]\n";
    "# a comment\n[package] # trailing\nname = \"x # not a comment\" # real one\npin_main = true\n[deps.depot]\ngit = \"u\"\nbranch = \"main\"\n[deps.near]\npath = \"/abs/near\"\n[deps.none]\nfoo = \"bar\"\n";
    "[package]\nname = \"g\"\n[deps]\na = { git = \"u\", grant = ['IO.Console', \"IO.FileRead(\\\"/srv\\\")\"] }\nb = { path = \"p\", grant = [] }\n[deps.c]\nversion = \"1\"\ngrant = [\n  'IO.Console', # why\n  'IO.Clock',\n]\n";
    "[package]\nname = \"g\"\n[deps]\na = { git = \"u\", grant = \"IO.Console\" }\n";
    "[package]\nname = \"g\"\n[deps]\na = { git = \"u\", grant = [true] }\n";
    "[package]\nname = \"g\"\n[dev-deps]\na = { git = \"u\", grant = [\"a\\tb\"] }\n";
    "[package]\nname = \"g\"\n[test-deps.a]\npath = \"p\"\nextra = 1\ngrant = {}\n";
    "[package]\nname = \"g\"\n[deps]\na = { grant = \"not a dep, so not checked\" }\n[dev-only-deps.b]\ngrant = 3\n";
    "[package]\nname = \"g\"\npin_main = \"true\"\ntype = \"weird\"\n";
    "[package]\nname = \"g\"\ntype = \"weird\"\n";
    "[package]\nname = \"g\"\ntype = tool\npin_main = false\n";
    "[package]\n[project]\nname = \"from project\"\n";
    "[package]\nname = \"f\"\n[[ffi]]\nos = \"macos\"\nsources = [\"a.c\"]\n[[ffi]]\nos = \"linux\"\ndependencies = [\"z\"]\ninputs = [\"i\"]\n";
    "[package]\nname = \"f\"\n[ffi]\nos = \"windows\"\n";
    "[package]\nname = \"f\"\n[[ffi]]\ndependencies = [\"\"]\n[[ffi]]\nos = 3\n";
    "[package]\nname = \"f\"\n[ffi]\ninputs = \"one\"\ndependencies = [\"ok\"]\n";
    "[package]\nname = \"f\"\n[ffi]\ninputs = [\"a\", true]\n";
    "name = \"top\"\n[deps]\n\"quoted key\" = \"1\"\n'lit' = { path = 'p' }\n\"a\\\"b\" = \"2\"\n";
    "[package]\nname = \"esc\\n\\t\\r\\\\\\q\\\"end\"\ndescription = ''\n";
    "[a.b.c]\nx = [1, 2, [3, 4], { k = \"v\", l = [true, false] }]\ny = { }\nz = [ ]\nw = [1,]\n";
    "[deps]\nmulti = [\n  \"a\",\n  \"b\", # note ] here\n  \"c # d\"\n]\nafter = \"x\"\n";
    "[deps]\nopen = [\n  \"never closed\"\n";
    "[deps]\nt = { a = 1, b = { c = [ { d = 'e' } ] } }\n";
    "[[bin]]\nname = \"one\"\n[[bin]]\nname = \"two\"\n[bin.extra]\nk = v w\n";
    "[package]\nname = unquoted name\nversion = 1.2.3 # c\n";
    "key\n";
    " = 1\n";
    "[unterminated\n";
    "[[unterminated]\n";
    "[]\n";
    "[ok] junk\n";
    "k = \"unterminated\n";
    "k = 'unterminated\n";
    "k = '''multi'''\n";
    "k = \"bad escape\\\n";
    "k = [1 2]\n";
    "k = { a 1 }\n";
    "k = { a = 1 b = 2 }\n";
    "k = { = 1 }\n";
    "k = \"v\" trailing\n";
    "k =\n";
    "k = { a = }\n";
    "\"k = 1\n";
    "'k = 1\n";
    "k = [\"a\", 'b', c]\r\nl = \"crlf\"\r\n";
    "\tk\t=\t\"tabs\"\t\n  [  spaced  ]  \n  x  =  y  \n";
    "k = \012 v \012\n\012[s]\012\n\012 l = \"\012\" \012\n";
    "[package]\nname = \"caf\xc3\xa9 $x ${y}\"\n[deps]\n\"d\xc3\xa9p\" = { path = \"\xc3\xa9/\xc3\xa9\" }\nbare = \xc3\xa9t\xc3\xa9\n";
    "k = [1 \xc3\xa9]\n";
    "k = { a = 1 \xc3\xa9 }\n";
    "[package]\nname = \"w\"\nnmae = \"typo\"\ncolour = 1\n[deps]\nanything = \"1\"\n[deps.d]\npath = \"p\"\ngrant = []\nbranhc = \"x\"\n[patch.p]\ngit = \"u\"\ngrant = []\n[ffi]\nos = \"linux\"\nlinks = []\n[ffi.rust]\ncrate = \"c\"\nx = 1\n[hot-reload]\nsocket = \"s\"\nhost = \"h\"\n[hot-reload.env]\nname = \"n\"\nurl = \"u\"\n[contracts]\nno_alloc = []\nalloc = []\n[refine]\nrlimit = \"5\"\nlimit = \"5\"\n[archive.task.t]\ncommand = \"c\"\nrun = \"r\"\n[archive-deps.a]\npath = \"p\"\ngrant = []\n[dev-deps.e]\nrev = \"r\"\nurl = \"u\"\n[unknown-section]\nfree = 1\n";
    "[[ffi]]\nos = \"linux\"\nbad1 = 1\n[package]\nname = \"two ffi\"\n[[ffi]]\nbad2 = 2\n[project]\nbad3 = 3\n[package]\nbad4 = 4\n";
    "[package]\nname = \"w\"\nbad = 1\ntype = \"weird\"\n";
    "[s] \xc3\xa9\n";
    (* Every field of a project. *)
    "[package]\nname = \"full\"\nversion = \"1.2.3\"\ntype = \"lib\"\ndescription = \"a \\\"quoted\\\" thing\"\nauthor = \"A <a@example.com>\"\nentrypoint = \"lib/main.march\"\njs_entrypoint = \"web/main.march\"\nmarch = \"~> 0.10\"\nlicense = \"MIT\"\nrepository = \"https://example.com/r\"\nhomepage = \"https://example.com\"\npin_main = true\n";
    "[deps]\na = { git = \"u\", tag = \"v1\", branch = \"b\", rev = \"r\" }\nb = { git = \"u\", branch = \"b\", rev = \"r\" }\nc = { git = \"u\", rev = \"r\" }\nd = { git = \"u\" }\ne = { registry = \"forge\" }\nf = { registry = \"forge\", version = \"~> 2\", git = \"ignored\" }\ng = { version = \"1\", path = \"p\" }\nh = { version = \"1\", git = \"u\" }\ni = { path = \"p\", git = \"u\", tag = \"t\" }\nj = \"0.2.1\"\n[dev-deps]\nk = \"1\"\n[dev-deps.l]\ngit = \"u\"\ntag = \"v2\"\n[dev-only-deps]\nm = { path = \"../m\" }\n[dev-only-deps.n]\nversion = \">= 1\"\n[test-deps]\no = \"3\"\n[test-deps.p]\npath = \"/abs\"\n[archive-deps]\nq = \"1\"\n[archive-deps.r]\ngit = \"u\"\nrev = \"abc\"\n";
    "[package]\nname = \"g\"\n[deps]\na = { git = \"u\", grant = [' IO.Console ', \"IO.FileRead(\\\"/srv\\\")\"] }\nb = { path = \"p\", grant = [] }\nc = \"1\"\n[deps.d]\nversion = \"1\"\ngrant = ['IO.Clock']\n[dev-deps]\na = { git = \"u\", grant = ['IO.Console'] }\nb = { path = \"p\" }\n[test-deps.d]\nversion = \"1\"\ngrant = ['IO.Clock']\n[test-deps.e]\npath = \"e\"\n";
    "[package]\nname = \"g\"\n[deps.a]\npath = \"a\"\ngrant = ['IO.Console']\n[deps]\na = { path = \"a\", grant = ['IO.Clock'] }\n";
    "[package]\nname = \"g\"\n[deps]\na = { path = \"a\" }\n[test-deps.a]\npath = \"a\"\ngrant = []\n[dev-deps]\na = { path = \"a\" }\n";
    "[patch.json]\ngit = \"https://example.com/fork\"\nbranch = \"fix\"\n[patch.local]\npath = \"../local\"\n[patch.none]\nfoo = 1\n[patch.]\npath = \"x\"\n[patch]\npath = \"y\"\n[archive.task.new]\ncommand = \"bastion.new\"\nmodule = \"forge/cmd_new.march\"\n[archive.task.half]\ncommand = \"only\"\n[archive.task.]\ncommand = \"c\"\nmodule = \"m\"\n[preprocessors]\n\".eex\" = \"eex --compile\"\nskip = true\n[js_deps]\nreact = \"18\"\nbad = [\"x\"]\n[contracts]\nno_alloc = [\"Dsp.*\", true, \"Audio.mix\"]\n";
    "[[ffi]]\nos = \"macos\"\ndependencies = [\"a\", \"b\"]\nsources = [\"x.c\", true, \"y.c\"]\ninputs = [\"h.h\"]\nlink = [\"-lz\"]\n[[ffi]]\nsources = \"not a list\"\n[ffi.rust]\ncrate = \"native/my_binding\"\n[[ffi.rust]]\ncrate = \"a/b/\"\nlib = \"named\"\n[[ffi.rust]]\nlib = \"no crate\"\n[[ffi.rust]]\ncrate = \"/\"\n";
    "[hot-reload]\nsocket = \"/run/s.sock\"\nssh_host = \"root@1.2.3.4\"\npublic_key = \"k\"\nhealth_check_url = \"http://h\"\nstrategy = \"simultaneous\"\ntarget = \"t\"\nmodule_prefix = \"App\"\ncompact_after = \"0x10\"\n[[hot-reload.env]]\nname = \"prod\"\nssh_host = \"a@b\"\n[[hot-reload.env]]\nname = \"no host\"\n[[hot-reload.env]]\nssh_host = \"c@d\"\nsocket = \"/s\"\npublic_key = \"pk\"\n";
    "[[hot-reload.env]]\nssh_host = \"only@env\"\n"; "[hot-reload]\ncompact_after = \"many\"\n"; "[hot-reload]\ncompact_after = 3\n[refine]\nrlimit = \" 0x20 \"\n";
    "[[hot-reload.env]]\nname = \"no host at all\"\n";
    "[package]\nname = \"lic\"\nversion = \"2.0.0\"\nlicense = \"MIT\"\n";
    "[project]\nname = \"lic\"\nversion = 3.1\nlicense = ' Apache-2.0 '\n[deps]\na = \"1\"\n";
    "[package]\nname = \"lic\"\nversion = \"\"\nlicense = \"\"\n";
    "[package]\nname = \"lic\"\nversion = \"1.0.0-rc.1\"\nlicense = \"MIT OR \\\"x\\\" \\t caf\xc3\xa9\"\n";
    "[package]\nname = \"lic\"\nversion = true\nlicense = [\"MIT\"]\n";
    "[package]\nversion = \"9\"\n[project]\nlicense = \"ignored\"\n";
    "[project]\nversion = \"7.7.7\"\nlicense = \"BSD-3-Clause\"\nlicence = \"typo\"\n";
    "\xc3\xa9\n" ]

(* What [int_of_string] reads decides whether [refine] rlimit is accepted. *)
let rlimits =
  [ "5"; " 12 "; "0"; "-3"; "+7"; "1_000"; "_1"; "1_"; "0x1F"; "0X1f"; "0o17"; "0b101"; "0u9"; "0xG"; "0b2"; "0o8"; "";
    "abc"; "12a"; "4611686018427387903"; "4611686018427387904"; "9999999999999999999999"; "0x3FFFFFFFFFFFFFFF";
    "0x4000000000000000"; "0x7FFFFFFFFFFFFFFF"; "0xFFFFFFFFFFFFFFFFF"; "1__2"; "0x"; "-0"; "+"; "-"; "0x_1"; "00012" ]

let rlimit_manifests = List.map (fun v -> Printf.sprintf "[package]\nname = \"r\"\n[refine]\nrlimit = \"%s\"\n" v) rlimits

(* One character of [text] removed, added or changed. *)
let damage text =
  let alphabet = "[]{}\"'#=, \n\\\ttfa.-_1\012$" in
  let c = alphabet.[pick (String.length alphabet)] in
  let n = String.length text in
  if n = 0 then String.make 1 c
  else
    let i = pick n in
    match pick 3 with
    | 0 -> String.sub text 0 i ^ String.sub text (i + 1) (n - i - 1)
    | 1 -> String.sub text 0 i ^ String.make 1 c ^ String.sub text i (n - i)
    | _ -> String.sub text 0 i ^ String.make 1 c ^ String.sub text (i + 1) (n - i - 1)

let damaged =
  let base = Array.of_list manifests in
  List.init 400 (fun _ -> damage base.(pick (Array.length base)))

let all_manifests = manifests @ rlimit_manifests @ damaged

(* Text on one line: the transcript is compared line by line. *)
let esc s =
  let b = Buffer.create (String.length s) in
  String.iter
    (function
      | '\\' -> Buffer.add_string b "\\\\"
      | '\n' -> Buffer.add_string b "\\n"
      | '\t' -> Buffer.add_string b "\\t"
      | '\r' -> Buffer.add_string b "\\r"
      | c -> Buffer.add_char b c)
    s;
  Buffer.contents b

let rec show_value = function
  | Toml.Str s -> "S(" ^ esc s ^ ")"
  | Toml.Bool b -> if b then "B(true)" else "B(false)"
  | Toml.InlineTable t -> "{" ^ String.concat ", " (List.map (fun (k, v) -> esc k ^ " = " ^ show_value v) t) ^ "}"
  | Toml.Array a -> "[" ^ String.concat ", " (List.map show_value a) ^ "]"

let toml_lines text =
  match Toml.parse_located text with
  | Error (line, msg) -> [ Printf.sprintf "toml error %d: %s" line (esc msg) ]
  | Ok doc ->
    List.concat_map
      (fun (ls : Toml.located_section) ->
        Printf.sprintf "[%s] at %d" (esc ls.sec_name) ls.sec_line
        :: List.map (fun (k, v, l) -> Printf.sprintf "  %s at %d = %s" (esc k) l (show_value v)) ls.sec_pairs)
      doc.located
    @ List.map (fun w -> "warns: " ^ esc w) (Project.unknown_key_warnings doc)

let scratch = lazy (Filename.temp_dir "forge_march_ocaml" "")

let write file text = Out_channel.with_open_bin file (fun oc -> output_string oc text)

let opt = function Some v -> "some(" ^ esc v ^ ")" | None -> "none"
let strs xs = "[" ^ String.concat "|" (List.map esc xs) ^ "]"

let show_source = function
  | Project.RegistryDep { version } -> "registry(" ^ esc version ^ ")"
  | Project.GitTagDep { url; tag } -> "tag(" ^ esc url ^ "," ^ esc tag ^ ")"
  | Project.GitBranchDep { url; branch } -> "branch(" ^ esc url ^ "," ^ esc branch ^ ")"
  | Project.GitRevDep { url; rev } -> "rev(" ^ esc url ^ "," ^ esc rev ^ ")"
  | Project.PathDep path -> "path(" ^ esc path ^ ")"

let show_deps ds = String.concat " " (List.map (fun (name, d) -> esc name ^ "=" ^ show_source d) ds)
let show_pairs ps = String.concat " " (List.map (fun (k, v) -> esc k ^ "=" ^ esc v) ps)

(* Every field of the project, the grant each dependency has, and whether two
   declarations disagree.  The first line is the name, version, license and
   [deps]; the rest follow, indented. *)
let project_lines text =
  let dir = Lazy.force scratch in
  write (Filename.concat dir "forge.toml") text;
  match Project.load_from_dir dir with
  | Error m -> [ "project error: " ^ esc m ]
  | Ok p ->
    let open Project in
    let license = match p.license with Some l -> "license(" ^ esc l ^ ")" | None -> "no license" in
    let ffi (f : ffi_binding) =
      Printf.sprintf "{os %s deps %s sources %s inputs %s link %s}"
        (match f.ffi_os with Some Macos -> "macos" | Some Linux -> "linux" | None -> "none")
        (strs f.ffi_dependencies) (strs f.ffi_sources) (strs f.ffi_inputs) (strs f.ffi_link)
    in
    let hot =
      match p.hot_reload with
      | None -> "none"
      | Some h ->
        Printf.sprintf "socket [%s] host [%s] key %s health %s strategy [%s] target %s prefix %s compact %s envs %s" (esc h.hr_socket)
          (esc h.hr_ssh_host) (opt h.hr_public_key) (opt h.hr_health_check_url) (esc h.hr_strategy) (opt h.hr_target)
          (opt h.hr_module_prefix)
          (match h.hr_compact_after with Some n -> string_of_int n | None -> "none")
          (String.concat " "
             (List.map
                (fun e -> Printf.sprintf "{%s,%s,%s,%s}" (esc e.hre_name) (esc e.hre_ssh_host) (esc e.hre_socket) (opt e.hre_public_key))
                h.hr_envs))
    in
    let entry (name, (e : dep_entry)) =
      Printf.sprintf "%s@%d=%s:%s" (esc name) e.grant_line (show_source e.source) (match e.grant with Some g -> strs g | None -> "none")
    in
    let granted name = match grant_of p name with Some (g, line) -> Printf.sprintf "%s:%s@%d" (esc name) (strs g) line | None -> esc name ^ ":none" in
    [ "project " ^ esc p.name ^ " " ^ esc p.version ^ " " ^ license ^ ": " ^ show_deps p.deps ^ ".";
      Printf.sprintf "  fields: kind %s desc [%s] author [%s] entry %s js %s march %s repo %s home %s pin %b rlimit %s"
        (project_type_to_string p.project_type) (esc p.description) (esc p.author) (opt p.entrypoint) (opt p.js_entrypoint)
        (opt p.march_req) (opt p.repository) (opt p.homepage) p.pin_main
        (match p.refine_rlimit with Some n -> string_of_int n | None -> "none");
      "  dev: " ^ show_deps p.dev_deps; "  dev-only: " ^ show_deps p.dev_only_deps; "  test: " ^ show_deps p.test_deps;
      "  patches: " ^ show_deps (List.map (fun pt -> (pt.patch_name, pt.patch_source)) p.patches);
      "  archive-deps: " ^ show_deps p.archive_deps;
      "  tasks: " ^ show_pairs (List.map (fun t -> (t.task_command, t.task_module)) p.archive_tasks);
      "  pre: " ^ show_pairs p.preprocessors; "  js: " ^ show_pairs p.js_deps; "  ffi: " ^ String.concat " " (List.map ffi p.ffi_bindings);
      "  rust: " ^ show_pairs (List.map (fun r -> (r.frc_path, r.frc_lib)) p.ffi_rust); "  hot: " ^ hot;
      "  no_alloc: " ^ strs p.contracts_no_alloc; "  entries: " ^ String.concat " " (List.map entry p.dep_entries);
      "  grants: " ^ String.concat " " (List.map (fun (n, _) -> granted n) p.dep_entries);
      "  conflict: " ^ opt (grant_conflict p) ]

let expected_manifest text = ("== manifest" :: toml_lines text) @ project_lines text

(* ── On disk: the cache with a lockfile, and the entry file ───────────── *)

let mkfile path text =
  ignore (Sys.command (Printf.sprintf "mkdir -p %s" (Filename.quote (Filename.dirname path))));
  write path text

(* A home whose cache holds: a dependency at a coordinate, a flat install
   (forge.toml), a flat install (lib/), two coordinates, a lone file, and one
   coordinate.  And projects for the entry file. *)
let fixture =
  lazy
    (let t = Filename.temp_dir "forge_march_fixture" "" in
     let dep rel = mkfile (Filename.concat t ("home/.march/cas/deps/" ^ rel)) "x\n" in
     List.iter dep [ "alpha/1.2.0/forge.toml"; "beta/forge.toml"; "delta/lib/delta.march"; "multi/1.0/a"; "multi/2.0/a"; "filecoord/a_file"; "single/7.7/a"; "flat-and-coord/forge.toml"; "flat-and-coord/3.0/a" ];
     let proj name manifest files =
       mkfile (Filename.concat t ("ent/" ^ name ^ "/forge.toml")) manifest;
       List.iter (fun f -> mkfile (Filename.concat t ("ent/" ^ name ^ "/" ^ f)) "") files
     in
     proj "a" "[package]\nname = \"a\"\n" [ "lib/a.march" ];
     proj "b" "[package]\nname = \"b\"\n" [ "src/b.march" ];
     proj "c" "[package]\nname = \"c\"\n" [ "lib/other.march" ];
     proj "d" "[package]\nname = \"d\"\nentrypoint = \"main.march\"\n" [ "main.march"; "lib/d.march" ];
     proj "e" "[package]\nname = \"e\"\nentrypoint = \"gone.march\"\n" [ "lib/e.march" ];
     proj "f" "[package]\nname = \"f\"\nentrypoint = \"gone.march\"\njs_entrypoint = \"web.march\"\n" [ "web.march" ];
     proj "g" "[package]\nname = \"g\"\njs_entrypoint = \"gone.js.march\"\n" [ "lib/g.march"; "src/g.march" ];
     proj "h" "name = \"h\"\n" [ "lib/unknown.march" ];
     t)

let coord_tables = [ []; [ ("alpha", "1.2.0"); ("multi", "2.0"); ("beta", "zzz"); ("missing", "1"); ("flat-and-coord", "3.0") ]; [ ("multi", "9.9"); ("alpha", "nope"); ("single", "7.7") ] ]
let cache_names = [ "alpha"; "beta"; "delta"; "multi"; "filecoord"; "single"; "flat-and-coord"; "missing" ]

let expected_cache () =
  let t = Lazy.force fixture in
  let saved = Sys.getenv_opt "HOME" in
  Unix.putenv "HOME" (Filename.concat t "home");
  let lines =
    List.concat_map
      (fun coords ->
        let tbl = Hashtbl.create 8 in
        List.iter (fun (n, c) -> Hashtbl.replace tbl n c) coords;
        List.concat_map
          (fun (offline, strict_locked) ->
            Net_gate.set_offline offline;
            List.map
              (fun name ->
                Printf.sprintf "cache [%s] offline %b strict %b %s: %s" (show_pairs coords) offline strict_locked name
                  (opt (Project.dep_cache_dir ~coords:tbl ~strict_locked name)))
              cache_names)
          [ (false, false); (false, true); (true, false); (true, true) ])
      coord_tables
  in
  Net_gate.set_offline false;
  (match saved with Some h -> Unix.putenv "HOME" h | None -> ());
  lines

let entry_projects = [ "a"; "b"; "c"; "d"; "e"; "f"; "g"; "h"; "none" ]

let expected_entry name =
  let dir = Filename.concat (Lazy.force fixture) ("ent/" ^ name) in
  let shown js = match Project.load_from_dir dir with
    | Error _ -> "no project"
    | Ok p -> (match Project.entry ~js p with Ok f -> "ok " ^ esc f | Error e -> "error " ^ esc e)
  in
  Printf.sprintf "entry %s: %s / js %s" name (shown false) (shown true)

let read_or_none file = try In_channel.with_open_bin file In_channel.input_all with Sys_error _ -> "<unreadable>"

(* ── On disk: the library path and the dependency grants of a build ───── *)

let md5_texts = [ ""; "a"; "abc"; String.make 55 'x'; String.make 56 'x'; String.make 63 'y'; String.make 64 'y'; String.make 65 'y'; String.make 119 'z'; String.make 120 'z'; String.make 1000 'q'; "caf\xc3\xa9\x00\xff\n"; "# Dependency grants, written by forge from /p/forge.toml. Do not edit.\nd1\t/p/lib\t/p/forge.toml:3\tIO.FileRead\n" ]
let expected_md5 s = Printf.sprintf "md5 [%s]: %s" (esc s) (Digest.to_hex (Digest.string s))

let test_file_names = [ "test_a.march"; "test_.march"; "test.march"; "a_test.march"; "_test.march"; "test_a.txt"; "a_test.marc"; "atest_b.march"; "test_"; ""; "contest.march"; "x/test_a.march" ]
let expected_test_file n = Printf.sprintf "testfile [%s]: %b" (esc n) (Cmd_build.is_test_file n)

let env_texts =
  [ ""; "MARCH_LIB_PATH='a' "; "MARCH_DEP_GRANTS='/p/.forge/dep-grants-ab' MARCH_LIB_PATH='x' "; "PATH='/b':$PATH MARCH_DEP_GRANTS='/it'\\''s/g' ";
    "MARCH_DEP_GRANTS='unclosed"; "MARCH_DEP_GRANTS='' "; "MARCH_DEP_GRANTS='a'\\''"; "xMARCH_DEP_GRANTS='q' MARCH_DEP_GRANTS='r' "; "MARCH_DEP_GRANTS=bare " ]
let expected_env_text e = Printf.sprintf "grantsfile [%s]: %s" (esc e) (opt (Cmd_build.dep_grants_file_of_env e))

(* A home with a toolchain and a cache, and the projects: path, git and
   registry dependencies, a cycle, a nearer dependency that shadows a further
   one, links that loop or lead nowhere, and every way a grant can be placed
   or refused. *)
let bp_fixture =
  lazy
    (let t = Filename.temp_dir "forge_march_build" "" in
     let f rel text = mkfile (Filename.concat t rel) text in
     let pkg ?(rest = "") name = f (name ^ "/forge.toml") (Printf.sprintf "[package]\nname = \"%s\"\n%s" name rest) in
     let dep rel text = f ("home/.march/cas/deps/" ^ rel) text in
     f "home/.march/versions/1.0/bin/march" "";
     dep "gitdep/abc123/forge.toml" "[package]\nname = \"gitdep\"\n[deps]\ninner = { path = \"inner\" }\nd2 = { path = \"/nowhere-at-all/d2\" }\n";
     dep "gitdep/abc123/lib/g.march" ""; dep "gitdep/abc123/lib/deep/h.march" "";
     dep "gitdep/abc123/inner/forge.toml" "[package]\nname = \"inner\"\n"; dep "gitdep/abc123/inner/lib/i.march" "";
     dep "gitdep/zzz/lib/other.march" "";
     dep "reg/1.0.0/forge.toml" "[package]\nname = \"reg\"\n"; dep "reg/1.0.0/r.march" ""; dep "reg/1.0.0/sub/s.march" "";
     dep "reg/2.0.0/r.march" "";
     dep "flat/lib/f.march" "";
     dep "two/1/a.march" ""; dep "two/2/a.march" "";
     (* Locked at a version that is not there, with one other version installed. *)
     dep "solo/1/forge.toml" "[package]\nname = \"solo\"\n[deps]\ninner2 = { path = \"inner2\" }\n"; dep "solo/1/lib/s.march" "";
     dep "solo/1/inner2/lib/i.march" "";
     pkg "main"
       ~rest:"[deps]\nd1 = { path = \"../d1\" }\ngitdep = { git = \"https://example.com/g.git\", tag = \"v1\" }\nreg = \"1.0.0\"\ntwo = \"1\"\nsolo = \"1\"\n[dev-deps]\nd3 = { path = \"../d3\" }\n[dev-only-deps]\nflat = { git = \"https://example.com/f.git\" }\nmissing = { path = \"../nowhere\" }\n[refine]\nrlimit = \"5000\"\n";
     List.iter (fun rel -> f ("main/" ^ rel) "")
       [ "lib/main.march"; "lib/a/x.march.spans"; "lib/.hidden/h.march"; "lib/.dot.march"; "lib/a/b/c.march"; "lib/a/x.march"; "lib/test_x.march"; "lib/y_test.march"; "lib/._junk.march"; "lib/notes.txt"; "lib/z/._d/e.march"; "config/c.march"; ".forge/generated/gen.march"; "test/t.march" ];
     f "main/.march-version" "1.0\n";
     Resolver_lockfile.write (Filename.concat t "main/forge.lock")
       [ { Resolver_lockfile.name = "gitdep"; version = None; source = "git:https://example.com/g.git"; commit = Some "abc123"; hash = "sha256:11"; checksum = None };
         { name = "reg"; version = Some "1.0.0"; source = "registry:forge"; commit = None; hash = "sha256:22"; checksum = None };
         { name = "two"; version = Some "9"; source = "registry:forge"; commit = None; hash = "sha256:33"; checksum = None };
         { name = "solo"; version = Some "9"; source = "registry:forge"; commit = None; hash = "sha256:44"; checksum = None } ]
       ~manifest_hash:"sha256:00";
     pkg "d1" ~rest:"[deps]\nd2 = { path = \"../d2\" }\n"; f "d1/lib/d1.march" ""; f "d1/lib/sub/s.march" "";
     pkg "d2" ~rest:"colour = 1\n[deps]\nd1 = { path = \"../d1\" }\n"; f "d2/lib/d2.march" "";
     pkg "d3" ~rest:"shape = 2\n"; f "d3/d3.march" ""; f "d3/more/m.march" "";
     pkg "shadow" ~rest:"[deps]\nbastion = { path = \"../bastion\" }\ndepot = { path = \"../depot\" }\n"; f "shadow/lib/s.march" "";
     pkg "bastion" ~rest:"[deps]\ndepot = { git = \"https://example.com/depot.git\" }\nd3 = { path = \"../d3\" }\n"; f "bastion/lib/b.march" "";
     pkg "depot"; f "depot/lib/depot.march" "";
     pkg "g_ok" ~rest:"[deps]\nd1g = { path = \"../d1g\", grant = [\"IO.FileRead\", \"IO.Console\"] }\nd2 = { path = \"../d2\", grant = [] }\ndepot = { path = \"../depot\" }\n[dev-deps]\nd3 = { path = \"../d3\", grant = [\"IO.Console\"] }\n";
     f "g_ok/lib/g.march" "";
     pkg "d1g" ~rest:"[deps]\nd2 = { path = \"../d2\", grant = [\"IO.Console\"] }\ndepot = { path = \"../depot\", grant = [] }\n"; f "d1g/lib/d.march" "";
     pkg "g_missing" ~rest:"[deps]\nd1 = { path = \"../d1\" }\nghost = { version = \"1.0\", grant = [\"IO.Console\"] }\n";
     pkg "g_conflict" ~rest:"[deps]\nd2 = { path = \"../d2\", grant = [\"IO.Console\"] }\n[dev-deps]\nd2 = { path = \"../d2\", grant = [\"IO.FileRead\"] }\n";
     pkg "g_nbad" ~rest:"[deps]\nbad = { path = \"../bad\" }\n"; f "bad/forge.toml" "[package\nname = \"bad\"\n# grant\n"; f "bad/lib/b.march" "";
     pkg "g_nbad2" ~rest:"[deps]\nbad2 = { path = \"../bad2\" }\n"; f "bad2/forge.toml" "[package\nname = \"bad2\"\n"; f "bad2/lib/b.march" "";
     pkg "g_nconf" ~rest:"[deps]\nnc = { path = \"../nc\" }\n";
     pkg "nc" ~rest:"[deps]\nd2 = { path = \"../d2\", grant = [\"IO.Console\"] }\n[dev-deps]\nd2 = { path = \"../d2\", grant = [] }\n"; f "nc/lib/n.march" "";
     pkg "g_nmiss" ~rest:"[deps]\nnm = { path = \"../nm\" }\n";
     pkg "nm" ~rest:"[deps]\nghost = { path = \"../ghost-none\", grant = [\"IO.Console\"] }\n"; f "nm/lib/n.march" "";
     pkg "g_ainst" ~rest:"[deps]\nq = { path = \"../q\" }\n[dev-deps]\nd2 = { path = \"../d2\" }\n";
     pkg "q" ~rest:"[deps]\nd2 = { path = \"../d2\", grant = [\"IO.Console\"] }\n"; f "q/lib/q.march" "";
     pkg "g_ndev" ~rest:"[dev-deps]\nq = { path = \"../q\" }\n";
     pkg "g_ndev2" ~rest:"[deps]\nd2 = { path = \"../d2\" }\n[dev-deps]\nq = { path = \"../q\" }\n";
     pkg "pinned" ~rest:"[deps]\nd3 = { path = \"../d3\" }\n"; f "pinned/.march-version" "9.9\n"; f "pinned/lib/p.march" "";
     pkg "absp" ~rest:(Printf.sprintf "[deps]\nx = { path = \"%s\" }\n" (Filename.concat t "d1"));
     pkg "g_two" ~rest:"[deps]\nq = { path = \"../q\" }\nd1g = { path = \"../d1g\" }\n";
     pkg "g_dup" ~rest:"[deps]\nd2 = { path = \"../d2\", grant = [\"IO.Console\"] }\n[dev-deps]\nd2 = { path = \"../d2\", grant = [\"IO.Console\"] }\n";
     pkg "nolock" ~rest:"[deps]\ngitdep = { git = \"https://example.com/g.git\", tag = \"v1\" }\nflat = { git = \"https://example.com/f.git\" }\n";
     pkg "pinlink" ~rest:"[deps]\nd3 = { path = \"../d3\" }\n"; f "pinlink/.march-version" "linked\n"; f "pinlink/lib/p.march" "";
     pkg "empty";
     let sh cmd = if Sys.command (Printf.sprintf "cd %s && %s" (Filename.quote t) cmd) <> 0 then failwith cmd in
     sh "printf '#!/bin/sh\\n' > home/.march/versions/1.0/bin/march && chmod +x home/.march/versions/1.0/bin/march && ln -s 1.0 home/.march/versions/linked && ln -s versions/1.0 home/.march/current && ln -s . main/lib/loop && ln -s .. main/lib/a/up && ln -s no-such-target main/lib/dangling && ln -s no-such-target main/lib/gone.march && ln -s main mainlink && ln -s g_ok g_oklink && ln -s ../../d1/lib main/lib/linked";
     t)

let bp_projects = [ "main"; "mainlink"; "d1"; "d2"; "d3"; "shadow"; "bastion"; "g_ok"; "d1g"; "g_missing"; "g_conflict"; "g_nbad"; "g_nbad2"; "g_nconf"; "g_nmiss"; "g_ainst"; "g_ndev"; "g_ndev2"; "pinned"; "absp"; "g_two"; "g_dup"; "g_oklink"; "nolock"; "pinlink"; "empty"; "none" ]

(* Run [f] with HOME at the fixture's home, no MARCH_HOME, and [dir] as the
   working directory, which is what the OCaml code reads them from. *)
let in_world ?(march_home = "") dir f =
  let t = Lazy.force bp_fixture in
  let saved_home = Sys.getenv_opt "HOME" and saved_mh = Sys.getenv_opt "MARCH_HOME" and saved_cwd = Sys.getcwd () in
  Unix.putenv "HOME" (Filename.concat t "home");
  Unix.putenv "MARCH_HOME" march_home;
  Sys.chdir (if Sys.file_exists dir then dir else t);
  Fun.protect f ~finally:(fun () ->
      Sys.chdir saved_cwd;
      (match saved_home with Some h -> Unix.putenv "HOME" h | None -> ());
      match saved_mh with Some h -> Unix.putenv "MARCH_HOME" h | None -> ())

let expected_bp name =
  let root = Filename.concat (Lazy.force bp_fixture) name in
  in_world root (fun () ->
      match Project.load_from_dir root with
      | Error _ -> [ Printf.sprintf "bp %s: no project" name ]
      | Ok proj ->
        let grants ~scope ~lib_paths =
          match Cmd_build.dep_grants_text ~scope ~lib_paths proj with
          | None -> "none"
          | Some text -> "some " ^ esc text
          | exception Cmd_build.Grant_error m -> "error " ^ esc m
        in
        Printf.sprintf "bp %s files: %s" name (strs (Cmd_build.find_march_files (Filename.concat root "lib")))
        :: List.concat_map
             (fun release ->
               let tag = Printf.sprintf "bp %s release %b" name release in
               let scope = Cmd_build.build_scope ~release proj in
               let lib_paths = Cmd_build.lib_paths ~release proj in
               let coords = Project.dep_coords ~project_root:root in
               let closure = Cmd_build.collect_transitive_deps ~coords (Hashtbl.create 8) (root, scope) in
               [ Printf.sprintf "%s paths: %s" tag (strs lib_paths);
                 Printf.sprintf "%s closure: %s" tag (strs (List.map (fun (r, n, d) -> r ^ " " ^ n ^ " " ^ show_source d) closure));
                 Printf.sprintf "%s grants: %s" tag (grants ~scope ~lib_paths);
                 Printf.sprintf "%s grants, the other path: %s" tag (grants ~scope ~lib_paths:(Cmd_build.lib_paths ~release:(not release) proj));
                 Printf.sprintf "%s env: %s" tag
                   (match Cmd_build.lib_path_env ~release proj with
                    | env ->
                      (* The file is read and then removed, so that the March
                         code has to write its own: one that is already there
                         with the right text is left alone. *)
                      let file = Cmd_build.dep_grants_file_of_env env in
                      let text = Option.map read_or_none file in
                      Option.iter (fun f -> try Sys.remove f with Sys_error _ -> ()) file;
                      "ok " ^ esc env ^ " file " ^ opt text
                    | exception Cmd_build.Grant_error m -> "error " ^ esc m);
                 Printf.sprintf "%s env, no grants: %s" tag (esc (Cmd_build.lib_path_env ~release ~grants:false proj));
                 Printf.sprintf "%s env, no toolchain: %s" tag
                   (in_world ~march_home:(Filename.concat (Lazy.force bp_fixture) "no-march-home") root (fun () ->
                        esc (Cmd_build.lib_path_env ~release ~grants:false proj))) ])
             [ false; true ])

(* Everything the March compiler needs, and a private HOME for its cache. *)
let work =
  lazy
    (Unix.putenv "MARCH_RUNTIME_DIR" (resolve "MARCH_TEST_RUNTIME_DIR");
     Unix.putenv "MARCH_STDLIB" (resolve "MARCH_TEST_STDLIB_DIR");
     (* selfhost/: `forge format` is the formatter and parser written there. *)
     Unix.putenv "MARCH_LIB_PATH" (resolve "MARCH_TEST_FORGE_MARCH_DIR" ^ ":" ^ resolve "MARCH_TEST_SELFHOST_DIR");
     let dir = Filename.temp_dir "forge_march" "" in
     Unix.putenv "HOME" dir;
     dir)

(* ── forge check: what it reads in the compiler's output, and its cache key ── *)

let diag_texts =
  [ ""; "\n"; "-- TYPE MISMATCH --- lib/a.march\n"; "-- WARNING: UNUSED -- lib/a.march\n"; "-- HINT -- x\n"; "-- CAPABILITY -- f\n-- WARNING -- g\n-- NAMING --\n";
    "\027[31m-- TYPE MISMATCH --- a\027[0m\n\027[1;33m-- WARNING --- b\027[0m\n"; "a.march:1:2: error: no\nb.march:3: warning: hm\nc: error: x: warning: y\n";
    "-- lower case -- x\n"; "--  -- x\n"; "-- A--\n"; "-- A -\n"; "-- A --"; "-- AB C: D -- e"; "--- TYPE --\n"; "-- TYPE MISMATCH\n"; " -- TYPE -- x\n"; "-- T1 -- x\n";
    "\027[\027[m-- X -- y"; "\027[31"; "tail\027["; "\027x-- X -- y"; "plain \027[0;1;31mred\027[m text"; ": error: "; ": warning:"; "x: error:y\n"; "-- WARNINGS -- a\n-- HINTS: X -- b\n-- WARN -- c\n"; "-- TYPE-- x\n"; "-- TYPE -x\n"; "-- TYPE - - x\n" ]

let expected_diag t =
  let e, w = Cmd_build.count_diagnostics t in
  Printf.sprintf "diag [%s]: %d %d [%s]" (esc t) e w (esc (Cmd_build.strip_ansi t))

let summary_cases = [ (0, 0, 0); (230, 0, 0); (470, 3, 1); (10, 1, 0); (1000, 0, 1); (61230, 2, 2); (90, 1, 1); (123450, 0, 12) ]

(* The line [Cmd_build.print_build_summary] prints, for a time that is a
   whole number of hundredths of a second (the OCaml code reads a clock). *)
let expected_summary (ms, e, w) =
  let time = Printf.sprintf "%d.%02ds" (ms / 1000) (ms mod 1000 / 10) in
  let plural n word = Printf.sprintf "%d %s%s" n word (if n = 1 then "" else "s") in
  let parts = (if e > 0 then [ plural e "error" ] else []) @ (if w > 0 then [ plural w "warning" ] else []) in
  Printf.sprintf "summary %d %d %d: [%s]" ms e w
    (if parts = [] then "  " ^ time else Printf.sprintf "  %s \xe2\x80\x94 %s" (String.concat ", " parts) time)

let libdir_texts =
  env_texts
  @ [ "MARCH_LIB_PATH='/a':'/b c':'/it'\\''s' "; "MARCH_LIB_PATH= "; "MARCH_LIB_PATH="; "xMARCH_LIB_PATH='/no' MARCH_LIB_PATH='/yes' "; "MARCH_LIB_PATH=/bare:/b\\ c:'/q'x "; "PATH='/p':$PATH MARCH_LIB_PATH='/a'::'/b' tail";
      "MARCH_LIB_PATH='/unclosed"; "MARCH_LIB_PATH='/a':\\"; "MARCH_DEP_GRANTS='/g' MARCH_LIB_PATH='/a' " ]

let expected_libdirs e = Printf.sprintf "libdirs [%s]: %s" (esc e) (strs (Cmd_build.lib_dirs_of_env e))

(* The check cache's key for each project of the build fixture, and the
   identity of the compiler its prefix runs. *)
let expected_key name =
  (* MARCH_STDLIB is part of the compiler's identity: set it as the driver will see it. *)
  ignore (Lazy.force work);
  let root = Filename.concat (Lazy.force bp_fixture) name in
  in_world root (fun () ->
      match Project.load_from_dir root with
      | Error _ -> [ Printf.sprintf "key %s: no project" name ]
      | Ok proj ->
        let files = Cmd_build.find_march_files (Filename.concat root "lib") in
        List.concat_map
          (fun release ->
            match Cmd_build.lib_path_env ~release proj with
            | exception Cmd_build.Grant_error _ -> [ Printf.sprintf "key %s release %b: no prefix" name release ]
            | env ->
              [ Printf.sprintf "key %s release %b: %s %s sources %s" name release
                  (Cmd_build.check_all_cache_key ~library:false ~lib_path_env:env ~compiler_id:"cid" files)
                  (Cmd_build.check_all_cache_key ~library:true ~lib_path_env:env ~compiler_id:"other" (List.rev files))
                  (strs (List.concat_map Cmd_build.lib_dir_sources (Cmd_build.lib_dirs_of_env env)));
                Printf.sprintf "key %s release %b: compiler %s" name release (Compiler_identity.compiler_identity ~toolchain_prefix:env) ])
          [ false; true ])

(* ── forge run: the interpreter's command line ────────────────────────── *)

let interp_cases =
  let prefixes = [ ""; "PATH='/t/bin':$PATH MARCH_LIB_PATH='/p/lib' " ] and dumps = [ ""; " --dump-phases" ]
  and ffis = [ ""; " --ffi-c '/p/shim.c' --ffi-link '-lm'" ]
  and argss = [ None; Some []; Some [ "a" ]; Some [ "two words"; "it's"; ""; "--x" ] ]
  and entries = [ "lib/app.march"; "/p/my file.march"; "it's.march" ] in
  List.concat_map (fun p -> List.concat_map (fun d -> List.concat_map (fun f -> List.concat_map (fun a -> List.map (fun e -> (p, d, f, a, e)) entries) argss) ffis) dumps) prefixes

let expected_interp (p, d, f, a, e) =
  Printf.sprintf "interp: %s" (esc (Cmd_run.interp_command ~lib_path_env:p ~dump_flag:d ~ffi_flags:f ~args:a ~entry:e ()))

(* ── forge build: the compiler's flags, and what is read in sources ───── *)

let build_targets = [ None; Some "js"; Some "javascript"; Some "JS"; Some "linux/amd64"; Some "wasm32-unknown-unknown"; Some "WASM32-unknown-unknown"; Some "wasm-browser"; Some "Browser"; Some "wasm64-wasi"; Some "was"; Some "wasm"; Some "wasix"; Some "Wasm32-wasi"; Some "" ]

let flag_cases =
  List.concat_map
    (fun target ->
      List.concat_map
        (fun (release, dump, pin) -> List.map (fun (pmap, int_check, hcr, flags) -> (target, release, dump, pin, pmap, int_check, hcr, flags))
          [ (None, None, None, ""); (Some "64", Some "1", Some ("My.App", "ed25519:ab"), " --ffi-c '/a b/x.c'"); (Some "", Some "0", None, " --x"); (None, Some "", None, "") ])
        [ (false, false, false); (true, true, true); (true, false, false) ])
    build_targets

let expected_flags (target, release, dump_phases, pin_main, pmap, int_check, hcr, flags) =
  let set name v = Unix.putenv name (Option.value ~default:"" v) in
  set "MARCH_PMAP_THRESHOLD" pmap;
  set "MARCH_JS_INT_CHECK" int_check;
  let hcr = Option.map (fun (prefix, public_key) -> { Cmd_build.prefix; public_key }) hcr in
  let f = Cmd_build.compile_flags ~ffi_flags:flags ~release ~dump_phases ?target ?hcr ~pin_main () in
  let cmd = Cmd_build.compile_command ~lib_path_env:"P='q' " ~ffi_flags:flags ~output:"/o ut/a" ~release ~dump_phases ?target ?hcr ~pin_main "it's.march" in
  set "MARCH_PMAP_THRESHOLD" None;
  set "MARCH_JS_INT_CHECK" None;
  Printf.sprintf "flags: [%s] ext [%s] browser %b command [%s]" (esc f) (Cmd_build.output_ext target) (Cmd_build.is_browser_target target) (esc cmd)

let replace_cases = [ ("", "a", "b"); ("aaa", "aa", "b"); ("aaaa", "aa", ""); ("x/y/x/", "x/", "zz/"); ("abc", "", "q"); ("abc", "abc", "abcabc"); ("ab", "abc", "x"); ("compiled /s/.forge-compile.7/app\n", "/s/.forge-compile.7/", "/s/") ]
let expected_replace (t, sub, by) = Printf.sprintf "replace: [%s]" (esc (Cmd_build.replace_all ~sub ~by t))

let island_texts =
  [ ""; "@island\nmod A do\nend\n"; "  @island  \n\n-- a comment\nmod  B do\nmod C do\n"; "@island\nfn x\nmod D do\n"; "@island\nfn x\n@island\nmod E\n"; "mod F do\n"; "@islands\nmod G do\n"; "x @island\nmod H do\n";
    "@island\r\nmod I do\r\n"; "@island"; "@island\nmod \nmod J do"; "@island\n--\n\t mod K.L do\n"; "@island\n@island\nmod M do\n"; "@island\nmodule N do\nmod O do\n" ]

let expected_island t =
  Printf.sprintf "island: %s" (opt (if Cmd_build.has_island_annotation t then Cmd_build.extract_island_module_name t else None))

let bench_files =
  [ "fib.march"; "a.b.march"; ".march"; "..march"; "...march"; ".x.march"; "a..march"; "it's a \"b\".march"; "\195\169.march"; "\001\t\n\r\031\\\127.march"; "a_name_that_is_longer_than_the_column.march";
    "exactly_twenty_eight_chars__.march" ]

(* (nanoseconds, ended well).  No time falls half way between two decimals:
   there OCaml rounds the nearest float, and March the exact number. *)
let bench_times =
  [ (0, true); (1, true); (499, true); (501, true); (999_999, true); (1_499_999, true); (1_500_001, true); (13_412_345, true); (999_499_999, true); (999_500_001, true);
    (999_999_499, true); (999_999_501, true); (1_000_000_000, true); (61_020_003_000, true); (3_599_999_999_999, true); (0, false) ]

let bench_results = List.mapi (fun i (ns, ok) -> (List.nth bench_files (i mod List.length bench_files), ns, ok)) bench_times
let bench_reports = [] :: bench_results :: List.map (fun r -> [ r ]) bench_results

let expected_bench results =
  let rows = List.map (fun (file, ns, ok) -> (Cmd_bench.bench_name file, float_of_int ns /. 1e9, ok)) results in
  Printf.sprintf "bench: [%s] [%s]" (esc (Cmd_bench.format_results rows ~json:false)) (esc (Cmd_bench.format_results rows ~json:true))

let paths = [ ""; "/"; "//"; "a"; "a/"; "a/b"; "/a"; "/a/"; "/a/b"; "/a//b//"; "a//b"; "."; ".."; "./a"; "/a/b/c.d" ]

let expected_path p =
  Printf.sprintf "path [%s]: dirname [%s] basename [%s] concat [%s] relative %b" p (Filename.dirname p) (Filename.basename p)
    (Filename.concat p "x") (Filename.is_relative p)

(* ── Integers and versions ────────────────────────────────────────────── *)

(* What [int_of_string_opt] reads: a version's components and its numeric
   pre-release identifiers go through it. *)
let int_texts =
  rlimits
  @ [ "-0x0"; "0u5"; "-0u5"; "0U12"; "0x8000000000000000"; "-0x7FFFFFFFFFFFFFFF"; "-0x4000000000000000"; "-0x4000000000000001";
      "-0x3FFFFFFFFFFFFFFF"; "-4611686018427387903"; "-4611686018427387904"; "-4611686018427387905"; "0u4611686018427387903";
      "0u4611686018427387904"; "0u9223372036854775807"; "0u9223372036854775808"; "-0u9223372036854775807"; "-0u4611686018427387905";
      "0o777777777777777777777"; "0o1000000000000000000000"; "0o400000000000000000000"; "-0o400000000000000000001";
      "0b" ^ String.make 62 '1'; "0b" ^ String.make 63 '1'; "0b" ^ String.make 64 '1'; "0b1" ^ String.make 62 '0'; " 1"; "1 "; "0x-1"; "--1";
      "+-1"; "0_"; "_"; "0__0"; "1e3"; "0X_"; "0xff"; "0XFF"; "0O17"; "0B11"; "+0x10"; "007"; "-007"; "1.0"; "\xd9\xa3"; "0xg"; "9"; "-9";
      "18446744073709551615"; "18446744073709551616"; "0x10000000000000000"; "0u18446744073709551616"; "99999999999999999999999999" ]

let expected_int s = Printf.sprintf "int [%s]: %s" (esc s) (match int_of_string_opt s with Some n -> string_of_int n | None -> "none")

let version_texts =
  [ "1.2.3"; "1.2"; "1"; "v1.2.3"; "v"; ""; "vv1"; "1.0.0-alpha.1"; "1.0.0+build.1"; "1.0.0-alpha+b"; "1.0.x"; "1.0.0.0"; "latest"; "1..2";
    "1.2."; "-1.2.3"; "1.-2.3"; "+1.2.3"; "1.0.0-"; "1.0.0-a..b"; "0x10.1.1"; "1_0.2.3"; "01.02.03"; "1.0.0-0x10.-3"; "1.0.0-rc.1";
    "1.0.0-rc.10"; "1.0.0-rc.2"; "1.0.0-beta"; "1.0.0-alpha"; "1.0.0-alpha.beta"; "1.0.0-1"; "1.0.0-2"; "1.0.0-10"; "1.0.0-a-b.c";
    "2.0.0"; "1.1.0"; "1.0.1"; "1.0.0"; "0.0.0"; "0.1.0"; "10.0.0"; "9.99.999"; "1.0.0-\xc3\xa9"; "1.2.3 "; " 1.2.3"; "1.0.0-rc.1+b.2-c";
    "v1"; "V1"; "1.0.0-RC.1"; "1.0.0-rc"; "1.0.0-rc.-1"; "1.0.0--"; "1.0.0-0"; "4611686018427387902.0.0"; "4611686018427387904.0.0";
    "0u7.1.1"; "-0.0.0"; "1.+2.3"; "1.0.0+"; "1.0.0+-"; "a\"b"; "0x7FFFFFFFFFFFFFFF.1.1"; "1.0x4000000000000000.1";
    "1.1.0u9223372036854775807"; "0x3FFFFFFFFFFFFFFE.0b11.0o17" ]

let parsed_versions = List.filter_map (fun s -> Result.to_option (Resolver_version.parse s)) version_texts

let expected_version s =
  match Resolver_version.parse s with
  | Error e -> [ Printf.sprintf "version [%s]: error %s" (esc s) (esc e) ]
  | Ok v ->
    let show = Resolver_version.to_string in
    [ Printf.sprintf "version [%s]: %s patch %s minor %s major %s" (esc s) (show v) (show (Versioning.bump Versioning.Patch v))
        (show (Versioning.bump Versioning.Minor v)) (show (Versioning.bump Versioning.Major v));
      Printf.sprintf "order [%s]: %s" (esc s)
        (String.concat "" (List.map (fun w -> let c = Resolver_version.compare v w in if c < 0 then "<" else if c > 0 then ">" else "=") parsed_versions)) ]

(* `forge version`'s two pure parts. *)
let bump_currents = [ "0.1.0"; "1.2.3-rc.1"; "v2"; "bad"; ""; "1.2"; "a\"b\\c" ]
let bump_specs = [ "patch"; "minor"; "major"; "2.0.0"; "v3"; "x"; "Patch"; "1.0.0-b+c"; "a\"b"; "1.0.0-\xc3\xa9\t" ]

let expected_resolve cur spec =
  Printf.sprintf "resolve [%s] [%s]: %s" (esc cur) (esc spec)
    (match Cmd_version.resolve_new ~cur ~spec with Ok v -> "ok " ^ esc v | Error e -> "error " ^ esc e)

let rewrite_texts =
  manifests
  @ [ "  [package]  \n\tversion = \"1\"  \n version=2\n[deps]\nversion = \"3\"\n[project]\nversionx = 1\n";
      "[package]\nversions\nversion\n version = 1"; "[package]\r\nversion = \"1\"\r\nname = \"x\"\r\n"; "version = \"0\"\n[package]\n\n\n";
      "[deps]\nversion = \"1\"\n[package]\n# version = \"2\"\nversion_note = \"=\"\n"; "[package] # c\nversion = \"1\"\n"; "[package]\n\012 version = 1 \012\n" ]

let rewrite_versions = [ "9.9.9"; "1.0.0-rc.1"; "a\"b\\c\td\xc3\xa9" ]

let expected_rewrite text =
  List.map (fun v -> Printf.sprintf "rewrite [%s]: %s" (esc v) (esc (Versioning.rewrite_version_line ~toml:text ~new_version:v))) rewrite_versions

(* ── `forge licenses`: rows ───────────────────────────────────────────── *)

(* Names shorter and longer than the column, in an order that differs from
   the order of their bytes, and with characters JSON output must escape.
   No NUL byte: a March string literal cannot hold one. *)
let row_names =
  [ "a"; "ab"; "a-b"; "a_b"; "A"; "Z"; "b"; "json"; "http"; "exactly-twenty-four-char"; "more-than-twenty-four-chars-long";
    "d\xc3\xa9p"; "\xc3\xa9"; "with space"; "q\"uote"; "back\\slash"; "tab\there"; "nl\nhere"; "~"; "\x7f"; "\x01"; "0"; "10"; "9" ]

let row_versions =
  [ None; Some "0.1.0"; Some "1.2.3"; Some ""; Some "10.20.30"; Some "0123456789"; Some "1.0.0-beta.11"; Some "v\"1\"";
    Some "\xc3\xa9"; Some " 1 " ]

let row_licenses =
  [ None; Some ""; Some " "; Some "\t\n"; Some "MIT"; Some " MIT "; Some "\012Apache-2.0\r\n"; Some "MIT OR Apache-2.0";
    Some "a\"b"; Some "c\\d"; Some "e\tf"; Some "g\nh"; Some "bell\b"; Some "caf\xc3\xa9"; Some "\x7f\x01\xff"; Some "LicenseRef-x" ]

let any xs = List.nth xs (pick (List.length xs))

(* Rows with distinct names, as the command has them, in a random order. *)
let random_rows () =
  let names = List.filter (fun _ -> pick 3 = 0) row_names in
  let shuffled = List.map snd (List.sort compare (List.map (fun n -> (pick 1000, n)) names)) in
  List.map (fun n -> (n, any row_versions, any row_licenses)) shuffled

let row_sets =
  [ []; [ ("solo", Some "1.0.0", Some "MIT") ]; [ ("none", None, None) ];
    List.mapi (fun i n -> (n, List.nth row_versions (i mod 10), List.nth row_licenses (i mod 16))) row_names ]
  @ List.init 40 (fun _ -> random_rows ())

let expected_rows rows =
  let sorted = List.sort compare rows in
  [ "== rows " ^ string_of_int (List.length rows);
    "order: " ^ String.concat " " (List.map (fun (n, _, _) -> esc n) sorted);
    "table: " ^ esc (Cmd_licenses.format sorted ~json:false);
    "json: " ^ esc (Cmd_licenses.format sorted ~json:true);
    Printf.sprintf "missing: %b" (Cmd_licenses.any_missing rows) ]

(* ── Constraints, lockfiles, toolchains ───────────────────────────────── *)

let constraint_texts =
  [ "~> 1.2.3"; "~> 1.2"; "~> 1"; "~> 0.2"; "~> 0.2.1"; "~> 0"; "~>1.2"; "~>  1.2 "; "~> v1.2.3"; "~> 1.2.3-rc.1"; "~> 1.2-rc.1"; "~> 1+b";
    ">= 2.0"; ">=2.0"; ">= "; ">="; "<= 2.5.0"; "<=2.5.0-beta"; "> 1.0.0"; ">1"; "> "; ">"; "< 3.0"; "<3"; "<"; "1.4.2"; "= 1.4.2"; "=1.4.2";
    "="; "== 1.0"; ">= 1.5, < 2.0"; ">= 1.5,< 2.0"; ">= 1.5, < 2.0, > 1.5.3"; " >= 1.0 , <= 1.0 "; ">= 1.0,"; ",>= 1.0"; ","; ""; " ";
    "~> 1.x"; ">= one"; "latest"; "*"; "^1.2"; "~ 1.2"; ">= 1.0.0-alpha, < 1.0.0"; "~> 1.0.0-0"; "1.0.0-rc.1"; "> 1.0.0-rc.1"; "<= v2";
    ">= 1.0 < 2.0"; "~> 1.2.3.4"; ">= 0x10"; "~> 0.0"; "~> 0.0.0"; "\t>= 1.0\n"; ">= 1.0\012, < 2" ]

let expected_constraint s =
  match Resolver_constraint.parse s with
  | Error e -> [ Printf.sprintf "constraint [%s]: error %s" (esc s) (esc e) ]
  | Ok c ->
    [ Printf.sprintf "constraint [%s]: %s" (esc s) (Resolver_constraint.to_string c);
      Printf.sprintf "selects [%s]: %s" (esc s)
        (String.concat "" (List.map (fun v -> if Resolver_constraint.satisfies v c then "1" else "0") parsed_versions)) ]

let tag_texts =
  [ ""; "."; ".."; "..."; "v1.0.0"; "nightly-20261201"; "a_b-c.d"; "A9"; "a/b"; "a b"; "a\tb"; "v1\n"; "caf\xc3\xa9"; "$x"; "-x"; "~";
    String.make 128 'a'; String.make 129 'a'; "a;b"; "a'b"; "a\"b" ]

let pin_texts =
  [ ""; "\n"; "v1.0.0"; "v1.0.0\n"; "  v1.0.0 \r\nnext\n"; "\nv1.0.0\n"; "bad/tag\n"; "..\n"; " \t \n"; "v1 v2\n"; "\012v3\012\nx"; "a\rb\n";
    String.make 129 'a' ^ "\n"; "nightly-20261201" ]

(* The warning for a pin that is not a safe tag goes to stderr; the runs on
   disk compare it.  Here only what is pinned. *)
let expected_pin text =
  let dir = Lazy.force scratch in
  let file = Filename.concat dir ".march-version" in
  write file text;
  let null = Unix.openfile "/dev/null" [ Unix.O_WRONLY ] 0 in
  let saved = Unix.dup Unix.stderr in
  Unix.dup2 null Unix.stderr;
  let pin = Toolchain.read_version_file file in
  flush stderr;
  Unix.dup2 saved Unix.stderr;
  Unix.close null;
  Unix.close saved;
  Printf.sprintf "pin [%s]: %s" (esc text) (match pin with Some v -> "some " ^ esc v | None -> "none")

let expected_tag s =
  Printf.sprintf "tag [%s]: %b quoted %s" (esc s) (Toolchain.valid_tag s) (esc (Filename.quote s))

let resolved_tags = [ "1.2.3"; "v1.2.3"; "0.9.0"; "2.0.0-rc.1"; "nightly-20261201"; ""; "1.5" ]
let march_reqs = [ ">= 1.0"; "~> 1.2"; "< 1.0"; ">= 2.0.0-alpha"; "nonsense"; ""; "= 1.2.3"; ">= 1.0, < 1.2\"x" ]

let expected_march_req resolved req =
  Printf.sprintf "march [%s] [%s]: %s" (esc resolved) (esc req)
    (match Toolchain.check_constraint ~resolved ~req with Ok () -> "ok" | Error e -> "error " ^ esc e)

let drift_pairs =
  [ (None, None); (Some "v1", None); (None, Some "v1"); (Some "v1", Some "v1"); (Some "v1", Some "v2"); (Some "", Some "v2"); (Some "a\"b", Some "") ]

let show_opt = function Some v -> "some " ^ esc v | None -> "none"

let expected_drift (locked, resolved) =
  Printf.sprintf "drift [%s] [%s]: %s" (show_opt locked) (show_opt resolved) (show_opt (Toolchain.toolchain_drift ~locked ~resolved))

(* Lockfile entries with every field there or not, and values that the
   writer must escape. *)
let lock_values = [ "json"; "1.4.7"; "registry:forge"; "git:https://example.com/x.git"; "sha256:aabb"; ""; "a\"b"; "c\\d"; "e = f"; " g "; "caf\xc3\xa9"; "[x]"; "#h"; "pending:1" ]

let random_entry () : Resolver_lockfile.entry =
  let v () = any lock_values in
  let opt () = if pick 2 = 0 then None else Some (v ()) in
  { name = (if pick 6 = 0 then "" else v ()); version = opt (); source = v (); commit = opt (); hash = v (); checksum = opt () }

let lock_sets =
  [ ([], "sha256:00", None);
    ( [ { Resolver_lockfile.name = "json"; version = Some "1.4.7"; source = "registry:forge"; commit = None; hash = "sha256:aa"; checksum = Some "sha256:99" };
        { name = "depot"; version = None; source = "git:https://example.com/depot.git"; commit = Some "f7a3b1c9"; hash = "sha256:11"; checksum = None } ],
      "sha256:abc", Some "v0.10.0" ) ]
  @ List.init 25 (fun _ -> (List.init (pick 5) (fun _ -> random_entry ()), any lock_values, (if pick 2 = 0 then None else Some (any lock_values))))

(* What the OCaml writer writes for a set. *)
let written (entries, manifest_hash, toolchain) =
  let file = Filename.concat (Lazy.force scratch) "forge.lock" in
  Resolver_lockfile.write ~toolchain file entries ~manifest_hash;
  In_channel.with_open_bin file In_channel.input_all

let lock_texts =
  let hand =
    [ ""; "\n"; "# only a comment\n"; "[manifest_hash]\nvalue = \"sha256:x\"\n";
      (* One name twice: the later entry gives the coordinate.  A git entry gives its commit, and none when that is empty. *)
      "[[package]]\nname = \"dup\"\nversion = \"1.0.0\"\nsource = \"registry:forge\"\n[[package]]\nname = \"dup\"\nversion = \"2.0.0\"\nsource = \"registry:forge\"\n\
       [[package]]\nname = \"g\"\nversion = \"3\"\nsource = \"registry:forge\"\ncommit = \"abc\"\n[[package]]\nname = \"e\"\nversion = \"4\"\nsource = \"registry:forge\"\ncommit = \"\"\n\
       [[package]]\nname = \"p\"\nversion = \"5\"\nsource = \"path:../p\"\n[[package]]\nname = \"dup\"\nsource = \"git:u\"\ncommit = \"c0ffee\"\n";
      (* A lone `[` is not a section header: the package goes on. *)
      "[[package]]\nname = \"a\"\n[\nhash = \"still a\"\n[manifest_hash]\n[\nvalue = \"still the hash\"\n"; "[manifest_hash]\nvalue = sha256:bare\nvalue = \"second\"\n";
      "[[package]]\nname = \"a\"\nversion = \"1\"\n[[package]]\nversion = \"kept for the next\"\nhash = \"h\"\n[[package]]\nname = \"b\"\n";
      "name = \"top\"\n[[package]]\n  name   =   \" spaced \"  \nsource=\"s\"\nunknown = 1\nhash = \"a=b\"\n[other]\nname = \"ignored\"\n";
      "[lockfile]\nversion = 2\n[toolchain]\nversion = \"v1\"\n[[package]]\nname = \"p\"\n[toolchain]\nversion = \"v2\"\nother = 1\n";
      "[lockfile]\nversion = \"3\"\n"; "[lockfile]\nversion = two\n"; "[lockfile]\nversion = 0x10\n"; "[lockfile]\nversion = -1\nversion =\n";
      " [lockfile] \n version = 7 \n[lockfile]x\nversion = 8\n"; "[\nname = \"x\"\n[[package]]\nname = \"one\n[x\nname = \"gone\"\n";
      "[[package]]\r\nname = \"crlf\"\r\nhash = \"h\"\r\n"; "[[package]]\nname = \"\"\"\nsource = \"\nhash = \"\\\"q\\\"\"\n";
      "[[package]]\nname\n= \"x\"\nname = \"y\" # c\n"; "[toolchain]\nversion = \"v1\"\n[manifest_hash]\nvalue = \"m\"\n[[package]]\nname = \"z\"" ]
  in
  let base = Array.of_list (hand @ List.map written lock_sets) in
  Array.to_list base @ List.init 150 (fun _ -> damage base.(pick (Array.length base)))

let drift_tomls = [ ""; "[package]\nname = \"app\"\n" ]

let expected_lock text =
  let file = Filename.concat (Lazy.force scratch) "forge.lock" in
  write file text;
  let entry (e : Resolver_lockfile.entry) =
    Printf.sprintf "  entry [%s] version %s source [%s] commit %s hash [%s] checksum %s" (esc e.name) (show_opt e.version) (esc e.source)
      (show_opt e.commit) (esc e.hash) (show_opt e.checksum)
  in
  let entries, mhash = match Resolver_lockfile.read file with Ok r -> r | Error e -> failwith e in
  let coords =
    Hashtbl.fold (fun n c acc -> (n, c) :: acc) (Project.dep_coords ~project_root:(Lazy.force scratch)) [] |> List.sort compare
  in
  ("== lock" :: List.map entry entries)
  @ [ Printf.sprintf "  manifest %s format %d toolchain %s drifted %s" (show_opt mhash) (Resolver_lockfile.read_format_version file)
        (show_opt (Resolver_lockfile.read_toolchain file))
        (String.concat " " (List.map (fun t -> string_of_bool (Resolver_lockfile.has_drifted file t)) drift_tomls));
      "  coords: " ^ String.concat " " (List.map (fun (n, c) -> esc n ^ "=" ^ esc c) coords) ]

(* A manifest whose hash the lockfile holds has not drifted. *)
let expected_hash text =
  let file = Filename.concat (Lazy.force scratch) "forge.lock" in
  let h = Resolver_lockfile.compute_manifest_hash text in
  Resolver_lockfile.write file [] ~manifest_hash:h;
  Printf.sprintf "hash: %s drifted %b %b" h (Resolver_lockfile.has_drifted file text) (Resolver_lockfile.has_drifted file (text ^ " "))

let expected_written set = "written: " ^ esc (written set)

(* ── `forge new`: the files of a new project ──────────────────────────── *)

let new_names = [ "app"; "my_app"; "__x__y_"; "\xc3\xa9a_b"; "A_b"; "a-b_c"; "1st_2nd"; ""; "a\"b"; "with space"; "z" ]

let expected_scaffold name =
  let kinds = [ Project.App; Project.Lib; Project.Tool ] in
  [ Printf.sprintf "pascal [%s]: %s readme %s" (esc name) (esc (Scaffold.snake_to_pascal name)) (esc (Scaffold.readme name));
    "test: " ^ esc (Scaffold.test_source name) ]
  @ List.concat_map
      (fun k ->
        [ Printf.sprintf "toml %s: %s" (Project.project_type_to_string k) (esc (Scaffold.forge_toml name k));
          Printf.sprintf "source %s: %s" (Project.project_type_to_string k) (esc (Scaffold.lib_source name k)) ])
      kinds

let expected_scaffold_fixed =
  [ "editorconfig: " ^ esc Scaffold.editorconfig; "gitignore: " ^ esc Scaffold.gitignore; "lint: " ^ esc Scaffold.march_lint_toml ]

let offline_values = [ ""; "0"; "1"; "false"; "FALSE"; " no "; "Off"; "yes"; "true"; "offline"; "\t0\n" ]
let expected_offline v = Printf.sprintf "offline [%s]: %b" (esc v) (Net_gate.env_truthy v)

(* ── The March side ───────────────────────────────────────────────────── *)

(* A March string literal.  March reads `${` as the start of an interpolation,
   so `$` is escaped too. *)
(* ── topology.toml ────────────────────────────────────────────────────── *)

(* (name, text) for each file, the base first. *)
let topology_files : (string * string) list list =
  let base = "[roles]\n\"Shop.Till\" = { actor = \"Shop.Till\", place = { on = \"db\", count = 2 }, set = true }\n\"Shop.Buyer\" = { body = \"Shop.buy\", capacity = 0x10 }\n\n"
             ^ "[pool.edge]\nstart = \"Shop.start\"\nserves = [\"Shop.Buyer\"]\ninitiates = [\"Shop.Till\"]\ncaps = [\"IO.Console\"]\npublic = [80, 443]\nmain = \"Shop.main\"\n"
             ^ "hosts = [\"a@one\", { host = \"b@two\", labels = [\"db\", \"lead\"] }]\n\n[pool.core]\nserves = \"*\"\nisolate = true\nreplicas = 3\n\n"
             ^ "[drain]\nsoft_ms = 100\nhard_ms = 2_000\n\n[backend]\nkind = \"ssh\"\nport = 7000\n\n[control]\ncandidates = \"lead\"\nport = 7100\n" in
  let values =
    [ "\"s\""; "\"\""; "\"*\""; "true"; "3"; "\" 4 \""; "0"; "-1"; "65535"; "65536"; "word"; "99999999999999999999"; "[]"; "[\"a\", \"b\"]"; "[1, true, \"0x1F\", \"70000\", { a = 1 }]"; "{ }"; "{ on = \"x\" }";
      "{ count = 2, z = 1 }"; "{ on = 3 }"; "{ count = \"none\" }"; "{ body = \"M.f\" }"; "{ body = \"M.f\", place = { count = 0 } }"; "{ body = \"M.f\", place = { count = 2 } }"; "{ actor = \"M.f\", place = { on = \"x\", at = 1 } }"; "{ body = 3, set = true }"; "[0, 65535, 65536]"; "{ body = \"M.f\", actor = \"M.A\", q = 1 }"; "{ actor = \"M.A\", capacity = 0, place = 3, set = 1 }"; "{ actor = \"M.A\", place = { }, set = false }";
      "[\"u@h\", { host = \"v@h\", labels = [\"l\", 3], port = 1 }, { labels = [\"l\"] }, 3, { host = 5 }]" ] in
  let key section k = List.map (fun v -> [ ("topology.toml", Printf.sprintf "[roles]\n\"A.B\" = { body = \"M.f\" }\n%s%s = %s\n" (if section = "roles" then "" else "[" ^ section ^ "]\n") k v) ]) values in
  let keyed =
    List.concat_map (key "pool.p") [ "start"; "serves"; "initiates"; "caps"; "isolate"; "public"; "main"; "hosts"; "replicas"; "colour" ]
    @ List.concat_map (key "roles") [ "\"C.D\""; "\"C\""; "\"C.D.E\""; "\".D\""; "\"C.\""; "\"A.B\"" ] @ List.concat_map (key "drain") [ "soft_ms"; "hard_ms"; "x" ]
    @ List.concat_map (key "backend") [ "kind"; "port"; "x" ] @ List.concat_map (key "control") [ "candidates"; "port"; "x" ] @ List.concat_map (key "pool.a.b") [ "start" ] @ List.concat_map (key "other") [ "start" ] in
  let whole t = [ ("dir/topology.toml", t) ] in
  let plain =
    List.map whole
      [ base; ""; "x = 1\ny = 2\n[roles]\n"; "[pool.]\n"; "[pool]\nstart = \"M.s\"\n"; "[drain]\nsoft_ms = 5\nhard_ms = 4\n"; "[drain]\nsoft_ms = 5\nhard_ms = 5\n"; "[control]\n"; "[control]\ncandidates = \"db\"\nport = 0\n";
        "[control]\ncandidates = \"db\"\n[pool.p]\nhosts = [\"a@b\"]\n"; "[control]\ncandidates = \"db\"\n[pool.p]\nhosts = [{ host = \"a@b\", labels = [\"db\"] }]\n[pool.q]\nhosts = [\"c@d\"]\n";
        "[pool.p]\nstart = 1\nstart = \"M.s\"\n"; "[pool.p]\nstart = \"M.s\"\n[pool.p]\nmain = \"M.m\"\n"; "[roles]\n\"A.B\" = { body = \"M.f\" }\n[roles]\n\"C.D\" = { body = \"M.g\" }\n"; "[pool.p]\nserves = \"*\"\n[roles]\n\"A.B\" = { body = \"M.f\" }\n\"A.C\" = 3\n";
        "[pool.p]\nmain = true\ncaps = 1\ninitiates = 1\nstart = 1\nhosts = 1\nreplicas = {}\npublic = 1\nisolate = 1\nserves = 1\nzz = 1\n"; "[roles\n"; "[roles]\n\"A.B\" = {\n" ] in
  let over t = [ ("topology.toml", base); ("topology.prod.toml", t) ] in
  let overlays =
    List.map over
      [ ""; "[roles]\n\"Shop.Till\" = { place = { count = 5 } }\n"; "[roles]\n\"Shop.Till\" = { body = \"Shop.x\", place = { x = 5 } }\n\"New.Role\" = { body = \"N.r\" }\n"; "[roles]\n\"Shop.Till\" = \"no\"\n";
        "[pool.edge]\nhosts = [\"z@prod\"]\nserves = \"*\"\nreplicas = 0\n"; "[pool.new]\nstart = \"N.s\"\n[drain]\nsoft_ms = 9000\n"; "[backend]\nport = 9\n[control]\ncandidates = \"nobody\"\n"; "top = 1\n[strange]\nx = 1\n"; "[pool.edge\n" ]
    @ [ [ ("topology.toml", base); ("b.toml", "[drain]\nsoft_ms = 1\n"); ("c.toml", "[drain]\nhard_ms = 0\n[pool.c]\nstart = \"C.c\"\n") ]; [] ] in
  let damaged = List.init 150 (fun _ -> [ ("topology.toml", damage base) ]) in
  plain @ overlays @ keyed @ damaged

let expected_topology files =
  let opt_int = function Some n -> string_of_int n | None -> "none" in
  let opt_strs = function Some xs -> strs xs | None -> "none" in
  let at (l : Topology.loc) = Printf.sprintf "%s:%d" (esc l.file) l.line in
  let head = Printf.sprintf "topology [%s]" (String.concat "|" (List.map (fun (f, t) -> esc f ^ "=" ^ esc t) files)) in
  match Topology.of_strings files with
  | Error ds -> head :: List.map (fun d -> "  wrong " ^ esc (Topology.render_diag d)) ds
  | Ok t ->
    (head :: List.map (fun (r : Topology.role) ->
         Printf.sprintf "  role %s %s %s body %s actor %s capacity %s place %s set %b at %s" (esc r.role_name) (esc r.protocol) (esc r.role) (opt r.body) (opt r.actor) (opt_int r.capacity)
           (match r.place with Some p -> opt p.on ^ "/" ^ opt_int p.count | None -> "none") r.set (at r.role_loc)) t.roles)
    @ List.map (fun (p : Topology.pool) ->
        Printf.sprintf "  pool %s start %s serves %s %b initiates %s caps %s isolate %b public [%s] main %s replicas %s hosts [%s] at %s keys [%s]" (esc p.pool_name) (opt p.start) (strs p.serves) p.serves_all
          (opt_strs p.initiates) (opt_strs p.caps) p.isolate (String.concat "|" (List.map string_of_int p.public)) (opt p.main) (opt_int p.replicas)
          (String.concat "|" (List.map (fun (h : Topology.host) -> esc h.host ^ strs h.labels) p.hosts)) (at p.pool_loc) (String.concat "|" (List.map (fun (k, l) -> esc k ^ "@" ^ at l) p.key_locs))) t.pools
    @ [ Printf.sprintf "  drain %s backend %s control %s sources %s" (match t.drain with Some d -> opt_int d.soft_ms ^ "/" ^ opt_int d.hard_ms | None -> "none")
          (match t.backend with Some b -> opt b.kind ^ "/" ^ opt_int b.port | None -> "none") (match t.control with Some c -> esc c.candidates ^ "/" ^ string_of_int c.control_port | None -> "none") (strs t.sources) ]

let march_string s =
  let b = Buffer.create (String.length s + 2) in
  Buffer.add_char b '"';
  String.iter
    (function
      | '\\' -> Buffer.add_string b "\\\\"
      | '"' -> Buffer.add_string b "\\\""
      | '$' -> Buffer.add_string b "\\$"
      | '\n' -> Buffer.add_string b "\\n"
      | '\t' -> Buffer.add_string b "\\t"
      | '\r' -> Buffer.add_string b "\\r"
      | c when Char.code c < 32 || Char.code c > 126 -> Buffer.add_string b (Printf.sprintf "\\x%02x" (Char.code c))
      | c -> Buffer.add_char b c)
    s;
  Buffer.add_char b '"';
  Buffer.contents b

let march_list f xs = "[" ^ String.concat ", " (List.map f xs) ^ "]"

let call g =
  Printf.sprintf "    graph_case(%s, %s)"
    (march_list (fun (name, deps) -> Printf.sprintf "(%s, %s)" (march_string name) (march_list march_string deps)) g.adj)
    (march_list march_string g.targets)

let march_option = function None -> "None" | Some s -> "Some(" ^ march_string s ^ ")"

let march_entry (e : Resolver_lockfile.entry) =
  Printf.sprintf "{ name: %s, version: %s, source: %s, commit: %s, hash: %s, checksum: %s }" (march_string e.name) (march_option e.version)
    (march_string e.source) (march_option e.commit) (march_string e.hash) (march_option e.checksum)

let rows_call rows =
  Printf.sprintf "    rows_case(%s)"
    (march_list (fun (n, v, l) -> Printf.sprintf "FlRow(%s, %s, %s)" (march_string n) (march_option v) (march_option l)) rows)

let driver =
  {|mod ForgeMarchPort do
  needs IO.Console
  needs IO.FileRead
  needs IO.FileWrite
  needs IO.Process
  needs IO.Clock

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

  fn esc(s : String) : String do
    let a = string_replace_all(s, "\\", "\\\\")
    let b = string_replace_all(a, "\n", "\\n")
    let c = string_replace_all(b, "\t", "\\t")
    string_replace_all(c, "\r", "\\r")
  end

  @[no_warn_recursion]
  fn show_value(v : ForgeToml.FtValue) : String do
    match v do
      FtStr(s) -> "S(" ++ esc(s) ++ ")"
      FtBool(b) -> if b do "B(true)" else "B(false)" end
      FtTable(t) -> "{" ++ string_join(List.map(t, fn p -> match p do (k, x) -> esc(k) ++ " = " ++ show_value(x) end), ", ") ++ "}"
      FtArray(a) -> "[" ++ string_join(List.map(a, fn x -> show_value(x)), ", ") ++ "]"
    end
  end

  fn pairs_out(pairs : List((String, ForgeToml.FtValue, Int))) : Unit do
    match pairs do
      Nil -> ()
      Cons((k, v, l), rest) ->
        out("  " ++ esc(k) ++ " at " ++ int_to_string(l) ++ " = " ++ show_value(v))
        pairs_out(rest)
    end
  end

  fn sections_out(secs : List(ForgeToml.FtSection)) : Unit do
    match secs do
      Nil -> ()
      Cons(FtSection(name, line, pairs), rest) ->
        out("[" ++ esc(name) ++ "] at " ++ int_to_string(line))
        pairs_out(pairs)
        sections_out(rest)
    end
  end

  fn opt(o : Option(String)) : String do
    match o do
      Some(v) -> "some(" ++ esc(v) ++ ")"
      None -> "none"
    end
  end

  fn opt_int(o : Option(Int)) : String do
    match o do
      Some(n) -> int_to_string(n)
      None -> "none"
    end
  end

  fn strs(xs : List(String)) : String do
    "[" ++ string_join(List.map(xs, fn x -> esc(x)), "|") ++ "]"
  end

  fn show_source(d : ForgeProject.FpDep) : String do
    match d do
      FpRegistry(v) -> "registry(" ++ esc(v) ++ ")"
      FpGitTag(url, tag) -> "tag(" ++ esc(url) ++ "," ++ esc(tag) ++ ")"
      FpGitBranch(url, branch) -> "branch(" ++ esc(url) ++ "," ++ esc(branch) ++ ")"
      FpGitRev(url, rev) -> "rev(" ++ esc(url) ++ "," ++ esc(rev) ++ ")"
      FpPath(p) -> "path(" ++ esc(p) ++ ")"
    end
  end

  fn show_deps(ds : List((String, ForgeProject.FpDep))) : String do
    string_join(List.map(ds, fn d -> match d do (name, src) -> esc(name) ++ "=" ++ show_source(src) end), " ")
  end

  fn show_pairs(ps : List((String, String))) : String do
    string_join(List.map(ps, fn p -> match p do (k, v) -> esc(k) ++ "=" ++ esc(v) end), " ")
  end

  fn show_ffi(f : ForgeProject.FpFfi) : String do
    let os = match f.os do
      Some(o) -> o
      None -> "none"
    end
    "{os " ++ os ++ " deps " ++ strs(f.dependencies) ++ " sources " ++ strs(f.sources) ++ " inputs " ++ strs(f.inputs) ++ " link "
    ++ strs(f.link) ++ "}"
  end

  fn show_hot(h : Option(ForgeProject.FpHot)) : String do
    match h do
      None -> "none"
      Some(x) ->
        "socket [" ++ esc(x.hr_socket) ++ "] host [" ++ esc(x.hr_ssh_host) ++ "] key " ++ opt(x.hr_public_key) ++ " health "
        ++ opt(x.hr_health_check_url) ++ " strategy [" ++ esc(x.hr_strategy) ++ "] target " ++ opt(x.hr_target) ++ " prefix "
        ++ opt(x.hr_module_prefix) ++ " compact " ++ opt_int(x.hr_compact_after) ++ " envs "
        ++ string_join(List.map(x.hr_envs, fn e ->
             "{" ++ esc(e.env_name) ++ "," ++ esc(e.env_ssh_host) ++ "," ++ esc(e.env_socket) ++ "," ++ opt(e.env_public_key) ++ "}"), " ")
    end
  end

  fn show_entry(t : (String, ForgeProject.FpEntry)) : String do
    match t do
      (name, e) ->
        let grant = match e.grant do
          Some(g) -> strs(g)
          None -> "none"
        end
        esc(name) ++ "@" ++ int_to_string(e.grant_line) ++ "=" ++ show_source(e.source) ++ ":" ++ grant
    end
  end

  fn show_granted(p : ForgeProject.FpProject, name : String) : String do
    match ForgeProject.grant_of(p, name) do
      Some((g, line)) -> esc(name) ++ ":" ++ strs(g) ++ "@" ++ int_to_string(line)
      None -> esc(name) ++ ":none"
    end
  end

  fn project_out(p : ForgeProject.FpProject) : Unit do
    let license = match p.license do
      Some(l) -> "license(" ++ esc(l) ++ ")"
      None -> "no license"
    end
    out("project " ++ esc(p.name) ++ " " ++ esc(p.version) ++ " " ++ license ++ ": " ++ show_deps(p.deps) ++ ".")
    out("  fields: kind " ++ p.kind ++ " desc [" ++ esc(p.description) ++ "] author [" ++ esc(p.author) ++ "] entry " ++ opt(p.entrypoint)
        ++ " js " ++ opt(p.js_entrypoint) ++ " march " ++ opt(p.march_req) ++ " repo " ++ opt(p.repository) ++ " home " ++ opt(p.homepage)
        ++ " pin " ++ yes(p.pin_main) ++ " rlimit " ++ opt_int(p.refine_rlimit))
    out("  dev: " ++ show_deps(p.dev_deps))
    out("  dev-only: " ++ show_deps(p.dev_only_deps))
    out("  test: " ++ show_deps(p.test_deps))
    out("  patches: " ++ show_deps(p.patches))
    out("  archive-deps: " ++ show_deps(p.archive_deps))
    out("  tasks: " ++ show_pairs(p.archive_tasks))
    out("  pre: " ++ show_pairs(p.preprocessors))
    out("  js: " ++ show_pairs(p.js_deps))
    out("  ffi: " ++ string_join(List.map(p.ffi, fn f -> show_ffi(f)), " "))
    out("  rust: " ++ show_pairs(p.ffi_rust))
    out("  hot: " ++ show_hot(p.hot_reload))
    out("  no_alloc: " ++ strs(p.contracts_no_alloc))
    out("  entries: " ++ string_join(List.map(p.dep_entries, fn t -> show_entry(t)), " "))
    out("  grants: " ++ string_join(List.map(p.dep_entries, fn t -> match t do (n, _) -> show_granted(p, n) end), " "))
    out("  conflict: " ++ opt(ForgeProject.grant_conflict(p)))
  end

  fn cache_case(home : String, coords : List((String, String)), offline : Bool, strict : Bool, names : List(String)) : Unit do
    match names do
      Nil -> ()
      Cons(name, rest) ->
        let world = { home: Some(home), offline: offline, warned: Nil, check_deps: false, topology_checked: false, client: ForgeProject.FpNoClient, registry: "", quiet: false, swap: None }
        out("cache [" ++ show_pairs(coords) ++ "] offline " ++ yes(offline) ++ " strict " ++ yes(strict) ++ " " ++ name ++ ": "
            ++ opt(ForgeProject.cache_dir(world, coords, strict, name)))
        cache_case(home, coords, offline, strict, rest)
    end
  end

  fn entry_shown(dir : String, js : Bool) : String do
    match ForgeProject.load_from_dir(dir) do
      (_, _, Err(_)) -> "no project"
      (_, _, Ok(p)) ->
        match ForgeProject.entry(p, js) do
          Ok(f) -> "ok " ++ esc(f)
          Err(e) -> "error " ++ esc(e)
        end
    end
  end

  fn entry_case(dir : String, name : String) : Unit do
    out("entry " ++ name ++ ": " ++ entry_shown(dir, false) ++ " / js " ++ entry_shown(dir, true))
  end

  fn lines_out(lines : List(String)) : Unit do
    match lines do
      Nil -> ()
      Cons(l, rest) ->
        out(l)
        lines_out(rest)
    end
  end

  fn manifest_case(text : String) : Unit do
    out("== manifest")
    match ForgeToml.parse(text) do
      Err((line, msg)) -> out("toml error " ++ int_to_string(line) ++ ": " ++ esc(msg))
      Ok(secs) -> sections_out(secs)
    end
    lines_out(List.map(ForgeProject.warnings(text), fn w -> "warns: " ++ esc(w)))
    match ForgeProject.of_text("/r", text) do
      Err(m) -> out("project error: " ++ esc(m))
      Ok(p) -> project_out(p)
    end
  end

  fn rows_case(rows : List(ForgeCmdLicenses.FlRow)) : Unit do
    let sorted = ForgeCmdLicenses.sorted(rows)
    out("== rows " ++ int_to_string(List.length(rows)))
    out("order: " ++ string_join(List.map(sorted, fn r -> match r do FlRow(n, _, _) -> esc(n) end), " "))
    out("table: " ++ esc(ForgeCmdLicenses.format(sorted, false)))
    out("json: " ++ esc(ForgeCmdLicenses.format(sorted, true)))
    out("missing: " ++ yes(ForgeCmdLicenses.any_missing(rows)))
  end

  fn yes(b : Bool) : String do
    if b do "true" else "false" end
  end

  fn path_case(p : String) : Unit do
    out("path [" ++ p ++ "]: dirname [" ++ ForgeProject.dirname(p) ++ "] basename [" ++ ForgeProject.basename(p) ++ "] concat ["
        ++ ForgeProject.concat(p, "x") ++ "] relative " ++ yes(ForgeProject.is_relative(p)))
  end

  fn int_case(s : String) : Unit do
    let shown = match ForgeText.int_of_string(s) do
      Some(n) -> int_to_string(n)
      None -> "none"
    end
    out("int [" ++ esc(s) ++ "]: " ++ shown)
  end

  fn opt_strs(o : Option(List(String))) : String do
    match o do
      Some(xs) -> strs(xs)
      None -> "none"
    end
  end

  fn at_loc(l : ForgeTopology.TpLoc) : String do esc(l.file) ++ ":" ++ int_to_string(l.line) end

  fn show_place(p : Option(ForgeTopology.TpPlace)) : String do
    match p do
      Some(q) -> opt(q.label) ++ "/" ++ opt_int(q.count)
      None -> "none"
    end
  end

  fn show_role(r : ForgeTopology.TpRole) : String do
    "  role " ++ esc(r.name) ++ " " ++ esc(r.proto) ++ " " ++ esc(r.role) ++ " body " ++ opt(r.body) ++ " actor " ++ opt(r.actor_name) ++ " capacity " ++ opt_int(r.capacity)
      ++ " place " ++ show_place(r.place) ++ " set " ++ yes(r.set) ++ " at " ++ at_loc(r.loc)
  end

  fn show_host(h : ForgeTopology.TpHost) : String do esc(h.host) ++ strs(h.labels) end

  fn show_key(k : (String, ForgeTopology.TpLoc)) : String do esc(Tuple.first(k)) ++ "@" ++ at_loc(Tuple.second(k)) end

  fn show_pool(p : ForgeTopology.TpPool) : String do
    "  pool " ++ esc(p.name) ++ " start " ++ opt(p.start) ++ " serves " ++ strs(p.serves) ++ " " ++ yes(p.serves_all) ++ " initiates " ++ opt_strs(p.initiates) ++ " caps " ++ opt_strs(p.caps)
      ++ " isolate " ++ yes(p.isolate) ++ " public [" ++ string_join(List.map(p.public, fn n -> int_to_string(n)), "|") ++ "] main " ++ opt(p.main) ++ " replicas " ++ opt_int(p.replicas)
      ++ " hosts [" ++ string_join(List.map(p.hosts, fn h -> show_host(h)), "|") ++ "] at " ++ at_loc(p.loc) ++ " keys [" ++ string_join(List.map(p.keys, fn k -> show_key(k)), "|") ++ "]"
  end

  fn show_ends(t : ForgeTopology.TpTopology) : String do
    let drain = match t.drain do
      Some(d) -> opt_int(d.soft_ms) ++ "/" ++ opt_int(d.hard_ms)
      None -> "none"
    end
    let backend = match t.backend do
      Some(b) -> opt(b.kind) ++ "/" ++ opt_int(b.port)
      None -> "none"
    end
    let control = match t.control do
      Some(c) -> esc(c.candidates) ++ "/" ++ int_to_string(c.port)
      None -> "none"
    end
    "  drain " ++ drain ++ " backend " ++ backend ++ " control " ++ control ++ " sources " ++ strs(t.sources)
  end

  fn topology_case(files : List((String, String))) : Unit do
    out("topology [" ++ string_join(List.map(files, fn f -> esc(Tuple.first(f)) ++ "=" ++ esc(Tuple.second(f))), "|") ++ "]")
    match ForgeTopology.of_strings(files) do
      Err(ds) -> List.each(ds, fn d -> out("  wrong " ++ esc(ForgeTopology.render(d))))
      Ok(t) ->
        List.each(t.roles, fn r -> out(show_role(r)))
        List.each(t.pools, fn p -> out(show_pool(p)))
        out(show_ends(t))
    end
  end

  fn sign(c : Int) : String do
    if c < 0 do "<" else if c > 0 do ">" else "=" end end
  end

  fn parsed(texts : List(String)) : List(ForgeVersion.FvVersion) do
    List.filter_map(texts, fn s ->
      match ForgeVersion.parse(s) do
        Ok(v) -> Some(v)
        Err(_) -> None
      end)
  end

  fn version_case(s : String, others : List(ForgeVersion.FvVersion)) : Unit do
    match ForgeVersion.parse(s) do
      Err(e) -> out("version [" ++ esc(s) ++ "]: error " ++ esc(e))
      Ok(v) ->
        out("version [" ++ esc(s) ++ "]: " ++ ForgeVersion.to_string(v)
            ++ " patch " ++ ForgeVersion.to_string(ForgeVersion.bump(FvPatch, v))
            ++ " minor " ++ ForgeVersion.to_string(ForgeVersion.bump(FvMinor, v))
            ++ " major " ++ ForgeVersion.to_string(ForgeVersion.bump(FvMajor, v)))
        out("order [" ++ esc(s) ++ "]: " ++ string_join(List.map(others, fn w -> sign(ForgeVersion.order(v, w))), ""))
    end
  end

  fn versions_case(texts : List(String)) : Unit do
    let others = parsed(texts)
    each_version(texts, others)
  end

  fn each_version(texts : List(String), others : List(ForgeVersion.FvVersion)) : Unit do
    match texts do
      Nil -> ()
      Cons(s, rest) ->
        version_case(s, others)
        each_version(rest, others)
    end
  end

  fn bits(c : ForgeConstraint.FcConstraint, versions : List(ForgeVersion.FvVersion)) : String do
    string_join(List.map(versions, fn v -> if ForgeConstraint.satisfies(v, c) do "1" else "0" end), "")
  end

  fn constraint_case(s : String, versions : List(ForgeVersion.FvVersion)) : Unit do
    match ForgeConstraint.parse(s) do
      Err(e) -> out("constraint [" ++ esc(s) ++ "]: error " ++ esc(e))
      Ok(c) ->
        out("constraint [" ++ esc(s) ++ "]: " ++ ForgeConstraint.to_string(c))
        out("selects [" ++ esc(s) ++ "]: " ++ bits(c, versions))
    end
  end

  fn each_constraint(texts : List(String), versions : List(ForgeVersion.FvVersion)) : Unit do
    match texts do
      Nil -> ()
      Cons(s, rest) ->
        constraint_case(s, versions)
        each_constraint(rest, versions)
    end
  end

  fn constraints_case(texts : List(String), version_texts : List(String)) : Unit do
    each_constraint(texts, parsed(version_texts))
  end

  fn show_opt(o : Option(String)) : String do
    match o do
      Some(v) -> "some " ++ esc(v)
      None -> "none"
    end
  end

  fn tag_case(s : String) : Unit do
    out("tag [" ++ esc(s) ++ "]: " ++ yes(ForgeToolchain.valid_tag(s)) ++ " quoted " ++ esc(ForgeText.shell_quoted(s)))
  end

  fn pin_case(text : String) : Unit do
    let pin = match ForgeToolchain.pin_of_text(text) do
      Ok(p) -> p
      Err(_) -> None
    end
    out("pin [" ++ esc(text) ++ "]: " ++ show_opt(pin))
  end

  fn march_req_case(resolved : String, req : String) : Unit do
    let shown = match ForgeToolchain.check_constraint(resolved, req) do
      Ok(_) -> "ok"
      Err(e) -> "error " ++ esc(e)
    end
    out("march [" ++ esc(resolved) ++ "] [" ++ esc(req) ++ "]: " ++ shown)
  end

  fn drift_case(locked : Option(String), resolved : Option(String)) : Unit do
    out("drift [" ++ show_opt(locked) ++ "] [" ++ show_opt(resolved) ++ "]: " ++ show_opt(ForgeToolchain.toolchain_drift(locked, resolved)))
  end

  fn entries_out(entries : List(ForgeLockfile.FkEntry)) : Unit do
    match entries do
      Nil -> ()
      Cons(e, rest) ->
        out("  entry [" ++ esc(e.name) ++ "] version " ++ show_opt(e.version) ++ " source [" ++ esc(e.source) ++ "] commit "
            ++ show_opt(e.commit) ++ " hash [" ++ esc(e.hash) ++ "] checksum " ++ show_opt(e.checksum))
        entries_out(rest)
    end
  end

  fn lock_case(text : String, tomls : List(String)) : Unit do
    out("== lock")
    match ForgeLockfile.of_text(text) do
      (entries, mhash) ->
        entries_out(entries)
        out("  manifest " ++ show_opt(mhash) ++ " format " ++ int_to_string(ForgeLockfile.format_version(text)) ++ " toolchain "
            ++ show_opt(ForgeLockfile.toolchain(text)) ++ " drifted "
            ++ string_join(List.map(tomls, fn t -> yes(ForgeLockfile.has_drifted(Some(text), t))), " "))
        let coords = List.sort_by(ForgeProject.dep_coords(entries), fn (a, b) ->
          match (a, b) do ((n, _), (m, _)) -> ForgeText.order(n, m) < 0 end)
        out("  coords: " ++ show_pairs(coords))
    end
  end

  fn hash_case(text : String) : Unit do
    let h = ForgeLockfile.compute_manifest_hash(text)
    let lock = ForgeLockfile.to_text(Nil, h, None)
    out("hash: " ++ h ++ " drifted " ++ yes(ForgeLockfile.has_drifted(Some(lock), text)) ++ " "
        ++ yes(ForgeLockfile.has_drifted(Some(lock), text ++ " ")))
  end

  fn written_case(entries : List(ForgeLockfile.FkEntry), manifest_hash : String, toolchain : Option(String)) : Unit do
    out("written: " ++ esc(ForgeLockfile.to_text(entries, manifest_hash, toolchain)))
  end

  fn scaffold_kinds(name : String, kinds : List(String)) : Unit do
    match kinds do
      Nil -> ()
      Cons(k, rest) ->
        out("toml " ++ k ++ ": " ++ esc(ForgeScaffold.forge_toml(name, k)))
        out("source " ++ k ++ ": " ++ esc(ForgeScaffold.lib_source(name, k)))
        scaffold_kinds(name, rest)
    end
  end

  fn scaffold_case(name : String) : Unit do
    out("pascal [" ++ esc(name) ++ "]: " ++ esc(ForgeScaffold.snake_to_pascal(name)) ++ " readme " ++ esc(ForgeScaffold.readme(name)))
    out("test: " ++ esc(ForgeScaffold.test_source(name)))
    scaffold_kinds(name, ["app", "lib", "tool"])
  end

  fn scaffold_fixed() : Unit do
    out("editorconfig: " ++ esc(ForgeScaffold.editorconfig()))
    out("gitignore: " ++ esc(ForgeScaffold.gitignore()))
    out("lint: " ++ esc(ForgeScaffold.march_lint_toml()))
  end

  fn resolve_case(cur : String, spec : String) : Unit do
    let shown = match ForgeCmdVersion.resolve_new(cur, spec) do
      Ok(v) -> "ok " ++ esc(v)
      Err(e) -> "error " ++ esc(e)
    end
    out("resolve [" ++ esc(cur) ++ "] [" ++ esc(spec) ++ "]: " ++ shown)
  end

  fn rewrite_case(text : String, versions : List(String)) : Unit do
    match versions do
      Nil -> ()
      Cons(v, rest) ->
        out("rewrite [" ++ esc(v) ++ "]: " ++ esc(ForgeCmdVersion.rewrite_version_line(text, v)))
        rewrite_case(text, rest)
    end
  end

  fn md5_case(t : String) : Unit do
    out("md5 [" ++ esc(t) ++ "]: " ++ md5(t))
  end

  fn test_file_case(n : String) : Unit do
    out("testfile [" ++ esc(n) ++ "]: " ++ yes(ForgeBuildPaths.is_test_file(n)))
  end

  fn env_text_case(e : String) : Unit do
    out("grantsfile [" ++ esc(e) ++ "]: " ++ opt(ForgeBuildPaths.dep_grants_file_of_env(e)))
  end

  fn bp_grants(world : ForgeProject.FpWorld, root : String, scope : List((String, ForgeProject.FpDep)), paths : List(String), p : ForgeProject.FpProject) : String do
    match ForgeBuildPaths.dep_grants_text(world, root, scope, paths, p) do
      (Ok(None), _) -> "none"
      (Ok(Some(text)), _) -> "some " ++ esc(text)
      (Err(m), _) -> "error " ++ esc(m)
    end
  end

  fn bp_file(env : String) : Option(String) do
    match ForgeBuildPaths.dep_grants_file_of_env(env) do
      None -> None
      Some(file) ->
        match File.read(file) do
          Ok(Ok(text)) -> Some(text)
          _ -> Some("<unreadable>")
        end
    end
  end

  fn bp_release(world : ForgeProject.FpWorld, home : String, root : String, name : String, p : ForgeProject.FpProject, release : Bool) : Unit do
    let tag = "bp " ++ name ++ " release " ++ yes(release)
    let scope = ForgeBuildPaths.build_scope(release, p)
    let paths = match ForgeBuildPaths.lib_paths(world, release, p) do (ps, _) -> ps end
    let other = match ForgeBuildPaths.lib_paths(world, !release, p) do (ps, _) -> ps end
    let closure = match ForgeBuildPaths.collect_transitive_deps(world, ForgeBuildPaths.coords_of(root), root, scope) do (c, _) -> c end
    out(tag ++ " paths: " ++ strs(paths))
    out(tag ++ " closure: " ++ strs(List.map(closure, fn e -> match e do ForgeBuildPaths.FbDep(r, n, d) -> r ++ " " ++ n ++ " " ++ show_source(d) end)))
    out(tag ++ " grants: " ++ bp_grants(world, root, scope, paths, p))
    out(tag ++ " grants, the other path: " ++ bp_grants(world, root, scope, other, p))
    let march_home = Some(ForgeProject.concat(home, ".march"))
    match ForgeBuildPaths.lib_path_env(world, march_home, root, release, true, p) do
      (Ok(env), _) -> out(tag ++ " env: ok " ++ esc(env) ++ " file " ++ opt(bp_file(env)))
      (Err(m), _) -> out(tag ++ " env: error " ++ esc(m))
    end
    match ForgeBuildPaths.lib_path_env(world, march_home, root, release, false, p) do
      (Ok(env), _) -> out(tag ++ " env, no grants: " ++ esc(env))
      (Err(m), _) -> out(tag ++ " env, no grants: error " ++ esc(m))
    end
    match ForgeBuildPaths.lib_path_env(world, Some(ForgeProject.concat(ForgeProject.dirname(home), "no-march-home")), root, release, false, p) do
      (Ok(env), _) -> out(tag ++ " env, no toolchain: " ++ esc(env))
      (Err(m), _) -> out(tag ++ " env, no toolchain: error " ++ esc(m))
    end
  end

  fn bp_case(home : String, root : String, name : String) : Unit do
    let world = { home: Some(home), offline: false, warned: Nil, check_deps: false, topology_checked: false, client: ForgeProject.FpNoClient, registry: "", quiet: false, swap: None }
    match ForgeProject.load_from_dir(root) do
      (_, _, Err(_)) -> out("bp " ++ name ++ ": no project")
      (_, _, Ok(p)) ->
        out("bp " ++ name ++ " files: " ++ strs(ForgeBuildPaths.find_march_files(ForgeProject.concat(root, "lib"))))
        bp_release(world, home, root, name, p, false)
        bp_release(world, home, root, name, p, true)
    end
  end

  fn diag_case(t : String) : Unit do
    match ForgeCheck.count_diagnostics(t) do
      (e, w) -> out("diag [" ++ esc(t) ++ "]: " ++ int_to_string(e) ++ " " ++ int_to_string(w) ++ " [" ++ esc(ForgeCheck.strip_ansi(t)) ++ "]")
    end
  end

  fn summary_case(ms : Int, e : Int, w : Int) : Unit do
    out("summary " ++ int_to_string(ms) ++ " " ++ int_to_string(e) ++ " " ++ int_to_string(w) ++ ": [" ++ ForgeCheck.summary(ms, e, w) ++ "]")
  end

  fn libdirs_case(e : String) : Unit do
    out("libdirs [" ++ esc(e) ++ "]: " ++ strs(ForgeCheck.lib_dirs_of_env(e)))
  end

  fn key_release(world : ForgeProject.FpWorld, home : String, root : String, name : String, p : ForgeProject.FpProject, files : List(String), release : Bool) : Unit do
    let tag = "key " ++ name ++ " release " ++ yes(release)
    let march_home = ForgeProject.concat(home, ".march")
    match ForgeBuildPaths.lib_path_env(world, Some(march_home), root, release, true, p) do
      (Err(_), _) -> out(tag ++ ": no prefix")
      (Ok(env), _) ->
        out(tag ++ ": " ++ ForgeCheck.cache_key(false, env, "cid", files) ++ " " ++ ForgeCheck.cache_key(true, env, "other", List.reverse(files))
            ++ " sources " ++ strs(List.flat_map(ForgeCheck.lib_dirs_of_env(env), fn d -> ForgeCheck.lib_dir_sources(d))))
        out(tag ++ ": compiler " ++ ForgeCheck.compiler_identity(env, ForgeToolchain.global_version(march_home), Authority.must(Process.env("MARCH_STDLIB"))))
    end
  end

  fn key_case(home : String, root : String, name : String) : Unit do
    let world = { home: Some(home), offline: false, warned: Nil, check_deps: false, topology_checked: false, client: ForgeProject.FpNoClient, registry: "", quiet: false, swap: None }
    match ForgeProject.load_from_dir(root) do
      (_, _, Err(_)) -> out("key " ++ name ++ ": no project")
      (_, _, Ok(p)) ->
        let files = ForgeBuildPaths.find_march_files(ForgeProject.concat(root, "lib"))
        key_release(world, home, root, name, p, files, false)
        key_release(world, home, root, name, p, files, true)
    end
  end

  fn flags_case(o : ForgeCmdBuild.FbOptions, pin : Bool, hot : Option((String, String))) : Unit do
    let f = ForgeCmdBuild.compile_flags(o, pin, hot)
    out("flags: [" ++ esc(f) ++ "] ext [" ++ ForgeCmdBuild.output_ext(o.target) ++ "] browser " ++ yes(ForgeCmdBuild.is_browser_target(o.target))
        ++ " command [" ++ esc(ForgeCmdBuild.compile_command("P='q' ", "/o ut/a", f, "it's.march")) ++ "]")
  end

  fn replace_case(t : String, a : String, b : String) : Unit do
    out("replace: [" ++ esc(ForgeCmdBuild.replace_all(t, a, b)) ++ "]")
  end

  fn bench_case(rows : List((String, Int, Bool))) : Unit do
    let results = List.map(rows, fn r ->
      match r do
        (file, ns, ok) -> ForgeCmdBench.FbResult(ForgeCmdBench.bench_name(file), ns, ok)
      end)
    out("bench: [" ++ esc(ForgeCmdBench.report(results, false)) ++ "] [" ++ esc(ForgeCmdBench.report(results, true)) ++ "]")
  end

  fn island_case(t : String) : Unit do
    out("island: " ++ opt(ForgeCmdBuild.island_name(t)))
  end

  fn interp_case(p : String, d : String, f : String, a : Option(List(String)), e : String) : Unit do
    out("interp: " ++ esc(ForgeCmdRun.interp_command(p, d, f, a, e)))
  end

  fn offline_case(v : String) : Unit do
    out("offline [" ++ esc(v) ++ "]: " ++ yes(ForgeProject.offline_value(v)))
  end

|}

(* The calls go into functions of 40, so no one function is huge. *)
let rec chunks n = function
  | [] -> []
  | xs ->
    let rec take k acc = function
      | x :: rest when k > 0 -> take (k - 1) (x :: acc) rest
      | rest -> (List.rev acc, rest)
    in
    let chunk, rest = take n [] xs in
    chunk :: chunks n rest

let calls =
  List.map call graphs
  @ List.map (fun t -> Printf.sprintf "    manifest_case(%s)" (march_string t)) all_manifests
  @ List.map rows_call row_sets
  @ List.map (fun p -> Printf.sprintf "    path_case(%s)" (march_string p)) paths
  @ List.map (fun s -> Printf.sprintf "    int_case(%s)" (march_string s)) int_texts
  @ List.map (fun fs -> Printf.sprintf "    topology_case(%s)" (march_list (fun (f, t) -> Printf.sprintf "(%s, %s)" (march_string f) (march_string t)) fs)) topology_files
  @ [ Printf.sprintf "    versions_case(%s)" (march_list march_string version_texts) ]
  @ List.concat_map (fun cur -> List.map (fun spec -> Printf.sprintf "    resolve_case(%s, %s)" (march_string cur) (march_string spec)) bump_specs) bump_currents
  @ List.map (fun t -> Printf.sprintf "    rewrite_case(%s, %s)" (march_string t) (march_list march_string rewrite_versions)) rewrite_texts
  @ [ Printf.sprintf "    constraints_case(%s, %s)" (march_list march_string constraint_texts) (march_list march_string version_texts) ]
  @ List.map (fun s -> Printf.sprintf "    tag_case(%s)" (march_string s)) tag_texts
  @ List.map (fun s -> Printf.sprintf "    pin_case(%s)" (march_string s)) pin_texts
  @ List.concat_map (fun r -> List.map (fun q -> Printf.sprintf "    march_req_case(%s, %s)" (march_string r) (march_string q)) march_reqs) resolved_tags
  @ List.map (fun (l, r) -> Printf.sprintf "    drift_case(%s, %s)" (march_option l) (march_option r)) drift_pairs
  @ List.map (fun t -> Printf.sprintf "    lock_case(%s, %s)" (march_string t) (march_list march_string drift_tomls)) lock_texts
  @ List.map (fun t -> Printf.sprintf "    hash_case(%s)" (march_string t)) manifests
  @ List.map (fun (es, h, tc) -> Printf.sprintf "    written_case(%s, %s, %s)" (march_list march_entry es) (march_string h) (march_option tc)) lock_sets
  @ (let home = Filename.concat (Lazy.force fixture) "home" in
     List.concat_map
       (fun coords ->
         List.map
           (fun (offline, strict) ->
             Printf.sprintf "    cache_case(%s, %s, %b, %b, %s)" (march_string home)
               (march_list (fun (n, c) -> Printf.sprintf "(%s, %s)" (march_string n) (march_string c)) coords)
               offline strict (march_list march_string cache_names))
           [ (false, false); (false, true); (true, false); (true, true) ])
       coord_tables)
  @ List.map
      (fun name -> Printf.sprintf "    entry_case(%s, %s)" (march_string (Filename.concat (Lazy.force fixture) ("ent/" ^ name))) (march_string name))
      entry_projects
  @ List.map (fun n -> Printf.sprintf "    scaffold_case(%s)" (march_string n)) new_names
  @ [ "    scaffold_fixed()" ]
  @ List.map (fun v -> Printf.sprintf "    offline_case(%s)" (march_string v)) offline_values
  @ List.map (fun t -> Printf.sprintf "    md5_case(%s)" (march_string t)) md5_texts
  @ List.map (fun n -> Printf.sprintf "    test_file_case(%s)" (march_string n)) test_file_names
  @ List.map (fun e -> Printf.sprintf "    env_text_case(%s)" (march_string e)) env_texts
  @ (let t = Lazy.force bp_fixture in
     List.map (fun name -> Printf.sprintf "    bp_case(%s, %s, %s)" (march_string (Filename.concat t "home")) (march_string (Filename.concat t name)) (march_string name)) bp_projects)
  @ List.map (fun t -> Printf.sprintf "    diag_case(%s)" (march_string t)) diag_texts
  @ List.map (fun (ms, e, w) -> Printf.sprintf "    summary_case(%d, %d, %d)" ms e w) summary_cases
  @ List.map (fun e -> Printf.sprintf "    libdirs_case(%s)" (march_string e)) libdir_texts
  @ (let t = Lazy.force bp_fixture in
     List.map (fun name -> Printf.sprintf "    key_case(%s, %s, %s)" (march_string (Filename.concat t "home")) (march_string (Filename.concat t name)) (march_string name)) bp_projects)
  @ List.map
      (fun (p, d, f, a, e) ->
        Printf.sprintf "    interp_case(%s, %s, %s, %s, %s)" (march_string p) (march_string d) (march_string f)
          (match a with None -> "None" | Some xs -> "Some(" ^ march_list march_string xs ^ ")")
          (march_string e))
      interp_cases
  @ List.map
      (fun (target, release, dump, pin, pmap, int_check, hcr, flags) ->
        Printf.sprintf "    flags_case({ release: %b, hot_reload: false, dump_phases: %b, target: %s, suffix: \"\", flags: %s, after: \"\", protocols: None, frozen: false, started: 0, pmap_threshold: %s, js_int_check: %s, overlay: None, pools: None }, %b, %s)" release dump
          (march_option target) (march_string flags) (march_option pmap) (march_option int_check) pin
          (match hcr with None -> "None" | Some (a, b) -> Printf.sprintf "Some((%s, %s))" (march_string a) (march_string b)))
      flag_cases
  @ List.map (fun (t, a, b) -> Printf.sprintf "    replace_case(%s, %s, %s)" (march_string t) (march_string a) (march_string b)) replace_cases
  @ List.map (fun t -> Printf.sprintf "    island_case(%s)" (march_string t)) island_texts
  @ List.map (fun rows -> Printf.sprintf "    bench_case(%s)" (march_list (fun (f, ns, ok) -> Printf.sprintf "(%s, %d, %b)" (march_string f) ns ok) rows)) bench_reports

let program =
  let parts = chunks 40 calls in
  let part i body = Printf.sprintf "  fn part_%d() : Unit do\n%s\n    ()\n  end\n" i (String.concat "\n" body) in
  driver
  ^ String.concat "\n" (List.mapi part parts)
  ^ "\n  fn main() do\n"
  ^ String.concat "\n" (List.mapi (fun i _ -> Printf.sprintf "    part_%d()" i) parts)
  ^ "\n    out(\"== end\")\n  end\nend\n"

let expected_all () =
  List.concat_map expected graphs
  @ List.concat_map expected_manifest all_manifests
  @ List.concat_map expected_rows row_sets
  @ List.map expected_path paths @ List.map expected_int int_texts @ List.concat_map expected_topology topology_files @ List.concat_map expected_version version_texts
  @ List.concat_map (fun cur -> List.map (expected_resolve cur) bump_specs) bump_currents
  @ List.concat_map expected_rewrite rewrite_texts
  @ List.concat_map expected_constraint constraint_texts @ List.map expected_tag tag_texts @ List.map expected_pin pin_texts
  @ List.concat_map (fun r -> List.map (expected_march_req r) march_reqs) resolved_tags
  @ List.map expected_drift drift_pairs @ List.concat_map expected_lock lock_texts @ List.map expected_hash manifests
  @ List.map expected_written lock_sets @ expected_cache () @ List.map expected_entry entry_projects
  @ List.concat_map expected_scaffold new_names @ expected_scaffold_fixed
  @ List.map expected_offline offline_values
  @ List.map expected_md5 md5_texts @ List.map expected_test_file test_file_names @ List.map expected_env_text env_texts
  @ List.concat_map expected_bp bp_projects
  @ List.map expected_diag diag_texts @ List.map expected_summary summary_cases @ List.map expected_libdirs libdir_texts
  @ List.concat_map expected_key bp_projects @ List.map expected_interp interp_cases
  @ List.map expected_flags flag_cases @ List.map expected_replace replace_cases @ List.map expected_island island_texts @ List.map expected_bench bench_reports @ [ "== end" ]

let read file = In_channel.with_open_bin file In_channel.input_all

let sh dir fmt = Printf.ksprintf (fun cmd -> Sys.command (Printf.sprintf "cd %s && %s" (Filename.quote dir) cmd)) fmt

(* Compile [source] to [dir]/[name]; the path of the binary. *)
let compile ~name source =
  let dir = Lazy.force work in
  let log = Filename.concat dir (name ^ ".compile.txt") in
  let status =
    sh dir "%s --compile -o %s %s > %s 2>&1" (Filename.quote (resolve "MARCH_TEST_BIN")) name (Filename.quote source)
      (Filename.quote log)
  in
  if status <> 0 then Alcotest.failf "%s did not compile:\n%s" source (read log);
  Filename.concat dir name

(* The March program under test.  The dune rule names the one it has built,
   which is also the one a release ships; without it, compile the sources in
   MARCH_TEST_FORGE_MARCH_DIR (to try a change to them). *)
let forge_march_program () =
  match Sys.getenv_opt "MARCH_TEST_FORGE_MARCH_BIN" with
  | Some path when path <> "" -> resolve "MARCH_TEST_FORGE_MARCH_BIN"
  | _ -> compile ~name:"forge-march" (Filename.concat (resolve "MARCH_TEST_FORGE_MARCH_DIR") "forge.march")

let run_march () =
  let dir = Lazy.force work in
  let file name = Filename.concat dir name in
  write (file "forge_march_port.march") program;
  let bin = compile ~name:"port_bin" (file "forge_march_port.march") in
  let status = sh dir "%s > out.txt 2> err.txt" (Filename.quote bin) in
  if status <> 0 then Alcotest.failf "the March driver exited with %d:\n%s" status (read (file "err.txt"));
  String.split_on_char '\n' (String.trim (read (file "out.txt")))

let test_port_agrees () =
  let want = expected_all () in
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

(* ── The version solver ───────────────────────────────────────────────── *)

(* Package graphs made at random from a fixed seed, given to both solvers as
   lines of a file: `v NAME VERSION [DEP CONSTRAINT]...` for one version,
   `r NAME CONSTRAINT` for a requirement of the project, `p NAME [VERSION]`
   for a pinned package, `end` after each graph; the fields split by tabs.
   Small numbers, so that requirements meet: some graphs solve, some
   have no version left and some contradict a choice already made. *)
type solver_case = {
  releases : (string * string * (string * string) list) list;
  roots : (string * string) list;
  pinned : (string * string option) list;
}

let solver_cases =
  let st = Random.State.make [| 20261230 |] in
  let int n = Random.State.int st n in
  let one xs = List.nth xs (int (List.length xs)) in
  let some_of n f = List.init (int n) (fun _ -> f ()) in
  let version () =
    Printf.sprintf "%d.%d.%d%s" (int 3) (int 4) (int 3) (match int 8 with 0 -> "-rc." ^ string_of_int (int 3) | 1 -> "-beta" | _ -> "")
  in
  let requirement () =
    let v = version () in
    match int 12 with
    | 0 | 1 -> "~> " ^ v
    | 2 | 3 -> Printf.sprintf "~> %d.%d" (int 3) (int 4)
    | 4 -> "< " ^ v
    | 5 -> "<= " ^ v
    | 6 -> "> " ^ v
    | 7 -> v
    | 8 -> Printf.sprintf ">= 0.%d, < 2.%d" (int 4) (int 4)
    | _ -> Printf.sprintf ">= 0.%d" (int 4)
  in
  let graph _ =
    (* Names that differ in case, length and bytes that are not letters. *)
    let names = List.filteri (fun i _ -> i < 2 + int 9) [ "a"; "b"; "json"; "Json"; "json2"; "http-core"; "http_core"; "z"; "caf\xc3\xa9"; "aa" ] in
    let requirements n = some_of n (fun () -> (one names, requirement ())) in
    { releases = List.concat_map (fun n -> some_of 16 (fun () -> (n, version (), if int 2 = 0 then requirements 4 else []))) names;
      roots = (one names, requirement ()) :: requirements 4;
      pinned = (if int 4 = 0 then some_of 3 (fun () -> (one names, if int 2 = 0 then None else Some (version ()))) else []) }
  in
  { releases = []; roots = []; pinned = [] } :: List.init 4000 graph

let solver_text c =
  let row xs = String.concat "\t" xs ^ "\n" in
  String.concat ""
    (List.map (fun (n, v, deps) -> row ("v" :: n :: v :: List.concat_map (fun (d, c) -> [ d; c ]) deps)) c.releases
     @ List.map (fun (n, c) -> row [ "r"; n; c ]) c.roots
     @ List.map (fun (n, v) -> row ("p" :: n :: Option.to_list v)) c.pinned
     @ [ "end\n" ])

let expected_solution c =
  let constr s = Result.get_ok (Resolver_constraint.parse s) and version s = Result.get_ok (Resolver_version.parse s) in
  let deps = List.map (fun (n, s) -> (n, constr s)) in
  let index = Resolver_registry.create () in
  List.iter (fun (name, v, ds) -> Resolver_registry.add_version index { Resolver_registry.name; version = version v; deps = deps ds }) c.releases;
  match Resolver_pubgrub.solve index ~root_deps:(deps c.roots) ~overrides:(List.map (fun (n, v) -> (n, Option.map version v)) c.pinned) with
  | Ok chosen -> "chosen: " ^ String.concat " " (List.map (fun (n, v) -> n ^ "=" ^ Resolver_version.to_string v) chosen)
  | Error e -> Printf.sprintf "error: %S" (Resolver_pubgrub.format_error e)

let solver_driver =
  {|mod SolverPort do
  needs IO.Console, IO.FileRead

  type Case = { index : ForgeSolver.FsIndex, roots : List((String, ForgeConstraint.FcConstraint)), pinned : List((String, Option(ForgeVersion.FvVersion))) }

  fn none() : Case do { index: ForgeSolver.empty(), roots: Nil, pinned: Nil } end

  fn deps(fields : List(String)) : List((String, ForgeConstraint.FcConstraint)) do
    match fields do
      Cons(n, Cons(c, rest)) -> match ForgeConstraint.parse(c) do
        Ok(k) -> Cons((n, k), deps(rest))
        Err(e) -> panic(e)
      end
      _ -> Nil
    end
  end

  fn version(s : String) : ForgeVersion.FvVersion do
    match ForgeVersion.parse(s) do
      Ok(v) -> v
      Err(e) -> panic(e)
    end
  end

  fn shown(p : (String, ForgeVersion.FvVersion)) : String do
    match p do (n, v) -> n ++ "=" ++ ForgeVersion.to_string(v) end
  end

  fn answer(c : Case) : String do
    match ForgeSolver.solve(c.index, List.reverse(c.roots), List.reverse(c.pinned)) do
      Ok(chosen) -> "chosen: " ++ string_join(List.map(chosen, shown), " ")
      Err(e) -> "error: " ++ ForgeText.quoted(ForgeSolver.error_text(e))
    end
  end

  fn go(lines : List(String), c : Case, acc : List(String)) : List(String) do
    match lines do
      Nil -> List.reverse(acc)
      Cons(l, rest) ->
        match ForgeText.split_on(l, 9) do
          Cons("v", Cons(n, Cons(v, ds))) -> go(rest, { c with index: ForgeSolver.add(c.index, n, { version: version(v), deps: deps(ds) }) }, acc)
          Cons("r", Cons(n, Cons(k, _))) -> go(rest, { c with roots: List.append(deps([n, k]), c.roots) }, acc)
          Cons("p", Cons(n, Cons(v, _))) -> go(rest, { c with pinned: Cons((n, Some(version(v))), c.pinned) }, acc)
          Cons("p", Cons(n, _)) -> go(rest, { c with pinned: Cons((n, None), c.pinned) }, acc)
          Cons("end", _) -> go(rest, none(), Cons(answer(c), acc))
          _ -> go(rest, c, acc)
        end
    end
  end

  fn main() do
    match File.read("solver_cases.txt") do
      Ok(Ok(text)) -> println(string_join(go(ForgeText.split_on(text, 10), none(), Nil), "\n"))
      _ -> panic("no solver_cases.txt")
    end
  end
end
|}

let test_solver_agrees () =
  let want = List.map expected_solution solver_cases in
  let has sub l = Str.string_match (Str.regexp (".*" ^ Str.quote sub)) l 0 in
  List.iter
    (fun (what, sub, at_least) ->
      let n = List.length (List.filter (has sub) want) in
      if n < at_least then Alcotest.failf "only %d graphs %s, expected at least %d" n what at_least)
    [ ("with a solution", "chosen: ", 800); ("with no version", "NO VERSIONS FOUND", 800); ("that contradict", "DEPENDENCY CONFLICT", 200);
      ("with several requirements on one package", ", ", 400); ("that choose a pre-release", "-rc.", 100) ];
  let dir = Lazy.force work in
  write (Filename.concat dir "solver_cases.txt") (String.concat "" (List.map solver_text solver_cases));
  write (Filename.concat dir "solver_port.march") solver_driver;
  let bin = compile ~name:"solver_bin" (Filename.concat dir "solver_port.march") in
  if sh dir "%s > solver_out.txt 2>&1" (Filename.quote bin) <> 0 then
    Alcotest.failf "the March solver stopped:\n%s" (read (Filename.concat dir "solver_out.txt"));
  let got = String.split_on_char '\n' (String.trim (read (Filename.concat dir "solver_out.txt"))) in
  Alcotest.(check int) "answers" (List.length want) (List.length got);
  List.iteri
    (fun i (c, (w, g)) ->
      if not (String.equal w g) then Alcotest.failf "graph %d:\n%s\n  OCaml: %s\n  March: %s" i (solver_text c) w g)
    (List.combine solver_cases (List.combine want got))

(* The transcript must be worth comparing: graphs with cycles, with several
   paths to one package, with unreachable targets, and with trees that mark a
   repeated package. *)
let test_transcript_has_content () =
  let want = expected_all () in
  let starts prefix l = String.length l >= String.length prefix && String.sub l 0 (String.length prefix) = prefix in
  let has sub l =
    let n = String.length sub and m = String.length l in
    let rec go i = i + n <= m && (String.sub l i n = sub || go (i + 1)) in
    go 0
  in
  let count p = List.length (List.filter p want) in
  (match List.find_opt (fun l -> starts "bp " l && (has "/lib/loop" l || has "/a/up" l)) want with
   | Some l -> Alcotest.failf "a build path went round a link that loops: %s" l
   | None -> ());
  List.iter
    (fun (what, n, at_least) -> if n < at_least then Alcotest.failf "only %d %s, expected at least %d" n what at_least)
    [ ("graphs", count (starts "== graph"), 40);
      ("graphs with a cycle", count (fun l -> starts "cyclic: p" l), 10);
      ("targets with two or more paths", count (fun l -> starts "why " l && List.length (String.split_on_char ' ' l) >= 4), 20);
      ("targets with no path", count (fun l -> starts "explain " l && has ": none" l), 20);
      ("targets with a proof", count (fun l -> starts "explain " l && has ": proved" l), 60);
      ("trees that mark a repeat", count (fun l -> starts "tree: " l && has "(*)" l), 10);
      ("build paths that follow a link", count (fun l -> starts "bp main release" l && has "/main/lib/linked/sub" l), 2);
      ("grant files", count (fun l -> starts "bp " l && has " env: ok " l && has " file some(# Dependency grants" l), 6);
      ("grants no one gives", count (fun l -> starts "bp " l && has " grants: none" l), 20);
      ("grants that are refused", count (fun l -> starts "bp " l && has " grants: error " l), 10);
      ("grants refused for a library root off the path", count (fun l -> starts "bp " l && has "is not on the MARCH_LIB_PATH this command uses" l), 3);
      ("nested grants", count (fun l -> starts "bp " l && has "\\tq\\t" l), 4);
      ("prefixes with a toolchain", count (fun l -> starts "bp " l && has "env: ok PATH='" l), 20);
      ("prefixes with no toolchain", count (fun l -> starts "bp pinned" l && has "env: ok MARCH_LIB_PATH=" l), 2);
      ("prefixes with no March home", count (fun l -> starts "bp " l && has "env, no toolchain: MARCH_" l), 40);
      ("a locked version that is not there", count (fun l -> starts "bp main release" l && has "/solo/1/lib" l && not (has "inner2" l)), 4);
      ("prefixes with a refine limit", count (fun l -> starts "bp " l && has "MARCH_REFINE_RLIMIT=5000 " l), 4);
      ("digests", count (starts "md5 ["), 12);
      ("interpreter command lines", count (starts "interp: "), 90);
      ("compile flags", count (starts "flags: "), 150);
      ("islands", count (fun l -> starts "island: some(" l), 6);
      ("cache keys", count (fun l -> starts "key " l && has " sources [" l), 30);
      ("cache keys over a spans file", count (fun l -> starts "key main" l && has "x.march.spans" l && not (has ".dot.march" l)), 2);
      ("compilers found under a prefix", count (fun l -> starts "key " l && has ": compiler " l), 30);
      ("prefixes whose compiler is behind a link", count (fun l -> starts "bp pinlink" l && has "env: ok PATH='" l && has "/versions/linked/bin'" l), 2);
      ("outputs with errors and warnings", count (fun l -> starts "diag [" l && not (has "]: 0 0 [" l)), 8);
      ("outputs with colour removed", count (fun l -> starts "diag [" l && has "\027[" l), 5);
      ("manifests", count (starts "== manifest"), 450);
      ("manifests the reader rejects", count (starts "toml error "), 100);
      ("manifests the reader accepts", count (starts "[] at 0"), 150);
      ("manifests rejected after reading", count (fun l -> starts "project error: " l && not (has "forge.toml:" l) || has "grant" l || has "[ffi]" l), 30);
      ("projects with a path dependency", count (fun l -> starts "project " l && has "=path(" l), 20);
      ("accepted rlimit values", count (fun l -> starts "  fields: " l && not (has " rlimit none" l)), 8);
      ("projects with a version of their own", count (fun l -> starts "project " l && not (starts "project error" l) && not (has " 0.1.0 " l)), 5);
      ("projects with a license", count (fun l -> starts "project " l && has " license(" l), 5);
      ("sets of rows", count (starts "== rows "), 40);
      ("sets of rows with a license missing", count (fun l -> l = "missing: true"), 10);
      ("sets of rows with every license there", count (fun l -> l = "missing: false"), 3);
      ("tables with a name longer than its column", count (fun l -> starts "table: " l && has "more-than-twenty-four-chars-long " l), 5);
      ("JSON with a control character escaped", count (fun l -> starts "json: " l && has "\\\\u00" l), 5);
      ("JSON with a letter that is not ASCII, as it is", count (fun l -> starts "json: " l && has "\195\169" l), 5);
      ("warnings for an unknown key", count (starts "warns: "), 40);
      ("projects with a git dependency", count (fun l -> starts "project " l && (has "=tag(" l || has "=branch(" l || has "=rev(" l)), 8);
      ("projects with dev or test dependencies", count (fun l -> (starts "  dev: " l || starts "  test: " l || starts "  dev-only: " l) && has "=" l), 10);
      ("projects with a grant", count (fun l -> starts "  grants: " l && has ":[" l), 10);
      ("projects with a grant conflict", count (fun l -> starts "  conflict: some" l), 3);
      ("projects with hot-reload", count (fun l -> starts "  hot: socket" l), 8);
      ("projects with ffi", count (fun l -> starts "  ffi: {" l), 8);
      ("projects with a patch", count (fun l -> starts "  patches: " l && has "=" l), 3);
      ("lockfiles with a coordinate", count (fun l -> starts "  coords: " l && has "=" l), 20);
      ("cache lookups that find a directory", count (fun l -> starts "cache [" l && has ": some(" l), 30);
      ("cache lookups that find none", count (fun l -> starts "cache [" l && has ": none" l), 30);
      ("entry files found", count (fun l -> starts "entry " l && has "ok " l), 6);
      ("entry files missing", count (fun l -> starts "entry " l && has "error " l), 4);
      ("integers read", count (fun l -> starts "int [" l && not (has ": none" l)), 40);
      ("negative integers read", count (fun l -> starts "int [" l && has "]: -" l), 12);
      ("texts that are not integers", count (fun l -> starts "int [" l && has ": none" l), 30);
      ("versions read", count (fun l -> starts "version [" l && not (has "]: error" l)), 35);
      ("texts that are not versions", count (fun l -> starts "version [" l && has "]: error" l), 15);
      ("bumps resolved", count (fun l -> starts "resolve [" l && has "]: ok " l), 20);
      ("bumps refused", count (fun l -> starts "resolve [" l && has "]: error " l), 20);
      ("constraints read", count (fun l -> starts "constraint [" l && not (has "]: error" l)), 30);
      ("texts that are not constraints", count (fun l -> starts "constraint [" l && has "]: error" l), 15);
      ("constraints that select some versions and not others", count (fun l -> starts "selects [" l && has "10" l && has "01" l), 20);
      ("lockfiles", count (fun l -> l = "== lock"), 150);
      ("lockfile entries", count (starts "  entry ["), 150);
      ("lockfiles with a manifest hash", count (fun l -> starts "  manifest some" l), 80);
      ("lockfiles with a toolchain", count (fun l -> starts "  manifest " l && has " toolchain some" l), 30);
      ("lockfiles in format 1", count (fun l -> starts "  manifest " l && has " format 1 " l), 10);
      ("manifests that have not drifted", count (fun l -> starts "hash: sha256:" l && has " drifted false true" l), 60);
      ("`march` requirements refused", count (fun l -> starts "march [" l && has "]: error" l), 10);
      ("manifests with the version rewritten", count (fun l -> starts "rewrite [9.9.9]" l && has "version = \"9.9.9\"" l), 8) ]

(* ── The two forge programs on the same projects ──────────────────────── *)

(* A home directory with installed dependencies, and projects that use them:
   a version directory, a flat install, two versions (so no one is picked), a
   lone file where a version should be, a manifest the reader rejects, one
   rejected after reading, a package that is not installed, path dependencies
   both relative and absolute, and cycles. *)
let make_world t =
  let mk rel text =
    let file = Filename.concat t rel in
    ignore (sh t "mkdir -p %s" (Filename.quote (Filename.dirname file)));
    write file text
  in
  let deps = "home/.march/cas/deps/" in
  mk (deps ^ "alpha/1.2.0/forge.toml")
    "[package]\nname = \"alpha\"\nlicence = \"MIT\"\nversion = \"1.2.0\"\n[deps]\nbeta = \"1\"\ngamma = { path = \"../../gamma_src\" }\n";
  mk (deps ^ "gamma_src/forge.toml") "[package]\nname = \"gamma\"\nlicense = \"  \"\n";
  mk (deps ^ "beta/forge.toml")
    "[package]\nname = \"beta\"\nversion = \"10.20.30-rc.1\"\nlicense = \" Apache-2.0 \"\n[deps]\nalpha = \"1\"\ndelta = \"3\"\n";
  mk (deps ^ "delta/lib/delta.march") "mod Delta do end\n";
  (* A flat install is its own directory even when lib/ is all it holds. *)
  mk (deps ^ "libonly/lib/forge.toml") "[package]\nname = \"inner\"\n[deps]\nhidden = \"1\"\n";
  mk (deps ^ "multi/1.0/forge.toml") "[package]\nname = \"multi\"\n[deps]\nhidden = \"1\"\n";
  mk (deps ^ "multi/2.0/forge.toml") "[package]\nname = \"multi\"\n[deps]\nhidden = \"1\"\n";
  mk (deps ^ "filecoord/a_file") "not a directory\n";
  mk (deps ^ "broken/forge.toml") "[package\nname = \"broken\"\n[deps]\nhidden = \"1\"\n";
  mk (deps ^ "badtype/9/forge.toml") "[package]\nname = \"badtype\"\ntype = \"weird\"\noops = 1\n[deps]\nhidden = \"1\"\n";
  mk "proj/forge.toml"
    (Printf.sprintf
       "[package]\nname = \"app\"\nversion = \"0.1.0\"\ncolour = \"red\"\n\n[deps]\nalpha = \"1.0\"\nbeta = { git = \"https://example.com/beta\" }\n\
        local = { path = \"../local\" }\nmulti = \"1\"\nfilecoord = \"1\"\nbroken = \"1\"\nbadtype = \"1\"\nmissing = \"1\"\nlibonly = \"1\"\n\n\
        [deps.far]\npath = \"%s\"\n[deps.far2]\npath = \"%s\"\nbranhc = \"x\"\n"
       (Filename.concat t "far") (Filename.concat t "far"));
  mk "proj/sub/dir/keep" "";
  (* A package with two versions in the cache, of which forge.lock names one,
     with a dependency only that one has; and a version that is not there. *)
  mk (deps ^ "two/old1/forge.toml") "[package]\nname = \"two\"\nversion = \"1.0.0\"\nlicense = \"MIT\"\n";
  mk (deps ^ "two/new2/forge.toml") "[package]\nname = \"two\"\nversion = \"2.0.0\"\n[deps]\nmulti = \"2.0\"\n";
  mk "locked/forge.toml" "[package]\nname = \"locked\"\n[deps]\ntwo = { git = \"u\", tag = \"v2\" }\nalpha = \"9.9\"\nlocal = { path = \"../local\" }\n";
  mk "locked/forge.lock"
    "[manifest_hash]\nvalue = \"x\"\n\n[[package]]\nname = \"two\"\nsource = \"git:u\"\ncommit = \"new2\"\nhash = \"x\"\n\n[[package]]\nname = \"multi\"\nversion = \"2.0\"\nsource = \"registry:forge\"\nhash = \"x\"\n\n\
     [[package]]\nname = \"alpha\"\nversion = \"9.9\"\nsource = \"registry:forge\"\nhash = \"x\"\n";
  mk "local/forge.toml" "[package]\nname = \"local\"\nlicense = \"MIT OR \\\"x\\\" \\t caf\xc3\xa9\"\n[deps]\nalpha = \"1\"\napp = { path = \"../proj\" }\nsolo = \"1\"\n";
  (* Reached under two names, far and far2: its warning is printed once. *)
  mk "far/forge.toml" "[package]\nname = \"far\"\nhomepgae = \"x\"\n[deps]\nmissing = \"2\"\na-dependency-with-a-very-long-name = \"1\"\n";
  mk "plain/forge.toml" "[project]\nname = \"plain\"\n[deps]\nleaf = { path = \"leaf\" }\nother = { path = \"./leaf/../other\" }\n";
  mk "plain/leaf/forge.toml" "[package]\nname = \"leaf\"\nversion = \"0.3.0\"\nlicense = \"MIT\"\n";
  mk "plain/other/forge.toml" "[package]\nname = \"other\"\nlicense = \"BSD-2-Clause\"\n[deps]\nleaf = { path = \"../leaf\" }\n";
  mk "empty/keep" "";
  mk "badroot/forge.toml" "[package]\nname = \"badroot\"\npin_main = \"yes\"\nstray = 1\n";
  mk "brokenroot/forge.toml" "[package]\nname = \"x\"\n[deps]\na = { path = \n";
  mk "grantroot/forge.toml" "[package]\nname = \"x\"\n[deps]\na = { path = \"p\", grant = \"IO\" }\n"

(* dir, environment, arguments.  Every run has HOME: OCaml forge stops at
   startup without it ("HOME not set"), before it reads a command. *)
let invocations t =
  let home = "HOME=" ^ Filename.quote (Filename.concat t "home") in
  let whys =
    [ "alpha"; "beta"; "gamma"; "delta"; "local"; "far"; "missing"; "hidden"; "solo"; "app"; "nope"; "multi"; "badtype"; "libonly"; "far2" ]
  in
  [ ("proj", home, "tree"); ("proj", home, "tree --cycles"); ("proj/sub/dir", home, "tree");
    ("proj", home ^ " FORGE_OFFLINE=1", "tree"); ("proj", home ^ " FORGE_OFFLINE=off", "tree");
    ("proj", home ^ " FORGE_OFFLINE=1", "tree --cycles"); ("plain", home, "tree"); ("plain", home, "tree --cycles");
    ("plain", home, "why leaf"); ("plain", home, "why --explain nope"); ("local", home, "tree");
    ("local", home, "why --explain solo"); ("proj", home, "why --explain far"); ("proj", home, "why --explain nope");
    ("locked", home, "tree"); ("locked", home, "why multi"); ("locked", home, "why hidden"); ("locked", home, "why beta"); ("locked", home, "licenses"); ("locked", home, "licenses --json");
    ("locked", home ^ " FORGE_OFFLINE=1", "tree"); ("empty", home, "tree"); ("empty", home, "why x"); ("badroot", home, "tree"); ("badroot", home, "why --explain x");
    ("brokenroot", home, "tree --cycles"); ("grantroot", home, "why a");
    (* `forge licenses`.  In proj: a version and a license, a blank license, none, a manifest that is
       not there or is rejected, a package that depends back on the project, and names longer than
       the column.  In plain: every dependency has a license.  In plain/leaf: no dependencies. *)
    ("proj", home, "licenses"); ("proj", home, "licenses --json"); ("proj", home, "licenses --strict");
    ("proj", home, "licenses --json --strict"); ("proj/sub/dir", home, "licenses");
    ("proj", home ^ " FORGE_OFFLINE=1", "licenses"); ("proj", home ^ " FORGE_OFFLINE=1", "licenses --json --strict");
    ("plain", home, "licenses"); ("plain", home, "licenses --strict"); ("plain", home, "licenses --json --strict");
    ("plain/leaf", home, "licenses"); ("plain/leaf", home, "licenses --json --strict"); ("local", home, "licenses");
    ("local", home, "licenses --json"); ("far", home, "licenses --strict"); ("empty", home, "licenses");
    ("badroot", home, "licenses --json"); ("brokenroot", home, "licenses --strict"); ("grantroot", home, "licenses") ]
  @ List.map (fun n -> ("proj", home, "why " ^ n)) whys

(* Run a command line in [t]/[dir] with only [env] set: status, stdout, stderr. *)
let run_in t (dir, env, command) =
  let status =
    sh (Filename.concat t dir) "env -i PATH=/usr/bin:/bin %s %s > %s/out.txt 2> %s/err.txt" env command (Filename.quote t)
      (Filename.quote t)
  in
  (status, read (Filename.concat t "out.txt"), read (Filename.concat t "err.txt"))

(* ── `tree --cycles` and `why --explain`: recorded output ─────────────── *)

(* These two are Datalog queries, and only the March program answers them.
   What they must print was recorded while forge still had an OCaml version of
   both (the two printed the same, byte for byte, on every command below).
   The temporary directory is written `$T`.  After an intentional change:

     UPDATE_FORGE_MARCH=1 MARCH_TEST_FORGE_MARCH_GOLDEN=$PWD/forge/test/forge_march ... test_forge_march.exe -e

   then review `git diff forge/test/forge_march/`. *)
let is_datalog_command args =
  let words = String.split_on_char ' ' args in
  let before_dashes =
    let rec take = function [] -> [] | "--" :: _ -> [] | w :: rest -> w :: take rest in
    take words
  in
  List.mem "--cycles" before_dashes || List.mem "--explain" before_dashes

let golden_file () = Filename.concat (resolve "MARCH_TEST_FORGE_MARCH_GOLDEN") "datalog_commands.expected"
let updating = Sys.getenv_opt "UPDATE_FORGE_MARCH" = Some "1"

let replace_all ~sub ~by text =
  let n = String.length sub in
  let b = Buffer.create (String.length text) in
  let rec go i =
    if i + n > String.length text then Buffer.add_string b (String.sub text i (String.length text - i))
    else if String.sub text i n = sub then (Buffer.add_string b by; go (i + n))
    else (Buffer.add_char b text.[i]; go (i + 1))
  in
  go 0;
  Buffer.contents b

let golden_key t (dir, env, args) = Printf.sprintf "%s | %s | %s" dir (replace_all ~sub:t ~by:"$T" env) args

let golden_entry t inv (status, out, err) =
  let mask = replace_all ~sub:t ~by:"$T" in
  Printf.sprintf "== %s\nstatus: %d\n--- stdout\n%s--- stderr\n%s--- end\n" (golden_key t inv) status (mask out) (mask err)

(* The recorded entry for [inv], whole, or a message that it is missing. *)
let golden_lookup t inv =
  let text = read (golden_file ()) in
  let header = "== " ^ golden_key t inv ^ "\n" in
  let n = String.length header and m = String.length text in
  let rec find i = if i + n > m then None else if String.sub text i n = header && (i = 0 || text.[i - 1] = '\n') then Some i else find (i + 1) in
  match find 0 with
  | None -> Printf.sprintf "(nothing recorded for `%s`)" (golden_key t inv)
  | Some i ->
    let stop = "--- end\n" in
    let k = String.length stop in
    let rec upto j = if j + k > m then m else if String.sub text j k = stop then j + k else upto (j + 1) in
    String.sub text i (upto i - i)

let test_programs_agree () =
  let forge = resolve "MARCH_TEST_FORGE_BIN" in
  let march_forge = forge_march_program () in
  let t = Filename.temp_dir "forge_march_world" "" in
  make_world t;
  (* `off`: this is the OCaml code, not the March program forge would run. *)
  let run bin (dir, env, args) = run_in t (dir, "FORGE_MARCH_BIN=off " ^ env, Filename.quote bin ^ " " ^ args) in
  let seen_error = ref 0 and seen_lines = ref 0 in
  List.iter
    (fun ((dir, env, args) as inv) ->
      let got_status, got_out, got_err = run march_forge inv in
      let where = Printf.sprintf "in %s, `%s forge %s`" dir env args in
      if got_status <> 0 then incr seen_error;
      seen_lines := !seen_lines + List.length (String.split_on_char '\n' got_out);
      if is_datalog_command args then begin
        if not updating then
          Alcotest.(check string) (where ^ ": the recorded output") (golden_lookup t inv) (golden_entry t inv (got_status, got_out, got_err))
      end
      else begin
        let want_status, want_out, want_err = run forge inv in
        Alcotest.(check string) (where ^ ": what it prints") want_out got_out;
        Alcotest.(check int) (where ^ ": exit status") want_status got_status;
        Alcotest.(check string) (where ^ ": stderr") want_err got_err
      end)
    (invocations t);
  if !seen_error < 10 then Alcotest.failf "only %d failing commands were compared" !seen_error;
  if !seen_lines < 250 then Alcotest.failf "only %d lines of output were compared" !seen_lines;
  ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote t)))

(* ── `forge clean`: what is left on disk ──────────────────────────────── *)

(* `forge clean` removes things, so each run gets a fresh copy of a tree, at
   the same path for both forges (the path is in what `--all` prints).  A tree
   is a shell script run in an empty directory; the project is `p`. *)
let clean_base =
  "mkdir -p p/src/deep p/src/.march/build outside/real/sub && echo x > outside/real/sub/f && echo x > p/src/.march/build/f && \
   printf '[package]\\nname = \"p\"\\ncolour = 1\\n' > p/forge.toml"

let clean_trees =
  [ (* Build output, a cache, other things under .march, and every kind of name under .forge:
       the two forms that are removed, near misses, a directory and links with such a name. *)
    ( "full",
      "mkdir -p p/.march/build/x/y p/.march/cas/artifacts-v2 p/.march/other p/.forge/audit-cache p/.forge/dep-grants-dir \
       p/.forge/dep-grants.d.tmp && \
       touch p/.march/build/x/y/f p/.march/build/g p/.march/cas/artifacts-v2/a p/.march/other/o p/.march/top \
       p/.forge/dep-grants-abc p/.forge/dep-grants- p/.forge/dep-grants.1.tmp p/.forge/dep-grants.tmp p/.forge/dep-grants.keep \
       p/.forge/dep-grantsX p/.forge/dep-grantsX.tmp p/.forge/dep-grants_1.tmp p/.forge/xdep-grants-a p/.forge/dep-grants.tmp.bak p/.forge/dep-grants p/.forge/audit-cache/k \
       p/.forge/dep-grants-dir/f p/.forge/dep-grants.d.tmp/f && \
       ln -s no-such-target p/.forge/dep-grants-dangling && ln -s ../../outside/real p/.forge/dep-grants-link && \
       ln -s ../../../outside/real p/.march/build/link && chmod 444 p/.march/build/g" );
    ("bare", "true");
    ("march is a file", "echo f > p/.march");
    ("build and cas are files", "mkdir p/.march && echo f > p/.march/build && echo c > p/.march/cas");
    ("build is a link, cas a dangling one", "mkdir p/.march && ln -s ../../outside/real p/.march/build && ln -s no-such-target p/.march/cas");
    ("build is a dangling link, cas a link", "mkdir p/.march && ln -s no-such-target p/.march/build && ln -s ../../outside/real p/.march/cas");
    ("march is a link", "ln -s ../outside/real p/.march && mkdir outside/real/build outside/real/cas && touch outside/real/build/f");
    ("march is a dangling link", "ln -s no-such-target p/.march");
    ("forge is a file", "echo f > p/.forge && mkdir -p p/.march/build p/.march/cas");
    (* What cannot be removed (unless the test runs as root): rm says so, and the command goes on. *)
    ( "a directory that cannot be written",
      "mkdir -p p/.march/build/ro p/.march/cas/ro && touch p/.march/build/ro/f p/.march/cas/ro/f p/.march/build/g && \
       chmod 555 p/.march/build/ro p/.march/cas/ro" );
    ("a manifest that is rejected", "mkdir -p p/.march/build p/.forge && touch p/.forge/dep-grants-abc && echo '[package' > p/forge.toml");
    ("no manifest", "mkdir -p p/.march/build p/.forge && touch p/.forge/dep-grants-abc && rm p/forge.toml") ]

let clean_forms = [ "clean"; "clean --cas"; "clean --all"; "clean --cas --all" ]

(* Build [tree] afresh in [t]/c, run [command] in [dir] under it, and say what
   happened: status, stdout, stderr, and every directory, file and link left. *)
let listing = "find . -type d | sort; echo --; find . -type f | sort; echo --; find . -type l | sort"

(* Build a tree afresh in [t]/c with the script [setup], run [command] in
   [dir] under it, and say what happened: status, stdout, stderr, and what
   the script [inspect] prints afterwards. *)
let fresh_outcome t ~setup ~inspect ~dir ~env command =
  let c = Filename.concat t "c" in
  ignore (sh t "{ chmod -R u+w c; rm -rf c; } 2> /dev/null; mkdir c && mkdir -p home");
  if sh c "{ %s; } > ../setup.txt 2>&1" setup <> 0 then
    Alcotest.failf "could not build the tree: %s\n%s" setup (read (Filename.concat t "setup.txt"));
  let status, out, err = run_in t (Filename.concat "c" dir, "HOME=" ^ Filename.quote (Filename.concat t "home") ^ " " ^ env, command) in
  ignore (sh c "{ %s; } > ../left.txt 2>&1" inspect);
  (status, out, err, read (Filename.concat t "left.txt"))

let clean_outcome t tree = fresh_outcome t ~setup:(clean_base ^ " && " ^ tree) ~inspect:listing

let check_same_outcome where (s1, o1, e1, l1) (s2, o2, e2, l2) =
  Alcotest.(check string) (where ^ ": what it prints") o1 o2;
  Alcotest.(check int) (where ^ ": exit status") s1 s2;
  Alcotest.(check string) (where ^ ": stderr") e1 e2;
  Alcotest.(check string) (where ^ ": what is left on disk") l1 l2

(* The stores under ~/.march/cas that every project shares: `--cas` and `--all`
   empty them, and nothing else there goes. *)
let test_clean_stores () =
  let forge = Filename.quote (resolve "MARCH_TEST_FORGE_BIN") in
  let march_forge = Filename.quote (forge_march_program ()) in
  let t = Filename.temp_dir "forge_march_clean_stores" "" in
  let stores = "find ../home -type d | sort" in
  let run ~env command =
    fresh_outcome t ~dir:"p" ~env ~inspect:stores command
      ~setup:(clean_base ^ " && mkdir -p ../home/.march/cas/objects-v1/x ../home/.march/cas/tclayers-v1 \
                          ../home/.march/cas/tcmodules-v1 ../home/.march/cas/deps/a") in
  List.iter (fun form ->
      let ocaml = run ~env:"FORGE_MARCH_BIN=off" (forge ^ " " ^ form) in
      check_same_outcome ("the shared stores, `forge " ^ form ^ "`") ocaml (run ~env:"" (march_forge ^ " " ^ form));
      let (_, _, _, left) = ocaml in
      let there name = List.exists (fun l -> Filename.basename l = name) (String.split_on_char '\n' left) in
      let kept = form = "clean" in
      List.iter (fun s -> Alcotest.(check bool) (form ^ " leaves " ^ s) kept (there s))
        [ "objects-v1"; "tclayers-v1"; "tcmodules-v1" ];
      Alcotest.(check bool) (form ^ " leaves the dependencies") true (there "deps")) clean_forms

let test_clean_agrees () =
  let forge = Filename.quote (resolve "MARCH_TEST_FORGE_BIN") in
  let march_forge = Filename.quote (forge_march_program ()) in
  let t = Filename.temp_dir "forge_march_clean" "" in
  let removed = ref 0 and failed = ref 0 and outcomes = ref [] in
  let compare_on ?(program = true) (name, tree) ~dir form =
    let where = Printf.sprintf "tree `%s`, in %s, `forge %s`" name dir form in
    let untouched = clean_outcome t tree ~dir ~env:"" "true" in
    (* The OCaml code; the March program alone; and forge handing over to it. *)
    let ocaml = clean_outcome t tree ~dir ~env:"FORGE_MARCH_BIN=off" (forge ^ " " ^ form) in
    let handed = clean_outcome t tree ~dir ~env:("FORGE_MARCH_BIN=" ^ march_forge) (forge ^ " " ^ form) in
    if program then check_same_outcome (where ^ ", the program") ocaml (clean_outcome t tree ~dir ~env:"" (march_forge ^ " " ^ form));
    check_same_outcome (where ^ ", forge with the program") ocaml handed;
    let left (_, _, _, l) = l and status (s, _, _, _) = s in
    if left handed <> left untouched then incr removed;
    if status handed <> 0 then incr failed;
    if not (List.mem (left handed) !outcomes) then outcomes := left handed :: !outcomes
  in
  List.iter (fun tree -> List.iter (compare_on tree ~dir:"p") clean_forms) clean_trees;
  List.iter (compare_on (List.hd clean_trees) ~dir:"p/src/deep") clean_forms;
  (* Forms of the command line that only forge reads. *)
  List.iter (compare_on ~program:false (List.hd clean_trees) ~dir:"p") [ "clean --all --cas"; "--offline clean"; "clean --cas --cas"; "clean extra"; "clean --al" ];
  if !removed < 30 then Alcotest.failf "only %d runs removed anything" !removed;
  if !failed < 8 then Alcotest.failf "only %d failing runs were compared" !failed;
  if List.length !outcomes < 20 then Alcotest.failf "only %d different outcomes on disk" (List.length !outcomes);
  (* What forge passes on. *)
  let fake = Filename.concat t "fake" in
  write fake "#!/bin/sh\necho \"got: $*\"\nexit 7\n";
  ignore (sh t "chmod +x fake");
  List.iter
    (fun (args, passed) ->
      let status, out, _, _ = clean_outcome t "true" ~dir:"p" ~env:("FORGE_MARCH_BIN=" ^ Filename.quote fake) (forge ^ " " ^ args) in
      Alcotest.(check string) ("forge " ^ args ^ ": what the program is given") ("got: " ^ passed ^ "\n") out;
      Alcotest.(check int) ("forge " ^ args ^ ": the program's status") 7 status)
    [ ("clean", "clean"); ("clean --cas", "clean --cas"); ("clean --all --cas", "clean --cas --all") ];
  ignore (Sys.command (Printf.sprintf "chmod -R u+w %s; rm -rf %s" (Filename.quote t) (Filename.quote t)))

(* ── `forge format`: what it prints and what it writes ────────────────── *)

(* The project is `p`.  Its files: one that is formatted, some that are not
   (one of them executable and group-writable: the mode a rewrite gives it
   depends on the umask, the same way for both; one with comments, one under
   a linked directory), two that do not parse with the same code (the explain pointer
   is printed once), and files that are not March. *)
let format_base =
  "mkdir -p p/lib/sub p/test p/other outside/linked && printf '[package]\\nname = \"p\"\\nversion = \"0.1.0\"\\n' > p/forge.toml"

let format_tree_full =
  "printf 'mod A do\\nfn f(x) do x+1 end\\n  -- a comment\\n  fn g(x) do\\n      x |> f\\n  end\\nend\\n' > p/lib/a.march && chmod 775 p/lib/a.march && \
   printf 'mod B do\\n\\n  fn f() do\\n    1\\n  end\\n\\nend\\n' > p/lib/b.march && \
   printf 'mod C do\\n  fn f() do 1 +\\nend\\n' > p/lib/sub/c.march && \
   printf 'module E do\\n  fn f() do 2 end\\nend\\n' > p/lib/sub/e.march && \
   printf 'module E2 do\\n  fn f() do 2 end\\nend\\n' > p/lib/sub/e2.march && \
   printf 'mod T do\\n  test \"x\" do assert(true) end\\nend\\n' > p/test/t.march && \
   printf 'mod O do\\nfn f() do 1 end\\nend\\n' > p/other/o.march && \
   printf 'mod L do\\nfn f() do 1 end\\nend\\n' > outside/linked/l.march && ln -s ../../outside/linked p/lib/zlink && \
   echo notes > p/lib/notes.txt && echo x > p/lib/a.march.bak && echo x > p/lib/nomarch && mkdir p/lib/dir.march"

let format_trees =
  [ ("full", format_tree_full);
    ( "only files that parse",
      "printf 'mod A do\\nfn f(x) do x+1 end\\nend\\n' > p/lib/a.march && printf 'mod T do\\nfn g() do 1 end\\nend\\n' > p/test/t.march" );
    ("already formatted", "printf 'mod B do\\n\\n  fn f() do\\n    1\\n  end\\n\\nend\\n' > p/lib/b.march");
    ("no March files", "echo notes > p/lib/notes.txt");
    ("no lib or test", "rmdir p/lib/sub p/lib p/test");
    ("a manifest that is rejected", "echo '[package' > p/forge.toml && printf 'mod A do\\nfn f() do 1 end\\nend\\n' > p/lib/a.march");
    ("no manifest", "rm p/forge.toml && printf 'mod A do\\nfn f() do 1 end\\nend\\n' > p/lib/a.march") ]

(* Every file with its permissions and its text; the linked directory too. *)
let format_listing = "find . outside/linked -type f | sort | while read f; do stat -c '%a %n' \"$f\"; cat \"$f\"; done; find . -type l | sort"

let format_outcome t tree = fresh_outcome t ~setup:(format_base ^ " && " ^ tree) ~inspect:format_listing

let format_stdin_texts =
  [ "mod A do\nfn f(x) do x+1 end\n  -- c\nend\n"; "mod B do\n\n  fn f() do\n    1\n  end\n\nend\n"; "mod C do\n  fn f() do 1 +\nend\n"; "";
    "no newline at the end"; "mod D do\n  fn f() do \"caf\xc3\xa9 \\t\" end\nend" ]

let test_format_agrees () =
  let forge = Filename.quote (resolve "MARCH_TEST_FORGE_BIN") in
  let march_forge = Filename.quote (compile ~name:"forge-march" (Filename.concat (resolve "MARCH_TEST_FORGE_MARCH_DIR") "forge.march")) in
  let t = Filename.temp_dir "forge_march_format" "" in
  let wrote = ref 0 and failed = ref 0 in
  let compare_on ?(program = true) (name, tree) ~dir form =
    let where = Printf.sprintf "tree `%s`, in %s, `forge %s`" name dir form in
    let untouched = format_outcome t tree ~dir ~env:"" "true" in
    let ocaml = format_outcome t tree ~dir ~env:"FORGE_MARCH_BIN=off" (forge ^ " " ^ form) in
    let handed = format_outcome t tree ~dir ~env:("FORGE_MARCH_BIN=" ^ march_forge) (forge ^ " " ^ form) in
    if program then check_same_outcome (where ^ ", the program") ocaml (format_outcome t tree ~dir ~env:"" (march_forge ^ " " ^ form));
    check_same_outcome (where ^ ", forge with the program") ocaml handed;
    let left (_, _, _, l) = l and status (s, _, _, _) = s in
    if left handed <> left untouched then incr wrote;
    if status handed <> 0 then incr failed
  in
  List.iter (fun tree -> List.iter (compare_on tree ~dir:"p") [ "format"; "format --check" ]) format_trees;
  List.iter (compare_on (List.hd format_trees) ~dir:"p/lib/sub") [ "format"; "format --check" ];
  (* Formatting what is already formatted changes nothing. *)
  let twice = "sh -c \"" ^ forge ^ " format > /dev/null 2>&1; " ^ forge ^ " format\"" in
  check_same_outcome "format twice"
    (format_outcome t (snd (List.nth format_trees 1)) ~dir:"p" ~env:"FORGE_MARCH_BIN=off" twice)
    (format_outcome t (snd (List.nth format_trees 1)) ~dir:"p" ~env:("FORGE_MARCH_BIN=" ^ march_forge) twice);
  if !wrote < 3 then Alcotest.failf "only %d runs wrote a file" !wrote;
  if !failed < 8 then Alcotest.failf "only %d failing runs were compared" !failed;
  (* `--stdin`: forge reads the text and hands the program a file. *)
  List.iteri
    (fun i text ->
      write (Filename.concat t "stdin.txt") text;
      let run env = format_outcome t "true" ~dir:"p" ~env (forge ^ " format --stdin < ../../stdin.txt") in
      let ((_, out, _, _) as ocaml) = run "FORGE_MARCH_BIN=off" in
      check_same_outcome (Printf.sprintf "format --stdin, text %d" i) ocaml (run ("FORGE_MARCH_BIN=" ^ march_forge));
      if i = 0 && (out = text || out = "") then Alcotest.fail "format --stdin did not format the first text")
    format_stdin_texts;
  (* What forge passes on. *)
  let fake = Filename.concat t "fake" in
  write fake "#!/bin/sh\necho \"got: $1 $2\"\nexit 7\n";
  ignore (sh t "chmod +x fake");
  List.iter
    (fun (args, passed) ->
      let status, out, _, _ = format_outcome t "true" ~dir:"p" ~env:("FORGE_MARCH_BIN=" ^ Filename.quote fake) (forge ^ " " ^ args ^ " < /dev/null") in
      Alcotest.(check string) ("forge " ^ args ^ ": what the program is given") ("got: " ^ passed ^ "\n") out;
      Alcotest.(check int) ("forge " ^ args ^ ": the program's status") 7 status)
    [ ("format", "format "); ("format --check", "format --check"); ("format --stdin", "format --stdin-file"); ("format --check --stdin", "format --stdin-file") ];
  ignore (Sys.command (Printf.sprintf "chmod -R u+w %s; rm -rf %s" (Filename.quote t) (Filename.quote t)))

(* ── `forge version` and `forge init`: the manifest and the repository ── *)

(* The OCaml code, the March program alone ([program]), and forge handing
   over to it, each on a fresh copy of the tree. *)
let compare_fresh t ~forge ~march_forge ?(program = true) ~setup ~inspect ~dir ~env where form =
  let ocaml = fresh_outcome t ~setup ~inspect ~dir ~env:("FORGE_MARCH_BIN=off " ^ env) (forge ^ " " ^ form) in
  let handed = fresh_outcome t ~setup ~inspect ~dir ~env:("FORGE_MARCH_BIN=" ^ march_forge ^ " " ^ env) (forge ^ " " ^ form) in
  if program then
    check_same_outcome (where ^ ", the program") ocaml (fresh_outcome t ~setup ~inspect ~dir ~env (march_forge ^ " " ^ form));
  check_same_outcome (where ^ ", forge with the program") ocaml handed;
  handed

let git_env = "GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com GIT_CONFIG_NOSYSTEM=1"

(* A manifest for `p`, and a repository around it with one commit. *)
let version_manifest text = Printf.sprintf "mkdir -p p/sub && printf '%%s' %s > p/forge.toml && echo x > p/other" (Filename.quote text)
let version_repo = Printf.sprintf "(cd p && export %s && git init -q && git add . && git commit -q -m first)" git_env
let usual_manifest = "[package]\nname = \"p\"\nversion = \"1.2.3\"\ncolour = 1\n\n[deps]\na = { version = \"9\" }\n[deps.b]\nversion = \"8\"\n"

let version_trees =
  [ ("no repository", version_manifest usual_manifest);
    ("a clean repository", version_manifest usual_manifest ^ " && " ^ version_repo);
    ("a changed file", version_manifest usual_manifest ^ " && " ^ version_repo ^ " && echo y >> p/other");
    ("a staged change", version_manifest usual_manifest ^ " && " ^ version_repo ^ " && echo y >> p/other && git -C p add other");
    ("a file git does not know", version_manifest usual_manifest ^ " && " ^ version_repo ^ " && echo y > p/new");
    ( "the next tags are taken",
      version_manifest usual_manifest ^ " && " ^ version_repo ^ " && (cd p && export " ^ git_env
      ^ " && git tag -a v1.2.4 -m x && git tag -a v2.0.0 -m x)" );
    ("no version key", version_manifest "[package]\nname = \"p\"\n[deps]\na = { version = \"9\" }\n" ^ " && " ^ version_repo);
    ("a pre-release", version_manifest "[package]\nname = \"p\"\nversion = \"1.0.0-rc.1\"\n" ^ " && " ^ version_repo);
    ("a version that is not semver", version_manifest "[package]\nname = \"p\"\nversion = \"one\"\n" ^ " && " ^ version_repo);
    ( "indented, [project], a comment, a later version key",
      version_manifest "  [project]  \n\tname = 'p'\n\t version = '1.0'  # the version\nversion = \"2\"\n[package]\nversions = 1\n"
      ^ " && " ^ version_repo );
    ("a manifest that is rejected", version_manifest "[package\nversion = \"1.2.3\"\n" ^ " && " ^ version_repo);
    ("no manifest", "mkdir -p p/sub") ]

let version_forms =
  [ "version"; "version patch"; "version minor --tag"; "version major --tag"; "version 3.0.0"; "version v4.1 --tag"; "version nonsense";
    "version 1.2.3 --tag"; "version 1.0.0-beta.2+build --tag"; "version --tag" ]

let version_inspect =
  "cat p/forge.toml; echo --; git -C p log --format=%s; echo --; git -C p tag -l; echo --; git -C p status --porcelain"

let test_version_agrees () =
  let forge = Filename.quote (resolve "MARCH_TEST_FORGE_BIN") in
  let march_forge = Filename.quote (forge_march_program ()) in
  let t = Filename.temp_dir "forge_march_version" "" in
  let tagged = ref 0 and failed = ref 0 and rewritten = ref 0 in
  let compare_on ?program (name, setup) ~dir form =
    let where = Printf.sprintf "tree `%s`, in %s, `forge %s`" name dir form in
    let status, out, _, left = compare_fresh t ~forge ~march_forge ?program ~setup ~inspect:version_inspect ~dir ~env:git_env where form in
    let has needle text =
      let n = String.length needle and m = String.length text in
      let rec at i = i + n <= m && (String.sub text i n = needle || at (i + 1)) in
      at 0
    in
    if status <> 0 then incr failed;
    if has "committed + tagged" out then incr tagged;
    if has " -> " out && not (has "version = \"1.2.3\"" left) then incr rewritten
  in
  List.iter (fun tree -> List.iter (compare_on tree ~dir:"p") version_forms) version_trees;
  List.iter (compare_on (List.nth version_trees 1) ~dir:"p/sub") [ "version"; "version minor --tag" ];
  (* Forms of the command line that only forge reads. *)
  List.iter
    (compare_on ~program:false (List.nth version_trees 1) ~dir:"p")
    [ "version --tag patch"; "version -- patch"; "version -- -x"; "version patch minor"; "--offline version major"; "version --tag --tag 5.0.0" ];
  if !tagged < 15 then Alcotest.failf "only %d runs made a tag" !tagged;
  if !failed < 30 then Alcotest.failf "only %d failing runs were compared" !failed;
  if !rewritten < 30 then Alcotest.failf "only %d runs rewrote the manifest" !rewritten;
  (* What forge passes on. *)
  let fake = Filename.concat t "fake" in
  write fake "#!/bin/sh\necho \"got: $*\"\nexit 7\n";
  ignore (sh t "chmod +x fake");
  List.iter
    (fun (args, passed) ->
      let status, out, _, _ =
        fresh_outcome t ~setup:(snd (List.hd version_trees)) ~inspect:"true" ~dir:"p" ~env:("FORGE_MARCH_BIN=" ^ Filename.quote fake) (forge ^ " " ^ args)
      in
      Alcotest.(check string) ("forge " ^ args ^ ": what the program is given") ("got: " ^ passed ^ "\n") out;
      Alcotest.(check int) ("forge " ^ args ^ ": the program's status") 7 status)
    [ ("version", "version"); ("version --tag", "version --tag"); ("version patch", "version -- patch");
      ("version 1.0.0 --tag", "version --tag -- 1.0.0"); ("version -- -x", "version -- -x"); ("init", "init") ];
  ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote t)))

(* `forge init`: the directory's name goes into the manifest as it is.  In the
   last tree the two are compared through forge only: forge's front end
   loads the project around the directory before any command runs and
   prints its warnings, and the bare program has no front end. *)
let init_trees =
  [ ("an empty directory", "mkdir p", "p"); ("a name with a space", "mkdir 'my app'", "my app");
    ("a name with a quote", "mkdir 'we\"ird'", "we\"ird"); ("a manifest is there", "mkdir p && echo '[package]' > p/forge.toml", "p");
    ("forge.toml is a directory", "mkdir -p p/forge.toml", "p"); ("forge.toml is a dangling link", "mkdir p && ln -s elsewhere p/forge.toml", "p");
    ("inside another project", "mkdir -p p/in && printf '[package]\\nname = \"outer\"\\nbad = 1\\n' > p/forge.toml", "p/in") ]

let test_init_agrees () =
  let forge = Filename.quote (resolve "MARCH_TEST_FORGE_BIN") in
  let march_forge = Filename.quote (forge_march_program ()) in
  let t = Filename.temp_dir "forge_march_init" "" in
  let created = ref 0 in
  List.iter
    (fun (name, setup, dir) ->
      let inspect = listing ^ "; echo --; cat " ^ Filename.quote (Filename.concat dir "forge.toml") in
      let program = name <> "inside another project" in
      let _, out, _, _ =
        compare_fresh t ~forge ~march_forge ~program ~setup ~inspect ~dir ~env:"" (Printf.sprintf "tree `%s`, `forge init`" name) "init"
      in
      if out = "created forge.toml\n" then incr created;
      ignore (compare_fresh t ~forge ~march_forge ~program:false ~setup ~inspect ~dir ~env:"" (Printf.sprintf "tree `%s`, `forge init extra`" name) "init extra"))
    init_trees;
  if !created < 5 then Alcotest.failf "only %d runs created a manifest" !created;
  ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote t)))

(* ── `forge toolchain list`, `which`, `pin`, `uninstall` ──────────────── *)

(* A March home `mh` with three installed toolchains (one without a `march`
   in it), a file among them, and v1.2.0 active; and a project. *)
let toolchain_base =
  "mkdir -p mh/versions/v1.0.0/bin mh/versions/v1.2.0/bin mh/versions/nightly-20261201 proj/sub/deep && \
   touch mh/versions/v1.0.0/bin/march mh/versions/v1.2.0/bin/march mh/versions/a-file && ln -s versions/v1.2.0 mh/current"

let toolchain_trees =
  [ ("three installed, one active", toolchain_base);
    ("no March home", "mkdir -p proj/sub/deep");
    ("a pin", toolchain_base ^ " && echo v1.0.0 > proj/.march-version");
    ("a pin that is not installed", toolchain_base ^ " && echo v9.9.9 > proj/.march-version");
    ("a pin that is not a tag, a good one above", toolchain_base ^ " && printf 'bad/tag\\n' > proj/sub/.march-version && echo v1.0.0 > proj/.march-version");
    ( "an empty pin, one with blanks above",
      toolchain_base ^ " && : > proj/sub/deep/.march-version && printf '  v1.0.0 \\r\\nignored\\n' > proj/.march-version" );
    ("a pin whose first line is blank", toolchain_base ^ " && printf '\\nv1.0.0\\n' > proj/sub/deep/.march-version");
    ("the pin file is a directory", toolchain_base ^ " && mkdir proj/sub/deep/.march-version");
    ("the active link dangles", toolchain_base ^ " && rm mh/current && ln -s versions/gone mh/current");
    ("the active link is a file", toolchain_base ^ " && rm mh/current && echo v1.0.0 > mh/current");
    ("the active link is absolute and ends in a slash", toolchain_base ^ " && rm mh/current && ln -s \"$PWD/mh/versions/v1.0.0/\" mh/current");
    ( "names that sort by byte, and a link to a directory",
      toolchain_base ^ " && mkdir mh/versions/V2 mh/versions/_x mh/versions/10 mh/versions/9 && ln -s v1.0.0 mh/versions/linked && \
                        ln -s no-such-target mh/versions/dangling" );
    ("the home is ~/.march", "mkdir hm && " ^ toolchain_base ^ " && mv mh hm/.march") ]

let toolchain_forms =
  [ "toolchain which"; "toolchain list"; "toolchain pin v1.0.0"; "toolchain pin v7"; "toolchain pin bad/tag"; "toolchain pin ..";
    "toolchain uninstall v1.0.0"; "toolchain uninstall v1.2.0"; "toolchain uninstall v3"; "toolchain uninstall ../x";
    "toolchain uninstall nightly-20261201" ]

let toolchain_inspect =
  listing ^ "; echo --; cat proj/sub/deep/.march-version; echo --; readlink mh/current hm/.march/current"

let test_toolchain_agrees () =
  let forge = Filename.quote (resolve "MARCH_TEST_FORGE_BIN") in
  let march_forge = Filename.quote (forge_march_program ()) in
  let t = Filename.temp_dir "forge_march_toolchain" "" in
  let c = Filename.concat t "c" in
  let failed = ref 0 and removed = ref 0 and pinned = ref 0 and outputs = ref [] in
  let compare_on ?program (name, setup) form =
    let where = Printf.sprintf "tree `%s`, `forge %s`" name form in
    (* MARCH_HOME is empty for the last tree, so that forge goes to $HOME/.march. *)
    let env =
      if name = "the home is ~/.march" then "MARCH_HOME= HOME=" ^ Filename.quote (Filename.concat c "hm")
      else "MARCH_HOME=" ^ Filename.quote (Filename.concat c "mh")
    in
    let status, out, _, _ = compare_fresh t ~forge ~march_forge ?program ~setup ~inspect:toolchain_inspect ~dir:"proj/sub/deep" ~env where form in
    let starts prefix = String.length out >= String.length prefix && String.sub out 0 (String.length prefix) = prefix in
    if status <> 0 then incr failed;
    if starts "Removed March" then incr removed;
    if starts "Pinned March" then incr pinned;
    if not (List.mem out !outputs) then outputs := out :: !outputs
  in
  (* Not compared: writing a pin where `.march-version` is a directory.  OCaml forge stops there with
     an uncaught exception (status 125); the March program reports that the file cannot be written. *)
  let unwritable (name, _) form = name = "the pin file is a directory" && (form = "toolchain pin v1.0.0" || form = "toolchain pin v7") in
  List.iter (fun tree -> List.iter (fun form -> if not (unwritable tree form) then compare_on tree form) toolchain_forms) toolchain_trees;
  (* Forms of the command line that only forge reads. *)
  List.iter (compare_on ~program:false (List.hd toolchain_trees))
    [ "toolchain pin"; "toolchain which extra"; "toolchain pin -- -x"; "toolchain uninstall -- v1.0.0"; "toolchain"; "toolchain list extra";
      "--offline toolchain which" ];
  if !failed < 40 then Alcotest.failf "only %d failing runs were compared" !failed;
  if !removed < 15 then Alcotest.failf "only %d runs removed a toolchain" !removed;
  if !pinned < 20 then Alcotest.failf "only %d runs wrote a pin" !pinned;
  if List.length !outputs < 15 then Alcotest.failf "only %d different outputs" (List.length !outputs);
  (* What forge passes on. *)
  let fake = Filename.concat t "fake" in
  write fake "#!/bin/sh\necho \"got: $*\"\nexit 7\n";
  ignore (sh t "chmod +x fake");
  List.iter
    (fun (args, passed) ->
      let status, out, _, _ =
        fresh_outcome t ~setup:toolchain_base ~inspect:"true" ~dir:"proj" ~env:("FORGE_MARCH_BIN=" ^ Filename.quote fake) (forge ^ " " ^ args)
      in
      Alcotest.(check string) ("forge " ^ args ^ ": what the program is given") ("got: " ^ passed ^ "\n") out;
      Alcotest.(check int) ("forge " ^ args ^ ": the program's status") 7 status)
    [ ("toolchain list", "toolchain list"); ("toolchain which", "toolchain which"); ("toolchain pin v1", "toolchain pin -- v1");
      ("toolchain uninstall v1", "toolchain uninstall -- v1"); ("toolchain pin -- -x", "toolchain pin -- -x") ];
  ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote t)))

(* ── `forge new` ──────────────────────────────────────────────────────── *)

(* forge finds the syntax reference next to its stdlib and names it to the
   program, so the two are compared through forge, with MARCH_STDLIB set to a
   directory in the tree: `std` (no reference beside it) or `ref/std` (one). *)
let new_setup = "mkdir -p std ref/std taken sub && echo reference > ref/syntax_reference.md && touch afile"

let new_forms =
  [ "new proj"; "new my_lib --lib"; "new a_tool --tool"; "new both --lib --tool"; "new plain --app"; "new 'with space'"; "new missing/inner";
    "new sub/inner"; "new taken"; "new afile"; "new afile/x"; "new ."; "new -- -dash"; "new __odd__name_"; "new"; "new one two" ]

let test_new_agrees () =
  let forge = Filename.quote (resolve "MARCH_TEST_FORGE_BIN") in
  let march_forge = Filename.quote (forge_march_program ()) in
  let t = Filename.temp_dir "forge_march_new" "" in
  let c = Filename.concat t "c" in
  let created = ref 0 and failed = ref 0 and with_reference = ref 0 in
  let inspect =
    listing ^ "; echo --; for d in proj my_lib a_tool both plain 'with space' sub/inner -dash __odd__name_; do ls -ld \"./$d\" | cut -c1-10; \
               cat \"./$d/forge.toml\" \"./$d\"/lib/*.march \"./$d\"/test/*.march \"./$d/README.md\" \"./$d/syntax_reference.md\"; done 2>&1"
  in
  List.iter
    (fun std ->
      List.iter
        (fun form ->
          let where = Printf.sprintf "MARCH_STDLIB=%s, `forge %s`" std form in
          let env = git_env ^ " MARCH_STDLIB=" ^ Filename.quote (Filename.concat c std) in
          let status, out, _, left = compare_fresh t ~forge ~march_forge ~program:false ~setup:new_setup ~inspect ~dir:"." ~env where form in
          let has needle text =
            let n = String.length needle and m = String.length text in
            let rec at i = i + n <= m && (String.sub text i n = needle || at (i + 1)) in
            at 0
          in
          if status <> 0 then incr failed;
          if has "created " out then incr created;
          if has "/syntax_reference.md\n" left && has "\nreference\n" left then incr with_reference)
        new_forms)
    [ "std"; "ref/std" ];
  if !created < 14 then Alcotest.failf "only %d runs created a project" !created;
  if !failed < 10 then Alcotest.failf "only %d failing runs were compared" !failed;
  if !with_reference < 7 then Alcotest.failf "only %d projects got the syntax reference" !with_reference;
  (* What forge passes on. *)
  let fake = Filename.concat t "fake" in
  write fake "#!/bin/sh\necho \"got: $*\"\nexit 7\n";
  ignore (sh t "chmod +x fake");
  List.iter
    (fun (std, args, passed) ->
      let env = "FORGE_MARCH_BIN=" ^ Filename.quote fake ^ " MARCH_STDLIB=" ^ Filename.quote (Filename.concat c std) in
      let status, out, _, _ = fresh_outcome t ~setup:new_setup ~inspect:"true" ~dir:"." ~env (forge ^ " " ^ args) in
      Alcotest.(check string) ("forge " ^ args ^ ": what the program is given") ("got: " ^ passed ^ "\n") out;
      Alcotest.(check int) ("forge " ^ args ^ ": the program's status") 7 status)
    [ ("std", "new p", "new -- p"); ("std", "new p --lib", "new --lib -- p"); ("std", "new --tool -- -p", "new --tool -- -p");
      ("ref/std", "new p", "new --syntax-reference " ^ Filename.concat c "ref/syntax_reference.md" ^ " -- p") ];
  ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote t)))

(* ── `forge check` ────────────────────────────────────────────────────── *)

(* [text] with every time `N.NNs` written as `T`: the summary line gives the
   wall time.  One of more than four digits is no time a test takes, and stays. *)
let mask_times text =
  let n = String.length text in
  let digit c = c >= '0' && c <= '9' in
  let b = Buffer.create n in
  let rec go i =
    if i >= n then ()
    else if digit text.[i] then begin
      let j = ref i in
      while !j < n && digit text.[!j] do incr j done;
      if !j - i <= 4 && !j + 3 < n && text.[!j] = '.' && digit text.[!j + 1] && digit text.[!j + 2] && text.[!j + 3] = 's' then begin
        Buffer.add_char b 'T'; go (!j + 4)
      end else begin
        Buffer.add_string b (String.sub text i (!j - i)); go !j
      end
    end else begin
      Buffer.add_char b text.[i]; go (i + 1)
    end
  in
  go 0;
  Buffer.contents b

let check_file rel text = Printf.sprintf "mkdir -p %s && printf '%%s' %s > %s" (Filename.quote (Filename.dirname rel)) (Filename.quote text) (Filename.quote rel)
let good name = Printf.sprintf "mod %s do\n  fn one() : Int do 1 end\nend\n" name
let warns name = Printf.sprintf "mod %s do\n  fn one(x : Int) : Int do 1 end\nend\n" name
let wrong name = Printf.sprintf "mod %s do\n  fn one() : Int do \"x\" end\nend\n" name

(* (name, the directory forge runs in, how the tree is made). *)
let check_trees =
  let all = String.concat " && " in
  let lib name = Printf.sprintf "[package]\nname = \"%s\"\ntype = \"lib\"\n" name in
  let app ?(rest = "") name = Printf.sprintf "[package]\nname = \"%s\"\n%s" name rest in
  [ ("a library that passes", "p", all [ check_file "p/forge.toml" (lib "p"); check_file "p/lib/p.march" (good "P"); check_file "p/lib/sub/q.march" (good "Q") ]);
    ("a library with a warning", "p", all [ check_file "p/forge.toml" (lib "p"); check_file "p/lib/p.march" (warns "P") ]);
    ("a library with an error", "p", all [ check_file "p/forge.toml" (lib "p"); check_file "p/lib/p.march" (wrong "P"); check_file "p/lib/q.march" (warns "Q") ]);
    ("an app whose entry is under lib/", "app", all [ check_file "app/forge.toml" (app "app"); check_file "app/lib/app.march" (good "App"); check_file "app/lib/other.march" (good "Other") ]);
    ("an app whose entry is outside lib/", "app", all [ check_file "app/forge.toml" (app ~rest:"entrypoint = \"main.march\"\n" "app"); check_file "app/main.march" (good "Main"); check_file "app/lib/other.march" (warns "Other") ]);
    ("an app with a warning in its entry", "app", all [ check_file "app/forge.toml" (app "app"); check_file "app/lib/app.march" (warns "App") ]);
    ("an app with only an entry", "app", all [ check_file "app/forge.toml" (app ~rest:"entrypoint = \"main.march\"\n" "app"); check_file "app/main.march" (good "Main") ]);
    ("an app whose entry is missing", "app", all [ check_file "app/forge.toml" (app ~rest:"entrypoint = \"gone.march\"\n" "app"); check_file "app/lib/other.march" (good "Other") ]);
    ("a library with no files", "p", all [ check_file "p/forge.toml" (lib "p"); "mkdir -p p/lib"; check_file "p/lib/notes.txt" "x" ]);
    ("test files only", "p", all [ check_file "p/forge.toml" (lib "p"); check_file "p/lib/test_p.march" (good "TestP") ]);
    ("run from a subdirectory", "p/lib/sub", all [ check_file "p/forge.toml" (lib "p"); check_file "p/lib/p.march" (good "P"); check_file "p/lib/sub/q.march" (warns "Q") ]);
    ( "a path dependency with an unknown key, used by the library", "p",
      all [ check_file "p/forge.toml" (lib "p" ^ "colour = 1\n[deps]\nd = { path = \"../d\" }\n");
            check_file "p/lib/p.march" "mod P do\n  fn two() : Int do D.one() + 1 end\nend\n";
            check_file "d/forge.toml" (lib "d" ^ "shape = 2\n"); check_file "d/lib/d.march" (good "D") ] );
    ( "a dependency that is granted nothing and prints", "p",
      all [ check_file "p/forge.toml" (lib "p" ^ "[deps]\nd = { path = \"../d\", grant = [] }\n");
            check_file "p/lib/p.march" "mod P do\n  needs IO.Console\n  fn two() : Unit do D.say() end\nend\n";
            check_file "d/forge.toml" (lib "d");
            check_file "d/lib/d.march" "mod D do\n  needs IO.Console\n  fn say() : Unit do\n    println(\"d\")\n    ()\n  end\nend\n" ] );
    ( "a dependency that is granted what it uses", "p",
      all [ check_file "p/forge.toml" (lib "p" ^ "[deps]\nd = { path = \"../d\", grant = [\"IO.Console\"] }\n");
            check_file "p/lib/p.march" "mod P do\n  needs IO.Console\n  fn two() : Unit do D.say() end\nend\n";
            check_file "d/forge.toml" (lib "d");
            check_file "d/lib/d.march" "mod D do\n  needs IO.Console\n  fn say() : Unit do\n    println(\"d\")\n    ()\n  end\nend\n" ] );
    ("a grant for a dependency that is not installed", "p", all [ check_file "p/forge.toml" (lib "p" ^ "[deps]\nghost = { path = \"../ghost\", grant = [\"IO.Console\"] }\n"); check_file "p/lib/p.march" (good "P") ]);
    ("a manifest that is rejected", "p", all [ check_file "p/forge.toml" "[package\n"; check_file "p/lib/p.march" (good "P") ]);
    ("no manifest", "p", all [ check_file "p/lib/p.march" (good "P") ]);
    ("a library with no file of its own name", "p", all [ check_file "p/forge.toml" (lib "p"); check_file "p/lib/other.march" (good "Other") ]);
    ("a library with an entrypoint key", "p", all [ check_file "p/forge.toml" (lib "p" ^ "entrypoint = \"main.march\"\n"); check_file "p/main.march" (wrong "Main"); check_file "p/lib/p.march" (good "P") ]);
    ( "a dependency for development only, used by the library", "p",
      all [ check_file "p/forge.toml" (lib "p" ^ "[dev-deps]\nd = { path = \"../d\" }\n[dev-only-deps]\ne = { path = \"../e\" }\n");
            check_file "p/lib/p.march" "mod P do\n  fn two() : Int do D.one() + E.one() end\nend\n";
            check_file "d/forge.toml" (lib "d"); check_file "d/lib/d.march" (good "D"); check_file "e/forge.toml" (lib "e"); check_file "e/lib/e.march" (good "E") ] );
    ("a compiler that fails without an error line", "p", all [ check_file "p/forge.toml" (lib "p"); check_file "p/lib/p.march" (good "P") ]);
    ("a compiler that prints an error and exits 0", "p", all [ check_file "p/forge.toml" (lib "p"); check_file "p/lib/p.march" (good "P") ]) ]

(* The line a `march` on PATH writes down for each call: its arguments,
   whether colour was asked for, and the library path and grants file forge
   gave it. *)
let call_line = {|echo "march $* (colour: ${MARCH_COLOR:-none}) path: $MARCH_LIB_PATH grants: $MARCH_DEP_GRANTS grant: ${MARCH_GRANT-none}" >> "$(dirname "$0")/../calls.log"|}

(* A `march` that only records the call, then prints [says] on stderr and
   exits with [status].  forge's part of a check (which files, which path,
   what is stored and printed again) does not depend on what the compiler
   is, and the compiler itself costs seconds a run: only three trees use it. *)
let stand_in ?(says = []) ?(status = 0) () =
  Printf.sprintf "mkdir -p bin && printf '%%s\\n' '#!/bin/sh' %s '[ \"$1\" = check ] || exit 0' %s 'exit %d' > bin/march && chmod +x bin/march" (Filename.quote call_line)
    (String.concat " " (List.map (fun l -> Filename.quote (Printf.sprintf "echo %s >&2" (Filename.quote l))) says))
    status

let real_compiler = [ "a library that passes"; "a library with a warning"; "a library with an error" ]
let unused = "p.march:2:9: warning: Unused variable `x`. [unused_binding]"

let check_trees =
  List.map
    (fun (name, dir, tree) ->
      let march =
        if List.mem name real_compiler then None
        else if name = "a compiler that fails without an error line" then Some (stand_in ~says:[ "boom" ] ~status:3 ())
        else if name = "a compiler that prints an error and exits 0" then Some (stand_in ~says:[ "p.march:1:1: error: made up"; "p.march:2:1: warning: also" ] ())
        else if List.mem name [ "an app whose entry is outside lib/"; "run from a subdirectory"; "an app with a warning in its entry" ] then Some (stand_in ~says:[ unused ] ())
        else Some (stand_in ())
      in
      (name, dir, match march with None -> tree | Some m -> tree ^ " && " ^ m))
    check_trees

(* The trees with no dependency: the preflight has nothing to do there, so
   the March program alone must do what the OCaml code does. *)
let check_no_deps name = not (List.exists (fun w -> let n = String.length w and m = String.length name in
                                                    let rec at i = i + n <= m && (String.sub name i n = w || at (i + 1)) in at 0) [ "dependency"; "[[ffi]]" ])

let test_check_agrees () =
  let forge = Filename.quote (resolve "MARCH_TEST_FORGE_BIN") in
  let march_forge = Filename.quote (forge_march_program ()) in
  let t = Filename.temp_dir "forge_march_check" "" in
  let c = Filename.concat t "c" in
  (* `march` on PATH is a script that records how it was called and runs the
     compiler under test, so a check that ran no compiler shows as no line. *)
  let wrapper =
    Printf.sprintf "mkdir -p bin tmp && printf '%%s\\n' '#!/bin/sh' %s 'exec %s \"$@\"' > bin/march && chmod +x bin/march"
      (Filename.quote call_line) (Filename.quote (resolve "MARCH_TEST_BIN"))
  in
  let env = Printf.sprintf "TMPDIR=%s PATH=%s:\"$PATH\"" (Filename.quote (Filename.concat c "tmp")) (Filename.quote (Filename.concat c "bin")) in
  let inspect =
    "echo calls:; cat calls.log; echo files:; find . -path ./bin -prune -o -path ./tmp -prune -o -type f -print | sort; echo kept:; ls tmp | grep forge_diag; \
     for f in */.forge/check-cache/* */.forge/dep-grants-*; do [ -f \"$f\" ] && { echo \"== $f\"; cat \"$f\"; }; done"
  in
  let passed = ref 0 and failed = ref 0 and replayed = ref 0 and ran_once = ref 0 and warned = ref 0 and alone = ref 0 in
  let shown = ref [] in
  let has needle text =
    let n = String.length needle and m = String.length text in
    let rec at i = i + n <= m && (String.sub text i n = needle || at (i + 1)) in
    at 0
  in
  let count needle text =
    let n = String.length needle and m = String.length text in
    let rec at i acc = if i + n > m then acc else at (i + 1) (if String.sub text i n = needle then acc + 1 else acc) in
    at 0 0
  in
  List.iter
    (fun (name, dir, tree) ->
      (* Twice in one tree: the second run has the first one's cache. *)
      let outcome ?(run = forge) bin =
        let twice = Printf.sprintf "sh -c %s" (Filename.quote (Printf.sprintf "%s check; echo \"status $?\"; echo \"status $?\" >&2; %s check; echo \"status $?\"" run run)) in
        let status, out, err, left = fresh_outcome t ~setup:(wrapper ^ " && " ^ tree ^ " && chmod +x bin/march") ~inspect ~dir ~env:("FORGE_MARCH_BIN=" ^ bin ^ " " ^ env) twice in
        (status, mask_times out, err, left)
      in
      let ((_, out, err, left) as ocaml) = outcome "off" in
      check_same_outcome (name ^ ", forge with the program") ocaml (outcome march_forge);
      if not (List.mem name real_compiler) then begin
        incr alone;
        check_same_outcome (name ^ ", the program alone") ocaml (outcome ~run:march_forge "off")
      end;
      if has "checked " out then incr passed;
      if has "status 1" out then incr failed;
      if has "warning" err then incr warned;
      if count "checked " out = 2 && count "march check" left = 1 then incr ran_once;
      (* The first run writes `status N` on stderr when it ends, so what
         follows that line is the second run's. *)
      let second =
        let mark = "status " in
        let n = String.length mark and m = String.length err in
        let rec at i = if i + n > m then "" else if String.sub err i n = mark then String.sub err i (m - i) else at (i + 1) in
        at 0
      in
      if has "warning: Unused" err then
        shown := Printf.sprintf "%s: %d `checked`, %d compiler runs, %d warnings, %d of them in the second run" name
                   (count "checked " out) (count "march check" left) (count "warning: Unused" err) (count "warning: Unused" second)
                 :: !shown;
      if count "checked " out = 2 && has "warning: Unused" second && count "march check" left = 1 then incr replayed)
    check_trees;
  if !passed < 8 then Alcotest.failf "only %d trees passed the check" !passed;
  if !failed < 6 then Alcotest.failf "only %d trees failed it" !failed;
  if !warned < 4 then Alcotest.failf "only %d trees had a warning" !warned;
  (* The check run from inside lib/ uses the stand-in compiler.  With the
     real one and z3 installed, the compiler leaves its proof cache in the
     working directory, forge puts those directories on the library path, and
     the second check misses
     (specs/todos/2026-12-26-forge-check-from-lib-misses-its-cache.md). *)
  if !ran_once < 8 then Alcotest.failf "only %d trees ran the compiler once for two checks" !ran_once;
  if !replayed < 3 then
    Alcotest.failf "only %d trees printed a stored warning again:\n%s" !replayed (String.concat "\n" (List.rev !shown));
  if !alone < 18 then Alcotest.failf "only %d trees were compared with the program alone" !alone;
  (* What forge passes on, with rules of its own or without: the program checks
     those too. *)
  let fake = Filename.concat t "fake" in
  write fake "#!/bin/sh\necho \"got: $*\"\nexit 7\n";
  ignore (sh t "chmod +x fake");
  let _, _, lib_tree = List.hd check_trees in
  let status, out, _, _ = fresh_outcome t ~setup:lib_tree ~inspect:"true" ~dir:"p" ~env:("FORGE_MARCH_BIN=" ^ Filename.quote fake) (forge ^ " check") in
  let out = Str.global_replace (Str.regexp "/[^ \n]*/forge_warned[0-9a-f]+\\.txt") "FILE" out in
  Alcotest.(check string) "forge check: what the program is given" "got: --check-deps check\n" out;
  Alcotest.(check int) "forge check: the program's status" 7 status;
  let _, _, empty_tree = List.find (fun (name, _, _) -> name = "a library with no files") check_trees in
  let with_rules bin = fresh_outcome t ~setup:(empty_tree ^ " && touch p/rules.dl") ~inspect:"true" ~dir:"p" ~env:("FORGE_MARCH_BIN=" ^ bin) (forge ^ " check") in
  let status, out, _, _ = with_rules (Filename.quote fake) in
  Alcotest.(check string) "forge check with rules: what the program is given" "got: --check-deps check\n" out;
  Alcotest.(check int) "forge check with rules: the program's status" 7 status;
  let status, _, err, _ = with_rules march_forge in
  Alcotest.(check int) "forge check with rules and no files: status" 1 status;
  if not (has "no .march files found" err) then Alcotest.failf "forge check with rules and no files said: %s" err;
  ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote t)))

(* ── The dependencies against forge.lock, before a check ──────────────── *)

(* The hash of a package, on trees made to be awkward: links, a link that
   leads nowhere and one back to its own directory, names in every order,
   empty files and directories, files that are not text, files that cannot
   count (`._x`, .git/, _build/). *)
let hash_trees dir =
  let st = Random.State.make [| 20261230 |] in
  let names = [| "a"; "B"; "a.b"; "a-b"; "a b"; "_c"; "\xc3\xa9"; "z9"; "lib"; "src"; "x.march"; "forge.toml"; "forge.lock"; "._x"; "._"; ".hidden"; ".git"; ".march";
                 "_build"; "node_modules"; ".DS_Store"; "it's"; "back\\slash"; "\"quoted\"" |] in
  let contents = [| ""; "x"; "line\n"; "\000\001\255\254"; String.make 300 'a'; String.make 70000 'b'; String.init 256 Char.chr |] in
  let pick a = a.(Random.State.int st (Array.length a)) in
  let rec fill d depth =
    for _ = 1 to 1 + Random.State.int st 6 do
      let p = Filename.concat d (pick names) in
      if not (try ignore (Unix.lstat p); true with Unix.Unix_error _ -> false) then
        match Random.State.int st 12 with
        | 0 -> Unix.symlink "nowhere" p
        | 1 -> Unix.symlink "." p
        | 2 -> Unix.symlink (pick names) p
        | (3 | 4 | 5) when depth < 3 -> Unix.mkdir p 0o755; fill p (depth + 1)
        | n -> write p (pick contents); if n = 11 then Unix.chmod p 0o755
    done
  in
  List.init 200 (fun i ->
      let d = Filename.concat dir (Printf.sprintf "t%d" i) in
      Unix.mkdir d 0o755;
      if i > 0 then fill d 0;
      d)

let checksums =
  let hex = String.concat "" (List.init 8 (fun _ -> "0123abcf")) in
  [ hex; "sha256:" ^ hex; "  sha256:" ^ hex ^ "\n"; String.uppercase_ascii hex; "SHA256:" ^ hex; "sha256:"; ""; "sha256"; hex ^ "0"; String.sub hex 0 63;
    String.sub hex 0 63 ^ "g"; "sha256:sha256:" ^ hex; String.sub hex 0 62 ^ "\xc3\xa9"; "../../" ^ String.sub hex 0 58; "sha256: " ^ hex ]

let test_package_hash_agrees () =
  let module P = March_forge.Resolver_cas_package in
  let t = Filename.temp_dir "forge_march_hash" "" in
  let dir = Filename.concat t "trees" in
  Unix.mkdir dir 0o755;
  let trees = hash_trees dir @ [ Filename.concat dir "gone" ] in
  let lines = List.map (fun s -> "      " ^ March_forge.Json_text.quoted s) in
  let src = Filename.concat t "ask.march" in
  write src
    (Printf.sprintf
       {|mod Ask do
  needs IO.Console
  needs IO.FileRead
  needs IO.FileWrite
  needs IO.Process
  pfn trees() : List(String) do
    [
%s
    ]
  end
  fn main() needs IO.Console, IO.FileRead, IO.FileWrite, IO.Process do
    List.each(trees(), fn d ->
      println(ForgeDepsCheck.hash_directory(d, false) ++ " " ++ ForgeDepsCheck.hash_directory(d, true) ++ " " ++ int_to_string(List.length(ForgeDepsCheck.collect_files(d, false)))))
    List.each([
%s
    ], fn c ->
      match ForgeArchives.hex_of_checksum(c) do
        Some(h) -> println("hex " ++ h)
        None -> println("no checksum")
      end)
  end
end
|}
       (String.concat ",\n" (lines trees)) (String.concat ",\n" (lines checksums)));
  let bin = compile ~name:"ask" src in
  let out = Filename.concat t "out.txt" in
  Alcotest.(check int) "the March program ran" 0 (Sys.command (Printf.sprintf "%s > %s" (Filename.quote bin) (Filename.quote out)));
  let march = String.split_on_char '\n' (String.trim (read out)) in
  let ocaml =
    List.map (fun d -> Printf.sprintf "%s %s %d" (P.hash_directory d) (P.hash_directory ~appledouble:true d) (List.length (P.collect_files d))) trees
    @ List.map (fun c -> match March_forge.Tarball_cache.hex_of_checksum c with Some h -> "hex " ^ h | None -> "no checksum") checksums in
  List.iteri (fun i (d, (a, b)) -> Alcotest.(check string) (Printf.sprintf "answer %d, %S" i d) a b)
    (List.combine (trees @ checksums) (List.combine ocaml march));
  let distinct = List.length (List.sort_uniq compare ocaml) in
  if distinct < 150 then Alcotest.failf "only %d different answers" distinct;
  (* A link that leads nowhere counts as an empty file, and what comes after
     it in the directory is still hashed. *)
  let d = Filename.concat t "dangling" in
  Unix.mkdir d 0o755;
  List.iter (fun i -> write (Filename.concat d (Printf.sprintf "f%d" i)) "1") [ 1; 2; 3; 4; 5; 6; 7; 8 ];
  Unix.symlink "nowhere" (Filename.concat d "link");
  Alcotest.(check int) "every file beside a dangling link counts" 9 (List.length (P.collect_files d));
  ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote t)))

(* What the scenarios are made of, built once in [fx]: package `g`, a git
   repository, whose manifest names `h`, another; package `r`, a registry
   archive; and `m`, an archive with macOS's `._NAME` files. *)
type fixtures = { fx : string; g_commit : string; g_hash : string; h_commit : string; h_hash : string; r_sum : string; r_hash : string;
                  m_sum : string; m_hash : string; m_whole : string; junk_sum : string }

let make_fixtures t =
  let module P = March_forge.Resolver_cas_package in
  let fx = Filename.concat t "fx" in
  let ok cmd = if sh t "{ %s; } > fx.txt 2>&1" cmd <> 0 then Alcotest.failf "fixture: %s\n%s" cmd (read (Filename.concat t "fx.txt")) in
  let q = Filename.quote in
  let lib ?(rest = "") name = Printf.sprintf "[package]\nname = \"%s\"\nversion = \"1.0.0\"\ntype = \"lib\"\n%s" name rest in
  let package name rest = Printf.sprintf "%s && %s" (check_file ("fx/" ^ name ^ "/forge.toml") (lib ~rest name))
      (check_file (Printf.sprintf "fx/%s/lib/%s.march" name name) (good (String.capitalize_ascii name))) in
  let commit name = Printf.sprintf "(cd fx/%s && export %s && git init -q && git add . && git commit -q -m one)" name git_env in
  ok (package "h" "" ^ " && " ^ commit "h");
  ok (package "g" (Printf.sprintf "shape = 1\n[deps]\nh = { git = \"%s/h\", branch = \"main\" }\n" fx) ^ " && " ^ commit "g");
  ok (package "r" "colour = 2\n" ^ " && " ^ package "m" "" ^ " && echo meta > fx/m/lib/._m.march");
  ok "printf junk > fx/junk";
  ok "tar czf fx/r.tar.gz -C fx r && tar czf fx/m.tar.gz -C fx m";
  let line cmd = let ic = Unix.open_process_in cmd in let l = input_line ic in ignore (Unix.close_process_in ic); l in
  let head name = line (Printf.sprintf "git -C %s rev-parse HEAD" (q (Filename.concat fx name))) in
  let at = Filename.concat fx in
  { fx; g_commit = head "g"; g_hash = P.hash_directory (at "g"); h_commit = head "h"; h_hash = P.hash_directory (at "h");
    r_sum = March_forge.Tarball_cache.sha256_file (at "r.tar.gz"); r_hash = P.hash_directory (at "r");
    m_sum = March_forge.Tarball_cache.sha256_file (at "m.tar.gz"); m_hash = P.hash_directory (at "m");
    m_whole = P.hash_directory ~appledouble:true (at "m"); junk_sum = March_forge.Tarball_cache.sha256_file (at "junk") }

(* The scenarios: name, script.  Each starts from project `p`, which uses
   `g` and `r`, both installed as forge.lock says. *)
let deps_scenarios ?(kind = "lib") f =
  let cas = "home/.march/cas" in
  let g = Printf.sprintf "%s/deps/g/%s" cas f.g_commit and h = Printf.sprintf "%s/deps/h/%s" cas f.h_commit and r = cas ^ "/deps/r/1.0.0" in
  let tar sum = Printf.sprintf "%s/tarballs/%s.tar.gz" cas sum in
  let entry ?version ?commit ?checksum name source hash =
    let opt k = Option.fold ~none:"" ~some:(Printf.sprintf "%s = \"%s\"\n" k) in
    Printf.sprintf "\n[[package]]\nname   = \"%s\"\n%ssource = \"%s\"\n%shash   = \"%s\"\n%s" name (opt "version" version) source (opt "commit" commit) hash (opt "checksum" checksum) in
  let e_g ?(commit = f.g_commit) ?(url = f.fx ^ "/g") ?(hash = f.g_hash) () = entry ~commit "g" ("git:" ^ url) hash in
  let e_h ?(hash = f.h_hash) () = entry ~commit:f.h_commit "h" ("git:" ^ f.fx ^ "/h") hash in
  let e_r ?(hash = f.r_hash) () = entry ~version:"1.0.0" ~checksum:f.r_sum "r" "registry:forge" hash in
  let manifest = Printf.sprintf "[package]\nname = \"p\"\ntype = \"%s\"\nodd = 3\n[deps]\ng = { git = \"%s/g\", branch = \"main\" }\nr = \"1.0.0\"\n" kind f.fx in
  let lock ?(format = "2") ?(toml = manifest) entries =
    check_file "p/forge.lock"
      (Printf.sprintf "[lockfile]\nversion = %s\n\n[manifest_hash]\nvalue = \"%s\"\n%s" format (March_forge.Resolver_lockfile.compute_manifest_hash toml) (String.concat "" entries)) in
  let usual = [ e_g (); e_h (); e_r () ] in
  let all = String.concat " && " in
  let install name dest = Printf.sprintf "mkdir -p %s && cp -a %s/%s/. %s && rm -rf %s/.git" dest f.fx name dest dest in
  let base =
    all [ check_file "p/forge.toml" manifest; check_file "p/lib/p.march" (good "P"); lock usual; install "g" g; install "h" h; install "r" r;
          Printf.sprintf "mkdir -p %s/tarballs tmp && cp %s/r.tar.gz %s" cas f.fx (tar f.r_sum); stand_in () ] in
  let only_m hash = 
    let toml = "[package]\nname = \"p\"\ntype = \"lib\"\n[deps]\nm = \"1.0.0\"\n" in
    all [ check_file "p/forge.toml" toml; lock ~toml [ entry ~version:"1.0.0" ~checksum:f.m_sum "m" "registry:forge" hash ];
          Printf.sprintf "cp %s/m.tar.gz %s" f.fx (tar f.m_sum) ] in
  let m = cas ^ "/deps/m/1.0.0" in
  let spoil file = Printf.sprintf "echo changed >> %s" file in
  (* A `march` whose --compile (of the registry client) leaves a client that
     answers one download with the archive of `r`, from the disk. *)
  let client =
    let script = Printf.sprintf "#!/bin/sh\ncase $FORGE_ACTION in\nselfcheck) exit 0;;\nfetch) cp %s/r.tar.gz \"$FORGE_OUT\";;\n*) exit 1;;\nesac\n" f.fx in
    Printf.sprintf "%s && chmod +x client && sed -i '3i if [ \"$1\" = --compile ]; then cp %s/../c/client \"$3\"; exit 0; fi' bin/march" (check_file "client" script) f.fx in
  let toml_with ?(keys = "") deps = Printf.sprintf "[package]\nname = \"p\"\ntype = \"%s\"\n%s[deps]\n%s" kind keys deps in
  base,
  [ ("everything as locked", "true");
    ("a changed file in the git package", spoil (g ^ "/lib/g.march"));
    ("a file added to the git package", spoil (g ^ "/lib/new.march"));
    ("a file taken from the git package", "rm " ^ g ^ "/lib/g.march");
    ("a git package that is an empty directory", Printf.sprintf "rm -rf %s && mkdir %s" g g);
    ("a file that does not count", spoil (g ^ "/forge.lock") ^ " && " ^ spoil (g ^ "/lib/._g.march"));
    ("a package of a package changed", spoil (h ^ "/lib/h.march"));
    ("the manifest of a git package changed, hiding a changed package", Printf.sprintf "%s && %s" (spoil (h ^ "/lib/h.march")) (check_file (g ^ "/forge.toml") "[package]\nname = \"g\"\ntype = \"lib\"\n"));
    ("a changed file in the registry package", spoil (r ^ "/lib/r.march"));
    ("both packages changed", spoil (g ^ "/lib/g.march") ^ " && " ^ spoil (r ^ "/lib/r.march"));
    ("the repository is gone", all [ spoil (g ^ "/lib/g.march"); lock [ e_g ~url:(f.fx ^ "/gone") (); e_h (); e_r () ] ]);
    ("the commit is gone", all [ Printf.sprintf "mv %s %s/deps/g/%s" g cas (String.make 40 'a'); spoil (Printf.sprintf "%s/deps/g/%s/forge.toml" cas (String.make 40 'a')); lock [ e_g ~commit:(String.make 40 'a') (); e_h (); e_r () ] ]);
    ("forge.lock has another hash for the git package", lock [ e_g ~hash:("sha256:" ^ String.make 64 '0') (); e_h (); e_r () ]);
    ("forge.lock has another hash for both", lock [ e_g ~hash:"sha256:1" (); e_h (); e_r ~hash:"sha256:2" () ]);
    ("one error and one repair", all [ spoil (r ^ "/lib/r.march"); lock [ e_g ~hash:"sha256:1" (); e_h (); e_r () ] ]);
    ("a changed registry package with no archive", spoil (r ^ "/lib/r.march") ^ " && rm " ^ tar f.r_sum);
    ("a changed registry package with a corrupt archive", spoil (r ^ "/lib/r.march") ^ " && " ^ spoil (tar f.r_sum));
    ("both changed, and no archive", all [ spoil (g ^ "/lib/g.march"); spoil (r ^ "/lib/r.march"); "rm " ^ tar f.r_sum ]);
    ("a changed registry package, downloaded again", all [ spoil (r ^ "/lib/r.march"); "rm " ^ tar f.r_sum; client ]);
    ("both changed, and one downloaded", all [ spoil (g ^ "/lib/g.march"); spoil (r ^ "/lib/r.march"); "rm " ^ tar f.r_sum; client ]);
    ("rules of its own, and a missing package", all [ "rm -rf " ^ g; check_file "p/rules.dl" "violation(X) :- calls(X, X).\n" ]);
    ("a registry package with no checksum", all [ spoil (r ^ "/lib/r.march"); lock [ e_g (); e_h (); entry ~version:"1.0.0" "r" "registry:forge" f.r_hash ] ]);
    ("an archive that is not an archive", all [ spoil (r ^ "/lib/r.march"); Printf.sprintf "printf junk > %s" (tar (f.junk_sum));
                                                 lock [ e_g (); e_h (); entry ~version:"1.0.0" ~checksum:f.junk_sum "r" "registry:forge" f.r_hash ] ]);
    ("the git package is missing", "rm -rf " ^ g);
    ("the registry package is missing", "rm -rf " ^ r);
    ("the registry package and its archive are missing", Printf.sprintf "rm -rf %s %s" r (tar f.r_sum));
    ("the registry package is missing and its archive is corrupt", Printf.sprintf "rm -rf %s && %s" r (spoil (tar f.r_sum)));
    ("the registry package is missing and its archive holds something else", all [ "rm -rf " ^ r; lock [ e_g (); e_h (); e_r ~hash:"sha256:3" () ] ]);
    ("the registry package is missing and its archive is not one", all [ "rm -rf " ^ r; Printf.sprintf "printf junk > %s" (tar (f.junk_sum));
                                                 lock [ e_g (); e_h (); entry ~version:"1.0.0" ~checksum:f.junk_sum "r" "registry:forge" f.r_hash ] ]);
    ("no forge.lock", "rm p/forge.lock");
    ("no forge.lock and only a path package", all [ "rm p/forge.lock"; check_file "p/forge.toml" (toml_with "d = { path = \"../d\" }\n"); check_file "d/forge.toml" "[package]\nname = \"d\"\ntype = \"lib\"\n"; check_file "d/lib/d.march" (good "D") ]);
    ("a path package that is not there", check_file "p/forge.toml" (toml_with "d = { path = \"../d\" }\n"));
    ("no packages", check_file "p/forge.toml" (toml_with ""));
    ("a forge.lock that is forge.toml", "cp p/forge.toml p/forge.lock");
    ("an empty forge.lock", ": > p/forge.lock");
    ("forge.toml changed since", "echo '# more' >> p/forge.toml");
    ("no hash recorded", lock [ e_g ~hash:"" (); e_h ~hash:"pending:x" (); e_r () ]);
    ("one hash not recorded", lock [ e_g (); e_h (); e_r ~hash:"pending:" () ]);
    ("a lockfile of the first format", lock ~format:"1" [ e_g (); e_h (); e_r ~hash:"sha256:9" () ]);
    ("the packages are not locked", lock [ e_h () ]);
    ("not locked, two versions there", all [ lock [ e_h (); e_g () ]; Printf.sprintf "cp -a %s %s/deps/r/0.9.0 && mkdir %s/deps/r/.tmp && touch %s/deps/r/file" r cas cas cas ]);
    ("not locked, none there", all [ lock [ e_g (); e_h () ]; Printf.sprintf "rm -rf %s/deps/r" cas ]);
    ("a git package with no commit", lock [ entry "g" ("git:" ^ f.fx ^ "/g") f.g_hash; entry ~commit:"" "h" "git:x" f.h_hash; e_r () ]);
    ("a package from somewhere else", all [ spoil (g ^ "/lib/g.march"); lock [ entry ~commit:f.g_commit "g" "svn:x" f.g_hash; e_h (); e_r () ] ]);
    ("a name with underscores that is missing", check_file "p/forge.toml" (toml_with "my_long_name = \"1.0.0\"\n") ^ " && " ^ lock [ entry ~version:"2.0.0" "my_long_name" "registry:forge" "sha256:1" ]);
    ("macOS files in the archive, the hash of today", only_m f.m_hash);
    ("macOS files in the tree, the hash of an old forge", all [ only_m f.m_whole; install "m" m ]);
    ("macOS files in the archive only, the hash of an old forge", all [ only_m f.m_whole; install "m" m; "rm " ^ m ^ "/lib/._m.march" ]) ],
  (* For the commands that take their dependencies from other places too. *)
  (let h_dep = Printf.sprintf "h = { git = \"%s/h\", branch = \"main\" }\n" f.fx in
   let with_toml toml entries = all [ check_file "p/forge.toml" toml; lock ~toml entries ] in
   let changed_h = spoil (h ^ "/lib/h.march") in
   [ ("a changed package that only the tests use", all [ with_toml (toml_with ("[test-deps]\n" ^ h_dep)) [ e_h () ]; changed_h ]);
     ("a changed package for development", all [ with_toml (toml_with ("[dev-deps]\n" ^ h_dep)) [ e_h () ]; changed_h ]);
     ("a wrong hash for a package for development", with_toml (toml_with ("[dev-deps]\n" ^ h_dep)) [ e_h ~hash:"sha256:4" () ]);
     ("C code and a changed package", all [ with_toml (toml_with h_dep ^ "[[ffi]]\nsources = [\"c/x.c\"]\n") [ e_h () ]; check_file "p/c/x.c" "int x;\n"; changed_h ]);
     ("C code and a wrong hash", with_toml (toml_with h_dep ^ "[[ffi]]\nsources = [\"c/x.c\"]\n") [ e_h ~hash:"sha256:4" () ]);
     ("no entry and a changed package", all [ with_toml (toml_with ~keys:"entrypoint = \"gone.march\"\n" h_dep) [ e_h () ]; changed_h ]);
     ("no entry and a wrong hash", with_toml (toml_with ~keys:"entrypoint = \"gone.march\"\n" h_dep) [ e_h ~hash:"sha256:4" () ]);
     ("a grant and a changed package", all [ with_toml (toml_with (Printf.sprintf "h = { git = \"%s/h\", branch = \"main\", grant = [\"IO.Console\"] }\n" f.fx)) [ e_h () ]; changed_h ]);
     ("a grant and a missing package", all [ with_toml (toml_with (Printf.sprintf "h = { git = \"%s/h\", branch = \"main\", grant = [\"IO.Console\"] }\n" f.fx)) [ e_h () ]; "rm -rf " ^ h ]) ])

(* The names of the registry client's temporary files. *)
let mask_client text = Str.global_replace (Str.regexp "\\(forge_registry_\\|\\.tmp-\\)[-0-9a-f]+") "\\1TMP" text

let deps_env c =
  let at name = Filename.quote (Filename.concat c name) in
  Printf.sprintf "HOME=%s MARCH_HOME=%s TMPDIR=%s FORGE_REGISTRY=http://127.0.0.1:9 PATH=%s:\"$PATH\" %s" (at "home") (at "mhome") (at "tmp") (at "bin") git_env

(* [text] without the lines it has had before. *)
let lines_once text =
  let seen = Hashtbl.create 16 in
  String.split_on_char '\n' text
  |> List.filter (fun l -> l = "" || not (Hashtbl.mem seen l) && (Hashtbl.add seen l (); true))
  |> String.concat "\n"

let test_deps_check_agrees () =
  let forge = Filename.quote (resolve "MARCH_TEST_FORGE_BIN") in
  let march_forge = Filename.quote (forge_march_program ()) in
  let t = Filename.temp_dir "forge_march_deps" "" in
  let f = make_fixtures t in
  let c = Filename.concat t "c" in
  let base, scenarios, _ = deps_scenarios f in
  let env = deps_env c in
  (* What is left of the cache, with every file's content, and whether
     anything of the work stays behind. *)
  let inspect =
    "echo calls:; cat calls.log; echo cache:; find home/.march/cas -name .git -prune -o -print | sort | grep -v registry-client; \
     find home/.march/cas/deps home/.march/cas/tarballs -name .git -prune -o -type f -print | sort | xargs sha256sum; echo tmp:; ls -A tmp; ls p/.forge/check-cache" in
  let downloaded = ref 0 and repaired = ref 0 and refused = ref 0 and needed_client = ref 0 and said = ref 0 and quiet = ref 0 in
  let has needle text =
    let n = String.length needle and m = String.length text in
    let rec at i = i + n <= m && (String.sub text i n = needle || at (i + 1)) in
    at 0 in
  let mask (s, o, e, l) =
    (s, mask_times o, mask_client e, mask_client l) in
  List.iter
    (fun (name, script) ->
      List.iter
        (fun flag ->
          let where = Printf.sprintf "%s, `forge%s check`" name flag in
          let setup = base ^ " && " ^ script in
          let outcome env2 cmd = mask (fresh_outcome t ~setup ~inspect ~dir:"p" ~env:(env ^ " " ^ env2) cmd) in
          let status, out, err, left = outcome "FORGE_MARCH_BIN=off" (forge ^ flag ^ " check") in
          (* The OCaml code says that a package is missing once for the check and
             once for the rules; the program says it once. *)
          let err = if name = "rules of its own, and a missing package" then lines_once err else err in
          let ocaml = (status, out, err, left) in
          check_same_outcome (where ^ ", forge with the program") ocaml (outcome ("FORGE_MARCH_BIN=" ^ march_forge) (forge ^ flag ^ " check"));
          let program = outcome ("FORGE_MARCH_FORGE=" ^ forge ^ if flag = "" then "" else " FORGE_OFFLINE=1") (march_forge ^ " --check-deps check") in
          let asked = has "registry client" out in
          if asked then incr needed_client;
          check_same_outcome (where ^ ", the program alone") ocaml program;
          if has "replaced it with" err then incr repaired;
          if status = 0 && asked then incr downloaded;
          if has "offline:" err then incr said;
          if status <> 0 then incr refused;
          if status = 0 && not (has "note:" err || has "error:" err || has "warning: offline" err) then incr quiet)
        [ ""; " --offline" ])
    scenarios;
  Alcotest.(check int) "only a download needs the registry client" 5 !needed_client;
  Alcotest.(check int) "a download that works, then the check" 2 !downloaded;
  if !repaired < 8 then Alcotest.failf "only %d runs repaired a package" !repaired;
  if !refused < 25 then Alcotest.failf "only %d runs refused one" !refused;
  if !said < 25 then Alcotest.failf "only %d runs said something about being offline" !said;
  if !quiet < 15 then Alcotest.failf "only %d runs had nothing to say" !quiet;
  ignore (Sys.command (Printf.sprintf "chmod -R u+w %s; rm -rf %s" (Filename.quote t) (Filename.quote t)))

(* ── `forge run` (interpreted) and `forge compile` ────────────────────── *)

let echo_program name =
  Printf.sprintf
    "mod %s do\n  needs IO.Console\n  needs IO.Process\n  fn main() do\n    println(\"hello from %s\")\n    println(string_join(List.map(Authority.must(Process.argv()), fn a -> \"[\" ++ a ++ \"]\"), \" \"))\n    println(\"read: \" ++ Authority.must(IO.read_line()))\n    Authority.ignore(IO.warn(\"on stderr\"))\n  end\nend\n"
    name name

let exit_program name code =
  Printf.sprintf "mod %s do\n  needs IO.Console\n  needs IO.Process\n  fn main() do\n    println(\"before\")\n    Authority.ignore(Process.exit(%d))\n  end\nend\n" name code

(* (name, the directory forge runs in, how the tree is made, the forms of the command). *)
let run_trees =
  let all = String.concat " && " in
  let app ?(rest = "") name = Printf.sprintf "[package]\nname = \"%s\"\n%s" name rest in
  [ ( "an app", "app",
      all [ check_file "app/forge.toml" (app "app"); check_file "app/lib/app.march" (echo_program "App"); check_file "app/lib/other.march" (echo_program "Other");
            check_file "app/scratch.march" (echo_program "Scratch"); "mkdir -p app/adir" ],
      [ "run"; "run lib/other.march"; "run scratch.march one 'two words' -- --three"; "run nofile.march"; "run adir"; "run scratch.march ''"; "run --grant 'IO.FileRead(\"/it'\\''s/\")'"; "run --grant '' scratch.march" ] );
    ( "an app that exits with 3", "app", all [ check_file "app/forge.toml" (app "app"); check_file "app/lib/app.march" (exit_program "App" 3); check_file "app/lib/zero.march" (exit_program "Zero" 0) ],
      [ "run"; "run lib/zero.march" ] );
    ("an app run from a subdirectory", "app/lib", all [ check_file "app/forge.toml" (app "app"); check_file "app/lib/app.march" (echo_program "App") ], [ "run"; "run app.march x" ]);
    ("an app whose entry is missing", "app", all [ check_file "app/forge.toml" (app ~rest:"entrypoint = \"gone.march\"\n" "app"); check_file "app/lib/other.march" (echo_program "Other") ], [ "run"; "run lib/other.march" ]);
    ("a file outside any project", "loose", all [ check_file "loose/x.march" (echo_program "X") ], [ "run x.march a b"; "run"; "run x.march"; "run --grant IO.Console x.march" ]);
    ("a manifest that is rejected", "app", all [ check_file "app/forge.toml" "[package\n"; check_file "app/x.march" (echo_program "X") ], [ "run"; "run x.march" ]);
    ( "the real interpreter", "app", all [ check_file "app/forge.toml" (app "app"); check_file "app/lib/app.march" (echo_program "App") ],
      [ "run"; "run lib/app.march 'two words'"; "run --grant 'IO.Console, IO.Process'"; "run --grant IO.Console" ] );
    ("the real interpreter, a program that does not typecheck", "app", all [ check_file "app/forge.toml" (app "app"); check_file "app/lib/app.march" (wrong "App") ], [ "run" ]);
    ( "a path dependency with an unknown key, used by the app", "app",
      all [ check_file "app/forge.toml" (app "app" ^ "colour = 1\n[deps]\nd = { path = \"../d\" }\n");
            check_file "app/lib/app.march" "mod App do\n  needs IO.Console\n  fn main() do\n    println(int_to_string(D.one()))\n  end\nend\n";
            check_file "d/forge.toml" "[package]\nname = \"d\"\ntype = \"lib\"\nshape = 2\n"; check_file "d/lib/d.march" (good "D") ],
      [ "run" ] );
    ( "a grant for a dependency that is not installed", "app",
      all [ check_file "app/forge.toml" (app "app" ^ "[deps]\nghost = { path = \"../ghost\", grant = [\"IO.Console\"] }\n"); check_file "app/lib/app.march" (echo_program "App") ],
      [ "run"; "run lib/app.march" ] );
    ( "a dependency for development only, used by the app", "app",
      all [ check_file "app/forge.toml" (app "app" ^ "[dev-deps]\nd = { path = \"../d\" }\n");
            check_file "app/lib/app.march" "mod App do\n  needs IO.Console\n  fn main() do\n    println(\"hello from \" ++ int_to_string(D.one()))\n  end\nend\n";
            check_file "d/forge.toml" "[package]\nname = \"d\"\ntype = \"lib\"\n"; check_file "d/lib/d.march" (good "D") ],
      [ "run" ] );
    ( "an app with an entry for the browser too", "app",
      all [ check_file "app/forge.toml" (app ~rest:"js_entrypoint = \"web.march\"\n" "app"); check_file "app/lib/app.march" (echo_program "App"); check_file "app/web.march" (echo_program "Web") ],
      [ "run"; "run 'my file.march' x" ] @ [] );
    ( "an app with [[ffi]] sources", "app",
      all [ check_file "app/forge.toml" (app "app" ^ "[[ffi]]\nsources = [\"shim.c\"]\nlink = [\"-lm\"]\n"); check_file "app/lib/app.march" (echo_program "App");
            check_file "app/my file.march" (echo_program "Mine"); check_file "app/shim.c" "int x;\n" ],
      [ "run"; "run --dump-phases"; "run --dump-phases lib/app.march a"; "run 'my file.march' b" ] ) ]

let compile_trees =
  [ ("files to compile", ".", String.concat " && " [ check_file "ok.march" (exit_program "Ok" 0); check_file "sub/deep.march" (exit_program "Deep" 0); check_file "bad.march" (wrong "Bad"); check_file "notes.txt" "x" ],
     [ "compile ok.march"; "compile sub/deep.march"; "compile bad.march"; "compile notes.txt"; "compile gone.march"; "compile -- -odd.march" ]);
    ("the real compiler", ".", check_file "ok.march" (exit_program "Ok" 0), [ "compile ok.march" ]) ]

let starts_with prefix s = String.length s >= String.length prefix && String.sub s 0 (String.length prefix) = prefix

(* A `march` made of [lines], which first writes down its call.  As for
   `forge check`, what is compared is forge's part, and a real run costs
   seconds: only the trees named "the real ..." use the compiler. *)
(* What the sources declare for a topology.toml is always the real compiler's
   answer, and not in the log: OCaml forge parses them itself.  With a file
   `old` beside bin/ the compiler is too old to know. *)
let sources_line () =
  Printf.sprintf "case \"$1\" in topology-index) [ ! -f \"$(dirname \"$0\")/../old\" ] || { echo \"march: $1: no such file\" >&2; exit 1; }; exec %s \"$@\";; esac"
    (Filename.quote (resolve "MARCH_TEST_BIN"))

let march_script lines =
  Printf.sprintf "mkdir -p bin && printf '%%s\\n' '#!/bin/sh' %s > bin/march && chmod +x bin/march"
    (String.concat " " (List.map Filename.quote (sources_line () :: call_line :: lines)))

(* For `run`: a program that prints its arguments, reads a line, writes to
   stderr and exits with [status]. *)
let run_stand_in status =
  march_script
    [ "while [ $# -gt 0 ] && [ \"$1\" != --args ]; do shift; done"; "[ $# -gt 0 ] && shift"; "echo hello from the stand-in";
      "for a in \"$@\"; do printf '[%s] ' \"$a\"; done; echo"; "read l; echo \"read: $l\""; "echo on stderr >&2"; Printf.sprintf "exit %d" status ]

(* For `compile`: writes the output file, which needs its directory to be
   there, and refuses a file named bad.march. *)
let compile_stand_in =
  march_script
    [ "while [ $# -gt 0 ]; do [ \"$1\" = -o ] && out=$2; last=$1; shift; done";
      "case \"$last\" in *bad.march) echo \"bad.march:1:1: error: made up\" >&2; exit 1;; esac";
      "echo bin > \"$out\" || exit 4"; "mkdir -p trace/phases && echo '{}' > trace/phases/phases.json" ]

let with_march stand_in trees =
  List.map
    (fun (name, dir, tree, forms) -> if starts_with "the real " name then (name, dir, tree, forms) else (name, dir, tree ^ " && " ^ stand_in name, forms))
    trees

let run_trees = with_march (fun name -> run_stand_in (if name = "an app that exits with 3" then 3 else 0)) run_trees
let compile_trees = with_march (fun _ -> compile_stand_in) compile_trees

let test_run_agrees () =
  let forge = Filename.quote (resolve "MARCH_TEST_FORGE_BIN") in
  let march_forge = Filename.quote (forge_march_program ()) in
  let t = Filename.temp_dir "forge_march_run" "" in
  let c = Filename.concat t "c" in
  let wrapper =
    "mkdir -p tmp && " ^ march_script [ Printf.sprintf "exec %s \"$@\"" (Filename.quote (resolve "MARCH_TEST_BIN")) ]
  in
  let env = Printf.sprintf "TMPDIR=%s PATH=%s:\"$PATH\"" (Filename.quote (Filename.concat c "tmp")) (Filename.quote (Filename.concat c "bin")) in
  let has needle text =
    let n = String.length needle and m = String.length text in
    let rec at i = i + n <= m && (String.sub text i n = needle || at (i + 1)) in
    at 0
  in
  let ran = ref 0 and failed = ref 0 and with_args = ref 0 and read = ref 0 and alone = ref 0 and compiled = ref 0 in
  let each trees ~inspect ~bare k =
    List.iter
      (fun (name, dir, tree, forms) ->
        List.iter
          (fun form ->
            let where = Printf.sprintf "%s, `forge %s`" name form in
            (* A line on stdin for the program to read. *)
            let outcome ?(run = forge ^ " " ^ form) bin =
              let cmd = Printf.sprintf "sh -c %s" (Filename.quote (Printf.sprintf "echo 'a line' | %s" run)) in
              fresh_outcome t ~setup:(wrapper ^ " && " ^ tree ^ " && chmod +x bin/march") ~inspect ~dir ~env:("FORGE_MARCH_BIN=" ^ bin ^ " " ^ env) cmd
            in
            (* The compiler says whether its own cache had the result, so fill
               that cache before the runs that are compared. *)
            if name = "the real compiler" then ignore (outcome "off");
            let ocaml = outcome "off" in
            check_same_outcome (where ^ ", forge with the program") ocaml (outcome march_forge);
            (match bare form with
             | Some plain when check_no_deps name ->
               incr alone;
               check_same_outcome (where ^ ", the program alone") ocaml (outcome ~run:(march_forge ^ " " ^ plain) "off")
             | _ -> ());
            k ocaml)
          forms)
      trees
  in
  (* The plain form forge gives the program for a run: the first word after
     `run` is the file, the rest are the program's arguments. *)
  let bare_run form =
    if form = "run" then Some "run --"
    else if has "'" form || has "--grant" form || has "--dump-phases" form then None
    else
      let rest = String.sub form 4 (String.length form - 4) in
      match String.index_opt rest ' ' with
      | None -> Some (Printf.sprintf "run --file %s --" rest)
      | Some i ->
        let file = String.sub rest 0 i and args = String.sub rest (i + 1) (String.length rest - i - 1) in
        (* forge's own command line drops a `--`; the program's keeps what follows it. *)
        if has " -- " (" " ^ args ^ " ") then None else Some (Printf.sprintf "run --file %s -- %s" file args)
  in
  each run_trees ~bare:bare_run
    ~inspect:"echo calls:; cat calls.log; echo files:; find . -path ./bin -prune -o -path ./tmp -prune -o -type f -print | sort; echo kept:; ls tmp"
    (fun (status, out, err, _) ->
      if has "hello from " out then incr ran;
      if status <> 0 then incr failed;
      if has "[one] [two words] [--three]" out then incr with_args;
      if has "read: a line" out && has "on stderr" err then incr read);
  if !ran < 14 then Alcotest.failf "only %d runs ran a program" !ran;
  if !failed < 8 then Alcotest.failf "only %d runs failed" !failed;
  if !with_args < 1 then Alcotest.failf "no run passed its arguments on";
  if !read < 14 then Alcotest.failf "only %d programs read stdin and wrote to stderr" !read;
  if !alone < 10 then Alcotest.failf "only %d runs were compared with the program alone" !alone;
  each compile_trees
    ~bare:(fun form -> Some ("compile -- " ^ (let f = String.sub form 8 (String.length form - 8) in if String.length f > 3 && String.sub f 0 3 = "-- " then String.sub f 3 (String.length f - 3) else f)))
    ~inspect:"echo calls:; cat calls.log; echo files:; find . -path ./bin -prune -o -path ./tmp -prune -o -path ./.march -prune -o -type f -print | sort; echo dirs:; find .forge -type d | sort"
    (fun (_, out, _, left) -> if has "compiled:  .forge/compile/" out && has "/phases.json" left then incr compiled);
  if !compiled < 3 then Alcotest.failf "only %d files were compiled" !compiled;
  (* What forge passes on. *)
  let fake = Filename.concat t "fake" in
  write fake "#!/bin/sh\nprintf 'got:'; for a in \"$@\"; do printf ' [%s]' \"$a\"; done; echo\nexit 7\n";
  ignore (sh t "chmod +x fake");
  let _, _, app_tree, _ = List.hd run_trees in
  List.iter
    (fun (args, passed) ->
      let status, out, _, _ = fresh_outcome t ~setup:(wrapper ^ " && " ^ app_tree) ~inspect:"true" ~dir:"app" ~env:("FORGE_MARCH_BIN=" ^ Filename.quote fake ^ " " ^ env) (forge ^ " " ^ args) in
      Alcotest.(check string) ("forge " ^ args ^ ": what the program is given") ("got: " ^ passed ^ "\n") out;
      Alcotest.(check int) ("forge " ^ args ^ ": the program's status") 7 status)
    [ ("run", "[--check-deps] [run] [--]"); ("run --dump-phases scratch.march a 'b c'", "[--check-deps] [run] [--dump-phases] [--file] [scratch.march] [--] [a] [b c]");
      ("compile scratch.march", "[compile] [--] [scratch.march]") ];
  (* A MARCH_GRANT in the person's environment is for the programs they run;
     forge-march is one too, and must not be narrowed by it. *)
  List.iter
    (fun (form, needle) ->
      let outcome bin =
        fresh_outcome t ~setup:(wrapper ^ " && " ^ app_tree) ~inspect:"cat calls.log" ~dir:"app" ~env:("MARCH_GRANT=IO.Console FORGE_MARCH_BIN=" ^ bin ^ " " ^ env) (forge ^ " " ^ form ^ " < /dev/null")
      in
      let ((status, out, _, left) as ocaml) = outcome "off" in
      if status <> 0 || not (has needle (out ^ left)) then Alcotest.failf "MARCH_GRANT set, `forge %s`: status %d, %s%s" form status out left;
      check_same_outcome ("MARCH_GRANT set, `forge " ^ form ^ "`") ocaml (outcome march_forge))
    [ ("tree", "app"); ("run", "grant: IO.Console") ];
  (* Ctrl-C goes to forge and to what it runs.  forge waits for the program
     and exits with its status. *)
  let slow = Filename.concat t "slow" in
  write slow "#!/bin/sh\nkill -INT $PPID; kill -QUIT $PPID; sleep 0.3; echo stopped; exit 7\n";
  ignore (sh t "chmod +x slow");
  let status, out, _, _ = fresh_outcome t ~setup:(wrapper ^ " && " ^ app_tree) ~inspect:"true" ~dir:"app" ~env:("FORGE_MARCH_BIN=" ^ Filename.quote slow ^ " " ^ env) (forge ^ " run") in
  Alcotest.(check (pair int string)) "forge run, Ctrl-C while the program runs" (7, "stopped\n") (status, out);
  ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote t)))

(* ── `forge build` ────────────────────────────────────────────────────── *)

(* A `march` whose answer is in the sources it is given: a file that holds
   WARN gets a warning, FAIL an error (exit 3).  SLOW holds the compile up in
   a child process, BUSY in the compiler's own.  A compile
   writes its output (a script, which `run --compiled` can run) and a
   directory beside it, as a debug build on macOS does; one that fails leaves a part of it. *)
let build_stand_in =
  march_script
    [ "says() { case \"$(cat \"$1\" 2>/dev/null)\" in *FAIL*) echo \"$1:1:1: error: made up\" >&2; return 3;; *WARN*) echo \"$1:1:1: warning: made up\" >&2;; esac; return 0; }";
      "if [ \"$1\" = check ]; then rc=0; for f in \"$@\"; do [ -f \"$f\" ] && { says \"$f\" || rc=1; }; done; exit $rc; fi";
      "while [ $# -gt 0 ]; do [ \"$1\" = -o ] && out=$2; last=$1; shift; done";
      "case \"$(cat \"$last\")\" in *SLOW*|*BUSY*) echo $$ > \"$(dirname \"$0\")/../slow.pid\";; esac";
      "case \"$(cat \"$last\")\" in *SLOW*) sleep 20;; *BUSY*) end=$(($(date +%s) + 20)); while [ \"$(date +%s || echo 0)\" -lt $end ]; do :; done;; esac"; "echo partial > \"$out\""; "says \"$last\" || exit $?";
      "printf '#!/bin/sh\\necho \"ran $*\"\\nexit 0\\n' > \"$out\" && chmod +x \"$out\" || exit 4"; "mkdir \"$out.d\" && echo x > \"$out.d/f\" || exit 5";
      "echo \"compiled $out\"" ]

(* (name, how the tree is made, the environment, the forms). *)
let build_trees =
  let all = String.concat " && " in
  let app ?(rest = "") name = Printf.sprintf "[package]\nname = \"%s\"\n%s" name rest in
  let lib name = Printf.sprintf "[package]\nname = \"%s\"\ntype = \"lib\"\n" name in
  let usual = all [ check_file "p/forge.toml" (app "p"); check_file "p/lib/p.march" (good "P"); check_file "p/lib/sub/q.march" (warns "Q ") ] in
  [ ("an app", usual, "", [ "build"; "build --release"; "build --dump-phases --target js"; "build --target linux-arm64"; "build --target wasm32-unknown-unknown --wasm-tracing-heap"; "run --compiled" ]);
    ("an app, with settings from the environment", usual, "MARCH_PMAP_THRESHOLD=9 MARCH_JS_INT_CHECK=1", [ "build --target js" ]);
    ("warnings in the entry and in another file", all [ check_file "p/forge.toml" (app "p"); check_file "p/lib/p.march" "-- WARN\n"; check_file "p/lib/q.march" "-- WARN\n" ], "", [ "build" ]);
    ("an entry that does not compile", all [ check_file "p/forge.toml" (app "p"); check_file "p/lib/p.march" "-- FAIL\n"; check_file "p/lib/q.march" "-- WARN\n" ], "", [ "build"; "run --compiled" ]);
    ("a slow entry, and another file that does not typecheck", all [ check_file "p/forge.toml" (app "p"); check_file "p/lib/p.march" "-- SLOW\n"; check_file "p/lib/q.march" "-- FAIL\n" ], "", [ "build" ]);
    ("a busy entry, and another file that does not typecheck", all [ check_file "p/forge.toml" (app "p"); check_file "p/lib/p.march" "-- BUSY\n"; check_file "p/lib/q.march" "-- FAIL\n" ], "", [ "build" ]);
    ("an app with only an entry outside lib/", all [ check_file "p/forge.toml" (app ~rest:"entrypoint = \"main.march\"\n" "p"); check_file "p/main.march" (good "Main") ], "", [ "build" ]);
    ("an app whose entry is missing", all [ check_file "p/forge.toml" (app ~rest:"entrypoint = \"gone.march\"\n" "p"); check_file "p/lib/q.march" (good "Q") ], "", [ "build" ]);
    ("an entry for the browser", all [ check_file "p/forge.toml" (app ~rest:"js_entrypoint = \"web.march\"\n" "p"); check_file "p/web.march" "-- WARN\n"; check_file "p/lib/p.march" (good "P") ], "", [ "build --target js"; "build" ]);
    ("a library", all [ check_file "p/forge.toml" (lib "p"); check_file "p/lib/p.march" "-- WARN\n" ], "", [ "build" ]);
    ("a library that does not typecheck", all [ check_file "p/forge.toml" (lib "p"); check_file "p/lib/p.march" "-- FAIL\n"; check_file "p/lib/i.march" "@island\nmod I do\nend\n" ], "", [ "build" ]);
    ( "islands", all [ check_file "p/forge.toml" (app "p"); check_file "p/lib/p.march" (good "P"); check_file "p/lib/a.march" "@island\nmod Counter do\nend\n"; check_file "p/lib/b.march" "-- WARN\n@island\nmod Two do\nend\n"; check_file "p/lib/no.march" "mod No do\nend\n" ], "", [ "build"; "build --release" ] );
    ("a library with an island", all [ check_file "p/forge.toml" (lib "p"); check_file "p/lib/a.march" "@island\nmod Counter do\nend\n" ], "", [ "build" ]);
    ( "hot reload, pin_main, [[ffi]] and generated files",
      all [ check_file "p/forge.toml" (app ~rest:"pin_main = true\n[hot-reload]\nsocket = \"/s\"\nssh_host = \"h\"\npublic_key = \"ed25519:ab\"\nmodule_prefix = \"P\"\n[[ffi]]\nsources = [\"shim.c\"]\nlink = [\"-lm\"]\n" "p"); check_file "p/lib/p.march" (good "P"); check_file "p/shim.c" "int x;\n"; check_file "p/.forge/generated/g.march" "-- WARN\n" ], "", [ "build" ] );
    ( "what a forge that died left behind",
      all [ usual; "mkdir -p p/.march/build/debug/.forge-compile.999999999/x p/.march/build/debug/.forge-compile.1 p/.march/build/debug/.forge-compile.x p/.march/build/debug/p.d/old p/.march/build/release/.forge-compile.999999998" ], "", [ "build" ] );
    ( "dependencies with a grant and an unknown key",
      all [ check_file "p/forge.toml" (app "p" ^ "colour = 1\n[deps]\nd = { path = \"../d\", grant = [\"IO.Console\"] }\n[dev-deps]\ne = { path = \"../e\" }\n"); check_file "p/lib/p.march" (good "P"); check_file "d/forge.toml" (lib "d" ^ "shape = 2\n"); check_file "d/lib/d.march" (good "D"); check_file "e/forge.toml" (lib "e"); check_file "e/lib/e.march" (good "E") ], "", [ "build"; "build --release" ] );
    ("a grant that cannot be placed", all [ check_file "p/forge.toml" (app "p" ^ "[deps]\nghost = { path = \"../ghost\", grant = [] }\n"); check_file "p/lib/p.march" (good "P") ], "", [ "build" ]);
    ("the real compiler", all [ check_file "p/forge.toml" (app "p"); check_file "p/lib/p.march" (exit_program "P" 0); check_file "p/lib/q.march" (warns "Q") ], "", [ "build" ]) ]

let test_build_agrees () =
  let forge = Filename.quote (resolve "MARCH_TEST_FORGE_BIN") in
  let march_forge = Filename.quote (forge_march_program ()) in
  let t = Filename.temp_dir "forge_march_build_cmd" "" in
  let c = Filename.concat t "c" in
  let path = Printf.sprintf "TMPDIR=%s PATH=%s:\"$PATH\"" (Filename.quote (Filename.concat c "tmp")) (Filename.quote (Filename.concat c "bin")) in
  (* The compile and the check run at the same time, so their calls are
     sorted; the staging directory's name holds a process id. *)
  let inspect =
    "echo calls:; sort calls.log | sed 's/forge-compile[.][0-9]*/forge-compile.PID/g'; echo files:; find . -path ./bin -prune -o -path ./tmp -prune -o -path ./slow.pid -prune -o -path '*/.march/cas' -prune -o -print | sort; \
     echo kept:; ls tmp; [ -f slow.pid ] && { sleep 0.3; ps -o stat= -p \"$(cat slow.pid)\" | grep -v Z && echo 'the compile still runs'; rm slow.pid; }; \
     for f in */.forge/check-cache/* */.forge/dep-grants-*; do [ -f \"$f\" ] && { echo \"== $f\"; cat \"$f\"; }; done"
  in
  let has needle text =
    let n = String.length needle and m = String.length text in
    let rec at i = i + n <= m && (String.sub text i n = needle || at (i + 1)) in
    at 0
  in
  let built = ref 0 and failed = ref 0 and islands = ref 0 and ran = ref 0 in
  List.iter
    (fun (name, tree, vars, forms) ->
      let real = name = "the real compiler" in
      let march = if real then march_script [ Printf.sprintf "exec %s \"$@\"" (Filename.quote (resolve "MARCH_TEST_BIN")) ] else build_stand_in in
      let setup = String.concat " && " [ "mkdir -p tmp"; march; "printf '#!/bin/sh\\n' > bin/zig"; "chmod +x bin/zig"; tree ] in
      List.iter
        (fun form ->
          (* Twice in one tree: the second build replaces the first one's
             files and finds its check in the cache. *)
          let outcome bin =
            let twice = Printf.sprintf "sh -c %s" (Filename.quote (Printf.sprintf "%s %s; echo \"status $?\"; echo \"status $?\" >&2; %s %s; echo \"status $?\"" forge form forge form)) in
            let status, out, err, left = fresh_outcome t ~setup ~inspect ~dir:"p" ~env:(String.concat " " [ "FORGE_MARCH_BIN=" ^ bin; path; vars ]) twice in
            (status, mask_times out, err, left)
          in
          if real then ignore (outcome "off");
          let started = Unix.gettimeofday () in
          let ((_, out, _, left) as ocaml) = outcome "off" in
          check_same_outcome (Printf.sprintf "%s, `forge %s`" name form) ocaml (outcome march_forge);
          if has "the compile still runs" left then Alcotest.failf "%s: the compiler was not stopped" name;
          if (has "SLOW" tree || has "BUSY" tree) && Unix.gettimeofday () -. started > 15. then Alcotest.failf "%s: the compile was not stopped" name;
          if has "built: " out then incr built;
          if has "status 1" out then incr failed;
          if has "Islands: 2/2" out && has "/islands/Counter.wasm" left then incr islands;
          if has "ran " out then incr ran)
        forms)
    build_trees;
  if !built < 14 then Alcotest.failf "only %d builds succeeded" !built;
  if !failed < 6 then Alcotest.failf "only %d builds failed" !failed;
  if !islands < 2 then Alcotest.failf "only %d builds made islands" !islands;
  if !ran < 1 then Alcotest.failf "no build was run";
  (* A program that breaks off without writing its error is still a failed build. *)
  let broken = Filename.concat t "broken" in
  write broken "#!/bin/sh\nexit 9\n";
  ignore (sh t "chmod +x broken");
  let _, usual, _, _ = List.hd build_trees in
  let status, out, err, _ = fresh_outcome t ~setup:("mkdir -p tmp && " ^ build_stand_in ^ " && " ^ usual) ~inspect:"true" ~dir:"p" ~env:("FORGE_MARCH_BIN=" ^ Filename.quote broken ^ " " ^ path) (forge ^ " build") in
  Alcotest.(check int) "forge build with a broken program: status" 1 status;
  if has "built" out || not (has "error: forge-march ended with status 9" err) then Alcotest.failf "forge build with a broken program said: %s%s" out err;
  ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote t)))

(* ── `forge test` and `forge interactive` ─────────────────────────────── *)

(* A `march` whose answer is in the sources it is given.  A compile fails for
   an entry that holds NOBUILD, and makes a program that prints how it was
   started and fails for FAIL or CRASH.  A parity or a lemma run looks for
   RED, NOTHING and BROKEN in the file. *)
let test_stand_in =
  march_script
    [ "last=; out=; mode=; for a in \"$@\"; do case \"$a\" in --reflect-parity) mode=parity;; --lemma-test) mode=lemma-test;; esac; [ \"$last\" = -o ] && out=$a; last=$a; done";
      "text=$(cat \"$last\" 2>/dev/null)";
      "if [ -n \"$mode\" ]; then case \"$text\" in *\"$mode RED\"*) echo \"$mode: RED in f\"; echo other; exit 1;; *\"$mode BROKEN\"*) echo \"$mode: 1 f\"; echo \"$last:1:1: error: made up\" >&2; exit 1;; *\"$mode NOTHING\"*) echo \"$mode: NOTHING COMPARED\"; exit 0;; esac; echo \"checked\"; echo \"$mode: 2 f\"; exit 0; fi";
      "if [ \"$1\" = test ]; then echo \"interpreted $*\"; case \"$text\" in *FAIL*) exit 1;; esac; exit 0; fi";
      "if [ \"$1\" = repl ] || [ $# -eq 0 ]; then read l; echo \"repl read: $l, interp ${MARCH_REPL_INTERP-none}\"; case \"$text\" in *FAIL*) exit 4;; esac; exit 0; fi";
      "case \"$text\" in *NOBUILD*) echo \"$last:1:1: error: made up\" >&2; exit 3;; esac";
      "end='exit 0'; case \"$text\" in *FAIL*) end='exit 1';; *CRASH*) end='kill -KILL $$';; esac";
      "printf '%s\\n' '#!/bin/sh' 'for a in \"$@\"; do printf \"[%s] \" \"$a\"; done' 'read l; echo \"ran, read: $l, seed ${MARCH_PROP_SEED-none}, skip ${MARCH_SKIP_PROPERTIES-none}, grant ${MARCH_GRANT-none}\"' 'echo on stderr >&2' \"$end\" > \"$out\" && chmod +x \"$out\"" ]

(* (name, the directory forge runs in, how the tree is made, the environment, the forms). *)
let test_trees =
  let all = String.concat " && " in
  let package ?(rest = "") name = Printf.sprintf "[package]\nname = \"%s\"\n%s" name rest in
  let lib name = Printf.sprintf "[package]\nname = \"%s\"\ntype = \"lib\"\n" name in
  let a_test name = Printf.sprintf "mod %s do\n  test \"t\" do assert true end\nend\n" name in
  let suite dir =
    all
      [ check_file (dir ^ "/forge.toml") (package "p"); check_file (dir ^ "/lib/p.march") (good "P"); check_file (dir ^ "/lib/sub/q.march") (good "Q");
        check_file (dir ^ "/test/test_a.march") (a_test "TestA"); check_file (dir ^ "/test/sub/b_test.march") (a_test "TestB"); check_file (dir ^ "/test/test_c.march") (a_test "TestC");
        check_file (dir ^ "/test/helper.march") (good "Helper"); check_file (dir ^ "/test/sub/deep/more.march") (good "More"); check_file (dir ^ "/test/notes.txt") "x" ]
  in
  let one ?(rest = "") ?(source = good "P") test = all [ check_file "p/forge.toml" (package ~rest "p"); check_file "p/lib/p.march" source; check_file "p/test/test_a.march" test ] in
  (* Every test file is an ordinary module: whichever comes first, the others
     can use its functions, `let`s, types and constructors.  Only [test_b]
     declares the files it reads. *)
  let test_files_as_peers =
    all [ check_file "p/forge.toml" (package "p"); check_file "p/lib/p.march" (good "P");
          check_file "p/test/test_a.march" "mod TestA do\n  let base = 10\n  type Colour = Red | Shade(Int)\n  derive Eq for Colour\n  fn one(n : Int) : Int do n + 1 end\n  test \"a calls b\" do assert (TestB.shade(1) == Shade(1)) end\nend\n";
          check_file "p/test/test_b.march" "mod TestB do\n  needs IO.FileRead\n  fn shade(n : Int) : TestA.Colour do TestA.Shade(n) end\n  test \"b uses a\" do assert (TestA.one(1) + TestA.base == 12) end\n  test \"b reads\" do\n    match File.read(\"forge.toml\") do\n      Ok(Ok(_)) -> assert true\n      _ -> assert false\n    end\n  end\nend\n";
          check_file "p/test/sub/c_test.march" "mod CTest do\n  test \"c\" do assert (TestHelpers.next(TestHelpers.start) + Support.three() == 9) end\nend\n";
          check_file "p/test/test_helpers.march" "mod TestHelpers do\n  let start = 5\n  fn next(n : Int) : Int do n + 1 end\nend\n";
          check_file "p/test/support.march" "mod Support do\n  fn three() : Int do 3 end\nend\n" ] in
  let lemma text = "mod P do\n  @[lemma]\n  -- " ^ text ^ "\nend\n" in
  [ ("a suite", "p", suite "p", "",
      [ "test"; "test --verbose --filter 'a b' --seed 7"; "test --skip-properties"; "test --release"; "test --coverage --seed 'x y'"; "test --reflection-parity"; "test test/test_a.march";
        "test test/sub/b_test.march ./test/test_a.march"; "test test/test_a.march test/test_a.march"; "test test/sub"; "test test"; "test test/test_a.march test/gone.march"; "test test/helper.march"; "test lib"; "interactive"; "i" ]);
    ("from a subdirectory", "p/test", suite "p", "", [ "test"; "test test_a.march"; "test sub"; "interactive" ]);
    ("the interpreter, asked for", "p", suite "p", "MARCH_TEST_INTERPRETER=1", [ "test"; "test --verbose --filter x --skip-properties --release"; "test test/test_a.march" ]);
    ("the interpreter, not asked for", "p", suite "p", "MARCH_TEST_INTERPRETER=0", [ "test" ]);
    ("a grant in the environment", "p", suite "p", "MARCH_GRANT='IO.Console, IO.Clock'", [ "test"; "test --coverage"; "test --reflection-parity"; "interactive" ]);
    ("a path with a space and a quote", "it's p", suite "it's p", "", [ "test"; "test test/test_a.march"; "test --reflection-parity"; "interactive" ]);
    ("a selection staged before", "p", all [ suite "p"; "mkdir -p p/.march/build/test-selected && echo old > p/.march/build/test-selected/test_old.march" ], "", [ "test test/test_c.march" ]);
    ("a test outside test/", "p", all [ suite "p"; check_file "p/other/x_test.march" (a_test "X") ], "", [ "test other/x_test.march"; "test other"; "test other/x_test.march test/test_a.march" ]);
    ("links: a helper, a test that leads nowhere, a loop", "p", all [ suite "p"; "ln -s ../lib/p.march p/test/linked.march && ln -s /nowhere-at-all p/test/test_gone.march && ln -s /nowhere-at-all p/test/gone_helper.march && ln -s . p/test/loop && ln -s test_a.march p/test/test_again.march" ], "",
      [ "test"; "test test/test_a.march"; "test test/test_again.march"; "test test/test_gone.march" ]);
    ("test/ is a link itself", "p", all [ suite "p"; "mv p/test elsewhere && ln -s ../elsewhere p/test && ln -s test_a.march p/test/test_again.march" ], "", [ "test"; "test test/test_a.march"; "test test/sub" ]);
    ("a link that leads nowhere in lib/, and a loop", "p", all [ suite "p"; "ln -s /nowhere-at-all p/lib/gone.march && ln -s .. p/lib/up && mkdir p/src && echo x > p/src/s.march" ], "", [ "test"; "test --reflection-parity" ]);
    ("a test program that fails", "p", one ~source:(lemma "x") "-- FAIL\n", "", [ "test"; "test --coverage" ]);
    ("a test program that is killed", "p", one "-- CRASH\n", "", [ "test" ]);
    ("a test that does not compile", "p", one "-- NOBUILD\n", "", [ "test --reflection-parity" ]);
    ("lemmas", "p", one ~source:(lemma "x") (a_test "TestA"), "", [ "test"; "test --reflection-parity" ]);
    ("a false lemma and one whose check fails", "p", all [ one ~source:(lemma "lemma-test RED") (a_test "TestA"); check_file "p/src/s.march" (lemma "lemma-test BROKEN"); check_file "p/lib/r.march" "mod R do\n\t@[lemma]\t\nend\n";
        check_file "p/lib/none.march" "-- @[lemma]\n-- lemma-test RED\n" ], "", [ "test" ]);
    ("parity: a mismatch, and a failed check", "p", all [ one ~source:"-- parity RED\n" (a_test "TestA"); check_file "p/src/s.march" "-- parity BROKEN\n"; check_file "p/src/t.march" "-- parity RED\n@[lemma]\n" ], "", [ "test --reflection-parity" ]);
    ("parity: nothing compared", "p", one ~source:"-- parity NOTHING\n" (a_test "TestA"), "", [ "test --reflection-parity" ]);
    ("parity: nothing compared in one file of two", "p", all [ one ~source:"-- parity NOTHING\n" (a_test "TestA"); check_file "p/src/s.march" (good "S") ], "", [ "test --reflection-parity" ]);
    ("parity: no source files", "p", all [ check_file "p/forge.toml" (package "p"); check_file "p/test/test_a.march" (a_test "TestA") ], "", [ "test --reflection-parity" ]);
    ("no test/", "p", all [ check_file "p/forge.toml" (lib "p"); "mkdir p/empty" ], "", [ "test"; "test empty"; "test gone_test.march"; "interactive" ]);
    ("no test files", "p", all [ check_file "p/forge.toml" (lib "p"); check_file "p/test/helper.march" (good "H") ], "", [ "test" ]);
    ("no project", "p", all [ check_file "p/test/test_a.march" (a_test "TestA"); check_file "p/x.march" "-- FAIL\n" ], "", [ "test"; "test --seed 3 x.march"; "test --release test"; "interactive" ]);
    ("no project and no test/", "p", "mkdir p", "", [ "test"; "test x.march"; "interactive" ]);
    ("a forge.toml that cannot be read", "p", all [ check_file "p/forge.toml" "[package\n"; check_file "p/test/test_a.march" (a_test "TestA") ], "", [ "test"; "test test/test_a.march"; "interactive" ]);
    ("a forge.toml that is refused", "p", all [ check_file "p/forge.toml" (package "p" ^ "[deps]\nd = { path = \"../d\", grant = 3 }\n"); check_file "p/test/test_a.march" (a_test "TestA") ], "", [ "test"; "test test/test_a.march"; "interactive" ]);
    ("a workspace", ".", all [ check_file "forge.toml" "[workspace]\nmembers = [\"p\", \"q\"]\n"; suite "p"; suite "q" ], "", [ "test --verbose"; "test -p q" ]);
    ("generated files, config/, [refine] and [[ffi]]", "p",
      all [ one ~rest:"[refine]\nrlimit = 5\n[[ffi]]\nsources = [\"shim.c\"]\nlink = [\"-lm\"]\n" (a_test "TestA"); check_file "p/shim.c" "int x;\n"; check_file "p/.forge/generated/g.march" (good "G"); check_file "p/config/c.march" (good "C") ], "",
      [ "test"; "test --coverage"; "interactive" ]);
    ("a preprocessor", "p", all [ one ~rest:"[preprocessors]\n\".txt\" = \"pp\"\n" (a_test "TestA"); "printf '#!/bin/sh\\ncp $1 $2\\n' > bin/pp && chmod +x bin/pp"; check_file "p/lib/t.txt" (good "T"); "ln -s /nowhere-at-all p/lib/gone.txt" ], "", [ "test" ]);
    ("dependencies of each kind, with grants and an unknown key", "p",
      all [ check_file "p/forge.toml" (package "p" ^ "colour = 1\n[deps]\nd = { path = \"../d\", grant = [\"IO.Console\"] }\n[dev-deps]\ne = { path = \"../e\" }\n[test-deps]\nt = { path = \"../t\", grant = [] }\n[dev-only-deps]\no = { path = \"../o\" }\n");
            check_file "p/lib/p.march" (good "P"); check_file "p/test/test_a.march" (a_test "TestA"); check_file "d/forge.toml" (lib "d" ^ "shape = 2\n[deps]\nf = { path = \"../f\" }\n"); check_file "d/lib/d.march" (good "D");
            check_file "e/forge.toml" (lib "e"); check_file "e/lib/e.march" (good "E"); check_file "f/forge.toml" (lib "f"); check_file "f/lib/f.march" (good "F"); check_file "t/forge.toml" (lib "t"); check_file "t/lib/t.march" (good "T");
            check_file "o/forge.toml" (lib "o"); check_file "o/lib/o.march" (good "O") ], "", [ "test"; "test --coverage"; "interactive" ]);
    ("a grant that cannot be placed", "p", all [ check_file "p/forge.toml" (package "p" ^ "[deps]\nghost = { path = \"../ghost\", grant = [] }\n"); check_file "p/lib/p.march" (good "P"); check_file "p/test/test_a.march" (a_test "TestA") ], "", [ "test"; "interactive" ]);
    ("an entry the REPL refuses", "p", all [ check_file "p/forge.toml" (package "p"); check_file "p/lib/p.march" "-- FAIL\n" ], "", [ "interactive" ]);
    ("the real compiler", "p", all [ check_file "p/forge.toml" (package "p"); check_file "p/lib/p.march" (good "P"); check_file "p/test/test_a.march" "mod TestA do\n  test \"one\" do assert (P.one() == 1) end\nend\n";
        check_file "p/test/test_b.march" "mod TestB do\n  test \"two\" do assert (P.one() == 2) end\nend\n" ], "", [ "test"; "test test/test_a.march --verbose" ]);
    ("the real compiler: test files as modules", "p", test_files_as_peers, "", [ "test"; "test test/sub/c_test.march" ]);
    ("the real compiler, interpreting: test files as modules", "p", test_files_as_peers, "MARCH_TEST_INTERPRETER=1", [ "test"; "test test/sub/c_test.march" ]) ]

let test_test_agrees () =
  let forge = Filename.quote (resolve "MARCH_TEST_FORGE_BIN") in
  let march_forge = Filename.quote (forge_march_program ()) in
  let t = Filename.temp_dir "forge_march_test_cmd" "" in
  let c = Filename.concat t "c" in
  let path = Printf.sprintf "TMPDIR=%s PATH=%s:\"$PATH\"" (Filename.quote (Filename.concat c "tmp")) (Filename.quote (Filename.concat c "bin")) in
  let inspect =
    "echo calls:; cat calls.log; echo files:; find . -path ./bin -prune -o -path ./tmp -prune -o -path '*/.march/cas' -prune -o -print | sort; echo links:; find . -type l -exec readlink {} ';' | sort; \
     echo kept:; ls tmp; for f in */.forge/dep-grants-*; do [ -f \"$f\" ] && { echo \"== $f\"; cat \"$f\"; }; done"
  in
  let has needle text =
    let n = String.length needle and m = String.length text in
    let rec at i = i + n <= m && (String.sub text i n = needle || at (i + 1)) in
    at 0
  in
  let count = Hashtbl.create 16 in
  let saw what yes = if yes then Hashtbl.replace count what (1 + Option.value ~default:0 (Hashtbl.find_opt count what)) in
  let setup march tree = String.concat " && " [ "mkdir -p tmp"; march; tree ] in
  let with_input form = Printf.sprintf "sh -c %s" (Filename.quote (Printf.sprintf "echo 'a line' | %s %s" forge form)) in
  List.iter
    (fun (name, dir, tree, vars, forms) ->
      let real = String.starts_with ~prefix:"the real compiler" name in
      let must_pass = String.ends_with ~suffix:"test files as modules" name in
      let march = if real then march_script [ Printf.sprintf "exec %s \"$@\"" (Filename.quote (resolve "MARCH_TEST_BIN")) ] else test_stand_in in
      List.iter
        (fun form ->
          let outcome bin =
            let status, out, err, left = fresh_outcome t ~setup:(setup march tree) ~inspect ~dir ~env:(String.concat " " [ "FORGE_MARCH_BIN=" ^ bin; path; vars ]) (with_input form) in
            (status, mask_times out, err, left)
          in
          (* The compiler says whether its own cache had the result. *)
          if real then ignore (outcome "off");
          let ((status, out, err, left) as ocaml) = outcome "off" in
          if has "uncaught exception" err then Alcotest.failf "%s, `forge %s`: %s" name form err;
          if must_pass && (status <> 0 || not (has "0 failures" out || has " passed ===" out)) then
            Alcotest.failf "%s, `forge %s` failed (%d):\n%s%s" name form status out err;
          check_same_outcome (Printf.sprintf "%s, `forge %s`" name form) ocaml (outcome march_forge);
          saw "ran a program" (has "ran, read: a line" out && has "on stderr" err);
          saw "interpreted" (has "interpreted test" out);
          saw "a REPL" (has "repl read: a line" out);
          saw "failed" (status <> 0);
          saw "staged" (has "test-selected/test_" left);
          saw "parity" (has "parity: " out);
          saw "lemmas" (has "lemma-test: " out);
          saw "skipped properties" (has "skip 1" out);
          saw "a grant passed on" (has "grant IO.Console, IO.Clock" out))
        forms)
    test_trees;
  List.iter
    (fun (what, least) ->
      let n = Option.value ~default:0 (Hashtbl.find_opt count what) in
      if n < least then Alcotest.failf "only %d outcomes: %s" n what)
    [ ("ran a program", 30); ("interpreted", 9); ("a REPL", 9); ("failed", 17); ("staged", 9); ("parity", 8); ("lemmas", 3); ("skipped properties", 1); ("a grant passed on", 2) ];
  (* What forge passes on, and what it does with a failure. *)
  let fake = Filename.concat t "fake" in
  write fake "#!/bin/sh\nprintf 'got:'; while [ $# -gt 0 ]; do [ \"$1\" = --error-file ] && { printf 'made up' > \"$2\"; shift 2; continue; }; printf ' [%s]' \"$1\"; shift; done; echo\nexit 7\n";
  ignore (sh t "chmod +x fake");
  let _, _, suite, _, _ = List.hd test_trees in
  List.iter
    (fun (form, passed) ->
      let status, out, err, _ = fresh_outcome t ~setup:(setup test_stand_in suite) ~inspect:"true" ~dir:"p" ~env:("FORGE_MARCH_BIN=" ^ Filename.quote fake ^ " " ^ path) (forge ^ " " ^ form) in
      Alcotest.(check (triple int string string)) ("forge " ^ form ^ ": what the program is given") (1, "got: " ^ passed ^ "\n", "error: made up\n") (status, out, err))
    [ ("test", "[--check-deps] [test]"); ("test -v --release --skip-properties --filter 'a b' test/sub 'x y'", "[--check-deps] [test] [--verbose] [--skip-properties] [--release] [--filter] [a b] [--file] [test/sub] [--file] [x y]");
      ("test --coverage --seed 7 --reflection-parity", "[--check-deps] [test] [--coverage] [--reflection-parity] [--seed] [7]");
      ("test --affected", "[--check-deps] [test] [--affected]"); ("test --affected --explain --release", "[--check-deps] [test] [--release] [--affected] [--explain]"); ("interactive", "[--check-deps] [interactive]") ];
  ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote t)))

(* ── `forge bench` ────────────────────────────────────────────────────── *)

(* A `march` whose answer is in the source: the program it makes prints how
   it was started and sleeps for SLEEP, fails for FAIL, is killed for CRASH;
   WARN compiles with a warning and NOBUILD does not compile. *)
let bench_stand_in =
  march_script
    [ "while [ $# -gt 0 ]; do [ \"$1\" = -o ] && out=$2; last=$1; shift; done"; "[ -f \"$last\" ] || exit 4"; "text=$(cat \"$last\")"; "echo compiled";
      "case \"$text\" in *WARN*) echo \"$last:1:1: warning: made up\" >&2;; *NOBUILD*) echo \"$last:1:1: error: made up\" >&2; exit 3;; esac";
      "end='exit 0'; case \"$text\" in *FAIL*) end='exit 1';; *CRASH*) end='kill -KILL $$';; *SLEEP*) end='sleep 1';; esac";
      "printf '%s\\n' '#!/bin/sh' 'read l; echo \"ran $0 $# read: $l, grant ${MARCH_GRANT-none}\"' 'echo on stderr >&2' \"$end\" > \"$out\" && chmod +x \"$out\"" ]

(* [text] with the decimals of every time, `N.NNNs` or `N.NNNNNN`, as `#`. *)
let mask_bench text =
  let digits = Str.regexp "[0-9]+\\.\\([0-9][0-9][0-9][0-9][0-9][0-9]\\|[0-9][0-9][0-9]s\\)" in
  Str.global_substitute digits (fun s -> if String.length (Str.matched_group 1 s) = 6 then "#.######" else "#.###s") text

let bench_trees =
  let all = String.concat " && " in
  let package ?(rest = "") name = Printf.sprintf "[package]\nname = \"%s\"\n%s" name rest in
  let lib name = Printf.sprintf "[package]\nname = \"%s\"\ntype = \"lib\"\n" name in
  let project = all [ check_file "p/forge.toml" (package "p"); check_file "p/lib/p.march" (good "P") ] in
  let suite = all [ project; check_file "p/bench/tree.march" "-- one\n"; check_file "p/bench/fib.march" "-- WARN\n"; check_file "p/bench/fib_big.march" "-- SLEEP\n"; check_file "p/bench/notes.txt" "x"; check_file "p/bench/more/deep.march" "x" ] in
  [ ("a suite", "p", suite, "", [ "bench"; "bench fib"; "bench fib_big"; "bench --json"; "bench ee --json"; "bench nothing"; "bench 'no \"such\"'"; "bench ''"; "bench .march" ]);
    ("from a subdirectory", "p/bench", suite, "", [ "bench tree" ]);
    ("a grant and a setting in the environment", "p", suite, "MARCH_GRANT=IO.Console MARCH_PMAP_THRESHOLD=9", [ "bench tree" ]);
    ("a Rust crate, which cargo builds", "p",
      all [ check_file "p/forge.toml" (package ~rest:"[[ffi.rust]]\ncrate = \"native/a\"\nlib = \"a\"\n" "p"); check_file "p/native/a/Cargo.toml" "x"; check_file "p/bench/a.march" "x";
            "printf '#!/bin/sh\\necho cargo says hello\\nmkdir -p target/release && echo x > target/release/liba.a\\n' > bin/cargo && chmod +x bin/cargo" ], "", [ "bench"; "bench --json"; "bench nothing --json" ]);
    ("one fails, one is killed, one does not compile", "p", all [ suite; check_file "p/bench/a.march" "-- FAIL\n"; check_file "p/bench/b.march" "-- CRASH\n"; check_file "p/bench/c.march" "-- NOBUILD\n" ], "", [ "bench"; "bench --json"; "bench b"; "bench c" ]);
    ("odd names", "it's p", all [ check_file "it's p/forge.toml" (package "p"); check_file "it's p/bench/it's \"q\".march" "x"; check_file "it's p/bench/a.b.march" "x"; check_file "it's p/bench/.march" "x"; check_file "it's p/bench/caf\195\169.march" "x" ], "", [ "bench"; "bench --json" ]);
    ("a link that leads nowhere, and a directory", "p", all [ suite; "ln -s /nowhere-at-all p/bench/gone.march && mkdir p/bench/dir.march" ], "", [ "bench gone"; "bench dir" ]);
    ("no bench/", "p", project, "", [ "bench"; "bench --json" ]);
    ("a bench that is a file", "p", all [ project; "echo x > p/bench" ], "", [ "bench" ]);
    ("no project", "p", check_file "p/bench/a.march" "x", "", [ "bench" ]);
    ("a forge.toml that is refused", "p", all [ check_file "p/forge.toml" (package "p" ^ "[deps]\nd = { path = \"../d\", grant = 3 }\n"); check_file "p/bench/a.march" "x" ], "", [ "bench" ]);
    ("pin_main and [[ffi]]", "p", all [ check_file "p/forge.toml" (package ~rest:"pin_main = true\n[[ffi]]\nsources = [\"shim.c\"]\nlink = [\"-lm\"]\n" "p"); check_file "p/shim.c" "int x;\n"; check_file "p/bench/a.march" "x" ], "", [ "bench" ]);
    ("dependencies, with a grant and an unknown key", "p",
      all [ check_file "p/forge.toml" (package "p" ^ "colour = 1\n[deps]\nd = { path = \"../d\", grant = [\"IO.Console\"] }\n[dev-deps]\ne = { path = \"../e\" }\n"); check_file "p/bench/a.march" "x"; check_file "d/forge.toml" (lib "d" ^ "shape = 2\n"); check_file "d/lib/d.march" (good "D"); check_file "e/forge.toml" (lib "e"); check_file "e/lib/e.march" (good "E") ], "", [ "bench" ]);
    ("a grant that cannot be placed", "p", all [ check_file "p/forge.toml" (package "p" ^ "[deps]\nghost = { path = \"../ghost\", grant = [] }\n"); check_file "p/bench/a.march" "x" ], "", [ "bench"; "bench nothing" ]);
    ("the real compiler", "p", all [ project; check_file "p/bench/a.march" (exit_program "A" 0) ], "", [ "bench"; "bench --json" ]) ]

let test_bench_agrees () =
  let forge = Filename.quote (resolve "MARCH_TEST_FORGE_BIN") in
  let march_forge = Filename.quote (forge_march_program ()) in
  let t = Filename.temp_dir "forge_march_bench" "" in
  let c = Filename.concat t "c" in
  let path = Printf.sprintf "TMPDIR=%s PATH=%s:\"$PATH\"" (Filename.quote (Filename.concat c "tmp")) (Filename.quote (Filename.concat c "bin")) in
  let inspect =
    "echo calls:; cat calls.log; echo files:; find . -path ./bin -prune -o -path ./tmp -prune -o -path '*/.march/cas' -prune -o -print | sort; \
     echo kept:; ls tmp; for f in */.forge/dep-grants-*; do [ -f \"$f\" ] && { echo \"== $f\"; cat \"$f\"; }; done"
  in
  let has needle text = match Str.search_forward (Str.regexp_string needle) text 0 with _ -> true | exception Not_found -> false in
  let setup march tree = String.concat " && " [ "mkdir -p tmp"; march; tree ] in
  let ran = ref 0 and failed = ref 0 and none = ref 0 and timed = ref 0 and parsed = ref 0 in
  List.iter
    (fun (name, dir, tree, vars, forms) ->
      let real = name = "the real compiler" in
      let march = if real then march_script [ Printf.sprintf "exec %s \"$@\"" (Filename.quote (resolve "MARCH_TEST_BIN")) ] else bench_stand_in in
      List.iter
        (fun form ->
          let where = Printf.sprintf "%s, `forge %s`" name form in
          let raw bin =
            fresh_outcome t ~setup:(setup march tree) ~inspect ~dir ~env:(String.concat " " [ "FORGE_MARCH_BIN=" ^ bin; path; vars ])
              (Printf.sprintf "sh -c %s" (Filename.quote (Printf.sprintf "echo 'a line' | %s %s" forge form)))
          in
          let mask (status, out, err, left) = (status, mask_bench out, err, left) in
          if real then ignore (raw "off");
          let ((status, out, err, _) as ocaml) = mask (raw "off") in
          if has "uncaught exception" err then Alcotest.failf "%s: %s" where err;
          let ((_, march_out, _, _) as handed) = raw march_forge in
          check_same_outcome where ocaml (mask handed);
          (* With --json, stdout is the report and nothing else. *)
          if has "--json" form then begin
            match Yojson.Safe.from_string march_out with
            | `List items ->
              incr parsed;
              if has "caf" tree && not (List.exists (function `Assoc l -> List.assoc_opt "name" l = Some (`String "caf\195\169") | _ -> false) items) then
                Alcotest.failf "%s: a name that is not ASCII is wrong in %s" where march_out
            | _ -> Alcotest.failf "%s: not a JSON array: %s" where march_out
            | exception Yojson.Json_error e when status = 0 || has "FAIL" tree -> Alcotest.failf "%s: stdout is not JSON (%s): %s" where e march_out
            | exception Yojson.Json_error _ -> ()
          end;
          (* The time itself: the program that sleeps a second took at least
             that, and one that does not, run after it, took less.  Times
             counted from the start of forge would only grow. *)
          let took name =
            match Str.search_forward (Str.regexp ("^  " ^ name ^ " +\\([0-9.]+\\)s")) march_out 0 with
            | _ -> Some (float_of_string (Str.matched_group 1 march_out))
            | exception Not_found -> None
          in
          (match took "fib_big", took "tree" with
           | Some slow, quick ->
             incr timed;
             if slow < 1. then Alcotest.failf "%s: a program that sleeps 1 s took %f s" where slow;
             (match quick with
              | Some quick when quick >= slow -> Alcotest.failf "%s: a program that sleeps 1 s took %f s, and one that does nothing %f s" where slow quick
              | _ -> ())
           | None, _ -> ());
          if has "ran " (out ^ err) && has "on stderr" err then incr ran;
          if status <> 0 then incr failed;
          if has "no benchmarks found" (out ^ err) then incr none)
        forms)
    bench_trees;
  List.iter
    (fun (what, n, least) -> if n < least then Alcotest.failf "only %d %s" n what)
    [ ("runs ran a benchmark", !ran, 14); ("runs failed", !failed, 8); ("runs had nothing to run", !none, 6); ("times were checked", !timed, 3); ("reports were read as JSON", !parsed, 7) ];
  let fake = Filename.concat t "fake" in
  write fake "#!/bin/sh\nprintf 'got:'; while [ $# -gt 0 ]; do [ \"$1\" = --error-file ] && { printf 'made up' > \"$2\"; shift 2; continue; }; printf ' [%s]' \"$1\"; shift; done; echo\nexit 7\n";
  ignore (sh t "chmod +x fake");
  let _, _, suite, _, _ = List.hd bench_trees in
  List.iter
    (fun (form, passed) ->
      let status, out, err, _ = fresh_outcome t ~setup:(setup bench_stand_in suite) ~inspect:"true" ~dir:"p" ~env:("FORGE_MARCH_BIN=" ^ Filename.quote fake ^ " " ^ path) (forge ^ " " ^ form) in
      Alcotest.(check (triple int string string)) ("forge " ^ form ^ ": what the program is given") (1, "got: " ^ passed ^ "\n", "error: made up\n") (status, out, err))
    (* With --json, what is said about downloads must not be on stdout. *)
    [ ("bench", "[--check-deps] [bench]"); ("bench 'a b' --json", "[--check-deps] [--quiet] [bench] [--json] [--filter] [a b]") ];
  ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote t)))

(* ── `forge fix` and `forge query` ────────────────────────────────────── *)

(* A `march` that answers `--check-json` and `--report-contracts` for each
   file it is given with the lines kept in FILE.fixes, FILE.fixes2 on its
   second run and so on, `%` in them being the file's path.  It writes down
   each call. *)
let fix_stand_in =
  march_script
    [ "n=$(cat \"$(dirname \"$0\")/../count\" 2>/dev/null || echo 1)"; "echo $((n + 1)) > \"$(dirname \"$0\")/../count\"";
      "echo 'noise on stderr' >&2"; "echo 'not json'";
      "for f in \"$@\"; do k=$f.fixes; [ $n -gt 1 ] && k=$f.fixes$n; case \"$f\" in *.march) [ -f \"$k\" ] && sed \"s#%#$f#g\" \"$k\";; esac; done"; "exit 1" ]

let fix_line ?(code = "unused_binding") ?tier ?(file = "%") fix =
  Printf.sprintf {|{"severity":"warning","file":"%s","start_line":1,"message":"m","code":"%s","fix":{%s%s}}|} file code fix
    (match tier with Some t -> Printf.sprintf {|,"applicability":"%s"|} t | None -> "")

let insert ?file line text = Printf.sprintf {|"kind":"insert","after_line":%d,"text":%s%s|} line (March_forge.Json_text.quoted text) (match file with Some f -> Printf.sprintf {|,"file":"%s"|} f | None -> "")
let delete a b = Printf.sprintf {|"kind":"delete","start_line":%d,"end_line":%d|} a b
let replace ?file line a b text =
  Printf.sprintf {|"kind":"replace","start_line":%d,"start_col":%d,"end_line":%d,"end_col":%d,"text":%s%s|} line a line b (March_forge.Json_text.quoted text)
    (match file with Some f -> Printf.sprintf {|,"file":"%s"|} f | None -> "")
let multi edits = Printf.sprintf {|"kind":"multi","edits":[%s]|} (String.concat "," (List.map (Printf.sprintf "{%s}") edits))

(* (name, the directory forge runs in, the tree, the forms). *)
let fix_trees =
  let all = String.concat " && " in
  let toml ?(rest = "") kind = check_file "p/forge.toml" (Printf.sprintf "[package]\nname = \"p\"\ntype = \"%s\"\ncolour = 1\n%s" kind rest) in
  let five = "one\ntwo\nthree\nfour\nfive\n" in
  let fixes ?(n = "") file lines = check_file (file ^ ".fixes" ^ n) (String.concat "\n" lines ^ "\n") in
  let lib ?rest lines = all [ toml ?rest "lib"; check_file "p/lib/p.march" five; check_file "p/lib/q.march" "a\nb\n"; fixes "p/lib/p.march" lines ] in
  let usual = [ "fix"; "fix --dry-run" ] in
  let everything =
    [ fix_line (insert 2 "new line"); fix_line (delete 4 4); fix_line (replace 1 0 3 "ONE"); fix_line (replace 3 2 4 "XX"); fix_line (replace 3 0 1 "Y") ] in
  [ ("every kind of edit", "p", lib everything, [ "fix"; "fix --dry-run"; "fix -n"; "fix --contracts"; "fix --only unused_binding"; "fix --only other"; "fix --only other --contracts" ]);
    ("the same fix twice, and two on one line", "p", lib (everything @ everything @ [ fix_line (insert 2 "second"); fix_line (delete 1 2) ]), usual);
    ("two on one line, the first one first", "p", lib [ fix_line (replace 3 0 1 "longer"); fix_line (replace 3 2 4 ""); fix_line (insert 3 "after"); fix_line (delete 3 3) ], usual);
    ("edits outside the file", "p", lib [ fix_line (insert 6 "x"); fix_line (insert 0 "x"); fix_line (delete 4 9); fix_line (delete 3 2); fix_line (replace 9 0 1 "x"); fix_line (replace 5 2 99 "ZZ"); fix_line (replace 2 7 9 "end") ], usual);
    ("nothing to fix", "p", lib [], usual @ [ "fix --contracts" ]);
    ("only edits that cannot be applied", "p", lib [ fix_line (insert 99 "x") ], usual);
    ("guesses", "p", lib [ fix_line ~tier:"maybe-incorrect" (insert 1 "guess"); fix_line ~tier:"machine-applicable" (insert 2 "sure"); fix_line ~code:"rename:Old" ~tier:"has-placeholders" (insert 3 "named") ],
     usual @ [ "fix --only rename"; "fix --only rename,unused_binding"; "fix --only rename:Old" ]);
    ("edits of several files in one fix", "p",
     all [ lib [ fix_line (multi [ replace 1 0 0 "x"; insert 2 "y"; replace ~file:"../p/lib/q.march" 1 0 1 "A" ]); fix_line (insert ~file:"lib/q.march" 2 "c") ] ], usual);
    ("a file of another project", "p",
     all [ lib [ fix_line (insert ~file:"../p2/lib/z.march" 1 "not mine"); fix_line (insert ~file:"../other/o.march" 1 "not mine"); fix_line (insert 1 "mine") ];
           check_file "p2/lib/z.march" "z\n"; check_file "other/o.march" "o\n" ], usual);
    ("lines that are not a fix", "p",
     lib [ "{"; "[]"; "3"; {|{"file":"%"}|}; {|{"severity":"error","file":"%","message":"m","fix":null}|}; {|{"severity":"error","file":"%","fix":{"kind":"insert","after_line":1,"text":"no message"}}|};
           fix_line {|"kind":"rewrite"|}; fix_line {|"kind":"insert","after_line":"1","text":"x"|}; fix_line {|"kind":"multi","edits":3|}; fix_line (multi [ insert 1 "good"; {|"kind":"insert"|} ]);
           {|{"severity":"error","file":"%","message":"m","code":null,"fix":{"kind":"insert","after_line":1,"text":"no code"}}|} ], usual);
    ("text with quotes and accents", "p", lib [ fix_line (insert 1 "say \"caf\xc3\xa9\" \\ \t end"); fix_line (replace 2 0 3 "") ], usual);
    ("a file with no last newline, and an empty one", "p",
     all [ toml "lib"; "mkdir -p p/lib && printf 'one\\ntwo' > p/lib/p.march && : > p/lib/q.march"; fixes "p/lib/p.march" [ fix_line (insert 2 "three") ]; fixes "p/lib/q.march" [ fix_line (insert 1 "x") ] ], usual);
    ("a file that is a link", "p", all [ toml "lib"; check_file "real/r.march" five; "mkdir -p p/lib && ln -s ../../real/r.march p/lib/p.march && ln -s ../keep/k.march p/lib/k.march"; check_file "p/keep/k.march" five;
                                          fixes "p/lib/p.march" [ fix_line (insert 1 "outside") ]; fixes "p/lib/k.march" [ fix_line (insert 1 "inside") ] ], usual);
    ("fixes that uncover others", "p",
     all [ lib [ fix_line ~code:"deprecated:call" (insert 1 "first") ]; fixes ~n:"2" "p/lib/p.march" [ fix_line ~code:"reply_param_unannotated" (insert 2 "second") ]; fixes ~n:"3" "p/lib/p.march" [ fix_line (insert 3 "third") ];
           fixes ~n:"4" "p/lib/p.march" [ fix_line (insert 1 "never") ] ], usual @ [ "fix --only deprecated"; "fix --contracts" ]);
    ("fixes without end", "p", all (lib [ fix_line ~code:"deprecated" (insert 1 "1") ] :: List.map (fun n -> fixes ~n "p/lib/p.march" [ fix_line ~code:"deprecated" (insert 1 n) ]) [ "2"; "3"; "4"; "5"; "6"; "7" ]), [ "fix" ]);
    ("an app", "p", all [ toml ~rest:"entrypoint = \"main.march\"\n" "app"; check_file "p/main.march" "m\n"; check_file "p/lib/a.march" "a\n"; fixes "p/main.march" [ fix_line (insert 1 "x") ]; fixes "p/lib/a.march" [ fix_line (insert 1 "y") ] ], usual @ [ "fix --contracts" ]);
    ("an app whose entry is missing", "p", all [ toml ~rest:"entrypoint = \"gone.march\"\n" "app"; check_file "p/lib/a.march" "a\n"; fixes "p/lib/a.march" [ fix_line (insert 1 "y") ] ], usual);
    ("no files", "p", all [ toml "lib"; "mkdir -p p/lib" ], usual);
    ("no project", ".", "true", usual);
    ("contracts in some modules", "p", lib ~rest:"[contracts]\nno_alloc = [\"P.*\", \"Q's\"]\n" [ fix_line (insert 1 "@[no_alloc]") ], [ "fix --contracts"; "fix --contracts --dry-run" ]);
    ("a dependency", "p", all [ lib ~rest:"[deps]\nd = { path = \"../d\", grant = [\"IO.Console\"] }\n" [ fix_line (insert 1 "x"); fix_line (insert ~file:"../d/lib/d.march" 1 "not mine") ]; check_file "d/forge.toml" "[package]\nname = \"d\"\ntype = \"lib\"\nshape = 2\n"; check_file "d/lib/d.march" "d\n" ], usual);
    ("paths", ".",
     all [ check_file "a/x.march" five; check_file "a/sub/y.march" five; check_file "a/.hidden/z.march" five; check_file "a/_build/w.march" five; check_file "a/note.txt" "t\n"; "ln -s x.march a/link.march && ln -s . a/loop";
           fixes "a/x.march" (everything @ [ fix_line (insert ~file:"a/sub/y.march" 1 "from x"); fix_line (insert ~file:"b.march" 1 "not asked") ]); fixes "a/sub/y.march" [ fix_line (insert 1 "y") ]; check_file "b.march" five;
           fixes ~n:"3" "a/x.march" [ fix_line (insert 1 "again") ] ],
     [ "fix a"; "fix a --dry-run"; "fix a/x.march a/sub"; "fix a/x.march b.march"; "fix a a/link.march"; "fix gone"; "fix a/note.txt"; "fix --only other a"; "fix a --contracts" ]) ]

let fix_env c = Printf.sprintf "TMPDIR=%s PATH=%s:\"$PATH\"" (Filename.quote (Filename.concat c "tmp")) (Filename.quote (Filename.concat c "bin"))

let test_fix_agrees () =
  let forge = Filename.quote (resolve "MARCH_TEST_FORGE_BIN") in
  let march_forge = Filename.quote (forge_march_program ()) in
  let t = Filename.temp_dir "forge_march_fix" "" in
  let c = Filename.concat t "c" in
  let inspect = "echo calls:; cat calls.log; echo files:; find . -path ./bin -prune -o \\( -type f -o -type l \\) -print | sort | while read -r f; do case $f in *.march) ls -l \"$f\" | cut -c1-10;; esac; echo \"== $f\"; cat \"$f\"; done; ls -A tmp" in
  let has needle text = match Str.search_forward (Str.regexp_string needle) text 0 with _ -> true | exception Not_found -> false in
  let fixed = ref 0 and dry = ref 0 and nothing = ref 0 and failed = ref 0 and again = ref 0 in
  List.iter
    (fun (name, dir, tree, forms) ->
      List.iter
        (fun form ->
          let where = Printf.sprintf "%s, `forge %s`" name form in
          let outcome ?(run = forge ^ " " ^ form) env = fresh_outcome t ~setup:("mkdir -p tmp && " ^ fix_stand_in ^ " && " ^ tree) ~inspect ~dir ~env:(env ^ " " ^ fix_env c) run in
          let ((status, out, _, left) as ocaml) = outcome "FORGE_MARCH_BIN=off" in
          check_same_outcome where ocaml (outcome ("FORGE_MARCH_BIN=" ^ march_forge));
          if has "not mine" left && not (has "\nnot mine\n" (Str.global_replace (Str.regexp "{.*}") "" left)) then ()
          else if has "not mine" left then Alcotest.failf "%s: a file of another project was changed" where;
          if has "would fix" out then incr dry else if has "applied" out then incr fixed;
          if has "no auto-fixable" out || has "no allocation contracts" out then incr nothing;
          if status <> 0 then incr failed;
          if List.length (Str.split (Str.regexp_string "--check-json") left) > 2 then incr again)
        forms)
    fix_trees;
  List.iter
    (fun (what, n, least) -> if n < least then Alcotest.failf "only %d %s" n what)
    [ ("runs changed files", !fixed, 20); ("dry runs found something", !dry, 12); ("runs found nothing", !nothing, 8); ("runs failed", !failed, 8); ("runs asked the compiler again", !again, 4) ];
  (* MARCH_BIN names another compiler, and what forge passes on. *)
  let name, dir, tree, _ = List.hd fix_trees in
  let with_bin env = fresh_outcome t ~setup:("mkdir -p tmp other && " ^ fix_stand_in ^ " && mv bin/march 'other/my march' && " ^ tree) ~inspect ~dir ~env:(env ^ " MARCH_BIN=" ^ Filename.quote (Filename.concat c "other/my march") ^ " " ^ fix_env c) (forge ^ " fix") in
  let ((_, out, _, _) as ocaml) = with_bin "FORGE_MARCH_BIN=off" in
  if not (has "applied" out) then Alcotest.failf "MARCH_BIN was not used: %s" out;
  check_same_outcome (name ^ ", MARCH_BIN") ocaml (with_bin ("FORGE_MARCH_BIN=" ^ march_forge));
  ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote t)))

(* A `march` that prints what it was asked and ends as the query says. *)
let query_stand_in = march_script [ "echo \"march $*\""; "echo on stderr >&2"; "case \"$*\" in *verify*) exit 1;; *three*) exit 3;; esac"; "exit 0" ]

let query_trees =
  let all = String.concat " && " in
  let toml ?(rest = "") kind = check_file "p/forge.toml" (Printf.sprintf "[package]\nname = \"p\"\ntype = \"%s\"\ncolour = 1\n%s" kind rest) in
  let app ?rest () = all [ toml ?rest "app"; check_file "p/lib/p.march" (good "P") ] in
  let hot = "[hot-reload]\nsocket = \"s\"\nssh_host = \"h\"\npublic_key = \"k3y\"\nmodule_prefix = \"P\"\n" in
  let usual = [ "query fn P.one"; "query fn P.one --release" ] in
  [ ("an app", "p", app (), "",
     usual @ [ "query verify"; "query fn three"; "query key --json"; "query fn P.one --at tir-perceus"; "query repr 'A (B)' --target js --release"; "query fn P.one lib/p.march"; "query fn P.one -- --no-opt";
               "query fn P.one -- --opt 2"; "query fn P.one -- --target=js"; "query why-miss --target amd64" ]);
    ("an app, asked from below, with the environment's flags", "p/lib", app (), "MARCH_PMAP_THRESHOLD=9 MARCH_JS_INT_CHECK=1", usual @ [ "query key --target js" ]);
    ("hot reload and a pinned main", "p", app ~rest:("pin_main = true\n" ^ hot) (), "", usual);
    ("a library with hot reload", "p", all [ toml ~rest:hot "lib"; check_file "p/lib/p.march" (good "P") ], "", usual @ [ "query fn P.one lib/p.march"; "query fn P.one lib/p.march --release" ]);
    ("an entry that is missing", "p", app ~rest:"entrypoint = \"gone.march\"\n" (), "", usual @ [ "query fn P.one lib/p.march" ]);
    ("a topology a build has written", "p", all [ app (); check_file "p/topology.toml" "x"; check_file "p/.forge/topology.json" "{}" ], "", usual);
    ("a topology no build has written", "p", all [ app (); check_file "p/topology.toml" "x" ], "", usual);
    ("protocols", "p", all [ app (); check_file "p/lib/proto.march" "mod Pr do\n  -- @[endpoints]\nend\n"; check_file "p/.forge/protocols/b.json" "{}"; check_file "p/.forge/protocols/a's.json" "{}"; check_file "p/.forge/protocols/c.txt" "" ], "", usual);
    ("protocols kept, none declared", "p", all [ app (); check_file "p/.forge/protocols/b.json" "{}" ], "", usual);
    ("C code", "p", all [ app ~rest:"[[ffi]]\nsources = [\"c/x.c\"]\nlink = [\"-lm\"]\n" (); check_file "p/c/x.c" "int x;\n" ], "", usual);
    ("a dependency", "p", all [ app ~rest:"[deps]\nd = { path = \"../d\", grant = [] }\n[dev-deps]\ne = { path = \"../e\" }\n" (); check_file "d/forge.toml" "[package]\nname = \"d\"\ntype = \"lib\"\nshape = 2\n"; check_file "d/lib/d.march" (good "D");
                                check_file "e/forge.toml" "[package]\nname = \"e\"\ntype = \"lib\"\n"; check_file "e/lib/e.march" (good "E") ], "", usual);
    ("a missing git dependency", "p", all [ app ~rest:"[deps]\nd = { git = \"nowhere\", branch = \"main\" }\n" () ], "", usual @ [ "--offline query fn P.one" ]);
    ("a manifest that is rejected", "p", check_file "p/forge.toml" "[package\n", "", usual @ [ "query fn P.one lib/p.march" ]);
    ("no project", ".", check_file "f.march" (good "F"), "MARCH_PMAP_THRESHOLD=9", usual @ [ "query fn F.one f.march"; "query fn F.one f.march --release --target js" ]) ]

let test_query_agrees () =
  let forge = Filename.quote (resolve "MARCH_TEST_FORGE_BIN") in
  let march_forge = Filename.quote (forge_march_program ()) in
  let t = Filename.temp_dir "forge_march_query" "" in
  let c = Filename.concat t "c" in
  let inspect = "echo calls:; cat calls.log; find . -path ./bin -prune -o -print | sort; ls -A tmp; for f in p/.forge/dep-grants-*; do [ -f \"$f\" ] && cat \"$f\"; done" in
  let has needle text = match Str.search_forward (Str.regexp_string needle) text 0 with _ -> true | exception Not_found -> false in
  let asked = ref 0 and failed = ref 0 and three = ref 0 in
  List.iter
    (fun (name, dir, tree, vars, forms) ->
      List.iter
        (fun form ->
          let where = Printf.sprintf "%s, `forge %s`" name form in
          let outcome bin = fresh_outcome t ~setup:("mkdir -p tmp && " ^ query_stand_in ^ " && " ^ tree) ~inspect ~dir ~env:(Printf.sprintf "FORGE_MARCH_BIN=%s %s %s" bin (fix_env c) vars) (forge ^ " " ^ form) in
          let ((status, out, _, _) as ocaml) = outcome "off" in
          check_same_outcome where ocaml (outcome march_forge);
          if has "march query" out then incr asked;
          if status = 3 then incr three;
          if status <> 0 then incr failed)
        forms)
    query_trees;
  Alcotest.(check int) "the compiler's own status 3 is passed on" 1 !three;
  (* The flags forge gives itself, refused by the program too. *)
  let _, dir, tree, _, _ = List.hd query_trees in
  List.iter
    (fun args ->
      let run env cmd = fresh_outcome t ~setup:("mkdir -p tmp && " ^ query_stand_in ^ " && " ^ tree) ~inspect ~dir ~env:(env ^ " " ^ fix_env c) cmd in
      let s1, o1, e1, _ = run "FORGE_MARCH_BIN=off" (forge ^ " query " ^ args) and s2, o2, e2, _ = run "" (march_forge ^ " query " ^ args) in
      if not (has "is set by" e1) then Alcotest.failf "forge query %s: %s" args e1;
      Alcotest.(check int) ("the program alone, query " ^ args ^ ": status") s1 s2;
      Alcotest.(check string) ("the program alone, query " ^ args ^ ": stdout") o1 o2;
      (* forge has read the manifest by then, and warned about it. *)
      let error text = String.concat "\n" (List.filter (String.starts_with ~prefix:"error:") (String.split_on_char '\n' text)) in
      Alcotest.(check string) ("the program alone, query " ^ args ^ ": stderr") (error e1) (error e2))
    [ "-- fn P.one --opt 2"; "-- fn P.one --opt=1"; "-- fn P.one --target js" ];
  if !asked < 30 then Alcotest.failf "only %d queries reached the compiler" !asked;
  if !failed < 10 then Alcotest.failf "only %d queries failed" !failed;
  ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote t)))

(* ── `forge outdated`, against a registry on the disk ─────────────────── *)

(* A registry client in shell.  It serves the directory $REG beside it: the
   metadata of package N is N.json, the archive of version V N-V.tar.gz.
   N.exit holds the status a request about N ends with, N-V.old says the
   registry has only the old address of that archive.  Each request is
   written down. *)
let shell_client =
  String.concat "\n"
    [ "#!/bin/sh"; "here=@HERE@; REG=$here/reg"; "[ -n \"$FORGE_TOKEN\" ] && echo 'the key is here' >> $here/requests.log";
      "answer() { # method url out: prints a status, or fails with one";
      "  p=${2#*/api/v1/packages/}; n=${p%%/*}; echo \"$FORGE_ACTION $1 $2\" >> $here/requests.log";
      "  [ -f \"$REG/$n.exit\" ] && return $(cat \"$REG/$n.exit\")";
      "  case $p in";
      "    */downloads) echo 204; return 0;;";
      "    */releases/*/download) v=${p#*/releases/}; f=$REG/$n-${v%/download}.tar.gz;;";
      "    */releases/*) v=${p#*/releases/}; v=${v%%/*}; f=$REG/$n-$v.tar.gz; [ -f \"$REG/$n-$v.old\" ] && return 4;;";
      "    *) f=$REG/$n.json;;"; "  esac";
      "  [ -f \"$f\" ] || return 4"; "  cp \"$f\" \"$3\"; echo 200"; "}";
      "case $FORGE_ACTION in"; "selfcheck) exit 0;;";
      "fetch) st=$(answer GET \"$FORGE_URL\" \"$FORGE_OUT\"); rc=$?; [ $rc = 0 ] && echo \"ok $st\" || echo \"failed\"; exit $rc;;";
      "fetch_many) [ -f $REG/many.exit ] && exit $(cat $REG/many.exit); i=0; : > \"$FORGE_RESULT\"";
      "  while IFS='\t' read -r m u o; do st=$(answer $m \"$u\" \"$o\"); rc=$?; [ $rc = 0 ] || st=404; [ $rc = 3 ] || printf '%s\\t%s\\n' $i $st >> \"$FORGE_RESULT\"; i=$((i + 1)); done < \"$FORGE_LIST\"; exit 0;;";
      "esac"; "exit 1"; "" ]

let sha256_of file = March_forge.Tarball_cache.sha256_file file

(* The setup every tree starts from: the client, and a `march` that hands it
   over for a --compile and is the real compiler for everything else. *)
let registry_setup t =
  let c = Filename.concat t "c" in
  let client = Str.global_replace (Str.regexp_string "@HERE@") (Filename.quote c) shell_client in
  String.concat " && "
    [ "mkdir -p tmp mhome reg home/.march/cas/tarballs home/.march/cas/deps"; check_file "client" client; "chmod +x client";
      march_script [ Printf.sprintf "if [ \"$1\" = --compile ]; then cp %s \"$3\"; exit 0; fi" (Filename.quote (Filename.concat c "client"));
                     "[ -f \"$(dirname \"$0\")/../old_compiler\" ] && [ \"$2\" = --declared ] && exit 1";
                     Printf.sprintf "exec %s \"$@\"" (Filename.quote (resolve "MARCH_TEST_BIN")) ] ]

(* Release [version] of package [name], whose module declares [needs]: a
   directory and its archive in [t]/rel. *)
let make_release ?(deps = "") t (name, version, needs) =
  let dir = Printf.sprintf "rel/%s-%s" name version in
  let cap = String.capitalize_ascii (String.concat "_" (String.split_on_char '-' name)) in
  let ok =
    sh t "{ %s && %s && tar czf %s.tar.gz -C rel %s-%s; } > rel.txt 2>&1"
      (check_file (dir ^ "/forge.toml") (Printf.sprintf "[package]\nname = \"%s\"\nversion = \"%s\"\ntype = \"lib\"\nshade = 1\n%s" name version deps))
      (check_file (Printf.sprintf "%s/lib/%s.march" dir name)
         (Printf.sprintf "mod %s do\n%s  fn one() : Int do 1 end\nend\n" cap (String.concat "" (List.map (Printf.sprintf "  needs %s\n") needs))))
      dir name version in
  if ok <> 0 then Alcotest.failf "could not make %s %s: %s" name version (read (Filename.concat t "rel.txt"))

let releases =
  [ ("a", "1.0.0", [ "IO.Console" ]); ("a", "1.2.0", [ "IO.Console"; "IO.FileRead" ]); ("b", "2.0.0", []); ("b", "2.1.0", []); ("long-name", "0.9.0", [ "IO.Clock" ]); ("long-name", "0.10.0", []) ]

let outdated_trees t =
  let all = String.concat " && " in
  let rel n v = Printf.sprintf "%s/rel/%s-%s" t n v in
  let sum n v = sha256_of (rel n v ^ ".tar.gz") in
  let serve n v = Printf.sprintf "cp %s.tar.gz reg/" (rel n v) in
  let install n v = Printf.sprintf "mkdir -p home/.march/cas/deps/%s && cp -a %s home/.march/cas/deps/%s/%s" n (rel n v) n v in
  let version ?(retired = false) ?cs n v = Printf.sprintf {|{"version":"%s","checksum":"%s","retired":%b}|} v (match cs with Some c -> c | None -> try sum n v with Sys_error _ -> String.make 64 '0') retired in
  let meta n vs = check_file ("reg/" ^ n ^ ".json") (Printf.sprintf {|{"name":"%s","versions":[%s]}|} n (String.concat "," vs)) in
  let entry ?version ?commit n source = 
    let opt k = Option.fold ~none:"" ~some:(Printf.sprintf "%s = \"%s\"\n" k) in
    Printf.sprintf "\n[[package]]\nname = \"%s\"\n%ssource = \"%s\"\n%shash = \"x\"\n" n (opt "version" version) source (opt "commit" commit) in
  let reg n v = entry ~version:v n "registry:forge" in
  let project deps entries =
    all [ check_file "p/forge.toml" (Printf.sprintf "[package]\nname = \"p\"\ntype = \"lib\"\nodd = 1\n[deps]\n%s" (String.concat "" (List.map (fun (n, v) -> Printf.sprintf "%s = \"%s\"\n" n v) deps)));
          check_file "p/forge.lock" ("[manifest_hash]\nvalue = \"x\"\n" ^ String.concat "" entries) ] in
  let usual =
    all [ project [ ("a", "1.0.0"); ("b", "2.1.0") ] [ reg "a" "1.0.0"; entry ~commit:"0123456789abcdef" "g" "git:somewhere"; reg "b" "2.1.0" ];
          meta "a" [ version "a" "1.0.0"; version "a" "1.2.0" ]; meta "b" [ version "b" "2.0.0"; version "b" "2.1.0" ]; serve "a" "1.2.0"; install "a" "1.0.0"; install "b" "2.1.0" ] in
  let one = all [ project [ ("a", "1.0.0") ] [ reg "a" "1.0.0" ]; meta "a" [ version "a" "1.0.0"; version "a" "1.2.0" ]; serve "a" "1.2.0"; install "a" "1.0.0" ] in
  let baseline ?(mode = "declared") caps = check_file "p/forge.caps.lock" (Printf.sprintf "mode = \"%s\"\n\n[[package]]\nname = \"a\"\ncaps = [%s]\n" mode (String.concat ", " (List.map (Printf.sprintf "%S") caps))) in
  let old = "touch old_compiler" in
  let dep_on ?(v = "2.0.0") lines = check_file ("home/.march/cas/deps/b/" ^ v ^ "/forge.toml") (Printf.sprintf "[package]\nname = \"b\"\nversion = \"%s\"\ntype = \"lib\"\nshade = 1\n[deps]\n%s\n" v lines) in
  let two = all [ usual; project [ ("b", "~> 2.0") ] [ reg "a" "1.0.0"; reg "b" "2.0.0" ]; "rm -rf home/.march/cas/deps/b"; dep_on "a = \"~> 1.0.0\"" ] in
  [ ("held back by a package that is up to date", all [ two; meta "b" [ version "b" "2.0.0" ] ]); ("held back by a package with a newer release", all [ two; serve "b" "2.1.0" ]);
    ("held back, and only a retired release fits", all [ two; meta "a" [ version "a" "1.0.0"; version ~retired:true "a" "1.0.9"; version "a" "1.2.0" ] ]);
    ("held back by one whose newer release cannot be read", two); ("the registry does not know the one that holds", all [ two; "rm reg/b.json" ]);
    ("a pre-release in use", all [ one; project [ ("a", "1.0.0") ] [ reg "a" "1.2.0-beta.1" ]; meta "a" [ version "a" "1.2.0-rc.1"; version "a" "1.0.0" ] ]);
    ("only pre-releases", all [ one; meta "a" [ version "a" "2.0.0-rc.1"; version "a" "banana" ] ]);
    ("one of two is outdated", usual); ("only one package", one); ("nothing is outdated", all [ usual; meta "a" [ version "a" "1.0.0" ] ]);
    ("both are outdated", all [ usual; project [ ("a", "1.0.0"); ("b", "2.0.0") ] [ reg "a" "1.0.0"; reg "b" "2.0.0" ]; serve "b" "2.1.0"; "rm -rf home/.march/cas/deps/b"; install "b" "2.0.0" ]);
    ("a package that is not installed", all [ one; "rm -rf home/.march/cas/deps/a" ]);
    ("a reviewed set that has it already", all [ one; baseline [ "IO.Console"; "IO.FileRead" ] ]); ("a reviewed set with less", all [ one; baseline [] ]);
    ("a reviewed set, inferred", all [ one; baseline ~mode:"inferred" [ "IO.Console" ] ]); ("an inferred baseline without it", all [ one; check_file "p/forge.caps.lock" "mode = \"inferred\"\n" ]);
    ("a release that asks for less, with a long name", all [ project [ ("long-name", "0.9.0") ] [ reg "long-name" "0.9.0"; entry ~commit:"abc" "g" "git:x"; entry "h" "path:x" ]; meta "long-name" [ version "long-name" "0.10.0"; version "long-name" "0.9.0" ]; serve "long-name" "0.10.0"; install "long-name" "0.9.0" ]);
    ("retired, unreadable and pre-release versions", all [ one; meta "a" [ version ~retired:true "a" "9.0.0"; version "a" "banana"; version "a" "1.0.0"; version "a" "1.2.0-beta.1"; version "a" "1.1.0-rc.1" ] ]);
    ("every version retired", all [ one; meta "a" [ version ~retired:true "a" "1.2.0" ] ]);
    ("a locked version that is not one", all [ one; project [ ("a", "1") ] [ reg "a" "banana" ] ]);
    ("metadata with blanks and other keys", all [ one; check_file "reg/a.json" (Printf.sprintf "{ \"latest\": {\"version\": \"3.0.0\"},\n \"yanked\": [{\"version\":\"9.0.0\",\"checksum\":\"z\"}],\n \"versions\": [ {\"meta\": {\"x\": 1}, \"version\": \"1.2.0\", \"checksum\": \"%s\", \"retired\":  false}, {\"version\":\"1.3.0\"}, {\"version\":\"1.4.0\",\"checksum\":\"x\",\"retired\": true} ], \"more\": [{\"version\":\"5.0.0\",\"checksum\":\"y\"}] }" (sum "a" "1.2.0")) ]);
    ("metadata that is cut short", all [ one; check_file "reg/a.json" "{\"versions\": [ {\"version\":\"1.2.0\",\"checksum\":\"x\"" ]); ("metadata that is empty", all [ one; ": > reg/a.json" ]);
    ("a package the registry does not have", all [ usual; "rm reg/a.json" ]); ("a request that gets no answer", all [ one; "echo 3 > reg/a.exit" ]); ("a client that fails", all [ usual; "echo 7 > reg/a.exit" ]);
    ("asking for all at once fails", all [ usual; "echo 1 > reg/many.exit" ]);
    ("a registry with the old addresses", all [ one; "touch reg/a-1.2.0.old" ]); ("an archive that is not there", all [ one; "rm reg/a-1.2.0.tar.gz" ]);
    ("an archive with other bytes", all [ one; "echo x >> reg/a-1.2.0.tar.gz" ]); ("a checksum that is not one", all [ one; meta "a" [ version ~cs:"sha1:abc" "a" "1.2.0" ] ]);
    ("an archive that is not an archive", all [ one; "printf junk > reg/a-1.2.0.tar.gz"; "printf '{\"versions\":[{\"version\":\"1.2.0\",\"checksum\":\"%s\"}]}' $(sha256sum reg/a-1.2.0.tar.gz | cut -c1-64) > reg/a.json" ]);
    ("an archive in the cache", all [ one; Printf.sprintf "cp %s.tar.gz home/.march/cas/tarballs/%s.tar.gz" (rel "a" "1.2.0") (sum "a" "1.2.0") ]);
    ("a corrupt archive in the cache", all [ one; Printf.sprintf "echo x > home/.march/cas/tarballs/%s.tar.gz" (sum "a" "1.2.0") ]);
    ("a package locked twice", all [ usual; project [ ("a", "1.0.0") ] [ reg "a" "1.0.0"; reg "a" "1.2.0" ] ]);
    ("only git packages", project [] [ entry ~commit:"0123456" "g" "git:x" ]); ("no packages", project [] []); ("no lockfile", all [ project [] []; "rm p/forge.lock" ]);
    ("no project", "mkdir p"); ("a manifest that is rejected", check_file "p/forge.toml" "[package\n");
    ("a compiler that cannot say what is declared", all [ one; old ]); ("such a compiler, and an inferred baseline", all [ one; baseline ~mode:"inferred" []; old ]) ]

let test_outdated_agrees () =
  let forge = Filename.quote (resolve "MARCH_TEST_FORGE_BIN") in
  let march_forge = Filename.quote (forge_march_program ()) in
  let t = Filename.temp_dir "forge_march_outdated" "" in
  let c = Filename.concat t "c" in
  List.iter (make_release t) releases;
  let env = deps_env c in
  (* The registry's side is what it was asked; the compiler's is left out,
     since the two forges ask it for the same facts in other words. *)
  let inspect =
    "echo asked:; cat requests.log; echo cache:; find home/.march/cas -print | sort | grep -v registry-client; find home/.march/cas/tarballs -type f | sort | xargs sha256sum; echo tmp:; ls -A tmp; find p -type f | sort" in
  let has needle text = match Str.search_forward (Str.regexp_string needle) text 0 with _ -> true | exception Not_found -> false in
  let newer = ref 0 and unknown = ref 0 and failed = ref 0 and gained = ref 0 and held = ref 0 in
  let setup = registry_setup t in
  (* Only the March program can write the report under the table.  For the
     OCaml side this one gives up on the command as a whole, as it does with
     an old toolchain, so OCaml prints the table and hands over the facts. *)
  let table_by_ocaml = Filename.concat t "table_by_ocaml" in
  write table_by_ocaml (Printf.sprintf "#!/bin/sh\n[ \"$1\" = --client ] && exit 3\nexec %s \"$@\"\n" march_forge);
  Unix.chmod table_by_ocaml 0o755;
  let compare_on ?(registry = "http://reg.example") ?(flag = "") (name, tree) =
    let where = Printf.sprintf "%s, `forge%s outdated` with %s" name flag registry in
    let outcome bin =
      let s, o, e, l = fresh_outcome t ~setup:(setup ^ " && " ^ tree) ~inspect ~dir:"p" ~env:(Printf.sprintf "%s FORGE_REGISTRY=%s FORGE_TOKEN=secret FORGE_MARCH_BIN=%s" env registry bin) (forge ^ flag ^ " outdated") in
      (s, o, mask_client e, l) in
    let ((status, out, _, left) as ocaml) = outcome (Filename.quote table_by_ocaml) in
    check_same_outcome where ocaml (outcome march_forge);
    if has "is held back" out then incr held;
    if has "the key is here" left then Alcotest.failf "%s: the client was given the API key" where;
    if has "OUTDATED" out then incr newer;
    if has "unknown (" out then incr unknown;
    if has "NEW capabilities" out then incr gained;
    if status <> 0 then incr failed in
  let trees = outdated_trees t in
  List.iter (fun tree -> compare_on tree) trees;
  compare_on ~registry:"http://reg.example/" (List.hd trees);
  compare_on ~registry:"''" (List.hd trees);
  compare_on ~flag:" --offline" (List.hd trees);
  List.iter
    (fun (what, n, least) -> if n < least then Alcotest.failf "only %d %s" n what)
    [ ("runs found a newer release", !newer, 18); ("runs could not tell", !unknown, 11); ("runs found new capabilities", !gained, 6); ("runs failed", !failed, 4); ("runs found one held back", !held, 3) ];
  ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote t)))

(* ── `forge deps` ─────────────────────────────────────────────────────── *)

(* Repositories in [t]/git: `core` (tags v1.0.0 and nightly, branches main and
   next), `mid`, which needs core and the registry's `a`, and `odd`, whose
   manifest is not one.  The commit of each branch and tag of core, in that
   order. *)
let make_repositories t =
  let ok cmd = if sh t "{ export %s; %s; } > git.txt 2>&1" git_env cmd <> 0 then Alcotest.failf "repository: %s\n%s" cmd (read (Filename.concat t "git.txt")) in
  let package ?(rest = "") name = Printf.sprintf "%s && %s"
      (check_file ("git/" ^ name ^ "/forge.toml") (Printf.sprintf "[package]\nname = \"%s\"\nversion = \"1.0.0\"\ntype = \"lib\"\ntint = 1\n%s" name rest))
      (check_file (Printf.sprintf "git/%s/lib/%s.march" name name) (good (String.capitalize_ascii name))) in
  let commit name = Printf.sprintf "(cd git/%s && git init -q -b main && git add . && git commit -q -m one)" name in
  ok (package "core" ^ " && " ^ commit "core" ^ " && cd git/core && git tag v1.0.0 && echo two > two && git add . && git commit -q -m two && git tag nightly && git checkout -q -b next && echo three > three && git add . && git commit -q -m three && git checkout -q main");
  ok (package "mid" ^ " && " ^ commit "mid" ^ " && git -C git/mid tag before");
  ok (package ~rest:(Printf.sprintf "[deps]\ncore = { git = \"%s/git/core\", tag = \"v1.0.0\" }\na = \"~> 1.0\"\n" t) "mid" ^ " && (cd git/mid && git add . && git commit -q -m two)");
  ok (check_file "git/odd/forge.toml" "[package\n" ^ " && mkdir -p git/odd/lib && " ^ commit "odd");
  let commit_of ref_name =
    let out = Filename.concat t "commit.txt" in
    ignore (sh t "git -C git/core rev-parse %s > commit.txt" ref_name);
    String.trim (read out) in
  (commit_of "main", commit_of "v1.0.0")

let mask_staging text =
  Str.global_replace (Str.regexp "\\(\\.staging-[a-z]*-\\|\\.legacy-\\|\\.migrating\\.\\)[0-9]+") "\\1N" text

(* Only the March program can work out the calls into a dependency
   (test_audit_paths.ml), so here just that the section is still there. *)
let mask_calls text = Str.global_replace (Str.regexp "^\\[calls\\]\n\\(.*=.*\n\\)*") "[calls]\nCALLS\n" text

(* (name, the directory forge runs in, the tree, the forms).  `!` in front of
   a form: run it in a tree where `forge deps` has worked and [damage] has
   been done. *)
let deps_trees t (main, tagged) =
  let all = String.concat " && " in
  let sum n v = sha256_of (Printf.sprintf "%s/rel/%s-%s.tar.gz" t n v) in
  let version ?(retired = false) ?cs ?written n v =
    Printf.sprintf {|{"version":"%s","checksum":"%s","retired":%b}|} (Option.value ~default:v written) (match cs with Some c -> c | None -> sum n v) retired in
  let meta n vs = check_file ("reg/" ^ n ^ ".json") (Printf.sprintf {|{"name":"%s","versions":[%s]}|} n (String.concat "," vs)) in
  let serve n v = Printf.sprintf "cp %s/rel/%s-%s.tar.gz reg/" t n v in
  let registry =
    all [ meta "a" [ version "a" "1.0.0"; version "a" "1.2.0"; version "a" "2.0.0" ]; meta "web" [ version "web" "0.3.0" ]; meta "hub" [ version "hub" "1.0.0" ]; meta "b" [ version "b" "2.0.0" ];
          serve "a" "1.0.0"; serve "a" "1.2.0"; serve "a" "2.0.0"; serve "web" "0.3.0"; serve "hub" "1.0.0"; serve "b" "2.0.0" ] in
  let toml text = all [ registry; check_file "p/forge.toml" ("[package]\nname = \"p\"\ntype = \"lib\"\nodd = 1\n" ^ text); check_file "p/lib/p.march" (good "P") ] in
  let deps lines = toml ("[deps]\n" ^ String.concat "\n" lines ^ "\n") in
  let git ?(repo = "core") name key v = Printf.sprintf "%s = { git = \"%s/git/%s\", %s = \"%s\" }" name t repo key v in
  let path name p = Printf.sprintf "%s = { path = \"%s\" }" name p in
  let lib ?(rest = "") dir = check_file (dir ^ "/forge.toml") (Printf.sprintf "[package]\nname = \"%s\"\ntype = \"lib\"\nhue = 1\n%s" (Filename.basename dir) rest) ^ " && " ^ check_file (dir ^ "/lib/x.march") (good "X") in
  let cached n = "home/.march/cas/deps/" ^ n in
  let once = [ "deps" ] and usual = [ "deps"; "deps && $F deps"; "deps update"; "--offline deps" ] in
  let baseline caps = check_file "p/forge.caps.lock" ("mode = \"declared\"\n" ^ String.concat "" (List.map (fun (n, cs) -> Printf.sprintf "\n[[package]]\nname = \"%s\"\ncaps = [%s]\n" n (String.concat ", " (List.map (Printf.sprintf "%S") cs))) caps)) in
  [ ("a branch", "p", deps [ git "core" "branch" "main" ], "true", usual @ [ "! --offline deps"; "deps update core"; "deps update nothing" ]);
    ("a tag", "p", deps [ git "core" "tag" "v1.0.0" ], "true", usual); ("a tag that is not a version", "p", deps [ git "core" "tag" "nightly" ], "true", usual);
    ("a commit", "p", deps [ git "core" "rev" tagged ], "true", usual); ("the start of a commit", "p", deps [ git "core" "rev" (String.sub main 0 9) ], "true", once);
    ("a branch that is not there", "p", deps [ git "core" "branch" "gone" ], "true", once @ [ "deps update" ]); ("a commit that is not there", "p", deps [ git "core" "rev" "0123456" ], "true", once);
    ("a repository that is not there, and one that is", "p", deps [ git ~repo:"gone" "gone" "branch" "main"; git "core" "branch" "main" ], "true", once);
    ("a package that needs others", "p", deps [ git ~repo:"mid" "mid" "branch" "main" ], "true", usual @ [ "! --offline deps"; "! deps" ]);
    ("a package named by two, the nearest counts", "p", deps [ git ~repo:"mid" "mid" "branch" "main"; git "core" "branch" "next"; "a = \"2.0.0\"" ], "true", once);
    ("a package with a manifest that is not one", "p", deps [ git ~repo:"odd" "odd" "branch" "main" ], "true", once);
    ("paths", "p", all [ deps [ path "one" "../one"; path "two" "sub/two"; path "gone" "../gone" ]; lib "one"; lib "p/sub/two" ], "true", usual);
    ("paths, from below", "p/lib", all [ deps [ path "one" "../one"; git "core" "branch" "main" ]; lib "one" ], "true", once);
    ("an absolute path", "p", all [ deps [ path "one" (Filename.concat t "c/one"); path "in" (Filename.concat t "c/p/in") ]; lib "one"; lib "p/in" ], "true", usual);
    ("a path that needs a path", "p", all [ deps [ path "one" "../one" ]; lib ~rest:"[deps]\ndeep = { path = \"../far/deep\" }\nback = { path = \"../p\" }\n" "one"; lib ~rest:(Printf.sprintf "[deps]\nlast = { path = \"../last\" }\n%s\n" (git "core" "tag" "v1.0.0")) "far/deep"; lib "far/last" ], "true", once @ [ "! --offline deps" ]);
    ("two paths that need the same", "p", all [ deps [ path "one" "../one"; path "two" "../two" ]; lib ~rest:"[deps]\nz = { path = \"../z\" }\nw = { path = \"../w\" }\n" "one"; lib ~rest:"[deps]\nw = { path = \"../one\" }\ny = { path = \"../y\" }\n" "two"; lib "z"; lib "w"; lib "y" ], "true", once);
    ("a registry package", "p", deps [ "a = \"~> 1.0\"" ], "true", usual @ [ "! --offline deps"; "! deps" ]);
    ("several registry packages", "p", deps [ "web = \">= 0.1\""; "b = \"2.0.0\""; "a = \">= 1.0, < 2.0\"" ], "true", once @ [ "! deps" ]);
    ("a registry package that needs others", "p", deps [ "web = \"~> 0.3\"" ], "true", usual @ [ "! --offline deps" ]);
    ("a registry package that needs a git one that needs a registry one", "p", deps [ "hub = \"1.0.0\"" ], "true", once @ [ "! --offline deps" ]);
    ("a pinned package a registry package needs", "p", deps [ "web = \"~> 0.3\""; git "a" "branch" "main" ], "true", once);
    ("no version fits", "p", deps [ "a = \">= 3.0\""; "b = \"1.0.0\"" ], "true", once); ("a requirement that is not one", "p", deps [ "a = \"newest\"" ], "true", once);
    ("a package the registry does not have", "p", deps [ "a = \"1.0.0\""; "c = \"1.0.0\"" ], "true", once); ("no versions at all", "p", all [ deps [ "a = \"1.0.0\"" ]; meta "a" [] ], "true", once);
    ("retired and unreadable versions", "p", all [ deps [ "a = \">= 1.0\"" ]; meta "a" [ version ~retired:true "a" "2.0.0"; version ~written:"x" "a" "1.2.0"; version "a" "1.0.0" ] ], "true", once);
    ("only retired versions", "p", all [ deps [ "a = \">= 1.0\"" ]; meta "a" [ version ~retired:true "a" "2.0.0" ] ], "true", once);
    ("a version written short", "p", all [ deps [ "a = \">= 1.0\"" ]; meta "a" [ version ~written:"1.0" "a" "1.0.0" ] ], "true", once);
    ("a version listed twice", "p", all [ deps [ "a = \"1.0.0\"" ]; meta "a" [ version ~cs:"0000" "a" "1.0.0"; version "a" "1.0.0" ] ], "true", once);
    ("an archive with other bytes", "p", all [ deps [ "a = \"1.0.0\""; "b = \"2.0.0\"" ]; "echo x >> reg/a-1.0.0.tar.gz" ], "true", once);
    ("an archive that is not one", "p", all [ deps [ "a = \"1.0.0\"" ]; "printf junk > reg/a-1.0.0.tar.gz"; "printf '{\"versions\":[{\"version\":\"1.0.0\",\"checksum\":\"%s\"}]}' $(sha256sum reg/a-1.0.0.tar.gz | cut -c1-64) > reg/a.json" ], "true", once);
    ("the registry does not answer", "p", all [ deps [ "a = \"1.0.0\""; git "core" "branch" "main" ]; "echo 3 > reg/a.exit"; check_file "p/forge.lock" "[manifest_hash]\nvalue = \"old\"\n" ], "true", once);
    ("old addresses, one at a time", "p", all [ deps [ "a = \"1.0.0\""; "b = \"2.0.0\"" ]; "touch reg/a-1.0.0.old"; "echo 1 > reg/many.exit" ], "true", once);
    ("a client that does not compile", "p", all [ deps [ "a = \"1.0.0\"" ]; "printf '#!/bin/sh\\nexit 1\\n' > bin/march" ], "true", once);
    ("patches", "p", all [ toml (Printf.sprintf "[deps]\n%s\n%s\n[patch.core]\npath = \"../one\"\n[patch.a]\ngit = \"%s/git/core\"\nbranch = \"next\"\n" (git ~repo:"mid" "mid" "branch" "main") (git "core" "branch" "main") t); lib "one" ], "true", usual);
    ("packages for development and tests", "p", all [ toml (Printf.sprintf "[deps]\na = \"1.0.0\"\n[dev-deps]\n%s\n[dev-only-deps]\n%s\n[test-deps]\nb = \"2.0.0\"\n" (git "core" "branch" "main") (path "one" "../one")); lib "one" ], "true", usual);
    ("no dependencies", "p", toml "", "true", usual); ("no project", ".", "mkdir p", "true", usual); ("a manifest that is rejected", "p", check_file "p/forge.toml" "[package\n", "true", usual);
    ("a pinned toolchain", "p", all [ deps [ git "core" "branch" "main" ]; check_file "p/.march-version" "v9.8.7\n" ], "true", once @ [ "! deps" ]);
    ("damaged and missing copies", "p", deps [ git "core" "branch" "main"; "a = \"1.0.0\""; "b = \"2.0.0\"" ],
     all [ Printf.sprintf "echo x >> %s/%s/lib/core.march" (cached "core") main; "rm -rf " ^ cached "a"; Printf.sprintf "echo x >> %s/2.0.0/forge.toml && echo old > %s/2.0.0/lib/old.march" (cached "b") (cached "b") ], [ "! deps"; "! --offline deps"; "! deps update" ]);
    ("copies and archives that are gone", "p", deps [ git "core" "branch" "main"; "a = \"1.0.0\""; "b = \"2.0.0\"" ],
     all [ "rm -rf " ^ cached "core/*"; "rm -rf " ^ cached "a/*"; "rm -rf " ^ cached "b/*"; Printf.sprintf "echo x > home/.march/cas/tarballs/%s.tar.gz" (sum "b" "2.0.0") ], [ "! --offline deps"; "! deps" ]);
    ("a changed manifest", "p", deps [ git "core" "branch" "main"; "a = \"1.0.0\"" ], "echo 'b = \"2.0.0\"' >> p/forge.toml && rm -rf " ^ cached "a/*" ^ " && rm -rf home/.march/cas/tarballs && mkdir -p " ^ cached "b/1.9.0", [ "! --offline deps"; "! deps" ]);
    ("a lockfile that is not one", "p", all [ deps [ git "core" "branch" "main" ]; check_file "p/forge.lock" "[deps]\n" ], "true", [ "deps"; "--offline deps" ]);
    ("a lockfile that is not one, and only paths", "p", all [ deps [ path "one" "../one" ]; lib "one"; check_file "p/forge.lock" "[deps]\n" ], "true", [ "--offline deps" ]);
    ("copies of the layout before versions", "p",
     all [ deps [ git "core" "branch" "main"; "a = \"1.0.0\"" ]; Printf.sprintf "mkdir -p %s && git clone -q -b next %s/git/core %s" (cached "a/lib") t (cached "core") ], "true", once);
    ("a copy of that layout with no commit", "p", all [ deps [ git "core" "branch" "main" ]; "mkdir -p " ^ cached "core/lib" ], "true", once);
    ("a reviewed set that covers all", "p", all [ deps [ "web = \"~> 0.3\"" ]; baseline [ ("a", [ "IO.Console" ]); ("web", []); ("core", []) ] ], "true", once @ [ "deps --accept-caps" ]);
    ("a reviewed set with less", "p", all [ deps [ "a = \"1.0.0\"" ]; baseline [ ("a", []) ]; check_file "p/forge.lock" "[manifest_hash]\nvalue = \"old\"\n" ], "true", once @ [ "deps --accept-caps" ]);
    ("no version", "p", deps [ "a = { registry = \"forge\" }" ], "true", once);
    ("adding a package", "p", deps [ "b = \"2.0.0\"" ], "true", [ "add a"; "add core --git " ^ t ^ "/git/core --tag v1.0.0"; "add one --path ../one" ]) ]

(* What `forge add` has to choose from: package, (version, retired). *)
let choices =
  [ ("c", [ ("1.0.0", false); ("1.0.1", false); ("1.2.0", false); ("2.0.0", false); ("2.1.0", true); ("3.0.0-rc.1", false) ]); ("odd", [ ("1.4.0", false); ("1.4.7", false) ]);
    ("zero", [ ("0.1.0", false); ("0.3.2", false) ]); ("pre", [ ("2.0.0-rc.1", false) ]); ("gone", [ ("1.0.0", true) ]) ]

let without_clashes text =
  String.split_on_char '\n' text
  |> List.filter (fun l -> not (Str.string_match (Str.regexp "warning: .* is installed, but .* asks for \"\\|  `forge deps` uses the requirement nearest") l 0))
  |> String.concat "\n"

(* Run every form of [trees t commits] both ways; [least]: how many runs
   must reach each outcome. *)
let compare_deps trees least =
  let forge = Filename.quote (resolve "MARCH_TEST_FORGE_BIN") in
  let march_forge = Filename.quote (forge_march_program ()) in
  let t = Filename.temp_dir "forge_march_fdeps" "" in
  let c = Filename.concat t "c" in
  let commits = make_repositories t in
  List.iter (make_release t) [ ("a", "1.0.0", [ "IO.Console" ]); ("a", "1.2.0", [ "IO.Console" ]); ("a", "2.0.0", []); ("b", "2.0.0", []) ];
  make_release ~deps:(Printf.sprintf "[deps]\na = \"~> 1.0\"\ncore = { git = \"%s/git/core\", branch = \"main\" }\n" t) t ("web", "0.3.0", []);
  make_release ~deps:(Printf.sprintf "[deps]\nmid = { git = \"%s/git/mid\", branch = \"main\" }\n" t) t ("hub", "1.0.0", []);
  List.iter (make_release t) [ ("net", "1.0.0", []); ("net", "1.1.0", [ "IO.Network" ]) ];
  List.iter (fun (n, vs) -> List.iter (fun (v, _) -> make_release t (n, v, [])) vs) choices;
  let env = deps_env c in
  let setup = registry_setup t in
  let inspect =
    "echo lock:; cat p/forge.lock p/forge.toml p/forge.caps.lock; echo asked:; cat requests.log; echo cache:; find home/.march/cas \\( -name .git -o -name registry-client -o -name 'tclayers*' \\) -prune -o -print | sort; \
     find home/.march/cas p -name .git -prune -o -name 'tclayers*' -prune -o -name registry-client -prune -o -name forge.caps.lock -prune -o -type f -print | sort | xargs sha256sum; echo tmp:; ls -A tmp" in
  let has needle text = match Str.search_forward (Str.regexp_string needle) text 0 with _ -> true | exception Not_found -> false in
  let count = Hashtbl.create 16 in
  let note what = Hashtbl.replace count what (1 + Option.value ~default:0 (Hashtbl.find_opt count what)) in
  let vars bin = Printf.sprintf "%s FORGE_REGISTRY=http://reg.example FORGE_TOKEN=secret FORGE_MARCH_BIN=%s" env bin in
  List.iter
    (fun (name, dir, tree, damage, forms) ->
      List.iter
        (fun form ->
          let again = String.length form > 0 && form.[0] = '!' in
          let form = if again then String.sub form 2 (String.length form - 2) else form in
          let where = Printf.sprintf "%s, `forge %s`%s" name form (if again then " after one that worked" else "") in
          let ready = if again then Printf.sprintf " && (cd %s && env %s %s deps) && rm requests.log; %s" dir (vars "off") forge damage else "" in
          let outcome bin =
            let command = "env " ^ vars bin ^ " " ^ forge ^ " " ^ String.concat (Printf.sprintf " && env %s %s " (vars bin) forge) (Str.split_delim (Str.regexp_string " && $F ") form) in
            let s, o, e, l = fresh_outcome t ~setup:(setup ^ " && " ^ tree ^ ready) ~inspect ~dir ~env:(vars bin) command in
            (s, mask_staging (mask_client o), mask_staging (mask_client e), mask_calls (mask_staging l)) in
          let ((status, out, err, left) as ocaml) = outcome "off" in
          (* Only the March program can say which requirements the installed
             versions do not meet (test_outdated.ml holds what it says to a
             reference). *)
          let s2, o2, e2, l2 = outcome march_forge in
          let said = without_clashes e2 in
          if said <> e2 then note "clash";
          check_same_outcome where ocaml (s2, o2, said, l2);
          if has "the key is here" left then Alcotest.failf "%s: the client was given the API key" where;
          if status = 0 then note "worked" else note "failed";
          List.iter (fun (what, text) -> if has text out || has text err then note what)
            [ ("installed", ": installed to "); ("cached", "already cached at"); ("replaced", "did not match the commit"); ("migrated", "migrated cached copy"); ("moved aside", "moved aside to"); ("used an archive", "using cached tarball");
              ("offline and whole", "offline: all "); ("offline and not", "not available locally"); ("corrupt", ": CORRUPT"); ("restored", "restored from the tarball"); ("unsolved", "NO VERSIONS FOUND"); ("refused", "does not grant it");
              ("accepted", "accepted with --accept-caps"); ("nothing new", "no new authority requested"); ("not looked at", "capabilities: not checked: one (the audit"); ("no baseline", "(no forge.caps.lock"); ("undone", "was not added; forge.toml is as it was."); ("no version", "does not say which version it needs; version = "); ("held back", "is the newest release, but"); ("nothing fits", " fits "); ("a line of its own", "edit forge.toml yourself"); ("not analyzable", "NOT ANALYZABLE"); ("there already", "already exists in") ])
        forms)
    (trees t commits);
  List.iter
    (fun (what, least) ->
      let n = Option.value ~default:0 (Hashtbl.find_opt count what) in
      if n < least then Alcotest.failf "only %d runs: %s" n what)
    least;
  ignore (Sys.command (Printf.sprintf "chmod -R u+w %s; rm -rf %s" (Filename.quote t) (Filename.quote t)))

let test_deps_agrees () = compare_deps deps_trees
    [ ("worked", 60); ("failed", 25); ("installed", 45); ("cached", 10); ("replaced", 2); ("migrated", 1); ("moved aside", 2); ("used an archive", 9); ("offline and whole", 8); ("offline and not", 3); ("corrupt", 1); ("restored", 2); ("unsolved", 2); ("refused", 1); ("no version", 1) ]

(* ── `forge add`, and the gate of both ────────────────────────────────── *)

let add_trees t (main, tagged) =
  let all = String.concat " && " in
  let sum n v = sha256_of (Printf.sprintf "%s/rel/%s-%s.tar.gz" t n v) in
  let registry =
    all (List.concat_map (fun (n, vs) ->
        check_file ("reg/" ^ n ^ ".json") (Printf.sprintf {|{"name":"%s","versions":[%s]}|} n
            (String.concat "," (List.map (fun v -> Printf.sprintf {|{"version":"%s","checksum":"%s","retired":false}|} v (sum n v)) vs)))
        :: List.map (fun v -> Printf.sprintf "cp %s/rel/%s-%s.tar.gz reg/" t n v) vs)
        [ ("a", [ "1.0.0"; "1.2.0"; "2.0.0" ]); ("b", [ "2.0.0" ]); ("web", [ "0.3.0" ]); ("net", [ "1.0.0"; "1.1.0" ]) ]) in
  let toml ?(head = "[package]\nname = \"p\"\ntype = \"lib\"\nodd = 1\n") text = all [ registry; check_file "p/forge.toml" (head ^ text); check_file "p/lib/p.march" (good "P") ] in
  let one = check_file "one/forge.toml" "[package]\nname = \"one\"\ntype = \"lib\"\nhue = 1\n" ^ " && " ^ check_file "one/lib/x.march" "mod X do\n  needs IO.Clock\n  fn f() : Int do 1 end\nend\n" in
  let core = Printf.sprintf "add core --git %s/git/core" t in
  let baseline ?(mode = "declared") ?(rest = "") caps =
    check_file "p/forge.caps.lock"
      ("# kept?\nmode = \"" ^ mode ^ "\"\n" ^ String.concat "" (List.map (fun (n, cs) -> Printf.sprintf "\n[[package]]\nname = \"%s\"\ncaps = [%s]\n" n (String.concat ", " (List.map (Printf.sprintf "%S") cs))) caps) ^ rest) in
  let both x = [ x; x ^ " --accept-caps" ] in
  let net v = Printf.sprintf "[deps]\nnet = \"%s\"\n" v in
  (* net 1.1.0 is locked by a run that worked, then the manifest changes. *)
  let bump = "sed -i 's/1.0.0/1.1.0/' p/forge.toml" in
  [ ("no dependencies yet", "p", all [ toml ""; one ], "true",
     [ "add one --path ../one"; core; core ^ " --tag v1.0.0"; core ^ " --branch next"; core ^ " --rev " ^ tagged; core ^ " --tag v1.0.0 --branch next --rev " ^ main; core ^ " --path ../one";
       "add a"; "add web"; "add nothing"; "add one --path ../one --dev"; "add one --path ../one --dev-only"; "add one --path ../one --test"; "add one --path ../one --dev --test"; "add one --path ../gone"; core ^ " --branch gone";
       "add one --path ../one --accept-caps"; "--offline add one --path ../one"; "--offline " ^ core; "--offline add a"; "add 'odd name' --path ../one" ]);
    ("from below", "p/lib", all [ toml ""; one ], "true", [ "add one --path ../one" ]);
    ("there already", "p", all [ toml "[deps]\nb = \"2.0.0\"\n[dev-deps]\none = { path = \"../one\" }\n"; one ], "true", [ "add b"; "add b --force"; "add one --path ../one"; "add one --path ../one --dev"; "add one --path ../one --dev --force" ]);
    ("a section in the middle", "p", all [ toml "[deps]\n# first\nb = \"2.0.0\"   # why\n\n\n[contracts]\nno_alloc = []\n[dev-deps]\n"; one ], "true", [ "add one --path ../one"; "add one --path ../one --dev"; "add one --path ../one --test" ]);
    ("a last line that does not end", "p", all [ toml "[deps]\nb = \"2.0.0\""; one ], "true", [ "add one --path ../one"; "add one --path ../one --dev" ]);
    ("a section with blanks around, and tables", "p", all [ toml "  [deps]  \n  b = \"2.0.0\"\n[deps.a]\nversion = \"1.0.0\"\n"; one ], "true", [ "add one --path ../one" ]);
    ("lines that end in CR", "p", all [ toml ~head:"[package]\r\nname = \"p\"\r\ntype = \"lib\"\r\n" "[deps]\r\nb = \"2.0.0\"\r\n[test-deps]\r\n"; one ], "true", [ "add one --path ../one" ]);
    ("no project", ".", "mkdir p", "true", [ "add a" ]); ("a manifest that is rejected", "p", check_file "p/forge.toml" "[package\n", "true", [ "add a" ]);
    ("a baseline", "p", all [ toml "[deps]\nb = \"2.0.0\"\n"; one; baseline [ ("b", []) ] ], "true",
     both "add net" @ [ core ^ " --tag v1.0.0"; "add web"; "add one --path ../one --dev"; "add one --path ../gone"; "! add one --path ../one --accept-caps" ]);
    ("a baseline with grants and calls", "p",
     all [ toml "[deps]\nb = { version = \"2.0.0\", grant = [\"IO.Console\"] }\nnet = { version = \"1.0.0\", grant = [\"IO.Network\"] }\n"; one; baseline ~rest:"grant = [\"IO.Network\"]\n\n[calls]\nx = 1\n" [ ("b", []); ("net", [ "IO.NetConnect" ]); ("z", [ "IO.Clock" ]) ] ], "true",
     both "add one --path ../one" @ [ "deps" ]);
    ("a baseline that is not one", "p", all [ toml "[deps]\nb = \"2.0.0\"\n"; one; check_file "p/forge.caps.lock" "mode = \"declared\"\n[[package]\n" ], "true", [ "add one --path ../one"; "deps" ]);
    ("an inferred baseline", "p", all [ toml ""; one; baseline ~mode:"inferred" [] ], "true", [ "add one --path ../one --accept-caps"; "add b" ]);
    ("an inferred baseline and a package that does not compile", "p", all [ toml ""; check_file "one/forge.toml" "[package]\nname = \"one\"\ntype = \"lib\"\n"; check_file "one/lib/x.march" (wrong "X"); baseline ~mode:"inferred" [ ("one", [ "IO.Clock" ]) ] ], "true", both "add one --path ../one");
    ("a compiler that cannot say", "p", all [ toml ""; one; "touch old_compiler" ], "true", [ "add one --path ../one"; "add net" ]);
    ("such a compiler and a baseline", "p", all [ toml ""; one; baseline []; "touch old_compiler" ], "true", both "add one --path ../one" @ [ "deps" ]);
    ("a pinned toolchain that is not there", "p", all [ toml ""; one; baseline []; check_file "p/.march-version" "v9.8.7\n" ], "true", [ "add one --path ../one" ]);
    ("an upgrade that asks for more", "p", all [ toml (net "1.0.0"); baseline [ ("net", []) ] ], bump, [ "! deps"; "! deps --accept-caps" ]);
    ("an upgrade that asks for more, and a compiler that cannot say", "p", all [ toml (net "1.0.0"); baseline [ ("net", []) ] ], bump ^ " && touch old_compiler", [ "! deps" ]);
    ("an upgrade, with no baseline", "p", toml (net "1.0.0"), bump, [ "! deps"; "! add b" ]);
    ("an upgrade that brings in another package", "p", all [ toml (Printf.sprintf "[deps]\nmid = { git = \"%s/git/mid\", tag = \"before\" }\n" t); baseline [ ("mid", []) ] ], "sed -i 's/, tag = .before./, branch = \"main\"/' p/forge.toml", [ "! deps" ]);
    ("a downgrade", "p", all [ toml (net "1.1.0"); baseline [ ("net", [ "IO.Network" ]) ] ], "sed -i 's/1.1.0/1.0.0/' p/forge.toml", [ "! deps" ]) ]

(* `forge add NAME` chooses a release: `odd` and `zero` have odd numbers, `c`
   is held back by who asks for it. *)
let choice_trees t _ =
  let all = String.concat " && " in
  let toml text = all [ check_file "p/forge.toml" ("[package]\nname = \"p\"\ntype = \"lib\"\nodd = 1\n" ^ text); check_file "p/lib/p.march" (good "P") ] in
  let one = check_file "one/forge.toml" "[package]\nname = \"one\"\ntype = \"lib\"\nhue = 1\n" ^ " && " ^ check_file "one/lib/x.march" "mod X do\n  needs IO.Clock\n  fn f() : Int do 1 end\nend\n" in
  let choices =   (* the registry *)
    all (List.concat_map (fun (n, vs) ->
        [ check_file ("reg/" ^ n ^ ".json") (Printf.sprintf {|{"name":"%s","versions":[%s]}|} n
              (String.concat "," (List.map (fun (v, retired) -> Printf.sprintf {|{"version":"%s","checksum":"%s","retired":%b}|} v (sha256_of (Printf.sprintf "%s/rel/%s-%s.tar.gz" t n v)) retired) vs)));
          Printf.sprintf "cp %s/rel/%s-*.tar.gz reg/" t n ])
        choices) in
  let needing n deps = check_file (n ^ "/forge.toml") (Printf.sprintf "[package]\nname = \"%s\"\ntype = \"lib\"\n[deps]\n%s" n deps) ^ " && " ^ check_file (Printf.sprintf "%s/lib/%s.march" n n) (good (String.capitalize_ascii n)) in
  [ ("a release of its own choice", "p", all [ toml ""; choices ], "true",
     [ "add odd"; "add zero"; "add pre"; "add gone"; "add none"; "add c"; "add c@1.0.1"; "add 'c@~> 1.0.0'"; "add 'c@>= 1.0, < 2.0'"; "add c@9.0.0"; "add c@banana"; "add c@"; "add pre@2.0.0-rc.1"; "add gone@1.0.0"; "add c@1.0.0 --path ../one"; "add @c";
       "add c --dev"; "--offline add c@1.0.0" ]);
    ("another section asks for it", "p", all [ toml "[test-deps]\nc = \"~> 1.0.0\"\n[dev-deps]\nodd = \"9.0.0\"\n[dev-only-deps]\nzero = \"nonsense\"\n"; choices ], "true", [ "add c"; "add odd"; "add zero"; "add c@2.0.0" ]);
    ("a test asks for it", "p", all [ toml "[test-deps]\nc = \"~> 1.0.0\"\n"; choices ], "true", [ "add c"; "add odd"; "add c@2.0.0" ]);
    ("an installed package asks for it", "p", all [ toml "[deps]\nuser = { path = \"../user\" }\n"; choices; needing "user" "c = \"~> 1.0.0\"\nfar = { path = \"../far\" }\n"; needing "far" "c = \"< 1.0.1\"\nodd = { path = \"../x\" }\n"; needing "x" "" ], "true", [ "add c"; "add odd"; "add c@2.0.0" ]);
    ("two packages that do not agree", "p", all [ toml "[deps]\nuser = { path = \"../user\" }\nfar = { path = \"../far\" }\n"; choices; needing "user" "c = \"2.0.0\"\n"; needing "far" "c = \"~> 1.0.0\"\n" ], "true", [ "add c" ]);
    (* These install: a failed add is undone, and would not show the new line. *)
    ("an entry to replace", "p",
     all [ toml "# top\n[deps]\nodd = \"1.4.0\"\n  c = { registry = \"forge\", version = \"1.0.0\", grant = [\"IO.FileRead(\\\"/x\\\")\", \"IO.Clock\"] } # why\none = { path = \"../far\" }\n[test-deps]\nc = \"~> 1.0.0\"\n[deps.zero]\nversion = \"0.1.0\"\n"; one; choices; needing "far" "" ], "true",
     [ "add c --force"; "add c@2.0.0 --force"; "add one --path ../one --force"; "add odd --path ../one --force"; "add c --test --force"; "add zero --force" ]);
    ("an entry on several lines", "p", all [ toml "[deps]\none = { path = \"../gone\", grant = [\n  \"IO.Clock\",\n] }\n"; one ], "true", [ "add one --path ../one --force" ]) ]

let test_choice_agrees () = compare_deps choice_trees
    [ ("worked", 19); ("failed", 13); ("held back", 4); ("clash", 1); ("nothing fits", 3); ("a line of its own", 2) ]

let test_add_agrees () = compare_deps add_trees
    [ ("worked", 43); ("failed", 21); ("refused", 8); ("accepted", 4); ("nothing new", 4); ("not looked at", 3); ("no baseline", 25); ("undone", 3); ("not analyzable", 2); ("there already", 2) ]

(* ── Installing a toolchain ───────────────────────────────────────────── *)

(* `curl` serves the directory `web`: the API's answers are JSON files, the
   archives and checksums of a release lie under `web/dl`.  `uname` says what
   the files `os` and `arch` say. *)
let install_base t =
  let c = Filename.concat t "c" in
  let q = Filename.quote in
  let script name lines = check_file ("bin/" ^ name) (String.concat "\n" (("#!/bin/sh\nhere=" ^ q c) :: lines) ^ "\n") ^ " && chmod +x bin/" ^ name in
  let release ?(sums = true) tag assets =
    check_file ("web/tags/" ^ tag ^ ".json")
      (Printf.sprintf {|{"tag_name":"%s","assets":[%s]}|} tag
         (String.concat "," (List.map (fun a -> Printf.sprintf {|{"name":"x","browser_download_url":"https://dl.example/%s/%s"}|} tag a) (assets @ if sums then [ "checksums.txt" ] else [])))) in
  String.concat " && "
    [ "mkdir -p proj web/dl mh tmp";
      script "curl"
        [ "echo \"curl $*\" >> $here/calls.log"; "out=; url="; "while [ $# -gt 0 ]; do case $1 in -o) out=$2; shift;; -K) sed 's/Bearer .*/Bearer .../' >> $here/calls.log; shift;; -*) ;; *) url=$1;; esac; shift; done";
          "case $url in https://api.github.com/repos/march-language/march/releases) f=$here/web/releases.json;; */releases/tags/*) f=$here/web/tags/${url##*/}.json;; https://dl.example/*) f=$here/web/dl/${url#https://dl.example/};; *) exit 6;; esac";
          "[ -f \"$f\" ] || { echo \"curl: (22) no $url\" >&2; exit 22; }"; "if [ -n \"$out\" ]; then cp \"$f\" \"$out\"; else cat \"$f\"; fi" ];
      script "uname" [ "case $1 in -s) cat $here/os;; -m) cat $here/arch;; esac" ]; "echo Linux > os && echo x86_64 > arch";
      check_file "web/releases.json" {|[{"tag_name":"nightly-20261229"},{"tag_name":"v1.3.0"},{"name":"no tag"},{"tag_name":"v1.2.0"},{"tag_name":"nightly-20261201"},3]|};
      release "v1.3.0" [ "march-1.3.0-darwin-arm64.tar.gz"; "march-1.3.0-linux-x86_64.tar.gz"; "march-1.3.0-linux-aarch64.tar.gz" ]; release "v1.2.0" [ "march-1.2.0-linux-x86_64.tar.gz" ];
      release "nightly-20261229" [ "march-nightly-linux-x86_64.tar.gz" ]; release ~sums:false "v0.9.0" [ "march-0.9.0-linux-x86_64.tar.gz" ]; release "v0.8.0" [ "march-0.8.0-darwin-arm64.tar.gz" ];
      Printf.sprintf "cp -r %s/dl/. web/dl/" (q t) ]

(* The archives, made once in [t]/dl. *)
let make_toolchains t =
  let make tag name =
    let cmd =
      Printf.sprintf
        "mkdir -p dl/%s src/%s/bin src/%s/stdlib && printf '#!/bin/sh\\necho \"march %s $* sync=$MARCH_JIT_PRELUDE_SYNC std=$MARCH_STDLIB\"\\n' > src/%s/bin/march && cp src/%s/bin/march src/%s/bin/forge && chmod +x src/%s/bin/* && echo s > src/%s/stdlib/s.march && \
         tar czf dl/%s/%s.tar.gz -C src %s && (cd dl/%s && sha256sum %s.tar.gz >> checksums.txt)"
        tag name name tag name name name name name tag name name tag name in
    if sh t "{ %s; } > made.txt 2>&1" cmd <> 0 then Alcotest.failf "could not make a toolchain: %s" (read (Filename.concat t "made.txt")) in
  List.iter (fun (tag, name) -> make tag name)
    [ ("v1.3.0", "march-1.3.0-linux-x86_64"); ("v1.3.0", "march-1.3.0-linux-aarch64"); ("v1.3.0", "march-1.3.0-darwin-arm64"); ("v1.2.0", "march-1.2.0-linux-x86_64"); ("nightly-20261229", "march-nightly-linux-x86_64"); ("v0.9.0", "march-0.9.0-linux-x86_64") ]

let install_trees =
  let sums = "web/dl/v1.3.0/checksums.txt" and tar = "web/dl/v1.3.0/march-1.3.0-linux-x86_64.tar.gz" in
  let installed tag = Printf.sprintf "mkdir -p mh/versions/%s/bin && touch mh/versions/%s/bin/march mh/versions/%s/old" tag tag tag in
  let resum = Printf.sprintf "echo \"$(sha256sum %s | cut -c1-64)  march-1.3.0-linux-x86_64.tar.gz\" > %s" tar sums in
  let once = [ "toolchain install" ] in
  [ ("nothing installed", "true", [ "toolchain install"; "toolchain install v1.2.0"; "toolchain install nightly"; "toolchain install v9.9.9"; "toolchain install v0.9.0"; "toolchain install v0.8.0"; "toolchain install bad/tag"; "toolchain install -- -x";
                                    "toolchain list --remote"; "upgrade"; "toolchain use v1.3.0"; "toolchain use ../x"; "--offline toolchain install"; "--offline toolchain install v1.2.0"; "--offline toolchain list --remote"; "--offline upgrade" ]);
    ("one in use", installed "v1.2.0" ^ " && ln -s versions/v1.2.0 mh/current", [ "toolchain install"; "toolchain install v1.2.0"; "toolchain list --remote"; "upgrade"; "toolchain use v1.2.0" ]);
    ("the newest is there, another in use", String.concat " && " [ installed "v1.2.0"; installed "v1.3.0"; "ln -s versions/v1.2.0 mh/current && ln -s nowhere mh/current.tmp" ], [ "upgrade"; "toolchain use v1.3.0"; "--offline toolchain use v1.3.0"; "toolchain install" ]);
    ("the newest is in use", installed "v1.3.0" ^ " && ln -s versions/v1.3.0 mh/current", [ "upgrade"; "toolchain list --remote" ]);
    ("only nightly builds", check_file "web/releases.json" {|[{"tag_name":"nightly-20261229"}]|}, [ "toolchain install"; "toolchain list --remote" ]);
    ("only one that is stable", check_file "web/releases.json" {|[{"tag_name":"v1.3.0"}]|}, [ "toolchain install nightly"; "toolchain list --remote" ]);
    ("no releases", check_file "web/releases.json" "[]", [ "toolchain install"; "toolchain list --remote"; "upgrade" ]); ("an answer that is an object", check_file "web/releases.json" {|{"message":"limit"}|}, [ "toolchain install"; "toolchain list --remote" ]);
    ("an answer that is not JSON", check_file "web/releases.json" "<html>", [ "toolchain install"; "toolchain list --remote" ]); ("no answer", "rm web/releases.json", [ "toolchain install"; "toolchain list --remote"; "upgrade" ]);
    ("a release that is not JSON", check_file "web/tags/v1.3.0.json" "{", once); ("a release with no assets", check_file "web/tags/v1.3.0.json" "{\"assets\":null}", once);
    ("a Mac", "echo Darwin > os && echo arm64 > arch", once); ("an Intel Mac", "echo Darwin > os", once); ("Linux on arm64", "echo arm64 > arch", once); ("another system", "echo Plan9 > os", once);
    ("a damaged archive", "echo x >> " ^ tar, once); ("an archive the checksums do not name", "echo 'abc  other.tar.gz' > " ^ sums, once); ("no checksums file", "rm " ^ sums, once); ("the archive is gone", "rm " ^ tar, once);
    ("checksums of the old kind", Printf.sprintf "echo \"sha256:$(sha256sum %s | cut -c1-64 | tr a-f A-F)  dist/march-1.3.0-linux-x86_64.tar.gz\" > %s" tar sums, once);
    ("an archive that is not one", Printf.sprintf "echo junk > %s && %s" tar resum, once); ("an archive with another layout", Printf.sprintf "mkdir odd && echo x > odd/march-file && tar czf %s -C odd march-file && %s" tar resum, once);
    ("a home that cannot be made", "rmdir mh && echo file > mh", once) ]

let test_install_agrees () =
  let forge = Filename.quote (resolve "MARCH_TEST_FORGE_BIN") in
  let march_forge = Filename.quote (forge_march_program ()) in
  let t = Filename.temp_dir "forge_march_install" "" in
  let c = Filename.concat t "c" in
  make_toolchains t;
  let base = install_base t in
  let at name = Filename.quote (Filename.concat c name) in
  let inspect =
    "echo calls:; cat calls.log; for i in 1 2 3 4 5 6 7 8 9 10; do ls mh/versions/*/warmup.log > /dev/null 2>&1 && [ ! -s mh/versions/*/warmup.log ] && sleep 0.1; done; echo home:; find mh -print | sort; readlink mh/current; \
     ls -l mh/bin | cut -c1-10; find mh -type f | sort | while read -r f; do echo \"== $f\"; cat \"$f\"; done; echo tmp:; ls -A tmp" in
  let mask text = Str.global_replace (Str.regexp "forge-toolchain-[A-Za-z0-9]+") "forge-toolchain-TMP" text in
  let installed = ref 0 and failed = ref 0 and seen = Hashtbl.create 32 in
  let compare_on ?(vars = "MARCH_TOOLCHAIN_NO_WARMUP=1") (name, setup) form =
    let where = Printf.sprintf "%s, `forge %s`" name form in
    let outcome bin =
      let s, o, e, l =
        fresh_outcome t ~setup:(base ^ " && " ^ setup) ~inspect ~dir:"proj"
          ~env:(Printf.sprintf "MARCH_HOME=%s TMPDIR=%s PATH=%s:\"$PATH\" FORGE_MARCH_BIN=%s %s" (at "mh") (at "tmp") (at "bin") bin vars) (forge ^ " " ^ form) in
      (s, mask o, mask e, mask l) in
    let ((status, out, err, left) as ocaml) = outcome "off" in
    check_same_outcome where ocaml (outcome march_forge);
    List.iter (fun text -> if Str.string_match (Str.regexp ".*s3cret") (Str.global_replace (Str.regexp "\n") " " text) 0 then Alcotest.failf "%s: the token is shown" where) [ out; err; left ];
    if status <> 0 then (incr failed; Hashtbl.replace seen err ()) else if Str.string_match (Str.regexp "March .* \\(re\\)?installed") out 0 then incr installed in
  List.iter (fun (name, setup, forms) -> List.iter (compare_on (name, setup)) forms) install_trees;
  let name, setup, _ = List.hd install_trees in
  compare_on ~vars:"GITHUB_TOKEN=s3cret" (name, setup) "toolchain install";
  compare_on ~vars:"GITHUB_TOKEN=s3cret MARCH_TOOLCHAIN_NO_WARMUP=1" (name, setup) "toolchain install v9.9.9";
  compare_on ~vars:"GITHUB_TOKEN= MARCH_TOOLCHAIN_NO_WARMUP=1" (name, setup) "toolchain install";
  if !installed < 10 then Alcotest.failf "only %d runs installed a toolchain" !installed;
  if Hashtbl.length seen < 15 then Alcotest.failf "only %d different errors" (Hashtbl.length seen);
  ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote t)))

(* ── Tools for every project: `forge install` ─────────────────────────── *)

(* Repositories in [t]/tools: `tool`, with a second commit on main that drops a
   file and a branch `old` at the first; `plain`, which is no archive. *)
let make_tools t =
  let ok cmd = if sh t "{ export %s; %s; } > git.txt 2>&1" git_env cmd <> 0 then Alcotest.failf "repository: %s\n%s" cmd (read (Filename.concat t "git.txt")) in
  let toml ?(rest = "") name = Printf.sprintf "[package]\nname = \"%s\"\nversion = \"1.0.0\"\n%s" name rest in
  let tasks = "[archive.task.hi]\ncommand = \"hi\"\nmodule = \"forge/hi.march\"\ndoc = \"d\"\n[archive.task.gone]\ncommand = \"gone\"\nmodule = \"forge/gone.march\"\n[archive.task.by]\ncommand = \"by.e\"\nmodule = \"lib/l.march\"\n" in
  ok (String.concat " && "
        [ check_file "tools/tool/forge.toml" (toml ~rest:tasks "tool"); check_file "tools/tool/forge/hi.march" "one\n"; check_file "tools/tool/forge/old.march" "old\n"; check_file "tools/tool/lib/l.march" "one\n"; check_file "tools/tool/README" "x\n";
          "cd tools/tool && git init -q -b main && git add . && git commit -q -m one && git branch old && echo two > forge/hi.march && git rm -q forge/old.march && git add . && git commit -q -m two" ]);
  ok (check_file "tools/plain/forge.toml" (toml "plain") ^ " && (cd tools/plain && git init -q -b main && git add . && git commit -q -m one)")

let archive_trees t =
  let all = String.concat " && " in
  let reg entries = check_file "home/.march/archives/registry.toml" (String.concat "" (List.map (fun (n, fields) -> Printf.sprintf "[%s]\n%s\n" n (String.concat "" (List.map (fun (k, v) -> Printf.sprintf "%s = \"%s\"\n" k v) fields))) entries)) in
  let url = "https://x.example/tool" in
  let old = Printf.sprintf "tool@%s#old" url in
  let local ?(toml = "[package]\nname = \"near\"\n[archive]\n[archive.task.x]\ncommand = \"x\"\nmodule = \"x.march\"\n") () = check_file "near/forge.toml" toml ^ " && echo x > near/x.march" in
  let installed = "install " ^ old in
  let path p = ("near", [ ("source", "path"); ("path", p); ("hash", "path:" ^ p); ("installed_at", "2020-01-01T00:00:00Z") ]) in
  [ ("nothing installed", "true",
     [ "archives"; "update"; "verify"; "update tool"; "verify tool"; "uninstall tool"; "install tool"; "install tool@latest"; "install tool@"; "install tool@1.2.0"; "install @x"; "install tool@" ^ url; installed; "install other@" ^ url ^ "#"; "install tool@" ^ url ^ "#gone";
       "install tool@https://x.example/gone"; "install plain@https://x.example/plain"; "--offline install tool@" ^ url; "--offline install tool"; "--offline archives" ]);
    ("one from git, an old one", "@ " ^ installed, [ "archives"; "update"; "update tool"; "verify"; "verify tool"; "verify nothing"; "install tool@" ^ url; "install tool@" ^ url ^ " --force"; "uninstall tool"; "update && @ update"; "--offline update"; "--offline verify"; "install tool@../near" ]);
    ("one from git, the newest", "@ install tool@" ^ url, [ "update"; "archives" ]);
    ("a copy that was changed", "@ " ^ installed ^ " && echo x >> home/.march/archives/tool/forge/hi.march", [ "verify"; "update"; "install " ^ old ^ " --force" ]);
    ("a copy that is gone", "@ " ^ installed ^ " && rm -r home/.march/archives/tool", [ "verify"; "archives"; "uninstall tool"; "update" ]);
    ("from a path", local (), [ "install near@../near"; "install near@./../near/"; "install other@../near"; "install near@" ^ t ^ "/c/near"; "install near@../gone"; "install near@../near && @ archives"; "install near@../near && @ install near@../near"; "install near@../near && @ uninstall near" ]);
    ("a path, a link to it", local () ^ " && ln -s near link", [ "install near@../link" ]);
    ("not a tool", all [ local ~toml:"[package]\nname = \"near\"\n" () ], [ "install near@../near" ]); ("a tool of the old kind", all [ local ~toml:"[project]\nname = \"near\"\n[archive]\n" () ], [ "install near@../near" ]);
    ("a tool with no name", all [ local ~toml:"[package]\n[archive]\n" () ], [ "install near@../near" ]); ("a tool whose manifest is not one", all [ local ~toml:"[package\n" () ], [ "install near@../near" ]);
    ("several, of every kind", all [ local (); reg [ path (t ^ "/c/near"); ("lost", [ ("source", "path"); ("path", "/nowhere/at/all") ]); ("r", [ ("source", "registry"); ("version", "1.0.0"); ("hash", "h") ]); ("r2", [ ("source", "registry") ]); ("g", [ ("source", "git"); ("url", "u"); ("rev", "0123456789abcdef"); ("ref", "main") ]);
                                                     ("no-url", [ ("source", "git") ]); ("what", [ ("source", "x") ]); ("a.b", [ ("source", "path"); ("path", "/x") ]); ("a-name-that-is-longer-than-twenty", [ ("source", "path"); ("path", t ^ "/c/near") ]) ] ],
     [ "archives"; "verify"; "update"; "uninstall lost"; "uninstall r"; "verify near"; "update r"; "uninstall a.b" ]);
    ("a registry that is not TOML", check_file "home/.march/archives/registry.toml" "[tool\n", [ "archives"; "verify"; "uninstall tool"; "install tool@" ^ url ]) ]

let test_archives_agree () =
  let forge = Filename.quote (resolve "MARCH_TEST_FORGE_BIN") in
  let march_forge = Filename.quote (forge_march_program ()) in
  let t = Filename.temp_dir "forge_march_tools" "" in
  let c = Filename.concat t "c" in
  make_tools t;
  let at name = Filename.quote (Filename.concat c name) in
  let vars bin =
    Printf.sprintf "HOME=%s TMPDIR=%s %s GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=%s GIT_CONFIG_VALUE_0=https://x.example/ FORGE_MARCH_BIN=%s" (at "home") (at "tmp") git_env
      (Filename.quote (Printf.sprintf "url.%s/tools/.insteadOf" t)) bin in
  let inspect = "find near -print | sort; find home/.march -print | sort; find home/.march -type f | sort | while read -r f; do echo \"== $f\"; cat \"$f\"; echo; done; echo tmp:; ls -A tmp" in
  let mask text =
    Str.global_replace (Str.regexp "20[0-9][0-9]-[0-9-]+T[0-9:]+Z") "TIME"
      (Str.global_replace (Str.regexp "'[^']*/tmp/[^']*/archive'") "'CLONE'" text) in
  let worked = ref 0 and errors = Hashtbl.create 32 in
  List.iter
    (fun (name, tree, forms) ->
      List.iter
        (fun form ->
          let where = Printf.sprintf "%s, `forge %s`" name form in
          let outcome bin =
            let again text = Str.global_replace (Str.regexp "\\(^\\|&& \\)@ ") (Printf.sprintf "\\1env %s %s " (vars bin) forge) text in
            let ready text = Str.global_replace (Str.regexp "^@ ") (Printf.sprintf "env %s %s " (vars "off") forge) text in
            let s, o, e, l = fresh_outcome t ~setup:("mkdir -p p tmp && " ^ ready tree) ~inspect ~dir:"p" ~env:(vars bin) ("env " ^ vars bin ^ " " ^ forge ^ " " ^ again form) in
            (s, mask o, mask e, mask l) in
          let ((status, _, err, left) as ocaml) = outcome "off" in
          check_same_outcome where ocaml (outcome march_forge);
          (* Whatever was installed, no copy of forge/ or lib/ is inside another. *)
          if Str.string_match (Str.regexp ".*/\\(forge/forge\\|lib/lib\\)") (Str.global_replace (Str.regexp "\n") " " left) 0 then Alcotest.failf "%s: a copy inside a copy:\n%s" where left;
          if status = 0 then incr worked else Hashtbl.replace errors err ())
        forms)
    (archive_trees t);
  if !worked < 30 then Alcotest.failf "only %d runs worked" !worked;
  if Hashtbl.length errors < 15 then Alcotest.failf "only %d different errors" (Hashtbl.length errors);
  ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote t)))

(* The other commands that check the dependencies first.  Which files, flags
   and paths they give the compiler is compared elsewhere: here, that the
   check runs at the same place with the same dependencies, whichever side
   does it, and that nothing runs when it refuses. *)
let test_deps_check_everywhere_agrees () =
  let forge = Filename.quote (resolve "MARCH_TEST_FORGE_BIN") in
  let march_forge = Filename.quote (forge_march_program ()) in
  let t = Filename.temp_dir "forge_march_deps_all" "" in
  let f = make_fixtures t in
  let c = Filename.concat t "c" in
  let base, scenarios, more = deps_scenarios ~kind:"app" f in
  let march =
    Printf.sprintf "mkdir -p bin && printf '%%s\\n' '#!/bin/sh' %s > bin/march && chmod +x bin/march"
      (String.concat " "
         (List.map Filename.quote
            [ call_line; "[ \"$1\" = check ] && exit 0"; "line=\"$*\"; while [ $# -gt 0 ]; do [ \"$1\" = -o ] && out=$2; shift; done";
              "[ -z \"$out\" ] && { echo \"interpreted $line\"; exit 0; }"; "printf '#!/bin/sh\\necho the program ran\\n' > \"$out\" && chmod +x \"$out\"" ])) in
  let base = String.concat " && " [ base; march; check_file "p/test/test_p.march" (good "TestP"); check_file "p/bench/b.march" (good "B") ] in
  let picked =
    [ "everything as locked"; "a changed file in the git package"; "forge.lock has another hash for both"; "a changed registry package with no archive";
      "a changed registry package, downloaded again"; "the git package is missing"; "no forge.lock" ] in
  let scenarios = List.filter (fun (name, _) -> List.mem name picked) scenarios @ more in
  Alcotest.(check int) "every scenario is there" (List.length picked + List.length more) (List.length scenarios);
  let env = deps_env c in
  let inspect =
    "echo calls:; sort calls.log | sed 's/forge-compile[.][0-9]*/forge-compile.PID/g'; echo files:; find p home/.march/cas -name .git -prune -o -print | sort | grep -v registry-client; \
     find home/.march/cas/deps home/.march/cas/tarballs -name .git -prune -o -type f -print | sort | xargs sha256sum; echo tmp:; ls -A tmp; \
     for g in p/.forge/dep-grants-*; do [ -f \"$g\" ] && cat \"$g\"; done" in
  let has needle text = match Str.search_forward (Str.regexp_string needle) text 0 with _ -> true | exception Not_found -> false in
  let mask (s, o, e, l) = (s, mask_bench (mask_times o), mask_client e, mask_client l) in
  let repaired = ref 0 and refused = ref 0 and ran = ref 0 in
  List.iter
    (fun (name, script) ->
      List.iter
        (fun form ->
          List.iter
            (fun flag ->
              let where = Printf.sprintf "%s, `forge%s %s`" name flag form in
              let outcome bin = mask (fresh_outcome t ~setup:(base ^ " && " ^ script) ~inspect ~dir:"p" ~env:(env ^ " FORGE_MARCH_BIN=" ^ bin) (forge ^ flag ^ " " ^ form)) in
              let ((status, out, err, left) as ocaml) = outcome "off" in
              check_same_outcome where ocaml (outcome march_forge);
              if has "replaced it with" err then incr repaired;
              let compiler = has "the program ran" out || has "interpreted" out || has "compiled" left || has "march check" left || has "--compile" left in
              if status <> 0 && has "does not match forge.lock" err then begin
                incr refused;
                if has "interpreted" out || has "the program ran" out || has "march check" left then Alcotest.failf "%s: something ran after the refusal" where
              end;
              if status = 0 && compiler then incr ran)
            [ ""; " --offline" ])
        [ "run"; "build"; "build --release"; "build --target js"; "test"; "interactive"; "bench --json" ])
    scenarios;
  List.iter
    (fun (what, n, least) -> if n < least then Alcotest.failf "only %d %s" n what)
    [ ("runs repaired a package", !repaired, 20); ("runs refused one", !refused, 15); ("runs went on to the compiler", !ran, 80) ];
  (* Who does the check: the program. *)
  let fake = Filename.concat t "fake" in
  write fake "#!/bin/sh\nprintf 'got:'; while [ $# -gt 0 ]; do case \"$1\" in --check-deps|run|build|test|interactive|bench) printf ' %s' \"$1\";; esac; shift; done; echo\nexit 1\n";
  ignore (sh t "chmod +x fake");
  List.iter
    (fun (name, script, forms) ->
      List.iter
        (fun (form, expected) ->
          let _, out, _, _ = fresh_outcome t ~setup:(base ^ " && " ^ script) ~inspect:"true" ~dir:"p" ~env:(env ^ " FORGE_MARCH_BIN=" ^ Filename.quote fake) (forge ^ " " ^ form) in
          if not (has ("got: " ^ expected ^ "\n") out) then Alcotest.failf "%s, `forge %s`: expected `%s`, and it printed %s" name form expected out)
        forms)
    [ ("everything as locked", "true",
       [ ("run", "--check-deps run"); ("build", "--check-deps build"); ("test", "--check-deps test"); ("interactive", "--check-deps interactive"); ("bench", "--check-deps bench");
         ("build --target js", "--check-deps build") ]);
      ("C code", List.assoc "C code and a changed package" more, [ ("run", "--check-deps run"); ("build", "--check-deps build"); ("build --target js", "--check-deps build") ]) ];
  ignore (Sys.command (Printf.sprintf "chmod -R u+w %s; rm -rf %s" (Filename.quote t) (Filename.quote t)))

(* ── C code and Rust crates ───────────────────────────────────────────── *)

let ffi_trees t =
  let all = String.concat " && " in
  let app ?(deps = "") ffi = all [ check_file "p/forge.toml" (Printf.sprintf "[package]\nname = \"p\"\ntype = \"app\"\nodd = 1\n%s%s" deps ffi); check_file "p/lib/p.march" (good "P"); check_file "p/lib/q.march" (good "Q"); check_file "p/test/test_p.march" (good "TestP"); check_file "p/bench/b.march" (good "B") ] in
  let dep ?(ffi = "") ?(rest = "") dir = all [ check_file (dir ^ "/forge.toml") (Printf.sprintf "[package]\nname = \"%s\"\ntype = \"lib\"\nhue = 1\n%s%s" (Filename.basename dir) rest ffi); check_file (dir ^ "/lib/x.march") (good "X") ] in
  let c = "[[ffi]]\nsources = [\"c/x.c\", \"/abs/y's.c\"]\ninputs = [\"c/x.h\"]\nlink = [\"-lm\", \"native/z.a\", \"-Lvendor\", \"-Iinc\"]\n" in
  let rust ?(path = "rs") lib = Printf.sprintf "[[ffi.rust]]\ncrate = \"%s\"\nlib = \"%s\"\n" path lib in
  let crate dir = check_file (dir ^ "/Cargo.toml") "[package]\n" in
  let wants names = Printf.sprintf "[[ffi]]\ndependencies = [%s]\n" (String.concat ", " (List.map (Printf.sprintf "%S") names)) in
  let d = "[deps]\nd = { path = \"../d\" }\n" in
  let some = [ "run"; "build"; "query fn P.one" ] and every = [ "run"; "run lib/q.march a"; "build"; "build --release"; "build --target linux/arm64"; "build --target browser"; "build --target js"; "test"; "interactive"; "bench"; "bench --json"; "query fn P.one"; "query fn P.one --target linux/amd64" ] in
  [ ("C code", app c, every); ("for each system", app (c ^ "[[ffi]]\nos = \"linux\"\nsources = [\"c/linux.c\"]\nlink = [\"-lrt\"]\n[[ffi]]\nos = \"macos\"\nsources = [\"c/mac.c\"]\n"), every);
    ("a crate", all [ app (c ^ rust "one"); crate "p/rs" ], every @ [ "--offline run"; "--offline bench --json" ]);
    ("two crates", all [ app (rust "one" ^ rust ~path:(t ^ "/c/far") "two"); crate "p/rs"; crate "far" ], some);
    ("a crate that is built", all [ app (rust "one"); crate "p/rs"; "mkdir -p p/rs/target/release && touch p/rs/target/release/libone.a" ], [ "query fn P.one"; "query fn P.one --target linux/arm64" ]);
    ("a crate that does not build", all [ app (rust "one"); crate "p/rs"; "touch p/rs/fail" ], some @ [ "test"; "interactive"; "bench --json" ]);
    ("a crate with another name", all [ app (rust "one"); crate "p/rs"; "touch p/rs/nothing" ], some); ("a crate that is not there", app (rust "one"), some);
    ("a crate that does not build, and a file that is wrong", all [ app (rust "one"); crate "p/rs"; "touch p/rs/fail"; check_file "p/lib/q.march" (wrong "Q") ], [ "build" ]);
    ("a dependency's code", all [ app ~deps:d (wants [ "d" ]); dep ~ffi:(c ^ "[[ffi]]\nos = \"linux\"\nlink = [\"-L sub/dir\", \"-L\", \"-L/abs\", \"\"]\n") "d" ], every);
    ("a dependency's code that is not asked for", all [ app ~deps:d c; dep ~ffi:c "d" ], some);
    ("a dependency's crate", all [ app ~deps:d (wants [ "d"; "d" ] ^ rust "own"); crate "p/rs"; dep ~ffi:(rust "one") "d"; crate "d/rs" ], some @ [ "test"; "bench --json"; "--offline run" ]);
    ("a dependency of a dependency", all [ app ~deps:d (wants [ "e" ]); dep ~rest:"[deps]\ne = { path = \"../far/e\" }\n" "d"; dep ~ffi:c "far/e" ], some);
    ("a name that is no dependency", app ~deps:d (wants [ "nope" ]) ^ " && " ^ dep "d", some @ [ "test"; "interactive"; "bench --json" ]);
    ("a dependency that is not there", app ~deps:d (wants [ "d" ]), some); ("a dependency that is not installed", app ~deps:"[deps]\ng = { git = \"nowhere\", branch = \"main\" }\n" (wants [ "g" ]), some);
    ("a dependency for development", all [ app ~deps:"[dev-deps]\nd = { path = \"../d\" }\n" (wants [ "d" ]); dep ~ffi:c "d" ], [ "run"; "build"; "build --release"; "test"; "query fn P.one --release" ]);
    ("a dependency for tests", all [ app ~deps:"[test-deps]\nd = { path = \"../d\" }\n" (wants [ "d" ]); dep ~ffi:c "d" ], [ "run"; "test" ]);
    ("only for another system", all [ app ~deps:d "[[ffi]]\nos = \"macos\"\ndependencies = [\"d\"]\nsources = [\"m.c\"]\n"; dep ~ffi:c "d" ], some);
    ("a library", all [ app c; "sed -i 's/\"app\"/\"lib\"/' p/forge.toml" ], [ "build"; "test"; "query fn P.one lib/p.march" ]) ]

let test_ffi_agrees () =
  let forge = Filename.quote (resolve "MARCH_TEST_FORGE_BIN") in
  let march_forge = Filename.quote (forge_march_program ()) in
  let t = Filename.temp_dir "forge_march_ffi" "" in
  let c = Filename.concat t "c" in
  let script name lines = Printf.sprintf "mkdir -p bin && printf '%%s\\n' '#!/bin/sh' %s > bin/%s && chmod +x bin/%s" (String.concat " " (List.map Filename.quote lines)) name name in
  let base =
    String.concat " && "
      [ "mkdir -p tmp mhome home";
        script "march"
          [ call_line; "[ \"$1\" = check ] && { grep -q '\"x\"' $(echo \"$*\" | tr ' ' '\\n' | grep '[.]march$') && { echo 'x.march:1:1: error: wrong' >&2; exit 1; }; exit 0; }"; "line=\"$*\"; while [ $# -gt 0 ]; do [ \"$1\" = -o ] && out=$2; shift; done";
            "[ -z \"$out\" ] && { echo \"interpreted $line\"; exit 0; }"; "printf '#!/bin/sh\\necho the program ran\\n' > \"$out\" && chmod +x \"$out\"" ];
        script "cargo"
          [ "echo \"cargo in $PWD: $*\" >> " ^ Filename.quote (Filename.concat c "calls.log"); "echo building; echo noise >&2"; "[ -f fail ] && exit 101"; "[ -f nothing ] && exit 0";
            "out=target; while [ $# -gt 0 ]; do [ \"$1\" = --target-dir ] && out=$2; shift; done"; "mkdir -p \"$out/release\" && for l in one two own; do touch \"$out/release/lib$l.a\"; done" ] ] in
  let env = deps_env c in
  let inspect = "echo calls:; sort calls.log | sed 's/forge-compile[.][0-9]*/forge-compile.PID/g'; echo files:; find . -path ./bin -prune -o -print | sort; echo tmp:; ls -A tmp" in
  let has needle text = match Str.search_forward (Str.regexp_string needle) text 0 with _ -> true | exception Not_found -> false in
  let flagged = ref 0 and cargo = ref 0 and errors = Hashtbl.create 16 in
  List.iter
    (fun (name, tree, forms) ->
      List.iter
        (fun form ->
          let where = Printf.sprintf "%s, `forge %s`" name form in
          let outcome bin =
            let s, o, e, l = fresh_outcome t ~setup:(base ^ " && " ^ tree) ~inspect ~dir:"p" ~env:(env ^ " FORGE_MARCH_BIN=" ^ bin) (forge ^ " " ^ form) in
            (s, mask_bench (mask_times o), e, l) in
          let ((status, _, err, left) as ocaml) = outcome "off" in
          check_same_outcome where ocaml (outcome march_forge);
          if has "--ffi-" left then incr flagged;
          if has "cargo in" left then incr cargo;
          if status <> 0 then Hashtbl.replace errors err ())
        forms)
    (ffi_trees t);
  List.iter (fun (what, n, least) -> if n < least then Alcotest.failf "only %d %s" n what)
    [ ("runs gave the compiler FFI flags", !flagged, 50); ("runs built a crate", !cargo, 25); ("different errors", Hashtbl.length errors, 8) ];
  ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote t)))

(* ── The handover: forge runs the March program ───────────────────────── *)

(* forge parses the command line, then runs the March program
   (forge/lib/march_program.ml).  So `forge ARGS` must do the same with the
   program as with FORGE_MARCH_BIN=off, for every form the command line
   takes, and the program must get the plain form of the command. *)
let test_handover () =
  let forge = Filename.quote (resolve "MARCH_TEST_FORGE_BIN") in
  let march_forge = forge_march_program () in
  let t = Filename.temp_dir "forge_march_handover" "" in
  make_world t;
  let home = "HOME=" ^ Filename.quote (Filename.concat t "home") in
  let extra =
    [ ("proj", home, "--offline tree"); ("proj", home, "tree --offline"); ("proj", home, "why --offline alpha");
      ("proj", home, "why alpha --explain"); ("proj", home, "why --explain -- far"); ("proj", home, "why -- -x");
      ("proj", home, "why -- --explain"); ("proj", home, "why"); ("proj", home, "tree extra"); ("proj", home, "tree --cycles --cycles");
      ("proj", home, "licenses --strict --json"); ("proj", home, "--offline licenses"); ("proj", home, "licenses --offline --json");
      ("proj", home, "licenses extra"); ("proj", home, "licenses --json --json"); ("plain", home, "licenses --strict --offline") ]
  in
  let recorded = Buffer.create 4096 in
  List.iter
    (fun ((dir, env, args) as inv) ->
      let march = run_in t (dir, "FORGE_MARCH_BIN=" ^ Filename.quote march_forge ^ " " ^ env, forge ^ " " ^ args) in
      let where = Printf.sprintf "in %s, `%s forge %s`" dir env args in
      if is_datalog_command args then begin
        if updating then Buffer.add_string recorded (golden_entry t inv march)
        else Alcotest.(check string) (where ^ ": the recorded output") (golden_lookup t inv) (golden_entry t inv march)
      end
      else begin
        let ocaml = run_in t (dir, "FORGE_MARCH_BIN=off " ^ env, forge ^ " " ^ args) in
        let status (s, _, _) = s and out (_, o, _) = o and err (_, _, e) = e in
        Alcotest.(check string) (where ^ ": what it prints") (out ocaml) (out march);
        Alcotest.(check int) (where ^ ": exit status") (status ocaml) (status march);
        Alcotest.(check string) (where ^ ": stderr") (err ocaml) (err march)
      end)
    (invocations t @ extra);
  if updating then Out_channel.with_open_bin (golden_file ()) (fun oc -> Buffer.output_buffer oc recorded);
  (* Without the program, the two Datalog commands say that it is missing. *)
  List.iter
    (fun args ->
      let status, out, err = run_in t ("plain", "FORGE_MARCH_BIN=off " ^ home, forge ^ " " ^ args) in
      let has needle =
        let n = String.length needle and m = String.length err in
        let rec at i = i + n <= m && (String.sub err i n = needle || at (i + 1)) in
        at 0
      in
      Alcotest.(check string) ("forge " ^ args ^ ", no program: prints nothing") "" out;
      if status = 0 || not (has "forge-march") then
        Alcotest.failf "forge %s with no program: status %d, stderr `%s`" args status err)
    [ "tree --cycles"; "why --explain leaf" ];
  (* A stand-in program shows what forge passes on, and that its status comes back. *)
  let fake = Filename.concat t "fake" in
  write fake "#!/bin/sh\necho \"got: $* offline=${FORGE_OFFLINE:-unset}\"\nexit 7\n";
  ignore (sh t "chmod +x fake");
  List.iter
    (fun (args, passed) ->
      let status, out, _ = run_in t ("proj", "FORGE_MARCH_BIN=" ^ Filename.quote fake ^ " " ^ home, forge ^ " " ^ args) in
      Alcotest.(check string) ("forge " ^ args ^ ": what the program is given") ("got: " ^ passed ^ "\n") out;
      Alcotest.(check int) ("forge " ^ args ^ ": the program's status") 7 status)
    [ ("tree", "tree offline=unset"); ("tree --cycles", "tree --cycles offline=unset");
      ("--offline tree", "tree offline=1"); ("why pkg", "why -- pkg offline=unset");
      ("why --explain pkg --offline", "why --explain -- pkg offline=1"); ("why -- -x", "why -- -x offline=unset");
      ("licenses", "licenses offline=unset"); ("licenses --strict --json", "licenses --json --strict offline=unset");
      ("licenses --json --offline", "licenses --json offline=1") ];
  (* With nothing set, forge finds the program dune built next to it. *)
  (* realpath: under dune the forge path is `.../forge/test/../bin/main.exe`, and forge names
     the program by its own resolved path. *)
  let beside = Filename.concat (Filename.dirname (Unix.realpath (resolve "MARCH_TEST_FORGE_BIN"))) "forge-march" in
  let status, out, err = run_in t ("plain", "FORGE_MARCH_TRACE=1 " ^ home, forge ^ " tree") in
  Alcotest.(check int) "forge tree, nothing set: exit status" 0 status;
  let named =
    let prefix = "forge: running " in
    let n = String.length prefix in
    if String.length err > n && String.sub err 0 n = prefix then Unix.realpath (String.trim (String.sub err n (String.length err - n)))
    else err
  in
  Alcotest.(check string) "forge tree, nothing set: runs the program beside it" beside named;
  let _, ocaml_out, _ = run_in t ("plain", "FORGE_MARCH_BIN=off " ^ home, forge ^ " tree") in
  Alcotest.(check string) "forge tree, nothing set: what it prints" ocaml_out out;
  ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote t)))

(* The layout of a release archive: bin/forge and libexec/forge-march
   (.github/workflows/build.yml).  scripts/check-forge-march.sh is what the
   release build runs on the real archive; here it runs on a copy made from
   this build, so a pull request that breaks the layout goes red.  It must
   also go red when the program is missing, and forge must find the program
   when it is started through a symlink from another directory. *)
let test_release_layout () =
  let check = Filename.quote (resolve "MARCH_TEST_CHECK_FORGE_MARCH") in
  let forge = Unix.realpath (resolve "MARCH_TEST_FORGE_BIN") in
  let t = Unix.realpath (Filename.temp_dir "forge_march_layout" "") in
  let sh_ok what cmd = Alcotest.(check int) what 0 (Sys.command cmd) in
  let q rel = Filename.quote (Filename.concat t rel) in
  sh_ok "lay out bin/ and libexec/"
    (Printf.sprintf "cd %s && mkdir -p dist/bin dist/libexec elsewhere home && cp %s dist/bin/forge && cp %s dist/libexec/forge-march"
       (Filename.quote t) (Filename.quote forge)
       (Filename.quote (Filename.concat (Filename.dirname forge) "forge-march")));
  let run_check () = Sys.command (Printf.sprintf "sh %s %s > %s 2>&1" check (q "dist") (q "log")) in
  let status = run_check () in
  if status <> 0 then
    Alcotest.failf "check-forge-march.sh on a full layout: status %d\n%s" status
      (In_channel.with_open_bin (Filename.concat t "log") In_channel.input_all);
  sh_ok "a symlink to forge in another directory" (Printf.sprintf "ln -s %s %s" (q "dist/bin/forge") (q "elsewhere/forge"));
  write (Filename.concat t "elsewhere/forge.toml") "[package]\nname = \"p\"\nversion = \"0.1.0\"\ntype = \"app\"\n";
  sh_ok "forge through the symlink finds the program"
    (Printf.sprintf "cd %s && env -u FORGE_MARCH_BIN HOME=%s ./forge tree --cycles > /dev/null" (q "elsewhere") (q "home"));
  Sys.remove (Filename.concat t "dist/libexec/forge-march");
  Alcotest.(check int) "check-forge-march.sh without the program fails" 1 (run_check ());
  ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote t)))

(* ── What comes before a compile ──────────────────────────────────────── *)

(* `march` says what it was asked, and makes the output it was asked for.
   `pre` makes a March file from another file.  `npm` says where it runs. *)
let prepare_base t =
  let script name lines = check_file ("bin/" ^ name) (String.concat "\n" ("#!/bin/sh" :: lines) ^ "\n") ^ " && chmod +x bin/" ^ name in
  let march = march_script [ "out=; while [ $# -gt 0 ]; do [ \"$1\" = -o ] && out=$2; shift; done"; "[ -z \"$out\" ] || { printf '#!/bin/sh\\necho ran\\n' > \"$out\"; chmod +x \"$out\"; }" ] in
  let archive = "march-1.3.0-linux-x86_64" in
  String.concat " && "
    [ Printf.sprintf "mkdir -p %s/dl" (Filename.quote t); install_base t; march;
      script "pre" [ "echo \"pre $(basename \"$1\")\""; "case \"$(cat \"$1\")\" in *BAD*) echo no >&2; exit 5;; esac"; "echo \"-- from $(cat \"$1\")\" > \"$2\"; echo spans > \"$3\"" ];
      script "npm" [ "echo \"npm $* in $(basename \"$PWD\")\""; "[ ! -f no_npm ] || { echo 'npm: made up' >&2; exit 9; }"; "mkdir -p node_modules" ];
      Printf.sprintf "mkdir -p src/%s/bin src/%s/stdlib web/dl/v1.3.0 && cp bin/march src/%s/bin/march && tar czf web/dl/v1.3.0/%s.tar.gz -C src %s && (cd web/dl/v1.3.0 && sha256sum %s.tar.gz > checksums.txt) && rm -r src" archive archive archive archive archive archive ]

(* (name, how the tree is made, the commands: $F is forge). *)
let prepare_trees =
  let all = String.concat " && " in
  let app ?(rest = "") () = check_file "p/forge.toml" ("[package]\nname = \"p\"\n" ^ rest) in
  let usual ?(rest = "") () = all [ app ~rest (); check_file "p/lib/p.march" (good "P") ] in
  let lock ?(rest = "") ?(fresh = true) () =
    Printf.sprintf "printf '%s[manifest_hash]\\nvalue = \"sha256:%%s\"\\n' \"$(%s)\" > p/forge.lock" rest (if fresh then "sha256sum p/forge.toml | cut -c1-64" else "echo old") in
  let pinned = check_file "p/.march-version" "v1.3.0\n" in
  let has tag = Printf.sprintf "mkdir -p mh/versions/%s/bin && cp bin/march mh/versions/%s/bin/march" tag tag in
  let pre = "[preprocessors]\n\".tpl\" = \"pre\"\n\".x.y\" = \"pre\"\n" in
  let templates = all [ app ~rest:pre (); check_file "p/lib/p.march" (good "P"); check_file "p/lib/b.tpl" "b"; check_file "p/lib/a/z.tpl" "z"; check_file "p/src/c.tpl" "c"; check_file "p/src/d d.x.y" "d"; check_file "p/src/.tpl" "none"; check_file "p/src/e.tplx" "e"; "ln -s . p/src/loop && ln -s nowhere p/src/gone.tpl" ] in
  let times input output = Printf.sprintf "touch -d '2026-01-01 00:00:00.%s' lib/b.tpl; touch -d '2026-01-01 00:00:00.%s' .forge/generated/lib/b.march; " input output in
  let js = "[js_deps]\npreact = \"^10.0.0\"\n\"@a/b\" = \"1.2\"\n" in
  let requires v = Printf.sprintf "march = \"%s\"\n" v in
  let gone = "rm -f p/lib/p.march" in
  let topology rest start =
    all [ usual ~rest (); check_file "p/lib/p.march" "mod P do\n  fn start() do () end\nend\n"; check_file "p/topology.toml" (Printf.sprintf "[pool.idle]\n[pool.edge]\nstart = \"%s\"\n" start) ] in
  let topology_forms =
    [ "$F build; cat .forge/topology.json"; "$F build --release"; "$F run --compiled"; "$F run lib/p.march"; "$F run --compiled lib/p.march; cat .forge/topology.json"; "$F run lib/none.march"; "$F run --target js"; "cd lib && $F build"; "$F check" ] in
  [ ("a lockfile that is up to date", all [ usual (); lock () ], [ "$F build --frozen"; "$F build" ]); ("a lockfile that is not", all [ usual (); lock ~fresh:false () ], [ "$F build --frozen"; "$F build"; "$F check" ]);
    ("no lockfile", usual (), [ "$F build --frozen" ]);
    ("a toolchain that will do", all [ usual ~rest:(requires "~> 1.2") (); has "v1.3.0"; pinned ], [ "$F build"; "$F run"; "$F run --compiled"; "$F run lib/p.march" ]); ("one that will not", all [ usual ~rest:(requires "~> 2.0") (); has "v1.3.0"; pinned ], [ "$F build"; "$F build --release" ]);
    ("one that will not, and is not here", all [ usual ~rest:(requires "~> 2.0") (); pinned ], [ "$F build" ]); ("a requirement that is not one", all [ usual ~rest:(requires "about 1") (); has "v1.3.0"; pinned ], [ "$F build" ]);
    ("a requirement and no toolchain", usual ~rest:(requires ">= 1.0") (), [ "$F build" ]); ("a requirement and a nightly", all [ usual ~rest:(requires ">= 9.0") (); has "nightly-20261201"; check_file "p/.march-version" "nightly-20261201\n" ], [ "$F build" ]);
    ("a lockfile from another toolchain", all [ usual (); has "v1.3.0"; pinned; lock ~rest:"[toolchain]\\nversion = \"v1.2.0\"\\n" () ], [ "$F build"; "$F build --frozen" ]); ("a lockfile from the same one", all [ usual (); has "v1.3.0"; pinned; lock ~rest:"[toolchain]\\nversion = \"v1.3.0\"\\n" () ], [ "$F build" ]);
    ("a toolchain that has to be installed", all [ usual (); pinned ], [ "$F build"; "$F build && $F build"; "$F run"; "$F run lib/p.march"; "$F --offline build"; "FORGE_OFFLINE=yes $F build"; "$F --offline run" ]);
    ("one that cannot be installed", all [ usual (); check_file "p/.march-version" "v7.7.7\n" ], [ "$F build"; "$F run"; "$F run lib/none.march" ]);
    ("an active one that is gone", all [ usual (); "ln -s versions/v1.3.0 mh/current" ], [ "$F build" ]);
    ("preprocessors", templates, [ "$F build; echo B > lib/b.tpl; $F build"; "$F build && " ^ times "2" "1" ^ "$F build"; "$F build && " ^ times "1" "2" ^ "$F build"; "$F build && " ^ times "1" "1" ^ "$F build"; "$F build --release" ]);
    ("preprocessors, before the tests", all [ templates; check_file "p/test/test_a.march" "mod TestA do\n  test \"t\" do assert true end\nend\n" ], [ "$F test"; "$F test test/test_a.march"; "$F test test/gone.march"; "$F test --coverage" ]);
    ("preprocessors, and no tests", templates, [ "$F test" ]); ("a preprocessor that fails", all [ templates; "echo BAD > p/lib/b.tpl" ], [ "$F build; $F build"; "$F test" ]);
    ("a preprocessor that is not there", all [ usual ~rest:"[preprocessors]\n\".tpl\" = \"pre2 2>/dev/null\"\n" (); check_file "p/lib/b.tpl" "b" ], [ "$F build" ]); ("only what the preprocessors make", all [ app ~rest:("type = \"lib\"\n" ^ pre) (); check_file "p/src/c.tpl" "c" ], [ "$F build" ]);
    ("nothing to build", all [ app ~rest:pre (); "mkdir p/lib" ], [ "$F build"; "$F build --target js" ]); ("a library with nothing in it", app ~rest:"type = \"lib\"\n" (), [ "$F build" ]);
    ("npm packages", usual ~rest:js (), [ "$F build --target js; $F build --target javascript"; "$F build"; "$F --offline build --target js"; "touch no_npm; $F build --target js" ]);
    ("a package.json that names them", all [ usual ~rest:js (); check_file "p/package.json" "{ \"scripts\": {}, \"dependencies\": { \"@a/b\": \"1.2\", \"preact\": \"^10.0.0\" } }\n" ], [ "$F build --target js" ]); ("a package.json that names one", all [ usual ~rest:js (); check_file "p/package.json" "{ \"scripts\": {}, \"dependencies\": { \"@a/b\": \"1.2\" } }\n" ], [ "$F build --target js"; "touch no_npm; $F build --target js" ]);
    ("a package.json that is empty", all [ usual ~rest:js (); check_file "p/package.json" "\n" ], [ "$F build --target js" ]);
    ("a package.json that cannot be written", all [ usual ~rest:js (); "mkdir p/package.json" ], [ "$F build --target js" ]); ("npm packages of a library", all [ app ~rest:("type = \"lib\"\n" ^ js) (); check_file "p/lib/p.march" (good "P") ], [ "$F build --target js" ]);
    ("protocols", all [ usual (); check_file "p/lib/q.march" "@[endpoints]\n"; check_file "p/.forge/protocols/B b.json" "{}"; check_file "p/.forge/protocols/A.json" "{}"; check_file "p/.forge/protocols/no.txt" "" ], [ "$F build"; "$F run --compiled"; "$F query fn main" ]);
    ("protocols, for the first time", all [ app (); check_file "p/lib/p.march" "-- @[endpoints]\n" ], [ "$F build" ]); ("kept protocols, and none declared", all [ usual (); check_file "p/.forge/protocols/A.json" "{}" ], [ "$F build" ]);
    ("a topology", topology "colour = 1\n" "P.start", topology_forms); ("a topology that is wrong", topology "" "P.gone", topology_forms); ("a topology that cannot be read", all [ usual (); check_file "p/topology.toml" "[pool.edge]\nstart = 1\ncolour = 1\n" ], [ "$F build --frozen"; "$F run lib/p.march" ]);
    ("a topology and an old compiler", all [ "touch old"; topology "" "P.start" ], topology_forms); ("a wrong one and an old compiler", all [ "touch old"; topology "" "P.gone" ], topology_forms);
    ("a topology and a toolchain that has to be installed", all [ topology "" "P.start"; pinned ], [ "$F build"; "$F run lib/p.march" ]); ("a topology of a library", all [ topology "type = \"lib\"\n" "P.start" ], [ "$F build" ]);
    ("the entry is missing, and so is a dependency", all [ usual ~rest:"[deps]\nd = \"1.0.0\"\n" (); gone; check_file "p/lib/q.march" (good "Q") ], [ "$F --offline build" ]) ]

let test_prepare_agrees () =
  let forge = Filename.quote (resolve "MARCH_TEST_FORGE_BIN") in
  let march_forge = Filename.quote (forge_march_program ()) in
  let t = Filename.temp_dir "forge_march_prepare" "" in
  let c = Filename.concat t "c" in
  let q = Filename.quote in
  let path = Printf.sprintf "F=%s TMPDIR=%s MARCH_HOME=%s PATH=%s:\"$PATH\"" forge (q (Filename.concat c "tmp")) (q (Filename.concat c "mh")) (q (Filename.concat c "bin")) in
  let inspect =
    "sort calls.log | sed 's/forge-compile[.][0-9]*/forge-compile.PID/g; s/forge-toolchain-[A-Za-z0-9]*/TMP/g; s#tmp/forge-run-[0-9a-f]*#RUN#; s#tmp/tmp[.][A-Za-z0-9]*/forge-run#RUN#'; find p mh tmp -path '*/.march/cas' -prune -o -print | sort; \
     for f in p/package.json $(find p/.forge/generated -type f 2>/dev/null | tr ' ' '?' | sort); do [ -f \"$f\" ] && { echo \"== $f\"; cat \"$f\"; }; done" in
  let seen = Hashtbl.create 16 in
  let note what found = if found then Hashtbl.replace seen what (1 + Option.value ~default:0 (Hashtbl.find_opt seen what)) in
  let has needle text = Str.string_match (Str.regexp (".*" ^ Str.quote needle)) (String.map (fun ch -> if ch = '\n' then ' ' else ch) text) 0 in
  List.iter
    (fun (name, tree, forms) ->
      List.iter
        (fun form ->
          let outcome bin =
            let status, out, err, left =
              fresh_outcome t ~setup:(prepare_base t ^ " && " ^ tree) ~inspect ~dir:"p" ~env:("FORGE_MARCH_BIN=" ^ bin ^ " " ^ path) ("sh -c " ^ q form) in
            (status, mask_times out, err, left) in
          let ((status, out, err, left) as ocaml) = outcome "off" in
          check_same_outcome (Printf.sprintf "%s, `%s`" name form) ocaml (outcome march_forge);
          note "worked" (status = 0); note "failed" (status <> 0); note "installed" (has "Installing to" err); note "offline" (has "refusing to" err); note "preprocessed" (has "[preprocess] " out);
          note "npm" (has "npm install --silent in p" out); note "npm kept" (has "npm pkg set dependencies[preact]=^10.0.0 in p" out && has "\"scripts\"" left); note "baselines" (has "--protocol-baseline" left); note "topology" (has "--topology" left); note "drift" (has "forge.lock records" err); note "frozen" (has "--frozen forbids" err))
        forms)
    prepare_trees;
  List.iter
    (fun (what, least) ->
      let n = Option.value ~default:0 (Hashtbl.find_opt seen what) in
      if n < least then Alcotest.failf "%s: only %d" what n)
    [ ("worked", 40); ("failed", 18); ("installed", 5); ("offline", 4); ("preprocessed", 10); ("npm", 5); ("npm kept", 2); ("baselines", 2); ("topology", 2); ("drift", 2); ("frozen", 1) ];
  (* What only a deploy passes. *)
  let _, _, _, left =
    fresh_outcome t ~setup:(prepare_base t ^ " && mkdir -p p/lib && printf '[package]\\nname = \"p\"\\n' > p/forge.toml && echo '-- @[endpoints]' > p/lib/p.march && echo '[pool.a]' > p/topology.toml && echo '[pool.b]' > p/topology.prod.toml") ~inspect:(inspect ^ "; cat p/.forge/topology.json") ~dir:"p" ~env:path
      (march_forge ^ " build --suffix -edge --topology-env prod --topology-pools a,b --protocol-flags ' --second' --after-flags ' --third' --started 0 --error-file error") in
  if not (has "/.forge/topology.json --topology-pools a,b --second --third" left && has "\"env\": \"prod\"" left && has "/p-edge" left) || has "--emit-protocols" left then Alcotest.failf "a build for a deploy: %s" left;
  ignore (Sys.command (Printf.sprintf "rm -rf %s" (q t)))

(* ── Tasks of a tool, `forge doc` and `forge notebook` ────────────────── *)

(* `march` says how it was started, and fails for a file that holds FAIL. *)
let task_base =
  String.concat " && "
    [ "mkdir -p tmp h p/lib";
      check_file "bin/march"
        "#!/bin/sh\necho \"march $* in $(pwd)\"\nenv | grep -a '^MARCH_LIB_PATH=\\|^MARCH_STDLIB=\\|^MARCH_GRANT=\\|^FORGE_NB_' | sort\nprintf 'args<%s>\\n' \"$FORGE_TASK_ARGS\"\n\
         case \"$(cat \"$1\")\" in *FAIL*) exit 4;; esac\n";
      check_file "bin/open" "#!/bin/sh\necho \"open $*\" >> \"$(dirname \"$0\")/../opened\"\n"; "chmod +x bin/march bin/open"; check_file "p/forge.toml" "[package]\nname = \"p\"\n" ]

let task_trees =
  let all = String.concat " && " in
  let task ?(file = "forge/go.march") tool name = Printf.sprintf "[archive.task.%s]\ncommand = \"%s.%s\"\nmodule = \"%s\"\n" name tool name file in
  let tool ?(rest = "") ?(tasks = [ "go" ]) dir name =
    all ([ check_file (dir ^ "/forge.toml") (Printf.sprintf "[package]\nname = \"%s\"\n%s%s" name (String.concat "" (List.map (fun t -> task ~file:("forge/" ^ t ^ ".march") name t) tasks)) rest); check_file (dir ^ "/lib/sub/x.march") (good "X") ]
         @ List.map (fun t -> check_file (dir ^ "/forge/" ^ t ^ ".march") ("-- " ^ t ^ "\n")) tasks) in
  let registry entries = check_file "h/.march/archives/registry.toml" (String.concat "" (List.map (fun (n, source) -> Printf.sprintf "[%s]\n%shash = \"\"\ninstalled_at = \"\"\n\n" n source) entries)) in
  let git = "source = \"git\"\nurl = \"u\"\n" in
  let installed ?rest ?tasks name = all [ tool ?rest ?tasks ("h/.march/archives/" ^ name) name; registry [ (name, git) ] ] in
  let cached name = "h/.march/cas/deps/" ^ name in
  let scroll = installed ~tasks:[ "serve" ] "scroll" in
  let has ?(stdlib = true) tag = Printf.sprintf "mkdir -p mh/versions/%s/bin %s && sed 's/\"march /\"march of %s /' bin/march > mh/versions/%s/bin/march && chmod +x mh/versions/%s/bin/march" tag (if stdlib then "mh/versions/" ^ tag ^ "/stdlib" else "") tag tag tag in
  let pin dir tag = check_file (dir ^ "/.march-version") (tag ^ "\n") in
  let page = "# Notes\n" in
  let go = [ "t.go"; "t.go a 'b c' --flag"; "t.none"; "u.go" ] in
  [ ("a tool that is installed", "p", installed "t", "", go @ [ "t.go ''"; "t. x"; "--offline t.go x" ]); ("no tool", "p", "true", "", go @ [ "doc"; "notebook --no-open"; "notebook serve --no-open x.scrollmd" ]); ("outside a project", "o", all [ installed "t"; "mkdir o" ], "", go);
    ("a task that fails", "p", all [ installed "t"; "echo FAIL > h/.march/archives/t/forge/go.march" ], "", [ "t.go" ]); ("a task whose file is missing", "p", all [ installed "t"; "rm h/.march/archives/t/forge/go.march" ], "", [ "t.go" ]);
    ("a grant", "p", all [ installed "t"; "mkdir march_doc && echo > march_doc/forge.toml && mkdir march_doc/forge && echo > march_doc/forge/doc.march" ], "MARCH_GRANT='IO.Console'", [ "t.go"; "doc" ]);
    ("one installed from a path", "p", all [ tool "tools/t t" "t"; "mkdir -p 'tools/t t/config' 'tools/t t/.forge/generated'"; registry [ ("t", "source = \"path\"\npath = \"../tools/t t\"\n") ] ], "", go);
    ("a stdlib that is named", "p", all [ installed "t"; "mkdir std" ], "MARCH_STDLIB=../std", [ "t.go" ]); ("one that is not there", "p", installed "t", "MARCH_STDLIB=../nowhere", [ "t.go" ]);
    ("a toolchain", "p", all [ installed "t"; has "v1.0.0"; pin "p" "v1.0.0" ], "", [ "t.go" ]); ("a toolchain with no stdlib", "p", all [ installed "t"; has ~stdlib:false "v1.0.0"; pin "p" "v1.0.0" ], "", [ "t.go" ]); ("a toolchain that is not there", "p", all [ installed "t"; pin "p" "v1.0.0" ], "", [ "t.go" ]);
    ("the project's own task", "p/lib", all [ tool "p" "p"; installed "t" ], "", [ "p.go x"; "p.none"; "t.go" ]); ("the project's own, and an installed tool of its name", "p", all [ tool "p" "p"; tool ~tasks:[ "go"; "more" ] "h/.march/archives/p" "p"; registry [ ("p", git) ] ], "", [ "p.go"; "p.more" ]);
    ("a tool in deps/", "p", all [ tool "p/deps/t" "t"; tool ~tasks:[ "go"; "more" ] "h/.march/archives/t" "t"; registry [ ("t", git) ] ], "", [ "t.go"; "t.more" ]);
    ("a project that cannot be read", "p", all [ installed "t"; check_file "p/forge.toml" "[package\n" ], "", [ "t.go"; "p.go" ]); ("a project with an unknown key", "p", all [ installed "t"; check_file "p/forge.toml" "[package]\nname = \"p\"\ncolour = 1\n" ], "", [ "t.go" ]);
    ("a tool whose forge.toml is broken", "p", all [ installed "t"; check_file "h/.march/archives/t/forge.toml" "[package]\nname = \n" ], "", [ "t.go" ]); ("a list of tools that is broken", "p", all [ installed "t"; "echo '[t' > h/.march/archives/registry.toml" ], "", [ "t.go"; "doc" ]);
    ( "a tool with dependencies", "p",
      all [ installed ~rest:"[deps]\na = { path = \"../a\" }\nr = \"1.0.0\"\nflat = \"1.0.0\"\ngone = \"1.0.0\"\nmissing = { path = \"../missing\" }\nt = { path = \"../t\" }\n[deps.g]\ngit = \"u\"\nbranch = \"main\"\n" "t";
            tool ~rest:"[deps]\nb = { path = \"../b\" }\nr = \"2.0.0\"\nk = \"2.0.0\"\n" "h/.march/archives/a" "a"; tool ~rest:"[deps]\na = { path = \"../a\" }\n" "h/.march/archives/b" "b"; tool (cached "r/1.0.0") "r"; tool (cached "g/abc") "g"; tool (cached "k/1.0.0") "k"; tool (cached "k/2.0.0") "k"; check_file "h/.march/archives/a/forge.lock" "[[package]]\nname = \"k\"\nversion = \"2.0.0\"\nsource = \"registry:forge\"\n"; check_file (cached "flat/1.0.0" ^ "/f.march") (good "F");
            check_file "h/.march/archives/t/forge.lock" "[[package]]\nname = \"r\"\nversion = \"1.0.0\"\nsource = \"registry:forge\"\n[[package]]\nname = \"g\"\nversion = \"abc\"\nsource = \"git\"\ncommit = \"abc\"\n" ], "", [ "t.go" ] );
    ("a tool whose dependency is broken", "p", all [ installed ~rest:"[deps]\na = { path = \"../a\" }\n" "t"; check_file "h/.march/archives/a/forge.toml" "[deps\n" ], "", [ "t.go" ]);
    ("march_doc here", "p", all [ tool ~tasks:[ "doc" ] "p/march_doc" "march_doc"; installed ~tasks:[ "doc" ] "march-doc" ], "", [ "doc"; "doc -o out --private --stdlib --try-it --site-base /x" ]); ("march_doc beside the project", "p", tool ~tasks:[ "doc" ] "march_doc" "march_doc", "", [ "doc" ]); ("march_doc in code/", "p", tool ~tasks:[ "doc" ] "h/code/march_doc" "march_doc", "", [ "doc" ]);
    ("march-doc installed", "p", installed ~tasks:[ "doc" ] "march-doc", "", [ "doc" ]); ("both names installed", "p", all [ tool ~tasks:[ "doc" ] "h/.march/archives/march_doc" "march_doc"; tool ~tasks:[ "doc" ] "h/.march/archives/march-doc" "march-doc"; registry [ ("march_doc", git); ("march-doc", git) ] ], "", [ "doc" ]);
    ("march-doc whose files are gone", "p", all [ tool ~tasks:[ "doc" ] "h/.march/archives/march_doc" "march_doc"; registry [ ("march_doc", git); ("march-doc", git) ] ], "", [ "doc" ]); ("march_doc that fails", "p", all [ tool ~tasks:[ "doc" ] "march_doc" "march_doc"; "echo FAIL > march_doc/forge/doc.march" ], "", [ "doc" ]);
    ("notebooks", "p", all [ scroll; check_file "p/n/a b.c.scrollmd" page; check_file "loose/x.scrollmd" page; check_file "p/n/plain" page; check_file "p/n/.hidden" page ], "",
      [ "notebook 'n/a b.c.scrollmd'"; "notebook n/plain"; "notebook n/.hidden"; "notebook n/.hidden -o out.html"; "notebook gone.scrollmd"; "notebook --serve --no-open 'n/a b.c.scrollmd'"; "notebook serve --no-open --port 99 new.scrollmd"; "notebook --no-open"; "notebook serve n/plain"; "notebook serve --no-open ../loose/x.scrollmd"; "notebook serve --no-open ../loose/none/x.scrollmd"; "notebook serve --no-open lib/../../loose/x.scrollmd" ]);
    ("notebooks with a toolchain", "p", all [ scroll; has "v1.0.0"; has ~stdlib:false "v2.0.0"; pin "p" "v1.0.0"; tool "q" "q"; pin "q" "v2.0.0"; check_file "p/a.scrollmd" page; check_file "q/a.scrollmd" page; check_file "r/a.scrollmd" page ], "", [ "notebook a.scrollmd"; "notebook serve --no-open a.scrollmd"; "notebook serve --no-open ../q/a.scrollmd"; "notebook serve --no-open ../r/a.scrollmd" ]);
    ("a notebook in a project with dependencies and C code", "p", all [ scroll; check_file "p/forge.toml" "[package]\nname = \"p\"\n[deps]\nd = { path = \"../d\", grant = [\"IO.Console\"] }\n[[ffi]]\nsources = [\"shim.c\"]\nlink = [\"-lm\"]\n"; check_file "p/shim.c" "int x;\n"; tool "d" "d"; check_file "p/a.scrollmd" page ], "MARCH_GRANT=IO.Console", [ "notebook serve --no-open a.scrollmd"; "notebook a.scrollmd" ]);
    ("a notebook in a project whose crate does not build", "p", all [ scroll; check_file "p/forge.toml" "[package]\nname = \"p\"\n[[ffi.rust]]\ncrate = \"native\"\nlib = \"native\"\n"; check_file "p/a.scrollmd" page ], "", [ "notebook serve --no-open a.scrollmd" ]);
    ("a notebook in a project that cannot be read", "p", all [ scroll; check_file "p/forge.toml" "[package\n"; check_file "p/a.scrollmd" page ], "", [ "notebook serve --no-open a.scrollmd" ]);
    ("a server and a renderer that fail", "p", all [ scroll; "echo FAIL > h/.march/archives/scroll/forge/serve.march"; "sed 's/^case.*/exit 4/' bin/march > bin/m2 && mv bin/m2 bin/march && chmod +x bin/march"; check_file "p/a.scrollmd" page ], "", [ "notebook serve --no-open a.scrollmd"; "notebook a.scrollmd" ]) ]

let test_tasks_agree () =
  let forge = Filename.quote (resolve "MARCH_TEST_FORGE_BIN") in
  let march_forge = Filename.quote (forge_march_program ()) in
  let t = Filename.temp_dir "forge_march_tasks" "" in
  let c = Filename.concat t "c" in
  let q = Filename.quote in
  let path = Printf.sprintf "TMPDIR=%s MARCH_HOME=%s HOME=%s PATH=%s:\"$PATH\"" (q (Filename.concat c "tmp")) (q (Filename.concat c "mh")) (q (Filename.concat c "h")) (q (Filename.concat c "bin")) in
  (* A temporary file has another name each time. *)
  let masked = Str.global_replace (Str.regexp "/c/tmp[A-Za-z0-9._/]*") "/c/TMP" in
  let inspect = "for f in $(find . -name '*.scrollmd' -o -name '*.html' -o -name forge.toml -newer bin/open | grep -v '^./tmp' | tr ' ' '?' | sort); do echo \"== $f\"; cat \"$f\"; done; find . -path ./tmp -prune -o -print | sort; sleep 0.1; [ ! -f opened ] || cat opened; ls tmp | grep -c scrollmd" in
  let ran = ref 0 and failed = ref 0 and served = ref 0 and opened = ref 0 and native = ref 0 in
  let has needle text = Str.string_match (Str.regexp (".*" ^ Str.quote needle)) (String.map (fun ch -> if ch = '\n' then ' ' else ch) text) 0 in
  List.iter
    (fun (name, dir, tree, vars, forms) ->
      List.iter
        (fun form ->
          (* With a browser to open, the server stays up until it is opened. *)
          let slow = if has "serve" form && not (has "--no-open" form) then " && sed -i 's/^case/sleep 1\\ncase/' bin/march" else "" in
          let outcome bin =
            let status, out, err, left = fresh_outcome t ~setup:(task_base ^ " && " ^ tree ^ slow) ~inspect ~dir ~env:(String.concat " " [ "FORGE_MARCH_BIN=" ^ bin; path; vars ]) (forge ^ " " ^ form) in
            (status, masked out, masked err, masked (Str.global_replace (Str.regexp "\n[01]\n$") "\n" left)) in
          let ((status, out, _, left) as ocaml) = outcome "off" in
          check_same_outcome (Printf.sprintf "%s, `forge %s`" name form) ocaml (outcome march_forge);
          if has "march " out then incr ran; if status <> 0 then incr failed; if has "FORGE_NB_PORT" out then incr served; if has "open http://localhost" left then incr opened; if has "FORGE_NB_REPL_ARGS" out then incr native)
        forms)
    task_trees;
  List.iter (fun (what, n, least) -> if n < least then Alcotest.failf "only %d %s" n what)
    [ ("tasks ran", !ran, 45); ("forms failed", !failed, 20); ("notebooks were served", !served, 12); ("browser was opened", !opened, 1); ("notebook had native code", !native, 1) ];
  ignore (Sys.command (Printf.sprintf "rm -rf %s" (q t)))

(* ── `forge run --compiled`, `forge release tag` and `forge watch` ────── *)

(* A `march` that makes programs which say how they were started; a file that
   holds NOBUILD does not compile, one that holds FAIL makes a program that
   fails, and SLOW one that takes long. *)
let whole_stand_in =
  march_script
    [ "out=; while [ $# -gt 0 ]; do [ \"$1\" = -o ] && out=$2; last=$1; shift; done"; "text=$(cat \"$last\" 2>/dev/null)";
      "case \"$text\" in *NOBUILD*) echo \"$last:1:1: error: made up\" >&2; exit 3;; esac";
      "end='exit 0'; case \"$text\" in *FAIL*) end='exit 6';; *SLOW*) end='sleep 20';; esac";
      "[ -z \"$out\" ] || { echo \"compiled $(basename \"$out\")\"; printf '%s\\n' '#!/bin/sh' 'for a in \"$@\"; do printf \"[%s] \" \"$a\"; done' 'echo \"ran, grant ${MARCH_GRANT-none}\"' \"$end\" > \"$out\"; chmod +x \"$out\"; }" ]

let whole_base =
  String.concat " && "
    [ "mkdir -p tmp"; whole_stand_in; check_file "bin/node" "#!/bin/sh\necho \"node with $(basename \"$1\")\"; f=$1; shift; exec sh \"$f\" \"$@\"\n"; "chmod +x bin/node";
      check_file "p/forge.toml" "[package]\nname = \"p\"\nversion = \"0.1.0\"\n"; check_file "p/lib/p.march" (good "P"); check_file "p/x y.march" (good "X"); check_file "p/test/test_a.march" "mod TestA do\n  test \"t\" do assert true end\nend\n" ]

let whole_trees =
  let all = String.concat " && " in
  let git = "(cd p && git init -q . && printf '.march\\n.forge\\n' > .gitignore && git config user.name a && git config user.email a@b && git add . && git commit -q -m first)" in
  let manifest rest = check_file "p/forge.toml" ("[package]\nname = \"p\"\nversion = \"0.1.0\"\n" ^ rest) in
  let both = [ "run --compiled"; "run --compiled 'x y.march'" ] in
  [ ("an app", "p", "true", "", [ "run --compiled"; "run --compiled --target js"; "run --compiled --dump-phases"; "run --compiled --target linux/x86_64"; "run --compiled 'x y.march' -- a 'b c' ''"; "run --compiled 'x y.march' --target js -- a"; "run --compiled 'x y.march' --dump-phases"; "run --compiled gone.march"; "run --compiled lib" ]);
    ("a grant", "p", "true", "MARCH_GRANT=IO.Console", both); ("a grant on the command line", "p", "true", "", [ "run --compiled --grant IO.Console"; "run --compiled --grant IO.Console 'x y.march'" ]);
    ("no project", "o", all [ "mkdir o"; "cp 'p/x y.march' o/x.march" ], "MARCH_PMAP_THRESHOLD=7", [ "run --compiled x.march a"; "run --compiled"; "watch"; "release tag" ]);
    ("a project with C code", "p", all [ manifest "pin_main = true\ncolour = 1\n[[ffi]]\nsources = [\"shim.c\"]\n"; check_file "p/shim.c" "int x;\n" ], "", both);
    ("programs that fail", "p", "echo '-- FAIL' | tee p/lib/p.march > 'p/x y.march'", "", both); ("files that do not compile", "p", "echo '-- NOBUILD' | tee p/lib/p.march > 'p/x y.march'", "", both);
    ("a library", "p", manifest "type = \"lib\"\n", "", both); ("a manifest that is broken", "p", check_file "p/forge.toml" "[package\n", "", both @ [ "watch"; "release tag" ]); ("a dependency that is missing", "p", manifest "[deps]\nd = { path = \"../d\", grant = [] }\n", "", both);
    ("a clean tree", "p", git, "", [ "release tag"; "release tag --bump minor"; "release tag --bump 4.5.6"; "release tag --bump nonsense" ]); ("a tree with a change", "p", all [ git; "echo >> p/lib/p.march" ], "", [ "release tag" ]); ("a tree with a staged change", "p", all [ git; "echo >> p/lib/p.march"; "git -C p add lib/p.march" ], "", [ "release tag" ]);
    ("a warning in forge.toml", "p", all [ manifest "colour = 1\n"; git ], "", [ "release tag" ]); ("a build that fails", "p", all [ "echo '-- NOBUILD' > p/lib/p.march"; git ], "", [ "release tag" ]); ("a test that fails", "p", all [ "echo '-- FAIL' > p/test/test_a.march"; git ], "", [ "release tag" ]); ("a tag that is there", "p", all [ git; "git -C p tag v0.1.1" ], "", [ "release tag" ]);
    ("a topology", "p", all [ check_file "p/topology.toml" "[pool.edge]\nstart = \"P.gone\"\n"; git ], "", [ "release tag" ]); ("a topology that is right", "p", all [ check_file "p/topology.toml" "[pool.edge]\n"; git ], "", [ "release tag" ]);
    ("a topology and an old compiler", "p", all [ "touch old"; check_file "p/topology.toml" "[pool.edge]\n"; git ], "", [ "release tag" ]) ]

(* Start `forge watch`, make the changes, one after each time it is done, and
   press Ctrl-C.  Gives its status and what it printed. *)
let watch_session c ~env args changes =
  let forge = resolve "MARCH_TEST_FORGE_BIN" in
  let p = Filename.concat c "p" in
  let log = Filename.concat c "watch.txt" in
  let fd = Unix.openfile log [ Unix.O_WRONLY; Unix.O_CREAT; Unix.O_TRUNC ] 0o644 in
  let pid =
    match Unix.fork () with
    | 0 ->
      ignore (Unix.setsid ()); Sys.set_signal Sys.sigint Sys.Signal_default; Unix.chdir p; Unix.dup2 fd Unix.stdout; Unix.dup2 fd Unix.stderr;
      (try Unix.execv "/bin/sh" [| "sh"; "-c"; Printf.sprintf "exec env %s %s watch --interval 60 %s" env (Filename.quote forge) args |] with _ -> Unix._exit 126)
    | pid -> pid in
  Unix.close fd;
  let ends text = List.length (List.filter (fun l -> List.exists (fun mark -> Str.string_match (Str.regexp (".*  " ^ mark)) l 0) [ "\xe2\x9c\x93"; "\xe2\x9c\x97"; "ran, grant" ] ) (String.split_on_char '\n' text)) in
  let rec wait n left =
    if ends (read log) >= n then ()
    else if left = 0 then (Unix.kill (-pid) Sys.sigkill; ignore (Unix.waitpid [] pid); Alcotest.failf "forge watch %s: waited for run %d:\n%s" args n (read log))
    else (Unix.sleepf 0.05; wait n (left - 1)) in
  wait 1 400;
  ignore (List.fold_left (fun n change -> ignore (sh p "%s" change); if change = "true" then (Unix.sleepf 0.3; n) else (wait n 400; n + 1)) 2 changes);
  (* Long enough for a run that nothing asked for to show. *)
  Unix.sleepf 0.4;
  Unix.kill (-pid) Sys.sigint;
  let rec reap left =
    match Unix.waitpid [ Unix.WNOHANG ] pid with
    | 0, _ -> if left = 0 then (Unix.kill (-pid) Sys.sigkill; ignore (Unix.waitpid [] pid); "still running") else (Unix.sleepf 0.05; reap (left - 1))
    | _, Unix.WSIGNALED s when s = Sys.sigint -> "ended by Ctrl-C"
    | _, Unix.WEXITED 130 -> "ended by Ctrl-C"
    | _, Unix.WEXITED n -> Printf.sprintf "exit %d" n
    | _ -> "ended by another signal" in
  let status = reap 100 in
  (status, mask_times (read log))

let test_whole_agrees () =
  let forge = Filename.quote (resolve "MARCH_TEST_FORGE_BIN") in
  let march_forge = Filename.quote (forge_march_program ()) in
  let t = Filename.temp_dir "forge_march_whole" "" in
  let c = Filename.concat t "c" in
  let path = Printf.sprintf "TMPDIR=%s PATH=%s:\"$PATH\"" (Filename.quote (Filename.concat c "tmp")) (Filename.quote (Filename.concat c "bin")) in
  let masked = Str.global_replace (Str.regexp "/c/tmp[A-Za-z0-9._/-]*\\|forge-run[-A-Za-z0-9]*") "TMP" in
  (* The compiler is not given the grant: the program that runs is (it says so). *)
  let inspect = "sort calls.log | sed 's/forge-compile[.][0-9]*/forge-compile.PID/g; s/ grant: .*//'; ls tmp; cat p/forge.toml; [ ! -d p/.git ] || { git -C p log --format=%s; git -C p tag; git -C p status --short; }; find . -path ./p/.git -prune -o -path ./tmp -prune -o -print | sort" in
  let has needle text = Str.string_match (Str.regexp (".*" ^ Str.quote needle)) (String.map (fun ch -> if ch = '\n' then ' ' else ch) text) 0 in
  let ran = ref 0 and failed = ref 0 and tagged = ref 0 in
  List.iter
    (fun (name, dir, tree, vars, forms) ->
      List.iter
        (fun form ->
          let outcome bin =
            let status, out, err, left = fresh_outcome t ~setup:(whole_base ^ " && printf '#!/bin/sh\\n' > bin/zig && chmod +x bin/zig && " ^ tree) ~inspect ~dir ~env:(String.concat " " [ "FORGE_MARCH_BIN=" ^ bin; path; vars ]) (forge ^ " " ^ form) in
            (status, masked (mask_times out), masked err, masked left) in
          let ((status, out, _, _) as ocaml) = outcome "off" in
          check_same_outcome (Printf.sprintf "%s, `forge %s`" name form) ocaml (outcome march_forge);
          if has "ran, " out then incr ran; if status <> 0 then incr failed; if has "committed + tagged" out then incr tagged)
        forms)
    whole_trees;
  List.iter (fun (what, n, least) -> if n < least then Alcotest.failf "only %d %s" n what) [ ("programs ran", !ran, 14); ("forms failed", !failed, 16); ("versions were tagged", !tagged, 4) ];
  let edit file = Printf.sprintf "echo '-- more' >> %s" file in
  let session ?(tree = "true") bin args changes =
    if sh t "chmod -R u+w c; rm -rf c; mkdir c" <> 0 || sh c "{ %s && %s; } > ../setup.txt 2>&1" whole_base tree <> 0 then Alcotest.fail "could not build the tree";
    watch_session c ~env:("FORGE_MARCH_BIN=" ^ bin ^ " " ^ path) args changes in
  let old = "touch -d '2026-01-01 00:00:00.1'" in
  List.iter
    (fun (args, tree, changes) ->
      let where = Printf.sprintf "forge watch %s after %s" args (String.concat "; " changes) in
      let ((status, _) as ocaml) = session ~tree "off" args changes in
      Alcotest.(check string) (where ^ ": how it ends") "ended by Ctrl-C" status;
      Alcotest.(check (pair string string)) where ocaml (session ~tree march_forge args changes))
    [ ("", "true", [ edit "lib/p.march"; "true"; "echo '-- FAIL' > lib/q.march"; "echo '-- NOBUILD' > lib/p.march"; "rm lib/q.march" ]); ("test", "true", [ edit "test/test_a.march"; edit "test/test_a.march"; "mv test/test_a.march test/b_test.march" ]);
      ("run --clear", "true", [ "mkdir -p src/deep && echo > src/deep/a.march"; "echo '-- FAIL' > lib/p.march" ]); ("build --target js", old ^ " p/lib/p.march", [ old ^ " lib/p.march; touch lib/p.march"; edit "forge.toml" ]);
      ("test", "echo 'colour = 1' >> p/forge.toml", [ edit "lib/p.march" ]);
      ("", "echo '[pool.edge]' > p/topology.toml", [ edit "lib/p.march"; "echo '[pool.edge' > topology.toml; " ^ edit "lib/p.march" ]) ];
  (* A change that matters to nobody, and Ctrl-C while a test runs. *)
  let _, quiet = session march_forge "" [ "true" ] in
  if List.length (List.filter (has "running build") (String.split_on_char '\n' quiet)) <> 1 then Alcotest.failf "forge watch built without a change: %s" quiet;
  ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote t)))

let test_watch_interrupt () =
  let march_forge = Filename.quote (forge_march_program ()) in
  let t = Filename.temp_dir "forge_march_interrupt" "" in
  let c = Filename.concat t "c" in
  let path = Printf.sprintf "TMPDIR=%s PATH=%s:\"$PATH\"" (Filename.quote (Filename.concat c "tmp")) (Filename.quote (Filename.concat c "bin")) in
  List.iter
    (fun (args, tree) ->
      if sh t "rm -rf c; mkdir c" <> 0 || sh c "{ %s && %s; } > ../setup.txt 2>&1" whole_base tree <> 0 then Alcotest.fail "could not build the tree";
      (* The program says it runs, and then takes long. *)
      if sh c "sed -i 's/echo \"ran/echo \"  ran/' bin/march && grep -q '  ran, grant' bin/march" <> 0 then Alcotest.fail "the stand-in has another text";
      let status, out = watch_session c ~env:("FORGE_MARCH_BIN=" ^ march_forge ^ " " ^ path) args [] in
      if status <> "ended by Ctrl-C" then Alcotest.failf "Ctrl-C while `forge watch %s` runs a program: %s\n%s" args status out)
    [ ("test", "echo '-- SLOW' > p/test/test_a.march"); ("run", "echo '-- SLOW' > p/lib/p.march") ];
  ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote t)))

(* ── `forge lint` ─────────────────────────────────────────────────────── *)

let lint_trees =
  let all = String.concat " && " in
  let manifest = check_file "p/forge.toml" "[package]\nname = \"p\"\n" in
  let config text = check_file "p/.march-lint.toml" text in
  (* One finding of each severity at least, some on one line. *)
  let bad = "mod Bad_name do\n  type T = A | B\n\n  fn camelName(x : Int) : Int do x end\n\n  fn f(x : Int) : Bool do\n    (x == 1) == true\n  end\n\n  pfn unused(a : Int, b : Int) : Int do a end\n\n  fn h(x : Int) : Int do panic(\"no\") end\nend\n" in
  let some = all [ manifest; check_file "p/lib/bad.march" bad; check_file "p/lib/bad/deep.march" bad; check_file "p/test/test_a.march" bad; check_file "p/src/no.march" bad; check_file "p/lib/ok.march" (good "Ok") ] in
  let forms = [ "lint"; "lint --all"; "lint --strict"; "lint --strict --all" ] in
  [ ("findings", some, forms); ("nothing to find", all [ manifest; check_file "p/lib/p.march" (good "P") ], [ "lint"; "lint --all" ]); ("no files", manifest, [ "lint" ]); ("no files and a config", all [ manifest; config "[rules]\n\"naming/x\" = \"loud\"\n" ], [ "lint" ]);
    ("a file that does not parse", all [ some; check_file "p/lib/a.march" "mod A do\n  fn (\nend\n" ], [ "lint" ]); ("odd file names", all [ manifest; check_file "p/lib/it's a.march" bad; "ln -s . p/lib/loop && ln -s nowhere p/lib/gone.march" ], [ "lint --all" ]);
    ("rules", all [ some; config (String.concat "\n" ([ "[rules]" ] @ List.mapi (fun i r -> Printf.sprintf "%S = %S" r (List.nth [ "error"; "off"; "warning"; "hint" ] (i mod 4))) March_lint.Lint.all_rule_slugs)) ], forms);
    ("rules that are not", all [ some; config "[rules]\n\"naming/fn-snake-case\" = \"loud\"\n\"no/such\" = \"error\"\nflag = true\nn = 3\nquo\\\"te = \"x\"\n" ], [ "lint" ]); ("rules with a bad value", all [ some; config "[rules]\n\"naming/fn-snake-case\" = \"loud\"\n\"no/such\" = \"error\"\nflag = true\noff = false\nn = 3\n[other]\nx = \"y\"\n" ], [ "lint" ]);
    ("a config that is broken", all [ some; config "[rules\n" ], [ "lint" ]); ("a warning in forge.toml", all [ some; check_file "p/forge.toml" "[package]\nname = \"p\"\ncolour = 1\n" ], [ "lint" ]); ("a manifest that is broken", check_file "p/forge.toml" "[package\n", [ "lint" ]) ]

let test_lint_agrees () =
  let forge = Filename.quote (resolve "MARCH_TEST_FORGE_BIN") in
  let march_forge = Filename.quote (forge_march_program ()) in
  let t = Filename.temp_dir "forge_march_lint" "" in
  let c = Filename.concat t "c" in
  let march = march_script [ Printf.sprintf "exec %s \"$@\"" (Filename.quote (resolve "MARCH_TEST_BIN")) ] in
  (* A compiler from before `march lint-types` takes the word for a file. *)
  let old = march_script [ "echo 'march: lint: no such file' >&2; exit 1" ] in
  let path = Printf.sprintf "PATH=%s:\"$PATH\"" (Filename.quote (Filename.concat c "bin")) in
  let has needle text = Str.string_match (Str.regexp (".*" ^ Str.quote needle)) (String.map (fun ch -> if ch = '\n' then ' ' else ch) text) 0 in
  let seen = List.map (fun w -> (w, ref 0)) [ "error ["; "warning ["; "hint ["; "no issues found"; "parse/error" ] in
  List.iter
    (fun (name, tree, forms) ->
      List.iter
        (fun form ->
          let outcome ?(march = march) bin = fresh_outcome t ~setup:(march ^ " && " ^ tree) ~inspect:"cat calls.log 2>/dev/null | cut -c1-10" ~dir:"p" ~env:("FORGE_MARCH_BIN=" ^ bin ^ " " ^ path) (forge ^ " " ^ form) in
          let ((s, out, e, _) as ocaml) = outcome "off" in
          let where = Printf.sprintf "%s, `forge %s`" name form in
          let s2, out2, e2, calls = outcome march_forge in
          let nothing = has "no .march files" out || has "TOML parse" e || has "forge.toml:1" e in
          if (calls = "") <> nothing then Alcotest.failf "%s: the compiler was asked: %s" where calls;
          check_same_outcome where ocaml (s2, out2, e2, "");
          let s3, out3, e3, _ = outcome ~march:old march_forge in
          check_same_outcome (where ^ ", with an old compiler") ocaml (s3, out3, e3, "");
          List.iter (fun (w, n) -> if has w out then incr n) seen;
          ignore (s : int))
        forms)
    lint_trees;
  List.iter (fun (w, n) -> if !n = 0 then Alcotest.failf "no run printed %S" w) seen;
  ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote t)))

(* ── `forge search` and `forge refactor` ──────────────────────────────── *)

let real_march () = march_script [ Printf.sprintf "exec %s \"$@\"" (Filename.quote (resolve "MARCH_TEST_BIN")) ]

(* A compiler from before a command takes its name for a file. *)
let old_march = "touch old && " ^ march_script [ "echo \"march: $1: no such file\" >&2; exit 1" ]

let search_trees =
  let all = String.concat " && " in
  let source name fn = Printf.sprintf "mod %s do\n  doc \"Stripes for %s.\"\n  fn %s(x : Int, s : String) : List(Int) do [x] end\n\n  fn uses_%s(x : Int) : List(Int) do %s(x, \"\") end\nend\n" name name fn fn fn in
  let dep dir name fn = check_file (dir ^ "/lib/deep/" ^ String.lowercase_ascii name ^ ".march") (source name fn) in
  let cached name = "h/.march/cas/deps/" ^ name in
  let project =
    all
      [ check_file "p/forge.toml" "[package]\nname = \"p\"\n[deps]\na = { path = \"../a\" }\nr = \"1.0.0\"\nmissing = \"1.0.0\"\n[dev-deps]\ng = { git = \"u\", tag = \"v1\" }\n[test-deps]\nt = { path = \"../t\" }\n";
        check_file "p/forge.lock" "[[package]]\nname = \"r\"\nversion = \"1.0.0\"\nsource = \"registry:forge\"\n[[package]]\nname = \"g\"\nversion = \"v1\"\nsource = \"git\"\ncommit = \"abc\"\n";
        dep "a" "Aa" "zebra_path"; dep (cached "r/1.0.0") "Rr" "zebra_registry"; dep (cached "r/0.9.0") "Rr" "zebra_older"; dep (cached "g/abc") "Gg" "zebra_git"; dep "t" "Tt" "zebra_test"; check_file "p/lib/p.march" (source "P" "zebra_own") ] in
  [ ("a project", "p", project,
      [ "$F search zebra; $F search zebra --limit 2; $F search zebra --json; $F search; $F search --json; $F search --type '(Int, String) -> List(Int)' --limit 3; $F search --doc Stripes --plain"; "$F search --callers Rr.zebra_registry; $F search --callers zebra_path --json; $F search --callers nobody"; "$F search --type '((' "; "$F search zebra_registry; rm -rf ../h/.march/cas/deps/r; $F search zebra_registry";
        "$F search zebra_new; sed -i 's/zebra_path/zebra_new/' ../a/lib/deep/aa.march; $F search zebra_new; $F search zebra_new --rebuild" ]);
    ("no project", "o", "mkdir o", [ "$F search monotonic_ns" ]); ("a project with an unknown key", "p", all [ project; "sed -i '2a colour = 1' p/forge.toml" ], [ "$F search zebra_git" ]); ("a project that cannot be read", "p", check_file "p/forge.toml" "[package\n", [ "$F search monotonic_ns" ]) ]

let refactor_trees =
  let all = String.concat " && " in
  let source = "mod P do\n  type Shape = Circle(Int) | Square(Int)\n\n  fn area(s : Shape) : Int do\n    match s do\n      Circle(r) -> scale(r, 3)\n      Square(w) -> scale(w, w)\n    end\n  end\n\n  fn scale(a : Int, b : Int) : Int do a * b end\n\n  fn badName(a : Int) : Int do scale(a, 2) end\nend\n" in
  let other = "mod Q do\n  fn twice(a : Int) : Int do P.scale(a, 2) + P.badName(a) end\nend\n" in
  let tree = all [ check_file "p/forge.toml" "[package]\nname = \"p\"\n"; check_file "p/lib/p.march" source; check_file "p/lib/deep/q.march" other; check_file "p/test/it's a_test.march" "mod T do\n  test \"t\" do assert P.scale(1, 2) == 2 end\nend\n"; check_file "p/lib/broken.march" "mod B do\n  fn (scale\nend\n"; check_file "p/.march/hidden.march" source ] in
  let twice form = [ form ^ " --dry-run"; form ] in
  [ ("a project", "p", tree,
      List.concat_map twice [ "rename scale grow"; "move badName lib/deep/q.march"; "bundle scale --record Pair" ]
      @ [ "rename Circle Disc --kind ctor"; "rename a b --kind var"; "rename 'sc\\(.*\\)' 'x\\1' --pattern"; "replace 'scale($a, $b)' 'scale($b, $a)'"; "fix"; "bundle scale"; "rename nothing here"; "rename '\\(' x --pattern"; "rename scale 'not a name'"; "rename scale grow --kind nonsense"; "move gone lib/deep/q.march"; "move badName lib/new.march"; "move badName /nowhere/x.march"; "replace '((' x"; "bundle gone"; "bundle badName" ]);
    ("from a subdirectory", "p/lib", tree, [ "rename scale grow"; "move badName lib/deep/q.march" ]); ("an unknown key", "p", all [ tree; "echo 'colour = 1' >> p/forge.toml" ], [ "fix" ]); ("no project", "o", "mkdir o", [ "fix" ]); ("a manifest that is broken", "p", check_file "p/forge.toml" "[package\n", [ "fix" ]) ]

let test_search_and_refactor_agree () =
  let forge = Filename.quote (resolve "MARCH_TEST_FORGE_BIN") in
  let march_forge = Filename.quote (forge_march_program ()) in
  let t = Filename.temp_dir "forge_march_search" "" in
  let c = Filename.concat t "c" in
  let q = Filename.quote in
  let path = Printf.sprintf "F=%s HOME=%s MARCH_STDLIB=%s PATH=%s:\"$PATH\"" forge (q (Filename.concat c "h")) (q (resolve "MARCH_TEST_STDLIB_DIR")) (q (Filename.concat c "bin")) in
  let has needle text = Str.string_match (Str.regexp (".*" ^ Str.quote needle)) (String.map (fun ch -> if ch = '\n' then ' ' else ch) text) 0 in
  let seen = List.map (fun w -> (w, ref 0)) [ "zebra_registry"; "zebra_git"; "zebra_test"; "no results found"; "would change"; "changed "; "skipped "; "no matches found" ] in
  let compare_on ~old name dir tree form command inspect =
    let outcome ?(march = real_march ()) bin =
      let status, out, err, left = fresh_outcome t ~setup:("mkdir -p h && " ^ march ^ " && " ^ tree) ~inspect ~dir ~env:("FORGE_MARCH_BIN=" ^ bin ^ " " ^ path) command in
      (status, out, err, left) in
    let ((_, out, _, _) as ocaml) = outcome "off" in
    let where = Printf.sprintf "%s, `%s`" name form in
    check_same_outcome where ocaml (outcome march_forge);
    if old then check_same_outcome (where ^ ", with an old compiler") ocaml (outcome ~march:old_march march_forge);
    (* The declaration stays where it is when its new place cannot be written. *)
    let _, _, _, left = ocaml in
    if form = "move badName /nowhere/x.march" && not (has "fn badName" left) then Alcotest.failf "%s: the declaration is lost" where;
    if has "zebra_older" out || has "zebra_own" out then Alcotest.failf "%s found what is not a dependency: %s" where out;
    List.iter (fun (w, n) -> if has w out then incr n) seen in
  List.iteri
    (fun i (name, dir, tree, forms) ->
      List.iteri (fun j form -> compare_on ~old:(i = 0 && j = 0) name dir tree form ("sh -c " ^ q form) "find . -name 'search-index.json*' | sort") forms)
    search_trees;
  List.iter
    (fun (name, dir, tree, forms) ->
      List.iter
        (fun form -> compare_on ~old:(form = "move badName lib/deep/q.march" || form = "rename scale grow") name dir tree form (forge ^ " refactor " ^ form) "find . -name '*.march' | sort | while read -r f; do echo \"== $f\"; cat \"$f\"; done")
        forms)
    refactor_trees;
  List.iter (fun (w, n) -> if !n = 0 then Alcotest.failf "no run printed %S" w) seen;
  ignore (Sys.command (Printf.sprintf "rm -rf %s" (q t)))

(* ── `forge refine` ───────────────────────────────────────────────────── *)

(* A `march` that infers nothing itself, so no solver is needed.  A proposal is
   the JSON beside the file asked about (FILE.QUESTION.json, @FILE@ in it for the
   path); `--refine-infer` does what the script infer/FILE says; and the real
   compiler makes the edits. *)
let refine_stand_in () =
  march_script
    [ "here=$(cd \"$(dirname \"$0\")/..\" && pwd)"; Printf.sprintf "[ \"$1\" != refine-edit ] || exec %s \"$@\"" (Filename.quote (resolve "MARCH_TEST_BIN"));
      "q=; prev=; for a in \"$@\"; do case \"$prev\" in --refine-suggest) q=fn-$a;; --refine-suggest-post) q=post-$a;; esac; case \"$a\" in --refine-suggest-all) q=all;; --refine-suggest-post-all) q=post-all;; esac; prev=$a; done; file=$prev";
      "case \" $* \" in *' --refine-suggest-json '*) [ -f \"$file.$q.json\" ] && sed \"s#@FILE@#$file#g\" \"$file.$q.json\" || echo '{\"suggestions\":[],\"postconditions\":[]}'; exit 0;; esac";
      "base=$(basename \"$file\")";
      "case \" $* \" in *' --refine-infer '*) if [ \"$base\" = forge_refine_infer.march ]; then echo \"unit:$(sed -n 2p \"$file\")\"; sed -n '3,$p' \"$file\"; fi; if [ -f \"$here/infer/$base\" ]; then . \"$here/infer/$base\"; else echo \"inferred $base: $*\" | sed 's# [^ ]*/# #g'; fi; exit 0;; esac";
      "case \"$(cat \"$file\")\" in *BROKEN*) echo; echo \"$base: error: made up\" >&2; exit 1;; *QUIET*) echo 'said on stdout'; exit 2;; *SILENT*) exit 5;; esac" ]

let refine_trees =
  let all = String.concat " && " in
  let app = check_file "p/forge.toml" "[package]\nname = \"p\"\n" in
  let source = "mod P do\n  fn split(n : Int, m : Map(String, Int)) : Int do 1 end\n\n  fn half(a : Int -- not (this\n  , b : Int) : Int do a end\n\n  fn main() : Int do split(1, Map.empty()) end\nend\n" in
  let param ?(name = "n") ?(annotation = "{Int | _ > 0}") () = Printf.sprintf {|{"param":%S,"base":"Int","predicate":"_ > 0","annotation":%S}|} name annotation in
  let answer ?(fn = "P.split") ?(line = 2) ?(before = 1) ?(after = 0) status params =
    Printf.sprintf {|{"fn":%S,"file":"@FILE@","line":%d,"status":%S,"debt_before":%d,"debt_after":%d,"suggestions":[%s]}|} fn line status before after (String.concat "," params) in
  let post ?(fn = "P.split") ?(line = 2) ?(predicate = "_ > 0") status =
    Printf.sprintf {|{"fn":%S,"file":"@FILE@","line":%d,"status":%S,"base":"Int","predicate":%S,"annotation":"{Int | _ > 0}","callers":2,"debt_before":3,"debt_after":%d}|} fn line status predicate (if status = "partial" then 1 else 0) in
  let ask ?(file = "p/lib/p.march") question answers = check_file (file ^ "." ^ question ^ ".json") (Printf.sprintf {|{"suggestions":[%s]}|} (String.concat "," answers)) in
  let ask_post ?(file = "p/lib/p.march") question answers = check_file (file ^ "." ^ question ^ ".json") (Printf.sprintf {|{"postconditions":[%s]}|} (String.concat "," answers)) in
  let base = all [ app; check_file "p/lib/p.march" source; check_file "p/lib/a/q.march" "mod Q do\n  fn one(x : Int) : Int do x end\nend\n"; "mkdir infer" ] in
  let infer name script = check_file ("infer/" ^ name) script in
  let unit script = infer "forge_refine_infer.march" script in
  let skipped = "echo noise >&2; echo '  --refine-infer: skipped (the program has errors)' >&2; exit 0\n" in
  let once = [ "refine split"; "refine split --apply" ] in
  let infers = [ "refine --infer"; "refine --infer --apply --apply-public --allow-caller-violations"; "refine --fixpoint --diff" ] in
  [ ("a proposal", all [ base; ask "fn-split" [ answer "solved" [ param () ] ] ], once @ [ "refine split --budget 7"; "refine other"; "refine"; "refine other --apply" ]);
    ("two parameters", all [ base; ask "fn-split" [ answer ~before:4 ~after:1 "partial" [ param (); param ~name:"m" ~annotation:"{Map(String, Int) | true}" () ] ] ], once);
    ("nothing to propose", all [ base; ask "all" [ answer "no-debt" []; answer "budget-exhausted" ~after:3 []; answer ~before:2 "no-candidate" [] ] ], [ "refine --all"; "refine --all --apply" ]); ("no answer at all", base, [ "refine --all"; "refine --all --apply"; "refine --all --postconditions" ]);
    ( "every function of two files", all [ base; ask "all" [ answer "solved" [ param () ] ]; ask ~file:"p/lib/a/q.march" "all" [ answer ~fn:"Q.one" "solved" [ param ~name:"x" () ]; answer ~fn:"Q.gone" "not-found" [] ] ], [ "refine --all"; "refine --all --apply" ]);
    ("a function in two files", all [ base; ask "fn-split" [ answer "solved" [ param () ] ]; ask ~file:"p/lib/a/q.march" "fn-split" [ answer ~fn:"Q.split" "solved" [ param () ] ] ], once);
    ("edits that cannot be made", all [ base; ask "all" [ answer ~fn:"P.half" ~line:4 "solved" [ param ~name:"a" () ]; answer "solved" [ param ~annotation:"{Int |" () ]; answer ~fn:"P.gone" ~line:7 "solved" [ param () ]; answer "solved" [ param () ] ] ], [ "refine --all --apply" ]);
    ("a file that is gone", all [ base; check_file "p/lib/p.march.fn-split.json" (Printf.sprintf {|{"suggestions":[%s]}|} (Str.global_replace (Str.regexp "@FILE@") "/nowhere/x.march" (answer "solved" [ param () ]))) ], once);
    ("a return type", all [ base; ask_post "post-split" [ post "solved" ] ], [ "refine split --postconditions"; "refine split --postconditions --apply" ]);
    ("every return type", all [ base; ask_post "post-all" (List.map (fun s -> post ~predicate:"" s) [ "no-return-type"; "already-refined"; "no-callers"; "no-debt"; "no-candidate" ] @ [ post "partial"; post ~fn:"P.none" "solved" ]) ], [ "refine --all --postconditions"; "refine --all --postconditions --apply" ]);
    ("an answer that is not JSON", all [ base; check_file "p/lib/p.march.fn-split.json" "oops" ], once); ("no files", app, [ "refine split"; "refine --infer" ]); ("a manifest that is broken", check_file "p/forge.toml" "[package\n", [ "refine split" ]);
    ("an entry outside lib/", all [ check_file "p/forge.toml" "[package]\nname = \"p\"\nentrypoint = \"main.march\"\ncolour = 1\n"; check_file "p/main.march" source; ask ~file:"p/main.march" "fn-split" [ answer "solved" [ param () ] ] ], once @ [ "refine --infer" ]);
    ("inference", base, infers); ("one file", all [ app; check_file "p/lib/p.march" source; "mkdir infer" ], infers); ("files with no module", all [ app; check_file "p/lib/a.march" "-- mod no do\n"; check_file "p/lib/b.march" " \tmod  Good.Name_1\tdo end"; check_file "p/lib/c.march" "mod low do\nmod X  do\nmod Y do\n"; check_file "p/lib/d.march" "modX Z do\nmod Zdo\n" ], [ "refine --infer" ]);
    ("inference that does not hold", all [ base; unit "exit 3\n" ], infers); ("inference that is refused", all [ base; unit "echo; echo '  bad flag' >&2; exit 2\n" ], [ "refine --infer" ]); ("one that says nothing", all [ base; unit "exit 9\n" ], [ "refine --infer" ]); ("a program that is skipped", all [ base; unit "echo '--refine-infer: skipped (no solver)' >&2\n" ], [ "refine --infer" ]);
    ("a file that is broken", all [ base; unit skipped; check_file "p/lib/bad.march" "mod Bad do BROKEN\n"; check_file "p/lib/quiet.march" "mod Quiet do QUIET\n"; check_file "p/lib/silent.march" "mod Silent do SILENT\n" ], infers); ("all but one are broken", all [ app; check_file "p/lib/p.march" source; check_file "p/lib/bad.march" "mod Bad do BROKEN\n"; "mkdir infer"; unit skipped ], [ "refine --infer" ]);
    ("all of them are", all [ app; check_file "p/lib/a.march" "mod A do BROKEN\n"; check_file "p/lib/bad.march" "mod Bad do BROKEN\n"; "mkdir infer"; unit skipped ], [ "refine --infer" ]); ("files that check only alone", all [ base; unit skipped; infer "q.march" "exit 3\n"; infer "p.march" "echo same\n" ], [ "refine --infer" ]);
    ("the second time it does not hold", all [ base; unit "if grep -q Bad \"$file\"; then echo '--refine-infer: skipped: the program has errors' >&2; else exit 3; fi\n"; check_file "p/lib/bad.march" "mod Bad do BROKEN\n" ], [ "refine --infer" ]); ("the second time it is refused", all [ base; unit "if grep -q Bad \"$file\"; then echo '--refine-infer: skipped: the program has errors' >&2; else exit 4; fi\n"; check_file "p/lib/bad.march" "mod Bad do BROKEN\n" ], [ "refine --infer" ]) ]

let test_refine_agrees () =
  let forge = Filename.quote (resolve "MARCH_TEST_FORGE_BIN") in
  let march_forge = Filename.quote (forge_march_program ()) in
  let t = Filename.temp_dir "forge_march_refine" "" in
  let c = Filename.concat t "c" in
  let path = Printf.sprintf "TMPDIR=%s PATH=%s:\"$PATH\"" (Filename.quote (Filename.concat c "tmp")) (Filename.quote (Filename.concat c "bin")) in
  let masked = Str.global_replace (Str.regexp "/c/tmp[A-Za-z0-9._/]*\\|unit/forge_refine\\|forge_refine_infer[0-9a-f]*/forge_refine") "TMP" in
  let has needle text = Str.string_match (Str.regexp (".*" ^ Str.quote needle)) (String.map (fun ch -> if ch = '\n' then ' ' else ch) text) 0 in
  let seen = List.map (fun w -> (w, ref 0)) [ "applied 1 refinement(s)"; "applied 2 refinement(s)"; "applied a postcondition"; "unit:"; "does not check on its own"; "produced no inference"; "refine --infer: done" ] in
  let errors = List.map (fun w -> (w, ref 0)) [ "could not locate"; "no longer parses"; "cannot read"; "did not match; edits reverted"; "no user function named" ] in
  let old = march_script [ "[ \"$1\" != refine-edit ] || { echo no such file >&2; exit 1; }"; "exec \"$(dirname \"$0\")/march.new\" \"$@\"" ] in
  List.iter
    (fun (name, tree, forms) ->
      List.iter
        (fun form ->
          let outcome ?(before = "true") bin =
            let status, out, err, left =
              fresh_outcome t ~setup:(String.concat " && " [ "mkdir -p tmp"; refine_stand_in (); before; tree ]) ~dir:"p" ~env:("FORGE_MARCH_BIN=" ^ bin ^ " " ^ path) (forge ^ " " ^ form)
                ~inspect:"grep -v 'march refine-edit' calls.log; ls tmp; for f in $(find p -name '*.march' | sort); do echo \"== $f\"; cat \"$f\"; done" in
            (status, masked out, masked err, masked left) in
          let ((_, out, err, _) as ocaml) = outcome "off" in
          let where = Printf.sprintf "%s, `forge %s`" name form in
          check_same_outcome where ocaml (outcome march_forge);
          if form = "refine split --apply" && name = "a proposal" then begin
            let s, o, e, _ = outcome ~before:("mv bin/march bin/march.new && " ^ old) march_forge and s1, o1, e1, _ = ocaml in
            check_same_outcome (where ^ ", with an old compiler") (s1, o1, e1, "") (s, o, e, "")
          end;
          List.iter (fun (w, n) -> if has w out then incr n) seen; List.iter (fun (w, n) -> if has w err then incr n) errors)
        forms)
    refine_trees;
  List.iter (fun (w, n) -> if !n = 0 then Alcotest.failf "no run printed %S" w) (seen @ errors);
  ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote t)))

(* ── `forge facts` ────────────────────────────────────────────────────── *)

(* The facts themselves, collected by both.  What the rules make of them is
   test_facts.ml's. *)
let facts_trees =
  let all = String.concat " && " in
  let package ?(kind = "lib") ?(rest = "") dir name = check_file (dir ^ "/forge.toml") (Printf.sprintf "[package]\nname = \"%s\"\ntype = \"%s\"\n%s" name kind rest) in
  let source name body = Printf.sprintf "mod %s do\n%send\n" name body in
  let calls name callee = source name (Printf.sprintf "  fn f(x : Int) : Int do %s end\n" callee) in
  let cached name = "h/.march/cas/deps/" ^ name in
  let deps =
    all
      [ package ~rest:"[deps]\na = { path = \"vendor/a\" }\nr = \"1.0.0\"\n[dev-deps]\nd = { path = \"../d\" }\n[test-deps]\nt = { path = \"../t\" }\n" "p" "p"; check_file "p/forge.lock" "[[package]]\nname = \"r\"\nversion = \"1.0.0\"\nsource = \"registry:forge\"\n";
        check_file "p/lib/p.march" (calls "P" "A.f(x) + R.f(x)"); check_file "p/lib/deep/q.march" (calls "Q" "P.f(x)"); package ~rest:"[deps]\nb = { path = \"../../../b\" }\nr = \"1.0.0\"\ngone = \"1.0.0\"\n[dev-deps]\nd = { path = \"../../../d\" }\n" "p/vendor/a" "a"; check_file "p/vendor/a/lib/a.march" (calls "A" "B.f(x)");
        package "b" "b"; check_file "b/lib/b.march" (calls "B" "x"); package "d" "d"; check_file "d/lib/d.march" (calls "D" "x"); package "t" "t"; check_file "t/lib/t.march" (calls "T" "x"); package (cached "r/1.0.0") "r"; check_file (cached "r/1.0.0" ^ "/lib/r.march") (calls "R" "x") ] in
  let io = source "P" "  needs IO.Console\n  fn main() do println(greet(\"a\\tb\\\\c\\n\")) end\n  pfn greet(s : String) : String do s ++ \"!\" end\n" in
  [ ("a library", all [ package "p" "p"; check_file "p/lib/p.march" (calls "P" "x") ], [ "facts" ]); ("dependencies of dependencies", deps, [ "facts"; "facts --offline" ]); ("an app", all [ package ~kind:"app" "p" "p"; check_file "p/lib/p.march" io; check_file "p/lib/other.march" (calls "Other" "x") ], [ "facts" ]);
    ("an entry outside lib/", all [ package ~kind:"app" ~rest:"entrypoint = \"src/m.march\"\n" "p" "p"; check_file "p/src/m.march" io; check_file "p/lib/zz.march" (calls "Zz" "x") ], [ "facts" ]); ("odd names", all [ package "p" "p"; check_file "p/lib/it's a.march" (calls "P" "x"); "ln -s . p/lib/loop" ], [ "facts" ]);
    ("a file that does not typecheck", all [ package "p" "p"; check_file "p/lib/p.march" (calls "P" "\"no\"") ], [ "facts" ]); ("a backslash and a tab in the name", all [ package "p" "p\\\\q\\tr"; check_file "p/lib/p.march" (calls "P" "x") ], [ "facts" ]); ("no files", all [ package "p" "p"; "mkdir p/lib" ], [ "facts" ]); ("no entry", all [ package ~kind:"app" "p" "p"; check_file "p/lib/q.march" (calls "Q" "x") ], [ "facts" ]);
    ("a manifest that is broken", check_file "p/forge.toml" "[package\n", [ "facts" ]); ("unknown keys", all [ deps; "echo 'colour = 1' >> b/forge.toml; sed -i '2a shape = 2' p/forge.toml" ], [ "facts" ]); ("a grant that cannot be placed", all [ package ~rest:"[deps]\ngone = { path = \"../gone\", grant = [] }\n" "p" "p"; check_file "p/lib/p.march" (calls "P" "x") ], [ "facts" ]);
    ("a changed package", all [ deps; "printf 'hash = \"sha256:00\"\\n' >> p/forge.lock" ], [ "facts --offline"; "facts" ]) ]

let test_facts_agree () =
  let forge = Filename.quote (resolve "MARCH_TEST_FORGE_BIN") in
  let march_forge = Filename.quote (forge_march_program ()) in
  let t = Filename.temp_dir "forge_march_facts" "" in
  let c = Filename.concat t "c" in
  (* One compiler cache for every run, or each checks the stdlib anew. *)
  let cache = Filename.quote (Filename.concat t "cache") in
  let path = Printf.sprintf "HOME=%s MARCH_STDLIB=%s PATH=%s:\"$PATH\"" (Filename.quote (Filename.concat c "h")) (Filename.quote (resolve "MARCH_TEST_STDLIB_DIR")) (Filename.quote (Filename.concat c "bin")) in
  let has needle text = Str.string_match (Str.regexp (".*" ^ Str.quote needle)) (String.map (fun ch -> if ch = '\n' then ' ' else ch) text) 0 in
  let outcome ?(march = real_march ()) ?(vars = "") ~tree form bin =
    fresh_outcome t ~setup:(Printf.sprintf "mkdir -p h %s && ln -s %s h/.cache && " cache cache ^ march ^ " && " ^ tree) ~inspect:"true" ~dir:"p" ~env:(String.concat " " [ "FORGE_MARCH_BIN=" ^ bin; path; vars ]) (forge ^ " " ^ form) in
  List.iter
    (fun (name, tree, forms) ->
      List.iter
        (fun form ->
          let ((status, out, _, _) as ocaml) = outcome ~tree form "off" in
          let where = Printf.sprintf "%s, `forge %s`" name form in
          check_same_outcome where ocaml (outcome ~tree form march_forge);
          let must what = if not (has what out) then Alcotest.failf "%s: no `%s` in %s" where (String.escaped what) out in
          if name = "dependencies of dependencies" then List.iter must [ "module_pkg\tA\ta"; "module_pkg\tP\tp"; "module_pkg\tR\tr"; "depends\ta\tb"; "depends\tp\td"; "pkg\tb" ];
          if name = "a library" && status <> 0 then Alcotest.failf "%s: status %d" where status)
        forms)
    facts_trees;
  let _, tree, _ = List.hd facts_trees in
  let old = march_script [ "echo 'march: facts: no such file' >&2; exit 1" ] and silent = march_script [ "exit 0" ] in
  List.iter (fun march -> check_same_outcome "a compiler without facts" (outcome ~march ~tree "facts" "off") (outcome ~march ~tree "facts" march_forge)) [ old; silent ];
  (* `forge check` runs the rules after its own work, and says each warning once. *)
  let _, tree, _ = List.find (fun (name, _, _) -> name = "unknown keys") facts_trees in
  let rules text = tree ^ " && " ^ check_file "p/rules.dl" text in
  let check what tree status words =
    let s, out, err, _ = outcome ~tree "check" march_forge in
    if s <> status || List.exists (fun w -> not (has w (out ^ err))) words then Alcotest.failf "forge check, %s: status %d\n%s%s" what s out err;
    let warned = List.length (List.filter (has "unknown key") (String.split_on_char '\n' err)) in
    if warned <> 2 then Alcotest.failf "forge check, %s: %d warnings\n%s" what warned err in
  check "rules that hold" (rules "violation(M) :- module(M, _), module_pkg(M, \"nobody\").\n") 0 [ "checked "; "project rules hold" ];
  check "rules that do not" (rules "violation(M) :- module_pkg(M, \"p\").\n") 1 [ "checked "; "error: the project breaks its own rules"; "error: project rules failed (" ];
  check "rules that are none" (rules "violation(\n") 1 [ "checked "; "error: project rules failed (" ];
  ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote t)))

(* ── `forge impact` with releases ─────────────────────────────────────── *)

(* `forge impact` has no OCaml version to compare with, and test_impact.ml holds
   its report to a reference.  These cases are the ways it gets the other
   version that test_impact.ml does not have: a registry, a branch of a
   repository, and a version that needs a package the project lacks. *)
let impact_trees t =
  let trees = outdated_trees t in
  let tree name = List.assoc name trees in
  let uses = check_file "p/lib/p.march" "mod P do\n  fn two() : Int do A.one() end\nend\n" in
  let on name = tree name ^ " && " ^ uses in
  let one = on "only one package" in
  let git dep = check_file "p/forge.toml" (Printf.sprintf "[package]\nname = \"p\"\ntype = \"lib\"\n[deps]\ncore = { path = \"../core\" }\n%s" dep)
                ^ " && " ^ check_file "p/lib/p.march" (good "P") ^ " && cp -a ../git/core core" in
  let greedy = check_file "greedy/forge.toml" "[package]\nname = \"core\"\nversion = \"3.0.0\"\ntype = \"lib\"\n[deps]\nabsent = \"1.0.0\"\n" in
  [ ("the newest release", one, "a", 0, [ "a 1.0.0 -> 1.2.0" ]);
    ("a release by name", one, "a --to 1.2.0", 0, [ "a 1.0.0 -> 1.2.0" ]);
    ("the installed release again", one ^ Printf.sprintf " && cp %s/rel/a-1.0.0.tar.gz reg/" t, "a --to 1.0.0", 0, [ "a 1.0.0 -> 1.0.0 (1.0.0)" ]);
    ("a release that is not there", one, "a --to 7.0.0", 1, [ "a 7.0.0: release not in registry metadata" ]);
    ("the newest release is installed", on "nothing is outdated", "a", 1, [ "a 1.0.0 is the newest release and is installed; name another with --to" ]);
    ("every version is retired", on "every version retired", "a", 1, [ "the registry lists no release of `a`" ]);
    ("the registry does not know the package", one ^ " && rm reg/a.json", "a", 1, [ "error: " ]);
    ("an archive with other bytes", on "an archive with other bytes", "a", 1, [ "a 1.2.0: " ]);
    ("an archive that is not an archive", on "an archive that is not an archive", "a", 1, [ "a 1.2.0: could not extract the release tarball" ]);
    ("an archive in the cache", on "an archive in the cache" ^ " && rm reg/a-1.2.0.tar.gz", "a", 0, [ "a 1.0.0 -> 1.2.0" ]);
    ("offline", one, "--offline a", 1, [ "`--path DIR` compares with a copy on disk." ]);
    ("a dependency that is not one", one, "zebra", 1, [ "`zebra` is not a dependency of this project" ]);
    ("both a path and a version", one, "a --to 1.2.0 --path x", 1, [ "--path and --to both name the version; give one" ]);
    ("the wrong package", one ^ " && cp -a ../rel/b-2.0.0 other", "a --path ../other", 1, [ "holds the package `b`, not `a`" ]);
    ("a path dependency", git "", "core", 1, [ "`core` is a path dependency: name the other copy, --path DIR" ]);
    ("a version that needs a package", git "" ^ " && " ^ greedy ^ " && " ^ check_file "greedy/lib/core.march" (good "Core"), "core --path ../greedy", 0,
      [ "note: core 3.0.0 needs absent, which this project does not have installed" ]);
    ("a version that does not load without a package", git "" ^ " && " ^ greedy ^ " && " ^ check_file "greedy/lib/core.march" "mod Core do\n  fn one( : Int do 1 end\nend\n",
      "core --path ../greedy", 1, [ "the project does not load with core 3.0.0:"; "It needs absent, which this project does not have installed." ]) ]

let test_impact_versions () =
  let forge = Filename.quote (resolve "MARCH_TEST_FORGE_BIN") and march_forge = Filename.quote (forge_march_program ()) in
  let t = Filename.temp_dir "forge_march_impact" "" in
  List.iter (make_release t) releases;
  ignore (make_repositories t);
  let env = deps_env (Filename.concat t "c") in
  let has needle text = match Str.search_forward (Str.regexp_string needle) text 0 with _ -> true | exception Not_found -> false in
  let setup = registry_setup t in
  let cases = impact_trees t in
  let run ?(bin = march_forge) tree args =
    let flag, args = if String.starts_with ~prefix:"--offline " args then (" --offline", String.sub args 10 (String.length args - 10)) else ("", args) in
    fresh_outcome t ~setup:(setup ^ " && " ^ tree) ~dir:"p"
      ~inspect:"cat requests.log; echo tmp:; ls -A tmp; echo project:; find p -type f | sort | grep -v '/.march/' | xargs sha256sum; ls home/.march/cas/deps/a"
      ~env:(Printf.sprintf "%s FORGE_REGISTRY=http://reg.example FORGE_TOKEN=secret FORGE_MARCH_BIN=%s" env bin) (forge ^ flag ^ " impact " ^ args) in
  List.iter
    (fun (name, tree, args, status, words) ->
      let before = let _, _, _, l = fresh_outcome t ~setup:(setup ^ " && " ^ tree) ~dir:"p" ~env ~inspect:"find p -type f | sort | grep -v '/.march/' | xargs sha256sum; ls home/.march/cas/deps/a" "true" in l in
      let s, out, err, left = run tree args in
      let shown = Printf.sprintf "%s, `forge impact %s`: status %d\n%s%s%s" name args s out err left in
      List.iter (fun w -> if not (has w (out ^ err)) then Alcotest.failf "no `%s`: %s" w shown) words;
      if s <> status then Alcotest.failf "want status %d: %s" status shown;
      if has "the key is here" left then Alcotest.failf "the client was given the API key: %s" shown;
      if not (has "tmp:\nproject:\n" left) then Alcotest.failf "temporary files are left: %s" shown;
      if not (String.ends_with ~suffix:before left) then Alcotest.failf "the project or an installed package changed: %s" shown)
    cases;
  (* It has to say that it needs the program. *)
  let _, tree, _, _, _ = List.hd cases in
  let s, _, err, _ = run ~bin:"off" tree "a" in
  if s <> 1 || not (has "runs in the forge-march program" err) then Alcotest.failf "without the program: status %d\n%s" s err;
  ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote t)))

(* ── `forge cap query` and `forge cap coverage` ───────────────────────── *)

let cap_trees =
  let all = String.concat " && " in
  let toml = check_file "p/forge.toml" "[package]\nname = \"p\"\n" in
  let files = check_file "p/lib/files.march" "mod Files do\n  needs IO.FileRead(\"/etc\"), IO.Console\n  fn load(p : String) : String do inner(p) end\n  pfn inner(p : String) : String do again(p) end\n  pfn again(p : String) : String do inner(p) end\nend\n" in
  let deep = check_file "p/lib/deep/time.march" "mod Deep.Time do\n  needs IO.Clock\n  needs IO.Clock\n  fn now() : Int do 1 end\n  mod Inner do\n    needs IO.Random\n    fn roll() : Int do now() end\n  end\nend\n" in
  let states = check_file "p/lib/states.march" "mod States do\n  proof cap Live\n  always_linear type Tok = Tok(Int)\n  type Handle(s) = Handle(Int)\n  tag Open\n  tag Closed\n  fn open_it(h : Handle(Closed)) : Handle(Open) do Handle(1) end\n  fn close_it(h : Handle(Open)) : Handle(Closed) do Handle(1) end\n  transitions Handle do\n    ConnTag: Closed -> Open via open_it\n    ConnTag: Open -> Closed via close_it\n  end\n  proof cap Dead\nend\n" in
  let net = check_file "p/lib/net.march" "mod Net do\n  needs IO.Network\n  fn get(u : String) : String do u end\nend\n" in
  let app = check_file "p/lib/app.march" "mod App do\n  use Files.*\n  use Deep.Time\n  fn start(p : String) : String do load(p) end\n  fn tick() : Int do (if true do 1 else Time.now() end) end\nend\n" in
  let test ?(name = "p/test/test_app.march") tests = check_file name ("mod TestApp do\n  needs IO.Process\n" ^ tests ^ "end\n") in
  let starts = "  test \"starts\\twell\" do assert App.start(\"x\") == \"x\" end\n" in
  let ticks = "  alias Deep.Time, as: T\n  describe \"time\" do\n    test \"now\" do assert T.now() == 1 end\n    test \"again\" do assert App.tick() == 1 end\n  end\n" in
  let project = all [ toml; files; deep; states; net; app; "mkdir p/test" ] in
  [ ("a project", "p", all [ project; test (starts ^ ticks) ], [ "query"; "coverage"; "query --dir lib"; "query --dir lib/"; "coverage --dir ."; "coverage --dir lib/deep"; "query --dir gone"; "coverage --dir gone"; "query --dir lib/net.march" ]);
    ("from a subdirectory", "p/lib", all [ project; test starts ], [ "query"; "coverage" ]); ("no tests", "p", project, [ "coverage" ]);
    ("everything is reached", "p", all [ toml; files; app; test starts ], [ "coverage" ]);
    ("a test that calls three functions", "p", all [ project; test "  test \"all\" do\n    let n = String.byte_size(Net.get(App.start(\"x\")))\n    assert n + App.tick() == 2\n  end\n" ], [ "coverage" ]);
    ("a test of the same name in two files", "p", all [ project; test starts; test ~name:"p/lib/app_test.march" (starts ^ "  test \"net\" do assert Net.get(\"a\") == \"a\" end\n") ], [ "coverage"; "query" ]);
    ("files that do not parse", "p", all [ project; test starts; check_file "p/lib/bad.march" "mod Bad do\n  fn (\nend\n"; check_file "p/lib/zbad.march" "mod" ], [ "query"; "coverage" ]);
    ("only files that do not parse", "p", all [ toml; check_file "p/lib/bad.march" "mod Bad do\n  fn (\nend\n" ], [ "query"; "coverage" ]);
    ("nothing declared", "p", all [ toml; check_file "p/lib/p.march" (good "P") ], [ "query"; "coverage" ]); ("no files", "p", toml, [ "query"; "coverage" ]);
    ("hidden and built directories", "p", all [ project; check_file "p/.hid/x.march" "mod X do\n  needs IO.Env\nend\n"; check_file "p/_build/y.march" "mod Y do\n  needs IO.Env\nend\n"; "ln -s . p/lib/loop" ], [ "query"; "coverage" ]);
    ("odd names", "p", all [ toml; check_file "p/lib/it's a.march" "mod A do\n  needs IO.Clock\nend\n"; check_file "p/lib/back\\slash.march" "mod B do\n  needs IO.Env\nend\n" ], [ "query"; "coverage" ]);
    ("an unknown key", "p", all [ project; "echo 'colour = 1' >> p/forge.toml" ], [ "query"; "coverage"; "query --dir lib" ]); ("a manifest that is broken", "p", all [ project; "echo '[' >> p/forge.toml" ], [ "query"; "coverage" ]);
    ("no project", "o", check_file "o/x.march" "mod X do\n  needs IO.Clock\nend\n", [ "query"; "coverage" ]) ]

let test_cap_agrees () =
  let forge = Filename.quote (resolve "MARCH_TEST_FORGE_BIN") in
  let march_forge = Filename.quote (forge_march_program ()) in
  let t = Filename.temp_dir "forge_march_cap" "" in
  let c = Filename.concat t "c" in
  let q = Filename.quote in
  let path = Printf.sprintf "HOME=%s MARCH_STDLIB=%s PATH=%s:\"$PATH\"" (q (Filename.concat c "h")) (q (resolve "MARCH_TEST_STDLIB_DIR")) (q (Filename.concat c "bin")) in
  let has needle text = match Str.search_forward (Str.regexp_string needle) text 0 with _ -> true | exception Not_found -> false in
  let seen = List.map (fun w -> (w, ref 0))
      [ "Covered:"; "\n\nUncovered:"; " 1 test\n"; " 2 tests\n"; "(100%)"; "(0%)"; "Closed -> Open  via open_it"; "proof_caps:\n    Live\n    Dead"; "always_linear:"; "no `needs` declarations"; "no capability declarations"; "\n./lib/deep/time.march" ] in
  List.iteri
    (fun i (name, dir, tree, forms) ->
      List.iter
        (fun form ->
          let outcome ?(march = real_march ()) bin =
            fresh_outcome t ~setup:("mkdir -p h && " ^ march ^ " && " ^ tree) ~inspect:"true" ~dir ~env:("FORGE_MARCH_BIN=" ^ bin ^ " " ^ path) (forge ^ " cap " ^ form) in
          let ((_, out, _, _) as ocaml) = outcome "off" in
          let where = Printf.sprintf "%s, `forge cap %s`" name form in
          check_same_outcome where ocaml (outcome march_forge);
          if i = 0 || name = "an unknown key" then check_same_outcome (where ^ ", with an old compiler") ocaml (outcome ~march:old_march march_forge);
          List.iter (fun (w, n) -> if has w out then incr n) seen)
        forms)
    cap_trees;
  List.iter (fun (w, n) -> if !n = 0 then Alcotest.failf "no run printed %S" w) seen;
  ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote t)))

(* ── `forge ffi add-rust` ─────────────────────────────────────────────── *)

let test_add_rust_agrees () =
  let forge = Filename.quote (resolve "MARCH_TEST_FORGE_BIN") and march_forge = Filename.quote (forge_march_program ()) in
  let t = Filename.temp_dir "forge_march_add_rust" "" in
  let has needle text = match Str.search_forward (Str.regexp_string needle) text 0 with _ -> true | exception Not_found -> false in
  let mine = check_file "p/native/my-lib/src/lib.rs" "// mine\n" in
  List.iter
    (fun (tree, form, status, words) ->
      let outcome bin =
        fresh_outcome t ~setup:("mkdir p && " ^ tree) ~dir:"p" ~env:("FORGE_MARCH_BIN=" ^ bin)
          ~inspect:"find . -type f | sort | while read -r f; do echo \"== $f\"; cat \"$f\"; done; find . -type d | sort" (forge ^ " ffi add-rust " ^ form) in
      let ((s, out, err, left) as ocaml) = outcome "off" in
      let where = Printf.sprintf "%s, `forge ffi add-rust %s`" tree form in
      check_same_outcome where ocaml (outcome march_forge);
      if s <> status then Alcotest.failf "%s: status %d" where s;
      List.iter (fun w -> if not (has w (out ^ err ^ left)) then Alcotest.failf "%s: no %S in\n%s%s%s" where w out err left) words)
    [ ("true", "my-lib", 0, [ "crate = \"native/my-lib\""; "lib   = \"my_lib\""; "name = \"my-lib\""; "march = { path = \"PATH/TO/march\" }" ]);
      ("true", "x --march-path '../a b/march'", 0, [ "../a b/march" ]); ("true", "x --dir deep/er/", 0, [ "crate = \"deep/er/x\"" ]); ("true", "x --dir .", 0, [ "crate = \"./x\"" ]);
      ("mkdir -p p/native/my-lib/src", "my-lib", 0, [ "scaffolded" ]);
      (* What someone wrote stays. *)
      (mine, "my-lib", 1, [ "native/my-lib/src/lib.rs already exists"; "// mine" ]); (check_file "p/native/my-lib/Cargo.toml" "mine", "my-lib", 1, [ "Cargo.toml already exists" ]);
      ("echo x > p/native", "my-lib", 1, [ "could not create native/my-lib/src/bin" ]); ("mkdir -p p/native/x/src/lib.rs", "x", 1, [ "already exists" ]) ];
  ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote t)))

(* ── `forge topology` ─────────────────────────────────────────────────── *)

(* Reads cases from a file and prints what March makes of them: many cases for
   one compile.  Fields are escaped as `march facts` escapes them. *)
let topology_probe = {|mod TopologyProbe do
  needs IO.Console
  needs IO.FileRead
  needs IO.Process

  type Case = { files : List((String, String)), index : String, derived : String }

  fn esc(s : String) : String do
    string_replace_all(string_replace_all(string_replace_all(s, "\\", "\\\\"), "\n", "\\n"), "\t", "\\t")
  end

  fn out(kind : String, text : String) : Unit do Authority.ignore(println(kind ++ " " ++ esc(text))) end

  fn value(j : Json.JsonValue) : ForgeJsonText.FjValue do
    match j do
      Json.Null -> ForgeJsonText.FjNull
      Json.Bool(b) -> ForgeJsonText.FjBool(b)
      Json.Number(n) -> ForgeJsonText.FjInt(float_to_int(n))
      Json.Str(s) -> ForgeJsonText.FjText(s)
      Json.Array(xs) -> ForgeJsonText.FjList(List.map(xs, fn x -> value(x)))
      Json.Object(fs) -> ForgeJsonText.FjObject(List.map(fs, fn f -> (Tuple.first(f), value(Tuple.second(f)))))
    end
  end

  fn json_case(text : String) : Unit do
    match Json.parse(text) do
      Ok(j) -> out("json", ForgeJsonText.pretty(value(j)))
      Err(_) -> out("json", "not read: " ++ text)
    end
  end

  fn files_of(found : Option(List(ForgeTopologyGen.TgFile))) : String do
    match found do
      None -> "none"
      Some(fs) -> string_join(List.map(fs, fn f -> file_text(f)), "")
    end
  end

  fn file_text(f : ForgeTopologyGen.TgFile) : String do
    match f do ForgeTopologyGen.TgFile(name, text) -> name ++ "\n" ++ text end
  end

  fn run(c : Case) : Unit do
    out("case", "")
    match (ForgeTopology.of_strings(c.files), ForgeTopologyCheck.index_of_text(c.index)) do
      (Err(ds), _) -> List.each(ds, fn d -> out("wrong", ForgeTopology.render(d)))
      (_, None) -> out("no index", "")
      (Ok(t), Some(i)) ->
        List.each(ForgeTopologyCheck.check(i, t), fn d -> out((if d.error do "error" else "warning" end), ForgeTopologyCheck.render(d)))
        out("digest", ForgeTopologyCheck.digest_text(t))
        let compiler = match ForgeTopologyCheck.derived_of_text(7, c.derived) do
          Ok(ds) -> ds
          Err(m) ->
            out("derived", m)
            Nil
        end
        out("export", ForgeJsonText.pretty(ForgeTopologyCheck.export_json(i, t, compiler)))
        List.each(["systemd", "ufw", "do-firewall", "compose", "other"], fn g ->
          out(g, files_of(ForgeTopologyGen.builtin(g, None, "shop", t))))
        out("released", files_of(ForgeTopologyGen.builtin("systemd", Some("/srv/x"), "shop", t)))
    end
  end

  fn go(lines : List(String), c : Case) : Unit do
    match lines do
      Nil -> ()
      Cons(l, rest) ->
        match List.map(ForgeText.split_on(l, 9), fn f -> ForgeFacts.unescape(f)) do
          ["json", text] ->
            json_case(text)
            go(rest, c)
          ["file", name, text] -> go(rest, { c with files: List.append(c.files, [(name, text)]) })
          ["index", text] -> go(rest, { c with index: text })
          ["derived", text] -> go(rest, { c with derived: text })
          ["run"] ->
            run(c)
            go(rest, { files: Nil, index: "", derived: "" })
          _ -> go(rest, c)
        end
    end
  end

  fn main() do
    match Authority.must(Process.argv()) do
      Cons(_, Cons(path, _)) ->
        match Authority.must(File.read(path)) do
          Ok(text) -> go(ForgeText.split_on(text, 10), { files: Nil, index: "", derived: "" })
          Err(_) -> out("cannot read", path)
        end
      _ -> out("no file", "")
    end
  end
end
|}

let field = March_typecheck.Typecheck_facts.field

(* A project's source: protocols, functions that call each other and start
   roles, an actor.  Names repeat between modules, so that how a name is
   resolved matters. *)
let random_source st =
  let int n = Random.State.int st n in
  let pick l = List.nth l (int (List.length l)) in
  let some n f = String.concat "" (List.init (int (n + 1)) (fun _ -> f ())) in
  let step () =
    let a = pick [ "Buyer"; "Till"; "Ledger" ] in
    let b = pick (List.filter (( <> ) a) [ "Buyer"; "Till"; "Ledger" ]) in
    Printf.sprintf "    %s%s -> %s : Int\n" (if int 3 = 0 then "" else Printf.sprintf "m%d: " (int 1000)) a b in
  let protocol name = Printf.sprintf "  protocol %s do\n%s%s  end\n" name (step ()) (some 3 step) in
  let call () =
    pick [ "one()"; "two()"; "Deep.one()"; "Shop.Deep.two()"; "Till.start()"; "Sale_Run.initiate_Buyer(1, 2)"; "Shop.Sale_Run.initiate_Till(1, 2)"; "Quote_Run.initiate_Ledger(1)"; "Sale_Run.other(1)"; "gone()" ] in
  let fn name = Printf.sprintf "  fn %s() do\n%s    0\n  end\n" name (some 3 (fun () -> Printf.sprintf "    let _ = %s\n" (call ()))) in
  let maybe text = if int 4 = 0 then "" else text in
  Printf.sprintf "mod Shop do\n%s%s%s%s  mod Deep do\n%s%s%s  end\n  mod Till do\n%s  end\n  actor Counter do\n    state { n : Int }\n    init { n: 0 }\n  end\nend\n" (maybe (protocol "Sale"))
    (maybe (protocol "Quote")) (fn "one") (maybe (fn "two")) (fn "one") (maybe (fn "two")) (if int 5 = 0 then protocol "Sale" else "") (fn "start")

let random_topology st =
  let int n = Random.State.int st n in
  let pick l = List.nth l (int (List.length l)) in
  let maybe n text = if int n = 0 then text () else "" in
  let some l = List.filter (fun _ -> int 2 = 0) l in
  let strings l = "[" ^ String.concat ", " (List.map (Printf.sprintf "%S") l) ^ "]" in
  let roles = [ "Sale.Buyer"; "Sale.Till"; "Quote.Ledger"; "Quote.Buyer"; "Gone.Role"; "Sale.Nobody" ] in
  let bound = if int 6 = 0 then some roles else List.filter (fun _ -> int 3 > 0) [ "Sale.Buyer"; "Sale.Till"; "Quote.Ledger" ] in
  let fn () = pick [ "Shop.one"; "Shop.two"; "Shop.Deep.one"; "Shop.Till.start"; "Shop.Deep.two"; "Shop.gone" ] in
  let role r =
    Printf.sprintf "%S = { %s%s%s }\n" r
      (if int 4 = 0 then Printf.sprintf "actor = %S" (pick [ "Shop.Counter"; "Shop.one" ]) else Printf.sprintf "body = %S" (fn ()))
      (maybe 2 (fun () -> Printf.sprintf ", capacity = %d" (1 + int 100000)))
      (maybe 3 (fun () -> Printf.sprintf ", place = { %s }" (pick [ "on = \"db\""; "count = 2"; "on = \"db\", count = 1"; "count = 1"; "on = \"gpu\", count = 3" ]))) in
  let host i = pick [ Printf.sprintf "\"m@10.0.0.%d\"" i; Printf.sprintf "{ host = \"node%d.example.com\", labels = %s }" i (strings (some [ "db"; "gpu"; "lead" ])); "\"two words\""; Printf.sprintf "{ host = \"m@node%d\", labels = [\"lead\"] }" (int 3) ] in
  let pool name =
    Printf.sprintf "[pool.%s]\n%s%s%s%s%s%s%s%s%s" name
      (maybe 2 (fun () -> Printf.sprintf "start = %S\n" (fn ())))
      (pick [ ""; "serves = \"*\"\n"; "serves = " ^ strings (some bound) ^ "\n"; "serves = " ^ strings (some bound) ^ "\n"; "serves = " ^ strings (some roles) ^ "\n" ])
      (maybe 3 (fun () -> "initiates = " ^ strings (some roles) ^ "\n"))
      (maybe 3 (fun () -> "caps = " ^ strings (some [ "IO.Console"; "IO.Network"; "IO.FileRead(\"/a \\\"b\\\"\")" ]) ^ "\n"))
      (maybe 3 (fun () -> "isolate = true\n"))
      (maybe 2 (fun () -> "public = [" ^ String.concat ", " (List.init (int 12) (fun i -> string_of_int (443 + (i * 1009)))) ^ "]\n"))
      (maybe 6 (fun () -> "main = \"Shop.Till.start\"\n"))
      (maybe 4 (fun () -> Printf.sprintf "replicas = %d\n" (1 + int 9)))
      (maybe 2 (fun () -> "hosts = [" ^ String.concat ", " (List.init (int 5) host) ^ "]\n")) in
  let rest () =
    maybe 2 (fun () -> Printf.sprintf "[drain]\nsoft_ms = %d\n%s" (int 3000) (maybe 2 (fun () -> Printf.sprintf "hard_ms = %d\n" (3000 + int 9000))))
    ^ maybe 2 (fun () -> "[backend]\n" ^ maybe 2 (fun () -> "kind = \"ssh\"\n") ^ maybe 2 (fun () -> "port = 9100\n"))
    ^ maybe 3 (fun () -> "[control]\ncandidates = \"lead\"\n" ^ maybe 2 (fun () -> "port = 7100\n")) in
  let base = "[roles]\n" ^ String.concat "" (List.map role bound) ^ String.concat "" (List.map pool (List.filter (fun _ -> int 4 > 0) [ "edge"; "core"; "long-pool-name-for-a-wide-line" ])) ^ rest () in
  ("topology.toml", base) :: (if int 4 = 0 then [ ("topology.prod.toml", (if int 2 = 0 then pool "edge" else rest ())) ] else [])

let random_json st =
  let int n = Random.State.int st n in
  let text () =
    (* Before OCaml 5.4, Format counted a character of two bytes as two. *)
    let wide = if Sys.ocaml_release.major > 5 || Sys.ocaml_release.minor >= 4 then [ "\xc3\xa9"; "\xe2\x82\xac" ] else [ "e"; "E" ] in
    let pieces = wide @ [ "a"; "bc"; "word"; "\""; "\\"; "\n"; "\t"; "\r"; "\x01"; "\x7f"; "\b"; "/"; " " ] in
    String.concat "" (List.init (int 9) (fun _ -> List.nth pieces (int 15))) in
  let rec value depth : Yojson.Safe.t =
    match int (if depth = 0 then 5 else 9) with
    | 0 -> `Null | 1 -> `Bool (int 2 = 0) | 2 -> `Int (int 2000000 - 1000000) | 3 -> `String (text ()) | 4 -> `String (String.make (int 90) 'x')
    | 5 | 6 -> `List (List.init (int 14) (fun _ -> if int 3 = 0 then value (depth - 1) else value 0))
    | _ -> `Assoc (List.init (int 6) (fun i -> (Printf.sprintf "k%d%s" i (if int 5 = 0 then text () else ""), value (depth - 1)))) in
  value (1 + int 4)

let test_topology_logic_agrees () =
  let st = Random.State.make [| 20261231 |] in
  let input = Buffer.create 100000 in
  let line fields = Buffer.add_string input (String.concat "\t" (List.map field fields) ^ "\n") in
  let want = Buffer.create 100000 in
  let seen = Hashtbl.create 40 in
  let note k = Hashtbl.replace seen k (1 + Option.value ~default:0 (Hashtbl.find_opt seen k)) in
  let say kind text = Buffer.add_string want (kind ^ " " ^ field text ^ "\n") in
  for _ = 1 to 3000 do
    let j = random_json st in
    line [ "json"; Yojson.Safe.to_string j ];
    say "json" (Yojson.Safe.pretty_to_string j)
  done;
  for _ = 1 to 1500 do
    let files = random_topology st in
    let idx = Topology.empty_index () in
    (match Topology.parse_source ~path:"lib/shop.march" (random_source st) with
     | Ok m -> Topology.index_module idx m
     | Error e -> Alcotest.failf "the source does not parse: %s" e);
    if Random.State.int st 10 = 0 then idx.parse_errors <- [ ("lib/bad one.march", "an \"error\"\nin two lines") ];
    let compiler = List.filter_map (fun p -> if Random.State.int st 2 = 0 then Some (p, ([ "IO.Console"; "IO.Process" ], [ "Sale.Buyer" ])) else None) [ "edge"; "core" ] in
    let derived =
      if Random.State.int st 8 = 0 then None
      else Some compiler in
    List.iter (fun (n, t) -> line [ "file"; n; t ]) files;
    line [ "index"; Topology.index_text idx ];
    line [ "derived";
           "march-topology-derived 1\n"
           ^ match derived with
           | None -> ""
           | Some ps -> "derived\n" ^ String.concat "" (List.map (fun (p, (caps, roles)) -> "pool\t" ^ p ^ "\n" ^ String.concat "" (List.map (fun c -> "cap\t" ^ c ^ "\n") caps) ^ String.concat "" (List.map (fun r -> "initiates\t" ^ r ^ "\n") roles)) ps) ];
    line [ "run" ];
    say "case" "";
    match Topology.of_strings files with
    | Error ds -> List.iter (fun d -> say "wrong" (Topology.render_diag d)) ds
    | Ok t ->
      List.iter (fun (d : Topology.diag) ->
          (* The message without its names: which checks were reached. *)
          note (Str.global_replace (Str.regexp "\"[^\"]*\"\\|'[^']*'\\|\\[[^]]*\\]\\|(.*)\\|[0-9]+\\|shop.*") "_" d.msg);
          say (if d.severity = Topology.Error then "error" else "warning") (Topology.render_diag d))
        (Topology.check ~index:idx t);
      say "digest" (Topology.digest_text t);
      if derived = None then say "derived" "the program does not typecheck, so its capabilities cannot be derived";
      let json = Topology.export_json ?compiler:derived ~index:idx t in
      say "export" (Yojson.Safe.pretty_to_string json);
      let ex = match Topology.export_of_json json with Ok ex -> ex | Error m -> Alcotest.fail m in
      if ex.edges <> [] then note "edges";
      if t.control <> None then note "control";
      let files_of = function None -> "none" | Some fs -> String.concat "" (List.map (fun (n, text) -> n ^ "\n" ^ text) fs) in
      List.iter (fun g -> say g (files_of (Topology.Gen.builtin ~project:"shop" g ex))) [ "systemd"; "ufw"; "do-firewall"; "compose"; "other" ];
      say "released" (files_of (Topology.Gen.builtin ~release_dir:"/srv/x" ~project:"shop" "systemd" ex))
  done;
  let dir = Lazy.force work in
  let file name = Filename.concat dir name in
  write (file "topology_probe.march") topology_probe;
  write (file "topology_cases.txt") (Buffer.contents input);
  let bin = compile ~name:"topology_probe_bin" (file "topology_probe.march") in
  let status = sh dir "%s topology_cases.txt > topology_out.txt 2> topology_err.txt" (Filename.quote bin) in
  if status <> 0 then Alcotest.failf "the probe exited with %d:\n%s" status (read (file "topology_err.txt"));
  let rec compare_lines n = function
    | a :: xs, b :: ys -> if a = b then compare_lines (n + 1) (xs, ys) else Alcotest.failf "line %d:\nOCaml %s\nMarch %s" n a b
    | [], [] -> ()
    | xs, ys -> Alcotest.failf "OCaml has %d more lines, March %d" (List.length xs) (List.length ys) in
  compare_lines 1 (String.split_on_char '\n' (Buffer.contents want), String.split_on_char '\n' (read (file "topology_out.txt")));
  if Sys.getenv_opt "TOPOLOGY_SEEN" <> None then Hashtbl.iter (fun k n -> Printf.printf "SEEN %5d %s\n" n k) seen;
  List.iter (fun k -> if not (Hashtbl.mem seen k) then Alcotest.failf "no case gave %S" k) [ "edges"; "control" ];
  if Hashtbl.length seen < 22 then Alcotest.failf "only %d kinds of message" (Hashtbl.length seen)

let topology_source = {|mod Shop do
  protocol Sale do
    ask: Buyer -> Till : Int
    Till -> Buyer : Int
  end
  mod Till do
    fn serve(e, s, st) do 0 end
  end
  fn start(c, n) do Sale_Run.initiate_Buyer(1, 2) end
  actor Counter do
    state { n : Int }
    init { n: 0 }
  end
end
|}

(* A `march` that reads sources with the real one and answers for the types
   itself, in the old form and the new one: [`Pools], or a failure. *)
let topology_march answer =
  let json, lines, status =
    match answer with
    | `Pools ->
      ( {|{"module":null,"topology":{"version":1,"pools":{"core":{"caps":["IO.Console","IO.FileRead(\"/a\\\\b\")"],"initiates":[]},"edge":{"caps":[],"initiates":["Sale.Buyer"]}}}}|},
        "march-topology-derived 1\nderived\npool\tcore\ncap\tIO.Console\ncap\tIO.FileRead(\"/a\\\\\\\\b\")\npool\tedge\ninitiates\tSale.Buyer\n", 0 )
    | `Untyped -> ({|{"module":null}|}, "march-topology-derived 1\n", 1)
    | `Silent -> ("", "", 4) in
  march_script
    [ "echo \"march: a word about $2\" >&2";
      Printf.sprintf "case \"$3\" in --topology-derived) printf '%%s' %s;; *) printf '%%s' %s;; esac" (Filename.quote lines) (Filename.quote json);
      Printf.sprintf "exit %d" status ]

let topology_trees =
  let all = String.concat " && " in
  let toml = "[roles]\n\"Sale.Till\" = { body = \"Shop.Till.serve\", capacity = 8 }\n\n[pool.edge]\nstart = \"Shop.start\"\npublic = [443]\nhosts = [\"m@one\"]\n\n[pool.core]\nserves = \"*\"\nhosts = [{ host = \"m@two\", labels = [\"lead\"] }]\n" in
  let project ?(manifest = "") ?(toml = toml) ?(source = topology_source) () =
    all [ check_file "p/forge.toml" ("[package]\nname = \"shop\"\n" ^ manifest); check_file "p/lib/shop.march" source; check_file "p/lib/test_x.march" "mod"; check_file "p/topology.toml" toml ] in
  let plugin status = check_file "bin/forge-topology-mine" (Printf.sprintf "#!/bin/sh\necho mine; cat; echo said >&2; echo ran >> ../ran; exit %d\n" status) ^ " && chmod +x bin/forge-topology-mine" in
  let every = [ "check"; "export"; "export --json"; "gen systemd"; "gen systemd --release-dir /srv/x"; "gen ufw"; "gen do-firewall"; "gen compose"; "gen systemd --out files"; "gen ufw --out ../new"; "gen mine"; "gen other" ] in
  let some = [ "check"; "export"; "gen compose" ] in
  [ ("a shop", "p", `Pools, all [ project (); plugin 0 ], every); ("in lib/", "p/lib", `Pools, project (), some); ("a plugin that fails", "p", `Pools, all [ project (); plugin 3 ], [ "gen mine" ]);
    ("a plugin that is a directory", "p", `Pools, all [ project (); "mkdir bin/forge-topology-mine" ], [ "gen mine" ]);
    ("an overlay", "p", `Pools, all [ project (); check_file "p/topology.prod.toml" "[backend]\nport = 7000\n[control]\ncandidates = \"lead\"\n"; check_file "p/topology.bad.toml" "[backend\n"; check_file "p/topology.wrong.toml" "[pool.edge]\nstart = \"Shop.gone\"\ncolour = 1\n" ],
     List.concat_map (fun e -> List.map (fun c -> c ^ " --env " ^ e) some) [ "prod"; "bad"; "wrong"; "none" ]);
    ("no topology", "p", `Pools, all [ project (); "rm p/topology.toml" ], some); ("a topology that is not TOML", "p", `Pools, project ~toml:"[roles]\nx\n" (), [ "check"; "check --env none" ]);
    ("one with errors", "p", `Pools, project ~toml:"[roles]\n\"Sale.Gone\" = { body = \"Shop.x\" }\n[pool.p]\n" (), some); ("one with an error of its own", "p", `Pools, project ~toml:"[pool.p]\nreplicas = 0\nzz = 1\n" (), some);
    ("a source that does not parse", "p", `Pools, all [ project (); check_file "p/lib/bad.march" "mod Bad do\n  fn f( do\nend\n" ], some); ("an unknown key", "p", `Pools, project ~manifest:"colour = 1\n" (), some);
    ("a forge.toml that is broken", "p", `Pools, project ~manifest:"[deps\n" (), some); ("no project", ".", `Pools, "true", some); ("a program with type errors", "p", `Untyped, project (), some); ("a compiler that says nothing", "p", `Silent, project (), some);
    ("no entry file", "p", `Pools, all [ project (); "mv p/lib/shop.march p/lib/store.march" ], some); ("a dependency", "p", `Pools, all [ project ~manifest:"[deps]\nd = { path = \"../d\", grant = [\"IO.Console\"] }\n" (); check_file "d/forge.toml" "[package]\nname = \"d\"\nhue = 1\n"; check_file "d/lib/d.march" (good "D") ], some);
    ("a grant to a dependency that is not there", "p", `Pools, project ~manifest:"[deps]\nd = { path = \"../d\", grant = [\"IO.Console\"] }\n" (), some); ("a digest from before", "p", `Pools, all [ project (); check_file "p/.forge/topology.json" "old" ], [ "check" ]) ]

let test_topology_commands_agree () =
  let forge = Filename.quote (resolve "MARCH_TEST_FORGE_BIN") and march_forge = Filename.quote (forge_march_program ()) in
  let t = Filename.temp_dir "forge_march_topology" "" in
  let c = Filename.concat t "c" in
  let q = Filename.quote in
  let has needle text = match Str.search_forward (Str.regexp_string needle) text 0 with _ -> true | exception Not_found -> false in
  let path = Printf.sprintf "TMPDIR=%s MARCH_HOME=%s MARCH_STDLIB=%s MARCH_RUNTIME_DIR=%s PATH=%s:\"$PATH\"" (q (Filename.concat c "tmp")) (q (Filename.concat c "mh")) (q (resolve "MARCH_TEST_STDLIB_DIR")) (q (resolve "MARCH_TEST_RUNTIME_DIR")) (q (Filename.concat c "bin")) in
  (* calls.log says how the compiler was asked, which differs on purpose. *)
  let inspect = "rm -f calls.log old; ls tmp; for f in $(find . -name '*.json' -o -name '*.sh' -o -name '*.service' -o -name ran | grep -v '^./bin' | sort); do echo \"== $f\"; cat \"$f\"; done; find . -name mh -prune -o -print | sort" in
  let outcome ?(old = false) ~march ~tree ~dir ~form bin =
    fresh_outcome t ~setup:("mkdir -p tmp mh && " ^ (if old then old_march else march) ^ " && " ^ tree) ~inspect ~dir ~env:("FORGE_MARCH_BIN=" ^ bin ^ " " ^ path) (forge ^ " topology " ^ form) in
  let seen = List.map (fun w -> (w, ref 0)) [ "topology ok: 1 role, 2 pools"; "\"source\": \"compiler\""; "\"source\": \"names\""; "wrote files/"; "mine\n{"; "ufw allow 443/tcp"; "\"IO.FileRead(\\\"/a\\\\\\\\b\\\")\"" ] in
  let said = List.map (fun w -> (w, ref 0))
      [ "derived caps unavailable: the program does not typecheck"; "derived caps unavailable: the compiler did not produce its analysis (exit 4)"; "derived caps unavailable: no entry file"; "no overlay topology.none.toml"; "no generator 'other'"; "no topology.toml"; "could not parse bad.march"; "topology check failed (1 error)"; "topology check failed (3 errors)"; "march: a word about" ] in
  List.iter
    (fun (name, dir, answer, tree, forms) ->
      List.iter
        (fun form ->
          let march = topology_march answer in
          let where = Printf.sprintf "%s, `forge topology %s`" name form in
          let ((_, out, err, left) as ocaml) = outcome ~march ~tree ~dir ~form "off" in
          check_same_outcome where ocaml (outcome ~march ~tree ~dir ~form march_forge);
          if name = "a shop" && (form = "check" || form = "gen mine") then begin
            (* The OCaml code does it, once. *)
            let old = outcome ~old:true ~march ~tree ~dir ~form "off" in
            check_same_outcome (where ^ ", with an old compiler") old (outcome ~old:true ~march ~tree ~dir ~form march_forge)
          end;
          if name = "a plugin that fails" && not (has "== ./ran\nran\n.\n" left) then Alcotest.failf "%s: the plugin did not run once:\n%s" where left;
          List.iter (fun (w, n) -> if has w out then incr n) seen;
          List.iter (fun (w, n) -> if has w err then incr n) said)
        forms)
    topology_trees;
  List.iter (fun (w, n) -> if !n = 0 then Alcotest.failf "no run printed %S" w) (seen @ said);
  (* The compiler's own answer, in both forms. *)
  let march = real_march () in
  let tree = Printf.sprintf "cp -r %s p" (q (resolve "TOPOLOGY_APP_DIR")) in
  let ((status, out, _, _) as ocaml) = outcome ~march ~tree ~dir:"p" ~form:"export" "off" in
  check_same_outcome "the example app, `forge topology export`" ocaml (outcome ~march ~tree ~dir:"p" ~form:"export" march_forge);
  if status <> 0 || not (has "\"source\": \"compiler\"" out) || has "\"source\": \"names\"" out then Alcotest.failf "the compiler derived nothing:\n%s" out;
  ignore (Sys.command (Printf.sprintf "rm -rf %s" (q t)))

(* ── `forge run` on a topology app ────────────────────────────────────── *)

(* A `march` that makes a program which says how it was started: its pools,
   name, labels and the rest.  In pool `bad` it exits with 3,
   and in `slow` it takes three seconds to stop.  Ports
   differ from run to run, so [masked] hides them, and the compiler's grant, which
   only OCaml forge passes on. *)
let topology_program =
  march_script
    [ "while [ $# -gt 0 ]; do [ \"$1\" = -o ] && out=$2; [ \"$1\" = --compile ] && compile=1; last=$1; shift; done";
      "[ -n \"$compile\" ] || exit 0"; "[ ! -f \"$(dirname \"$0\")/../fails\" ] || { echo 'made up' >&2; exit 1; }";
      "cat > \"$out\" <<'END'"; "#!/bin/sh"; "echo \"I am $0\""; "env | grep '^MARCH_[NPCTGH]' | grep -v 'MARCH_HOME=' | sort";
      "[ \"$MARCH_POOLS\" != slow ] || { trap 'sleep 3; exit 0' TERM; while :; do sleep 0.1; done; }"; "[ \"$MARCH_POOLS\" != bad ] || { sleep 1; exit 3; }"; "END"; "chmod +x \"$out\"" ]

let topology_run_trees =
  let all = String.concat " && " in
  let roles = "[roles]\n\"Sale.Till\" = { body = \"Shop.Till.serve\", capacity = 8, place = { on = \"lead\" } }\n\n" in
  let edge = "[pool.edge]\nstart = \"Shop.start\"\nhosts = [\"m@one\"]\n\n" in
  let core = "[pool.core]\nserves = \"*\"\nhosts = [{ host = \"m@two\", labels = [\"lead\", \"big\"] }, { host = \"m@three\" }]\n" in
  let toml = roles ^ edge ^ core in
  let project ?(manifest = "") ?(toml = toml) () =
    all [ topology_program; check_file "p/forge.toml" ("[package]\nname = \"shop\"\n" ^ manifest); check_file "p/lib/shop.march" topology_source; check_file "p/topology.toml" toml ] in
  let both = [ "run"; "run --processes" ] in
  let dep = "[deps]\nd = { path = \"../d\" }\n" in
  let dependency = all [ check_file "d/forge.toml" "[package]\nname = \"d\"\nhue = 1\n"; check_file "d/lib/d.march" (good "D") ] in
  let isolated = roles ^ "[pool.edge]\nstart = \"Shop.start\"\nisolate = true\n\n[pool.spare]\nisolate = true\n\n" ^ core in
  [ ("a shop", "p", project ~manifest:"colour = 1\n" (),
     [ "run"; "run --compiled"; "run --processes"; "run --processes --hot-reload"; "run --hot-reload"; "run --dump-phases --processes"; "run --grant IO.Console" ]);
    ("in lib/", "p/lib", project (), both);
    ("an old compiler", "p", all [ "touch old"; project ~manifest:"colour = 1\n" () ], both);
    ("isolated pools", "p", project ~toml:isolated (), both); ("only isolated pools", "p", project ~toml:"[pool.a]\nisolate = true\n[pool.b]\nisolate = true\n" (), both);
    ("isolated pools and a dependency", "p", all [ project ~manifest:dep ~toml:isolated (); dependency ], both);
    ("a control plane", "p", project ~toml:(toml ^ "[control]\ncandidates = \"lead\"\n[drain]\nhard_ms = 700\n") (), both);
    ("a hot reload section", "p", project ~manifest:"[hot-reload]\nmodule_prefix = \"Shop.Till\"\npublic_key = \"a+b/c=\"\n" (), [ "run --processes --hot-reload" ]);
    ("a hot reload of what does not parse", "p", all [ project (); check_file "p/lib/shop.march" "mod Shop do\n  fn f( do\nend\n" ], [ "run --processes --hot-reload" ]);
    ("an overlay", "p", all [ project (); check_file "p/topology.dev.toml" "[pool.edge]\nhosts = [{ host = \"x\", labels = [\"l1\"] }, { host = \"y\" }]\n"; check_file "p/topology.wrong.toml" "[pool.edge]\nstart = \"Shop.gone\"\ncolour = 1\n" ],
     List.concat_map (fun e -> List.map (fun f -> f ^ " --env " ^ e) both) [ "dev"; "wrong"; "none" ]);
    ("a pool that fails", "p", project ~toml:(toml ^ "[pool.bad]\n") (), [ "run --processes"; "run" ]);
    ("a pool that takes its time to drain", "p", project ~toml:"[pool.slow]\n[pool.bad]\n[drain]\nsoft_ms = 1000\nhard_ms = 3000\n" (), [ "run --processes --fail-fast" ]);
    ("two labels", "p", project ~toml:(String.trim roles ^ "\n\"Sale.Buyer\" = { body = \"Shop.Till.serve\", capacity = 1, place = { on = \"alone\" } }\n\n" ^ edge ^ core ^ "[pool.last]\nhosts = [{ host = \"m@four\", labels = [\"alone\"] }]\nserves = [\"Sale.Buyer\"]\n") (), [ "run" ]);
    ("a topology that is not TOML", "p", project ~toml:"[roles]\nx\n" (), both); ("one with errors", "p", project ~toml:"[pool.p]\nstart = \"Shop.gone\"\n" (), both);
    ("a build that fails", "p", all [ "touch fails"; project () ], both); ("no pools", "p", project ~toml:"[drain]\nsoft_ms = 1\n" (), both);
    ("no entry file", "p", all [ project (); "mv p/lib/shop.march p/lib/store.march" ], both); ("a library", "p", project ~manifest:"type = \"lib\"\n" (), both);
    ("a dependency that is not there", "p", project ~manifest:dep (), both) ]

(* Two processes print at the same time: their lines are sorted, forge's own are not. *)
let masked = "sed -E 's/127\\.0\\.0\\.1:[0-9]+/ADDR/g; s/PORT=[0-9]+/PORT=P/; s/port [0-9]+/port P/; s/[0-9]+\\.[0-9]+s/T s/; s/compile\\.[0-9]+/compile.N/; s/ grant: .*//'"

let test_topology_run_agrees () =
  let forge = Filename.quote (resolve "MARCH_TEST_FORGE_BIN") and march_forge = Filename.quote (forge_march_program ()) in
  let t = Filename.temp_dir "forge_march_topology_run" "" in
  let c = Filename.concat t "c" and q = Filename.quote in
  let has needle text = match Str.search_forward (Str.regexp_string needle) text 0 with _ -> true | exception Not_found -> false in
  let env = Printf.sprintf "TMPDIR=%s MARCH_HOME=%s PATH=%s:\"$PATH\"" (q (Filename.concat c "tmp")) (q (Filename.concat c "mh")) (q (Filename.concat c "bin")) in
  let inspect =
    Printf.sprintf "ls tmp; { cat calls.log; for f in $(find p -name '*.log' -o -name topology.json | sort); do echo \"== $f\"; cat \"$f\"; done; } 2>&1 | %s; find . -path ./mh -prune -o -print | sort" masked in
  let outcome ~tree ~dir ~form bin =
    let run = Printf.sprintf "%s %s > ../all.txt 2> ../err.txt; s=$?; grep -v '^\\[' ../all.txt | %s; grep '^\\[' ../all.txt | %s | sort; cat ../err.txt >&2; exit $s" forge form masked masked in
    fresh_outcome t ~setup:("mkdir -p tmp mh p && " ^ tree) ~inspect ~dir ~env:("FORGE_MARCH_BIN=" ^ bin ^ " " ^ env) ("sh -c " ^ q run) in
  let seen =
    List.map (fun w -> (w, ref 0))
      [ "MARCH_NODE_LABELS=lead\n"; "MARCH_NODE_LABELS=lead,big"; "MARCH_NODE_LABELS=l1\n"; "MARCH_POOLS=spare"; "MARCH_NODE_LABELS=alone,lead"; "slow-1 exited 0"; "I am"; "shop-shared"; "shop-edge"; "MARCH_GRANT=IO.Console"; "MARCH_CONTROL_PORT_OFFSET=1000"; "MARCH_HOT_RELOAD_SOCKET";
        "--hot-reload Shop "; "--hot-reload Shop.Till --signing-pubkey"; "--topology-pools"; "bad-1 exited 3"; "1 of 4 processes did not exit cleanly"; "topology check failed\n"; "topology check failed (1 error)"; "does not parse"; "no overlay topology.none.toml"; "exited with code 1"; "this is a library" ] in
  List.iter
    (fun (name, dir, tree, forms) ->
      List.iter
        (fun form ->
          let where = Printf.sprintf "%s, `forge %s`" name form in
          let ((_, out, err, left) as ocaml) = outcome ~tree ~dir ~form "off" in
          check_same_outcome where ocaml (outcome ~tree ~dir ~form march_forge);
          List.iter (fun (w, n) -> if List.exists (has w) [ out; err; left ] then incr n) seen)
        forms)
    topology_run_trees;
  List.iter (fun (w, n) -> if !n = 0 then Alcotest.failf "no run printed %S" w) seen;
  ignore (Sys.command (Printf.sprintf "rm -rf %s" (q t)))

(* ── `forge release build` ────────────────────────────────────────────── *)

(* A `march` that makes the program and, for a patch, its manifest and
   schemas.  It says what a pool may do only when the digest it is given is
   there, as the real one does, and which toolchain it belongs to. *)
let release_march =
  march_script
    [ "[ \"$1\" != --version ] || { echo \"march of $(basename \"$(dirname \"$(dirname \"$0\")\")\")\"; echo more; exit 0; }"; "top=$(dirname \"$0\")/..";
      "[ \"$1\" != --topology ] || { [ -f \"$2\" ] || exit 4; [ \"$3\" = --topology-derived ] && printf 'march-topology-derived 1\\nderived\\npool\\tcore\\ncap\\tIO.Console\\n' || printf '{\"module\":null,\"topology\":{\"version\":1,\"pools\":{\"core\":{\"caps\":[\"IO.Console\"],\"initiates\":[]}}}}'; exit 0; }";
      "while [ $# -gt 0 ]; do [ \"$1\" = -o ] && out=$2; [ \"$1\" = --compile ] && compile=1; [ \"$1\" = --compile-so ] && so=1; shift; done"; "[ -n \"$compile\" ] || exit 0";
      "[ ! -f \"$top/fails\" ] || { echo 'made up' >&2; exit 3; }"; "echo \"program\" > \"$out\"; [ -n \"$so\" ] || exit 0";
      "[ ! -f \"$top/no_so\" ] || { echo 'no patch' >&2; exit 5; }"; "[ -f \"$top/no_manifest\" ] || printf '# march-hcr-manifest v2\\n%s\\nf a b\\n' \"$(cat \"$top/hash\" 2>/dev/null || echo '# cas_hash  abc123 ')\" > \"$out.hcr_manifest\"";
      "[ ! -f \"$top/schemas\" ] || echo '{}' > \"$out.schemas.json\"" ]

let release_trees =
  let all = String.concat " && " in
  let app ?(name = "p") ?(rest = "") ?(more = "") () = all [ check_file "p/forge.toml" (Printf.sprintf "[package]\nname = \"%s\"\nversion = \"0.3.0\"\n%s%s" name rest more); check_file (Printf.sprintf "p/lib/%s.march" name) (good "P") ] in
  let hot ?(more = "") () = app ~more:("[hot-reload]\nmodule_prefix = \"P q\"\npublic_key = \"a+b/c=\"\n" ^ more) () in
  let etc = all [ check_file "p/release/etc/policy" "allow all\n"; check_file "p/release/etc/shell_policy" "x"; check_file "p/release/etc/env" "\n A=1 \nB=@ROOT@/x\n\n" ] in
  let shop ?(more = "") ?(toml = "") () =
    all [ check_file "p/forge.toml" ("[package]\nname = \"shop\"\nversion = \"1.0.0\"\n" ^ more); check_file "p/lib/shop.march" topology_source;
          check_file "p/topology.toml" ("[roles]\n\"Sale.Till\" = { body = \"Shop.Till.serve\", capacity = 8 }\n\n[pool.core]\nserves = \"*\"\n\n[pool.idle]\n" ^ toml) ] in
  let dep = all [ check_file "d/forge.toml" "[package]\nname = \"d\"\nhue = 1\n"; check_file "d/lib/d.march" (good "D") ] and on_d = "[deps]\nd = { path = \"../d\" }\n" in
  let once = [ "$F release build" ] in
  let pinned = "mkdir -p mh/versions/v1.3.0/bin && cp bin/march mh/versions/v1.3.0/bin/march && echo v1.3.0 > p/.march-version" in
  [ ("an app", app ~rest:"colour = 1\n" (), [ "$F release build"; "$F release build --tar"; "$F release build --profile debug"; "$F release build --profile 'x\"y'"; "$F release build --target linux/amd64"; "$F release build --target linux/x86_64 --tar"; "$F release build --target linux-arm64"; "cd lib && $F release build"; "$F release build && touch \"$(echo .march/release/*/bin)/old\" && $F release build" ]);
    ("files of its own", all [ app (); etc ], once); ("an empty env", all [ app (); check_file "p/release/etc/env" "" ], once); ("an env of blanks", all [ app (); check_file "p/release/etc/env" " \n" ], once);
    ("a library", app ~rest:"type = \"lib\"\n" (), once); ("a tool", app ~rest:"type = \"tool\"\n" (), once); ("a name with a blank", app ~name:"a b" (), once); ("a name with a dash first", app ~name:"-a" (), once); ("dots in the name", app ~name:"a.b_c-D9" (), once);
    ("no project", "true", once); ("a build that fails", all [ "touch fails"; app () ], once); ("no entry file", all [ app (); "mv p/lib/p.march p/lib/q.march" ], once);
    ("hot reload", hot (), [ "$F release build"; "$F release build --profile debug --tar"; "$F release build --target linux/amd64" ]); ("hot reload with schemas", all [ "touch schemas"; hot () ], once); ("hot reload for another platform", hot ~more:"target = \"linux/amd64\"\n" (), once);
    ("a key and no module", app ~more:"[hot-reload]\npublic_key = \"k\"\n" (), once); ("hot reload and C code", all [ hot ~more:"[[ffi]]\nsources = [\"shim.c\"]\nlink = [\"-lm\"]\n" (); check_file "p/shim.c" "int x;\n" ], once);
    ("hot reload and a dependency", all [ hot ~more:on_d (); dep ], once); ("a patch that fails", all [ "touch no_so"; hot () ], once); ("no manifest", all [ "touch no_manifest"; hot () ], once); ("a manifest without a hash", all [ "echo '# cas_hash' > hash"; hot () ], once); ("a manifest with two", all [ "printf '# cas_hash one\\n  # cas_hash two\\n' > hash"; hot () ], once);
    ("a topology", shop (), [ "$F release build"; "$F release build && $F release build" ]); ("a topology that drains", shop ~toml:"[drain]\nsoft_ms = 1001\nhard_ms = 9000\n" (), once); ("one that has to stop", shop ~toml:"[drain]\nhard_ms = 120000\n" (), once);
    ("a topology and a dependency", all [ shop ~more:on_d (); dep ], once); ("a topology and an old compiler", all [ "touch old"; shop () ], once); ("a topology that is wrong", shop ~toml:"[pool.x]\nstart = \"Shop.gone\"\n" (), once); ("one that cannot be read", shop ~toml:"[pool.x]\nreplicas = 0\nzz = 1\n" (), once);
    ("a pinned toolchain", all [ app (); pinned ], once) ]

let test_release_build_agrees () =
  let forge = Filename.quote (resolve "MARCH_TEST_FORGE_BIN") and march_forge = Filename.quote (forge_march_program ()) in
  let t = Filename.temp_dir "forge_march_release" "" in
  let c = Filename.concat t "c" and q = Filename.quote in
  let has needle text = match Str.search_forward (Str.regexp_string needle) text 0 with _ -> true | exception Not_found -> false in
  let env = Printf.sprintf "F=%s TMPDIR=%s MARCH_HOME=%s PATH=%s:\"$PATH\"" forge (q (Filename.concat c "tmp")) (q (Filename.concat c "mh")) (q (Filename.concat c "bin")) in
  let masked = "sed -E 's/compile\\.[0-9]+/compile.N/g; s/^built_at=[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$/built_at=NOW/; s/forge_launcher[0-9a-z]+/LAUNCHER/g'" in
  let inspect =
    Printf.sprintf "ls tmp; { cat calls.log mh/versions/*/calls.log; find p/.march/release p/.march/release-tmp -type f ! -name '*.tar.gz' | sort | while read -r f; do echo \"== $(stat -c %%a \"$f\") $f\"; cat \"$f\"; done; for f in p/.march/release/*.tar.gz; do tar tzf \"$f\" | sort; done; } 2>&1 | grep -v '^march topology-index\\|--topology-derived\\|--emit-core-ast' | %s; find . -path ./mh -prune -o -print | sort" masked in
  let outcome ~tree ~form bin =
    fresh_outcome t ~setup:("mkdir -p tmp mh p && " ^ release_march ^ " && printf '#!/bin/sh\\n' > bin/zig && chmod +x bin/zig && " ^ tree) ~inspect ~dir:"p" ~env:("FORGE_MARCH_BIN=" ^ bin ^ " " ^ env)
      ("sh -c " ^ q (Printf.sprintf "( %s ) > ../said.txt; s=$?; sed -E 's/[0-9]+\\.[0-9]+s$/T s/' ../said.txt; rm ../said.txt; exit $s" form)) in
  let seen =
    List.map (fun w -> (w, ref 0))
      [ ".tar.gz"; "target=linux-amd64"; "target=linux-arm64"; "profile=debug"; "MARCH_STOP_GRACE=30"; "MARCH_STOP_GRACE=2"; "MARCH_STOP_GRACE=120"; "\nA=1 \nB=@ROOT@/x\n"; "allow all"; "cas_hash=abc123"; "cas_hash=two"; "cas_hash=-"; "== 755 p/.march/release/"; "compiler=march of v1.3.0"; "compiler=march of c";
        "\"source\": \"compiler\""; "unknown profile \"x\\\"y\""; "a library has no binary"; "\"a b\" is not usable"; "build failed (exit 5)"; "no manifest at"; "missing # cas_hash line"; "topology check failed:"; "--ffi-c"; ".schemas.json"; "APP='a.b_c-D9'" ] in
  List.iter
    (fun (name, tree, forms) ->
      List.iter
        (fun form ->
          let where = Printf.sprintf "%s, `%s`" name form in
          let ((status, out, err, left) as ocaml) = outcome ~tree ~form "off" in
          check_same_outcome where ocaml (outcome ~tree ~form march_forge);
          (* The first build of a topology asks the compiler as the second does. *)
          if status = 0 && has "topology.json" left && not (has "\"source\": \"compiler\"" left) then Alcotest.failf "%s: the compiler's answer is missing" where;
          (* A program for this machine has a manifest for this machine. *)
          if name = "hot reload for another platform" && has "--target" left then Alcotest.failf "%s: the manifest is for another platform" where;
          List.iter (fun (w, n) -> if List.exists (has w) [ out; err; left ] then incr n) seen)
        forms)
    release_trees;
  List.iter (fun (w, n) -> if !n = 0 then Alcotest.failf "no run printed %S" w) seen;
  ignore (Sys.command (Printf.sprintf "rm -rf %s" (q t)))

(* ── `forge deploy --plan` ────────────────────────────────────────────── *)

(* The rules are compared in test_deploy_plan.ml.  This is the command, with
   the real compiler: it builds the example app for a host that never answers
   (the `ssh` here fails), first with nothing deployed, then with that build
   recorded as deployed, then after changes to the code, an actor's state, a
   protocol and the topology. *)
let test_deploy_plan_agrees () =
  let forge = Filename.quote (resolve "MARCH_TEST_FORGE_BIN") in
  let t = Filename.temp_dir "forge_march_deploy" "" in
  let q = Filename.quote in
  let has needle text = match Str.search_forward (Str.regexp_string needle) text 0 with _ -> true | exception Not_found -> false in
  let sh what cmd = if Sys.command (Printf.sprintf "cd %s && ( %s ) > setup.log 2>&1" (q t) cmd) <> 0 then Alcotest.failf "%s:\n%s" what (read (Filename.concat t "setup.log")) in
  (* FORGE_DEPLOY_NATIVE: no zig, when the host is like this machine. *)
  let env bin =
    Printf.sprintf "HOME=%s/home MARCH_HOME=%s/mh MARCH_STDLIB=%s MARCH_RUNTIME_DIR=%s FORGE_DEPLOY_NATIVE=1 FORGE_MARCH_TRACE=1 FORGE_MARCH_BIN=%s PATH=%s/bin:\"$PATH\"" (q t) (q t)
      (q (resolve "MARCH_TEST_STDLIB_DIR")) (q (resolve "MARCH_TEST_RUNTIME_DIR")) bin (q t) in
  sh "setup" (String.concat " && "
    [ "mkdir -p bin home"; "ln -s " ^ q (resolve "MARCH_TEST_BIN") ^ " bin/march"; "printf '#!/bin/sh\\nexit 255\\n' > bin/ssh"; "chmod +x bin/ssh";
      "cp -r " ^ q (resolve "TOPOLOGY_APP_DIR") ^ " p"; "chmod -R u+w p"; "mkdir -p p/.forge/hosts";
      check_file "p/topology.prod.toml" "[pool.back]\nhosts = [{ host = \"root@web-1\", labels = [\"db\"] }]\n\n[backend]\nkind = \"ssh\"\n";
      "target=$(uname -sm | sed 's/^Linux x86_64$/linux\\/amd64/; s/^Linux aarch64$/linux\\/arm64/; s/^Darwin arm64$/darwin\\/arm64/; s/^Darwin x86_64$/darwin\\/amd64/')";
      "printf '{\"version\":1,\"env\":\"prod\",\"hosts\":[{\"host\":\"root@web-1\",\"pool\":\"back\",\"node\":\"back-web-1\",\"target\":\"%s\",\"triple\":\"\",\"uname\":\"\",\"initialized_at\":1}]}' \"$target\" > p/.forge/hosts/prod.json";
      Printf.sprintf "cd p && env %s %s hot-reload keygen" (env "off") forge ]);
  let plan ~form bin =
    let file n = Filename.concat t n in
    (try Sys.remove (file "p/.forge/deploy/prod/build/plan.json") with Sys_error _ -> ());
    let status = Sys.command (Printf.sprintf "cd %s/p && env %s %s %s > ../out.txt 2> ../err.txt" (q t) (env bin) forge form) in
    (status, read (file "out.txt"), read (file "err.txt")) in
  let same ?(form = "deploy --env prod --plan") what subs =
    let (s1, o1, _) = plan ~form "off" in
    let (s2, o2, e2) = plan ~form (q (forge_march_program ())) in
    Alcotest.(check string) (what ^ ": the plan") o1 o2;
    Alcotest.(check (pair int int)) (what ^ ": the status") (0, 0) (s1, s2);
    if not (has "forge: running" e2 && Sys.file_exists (Filename.concat t "p/.forge/deploy/prod/build/plan.json")) then Alcotest.failf "%s: the March program did not answer:\n%s" what e2;
    List.iter (fun sub -> if not (has sub o2) then Alcotest.failf "%s: no %S in\n%s" what sub o2) subs in
  same "nothing deployed" [ "nothing has been deployed to this environment yet"; "pool back (build shared, 1 host): restart" ];
  (* What forge records after a deploy (Cmd_deploy.record). *)
  sh "record" (String.concat " && "
    [ "cd p/.forge/deploy/prod"; "cp build/shared-*/patch.so.hcr_manifest shared.hcr_manifest"; "cp build/shared-*/patch.so.schemas.json shared.schemas.json"; "cp -r build/protocols protocols";
      "cp ../../topology.json topology.json"; "echo '{\"back\":{\"caps\":[\"IO.Console\"],\"initiates\":[]},\"front\":{\"caps\":[\"IO.Console\"],\"initiates\":[\"Echo.Client\"]}}' > derived.json" ]);
  same "the same again" [ "1. What changed\n  nothing"; "front derived caps (D26) widens to" ];
  sh "edit" (String.concat " && "
    [ "cd p"; "sed -i.bak -e 's/back: echo /back: said /' -e 's/state { total : Int,/state { total : Int, seen : Int,/' -e 's/{ total: 0,/{ total: 0, seen: 0,/' -e 's/    total: Counter -> Client : Int/    total: Counter -> Client : String/' -e 's/send_Total(s, st, t)/send_Total(s, st, int_to_string(t))/' -e '/Count_Client.recv_Total/,$s/\"v\", m)/\"v\", string_byte_length(m))/' src/topology_app.march";
      "sed -i.bak 's/capacity = 8 }/capacity = 9 }/' topology.toml" ]);
  same ~form:"deploy --env prod --plan --grant-cap IO --no-new-slots" "after the changes"
    [ "changed: $lam0_Back_serve_one"; "state changed (+seen : Int)"; "protocol Count: fingerprint"; "placement: Echo.Server: capacity 8 -> 9"; "granted by --grant-cap" ];
  ignore (Sys.command (Printf.sprintf "rm -rf %s" (q t)))

(* ── `forge phases` ───────────────────────────────────────────────────── *)

(* Start the server in [dir], ask it [requests] one after another (each on a
   connection of its own, whose whole answer is read), press Ctrl-C, and give
   the answers, how it ended and what it printed. *)
let phases_outcome ?(silent = false) ~dir ~bin ~port requests =
  let out = Filename.concat dir "out.txt" and forge = resolve "MARCH_TEST_FORGE_BIN" in
  let env = Array.append [| "FORGE_MARCH_BIN=" ^ bin; "TMPDIR=" ^ Filename.concat dir "tmp"; "PATH=" ^ Filename.concat dir "bin" ^ ":" ^ Sys.getenv "PATH" |]
      (Array.of_list (List.filter (fun kv -> not (List.exists (fun p -> String.starts_with ~prefix:p kv) [ "FORGE_MARCH_BIN="; "TMPDIR="; "PATH=" ])) (Array.to_list (Unix.environment ())))) in
  let pid = match Unix.fork () with
    | 0 ->
      (try
         ignore (Unix.setsid ()); Unix.chdir (Filename.concat dir "p");
         let fd = Unix.openfile out [ Unix.O_WRONLY; Unix.O_CREAT; Unix.O_TRUNC ] 0o644 in
         Unix.dup2 fd Unix.stdout; Unix.dup2 fd Unix.stderr;
         Unix.execve forge [| "forge"; "phases"; "--port"; string_of_int port |] env
       with _ -> Unix._exit 127)
    | pid -> pid in
  let connect host =
    let s = Unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
    match Unix.connect s (Unix.ADDR_INET (Unix.inet_addr_of_string host, port)) with
    | () -> Unix.setsockopt_float s Unix.SO_RCVTIMEO 20.; Some s | exception Unix.Unix_error _ -> Unix.close s; None in
  let rec first tries = match connect "127.0.0.1" with
    | Some s -> s
    | None when tries = 0 -> Unix.kill (-pid) Sys.sigkill; Alcotest.failf "the server never answered:\n%s" (read out)
    | None -> Unix.sleepf 0.1; first (tries - 1) in
  let talk s request =
    ignore (Unix.write_substring s request 0 (String.length request));
    let ic = Unix.in_channel_of_descr s in
    let answer = try In_channel.input_all ic with Sys_error e -> e | Sys_blocked_io -> "no answer" in
    close_in_noerr ic; answer in
  (* A connection that never asks for anything, as browsers open them. *)
  let waiting = if silent then Some (first 100) else None in
  let answers = List.map (fun r -> talk (first 100) r) requests in
  Option.iter Unix.close waiting;
  (* Another address of this machine, where a server for the network answers too. *)
  let outside = match connect "127.0.0.2" with Some s -> Unix.close s; true | None -> false in
  Unix.kill (-pid) Sys.sigint;
  let rec ended tries = match Unix.waitpid [ Unix.WNOHANG ] pid with
    | 0, _ when tries = 0 -> Unix.kill (-pid) Sys.sigkill; ignore (Unix.waitpid [] pid); "still running after Ctrl-C"
    | 0, _ -> Unix.sleepf 0.1; ended (tries - 1)
    | _, Unix.WSIGNALED n when n = Sys.sigint -> "interrupted"
    | _, Unix.WSIGNALED n -> Printf.sprintf "signal %d" n
    | _, (Unix.WEXITED n | Unix.WSTOPPED n) -> Printf.sprintf "exit %d" n in
  let status = ended 100 in
  (answers, outside, status, read out, Array.to_list (Sys.readdir (Filename.concat dir "tmp")))

let test_phases_agrees () =
  let march_forge = forge_march_program () in
  let dir = Filename.temp_dir "forge_march_phases" "" in
  let q = Filename.quote in
  let free () =
    let s = Unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
    Unix.bind s (Unix.ADDR_INET (Unix.inet_addr_loopback, 0));
    let p = match Unix.getsockname s with Unix.ADDR_INET (_, p) -> p | _ -> assert false in
    Unix.close s; p in
  if Sys.command (Printf.sprintf "cd %s && mkdir -p bin tmp p/march-phases && printf '#!/bin/sh\\necho \"opened $1\"\\n' | tee bin/open > bin/xdg-open && chmod +x bin/*" (q dir)) <> 0 then Alcotest.fail "setup";
  let get p = Printf.sprintf "GET %s HTTP/1.1\r\nHost: localhost\r\n\r\n" p in
  let requests = [ get "/"; get "/index.html?x=1&y"; get "/phases.json"; get "/phases.json?v=2"; get "/../forge.toml"; get "//"; "nonsense\r\n\r\n"; "GET /\n\n"; "\n"; "POST /phases.json HTTP/1.1\r\n\r\n" ] in
  let json = Filename.concat dir "p/march-phases/phases.json" in
  let compare_on what =
    let port = free () in
    let run bin = phases_outcome ~dir ~bin ~port requests in
    let a1, o1, s1, t1, l1 = run "off" in
    let a2, o2, s2, t2, l2 = run march_forge in
    List.iteri (fun i (x, y) -> if x <> y then Alcotest.failf "%s, request %d: %d bytes from OCaml, %d from March" what i (String.length x) (String.length y)) (List.combine a1 a2);
    Alcotest.(check string) (what ^ ": what it prints") t1 t2; Alcotest.(check string) (what ^ ": how it ends") s1 s2;
    Alcotest.(check string) (what ^ ": Ctrl-C") "interrupted" s1;
    Alcotest.(check (pair bool bool)) (what ^ ": only this machine can connect") (false, false) (o1, o2);
    Alcotest.(check (pair (list string) (list string))) (what ^ ": temporary files") ([], []) (l1, l2);
    a1 in
  let answers = compare_on "no phases.json" in
  if not (String.starts_with ~prefix:"HTTP/1.1 404" (List.nth answers 2)) then Alcotest.fail "no 404 without phases.json";
  write json ("{\"é\": \"" ^ String.make 9_000_000 'x' ^ "\"}");
  let answers = compare_on "a large phases.json" in
  if String.length (List.nth answers 2) < 9_000_000 then Alcotest.fail "the whole phases.json did not arrive";
  (* The OCaml server waits for a silent client for good; this one does not. *)
  let started = Unix.gettimeofday () in
  let a, _, _, _, _ = phases_outcome ~silent:true ~dir ~bin:march_forge ~port:(free ()) [ get "/nothing" ] in
  if not (String.ends_with ~suffix:"Not found" (List.hd a)) || Unix.gettimeofday () -. started > 30. then Alcotest.failf "a silent client holds up the next one: %S" (List.hd a);
  (* A port that is taken. *)
  let s = Unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
  Unix.bind s (Unix.ADDR_INET (Unix.inet_addr_loopback, 0)); Unix.listen s 1;
  let port = match Unix.getsockname s with Unix.ADDR_INET (_, p) -> p | _ -> assert false in
  let taken bin = run_in dir ("p", Printf.sprintf "HOME=%s TMPDIR=%s FORGE_MARCH_BIN=%s" (q dir) (q (Filename.concat dir "tmp")) (q bin), Printf.sprintf "%s phases --port %d" (q (resolve "MARCH_TEST_FORGE_BIN")) port) in
  let (status, _, err) as ocaml = taken "off" in
  Alcotest.(check (triple int string string)) "a taken port" ocaml (taken march_forge);
  Alcotest.(check (pair int string)) "a taken port" (1, Printf.sprintf "error: cannot listen on port %d: is it in use?\n" port) (status, err);
  Unix.close s;
  ignore (Sys.command (Printf.sprintf "rm -rf %s" (q dir)))

(* ── The sandbox of `forge cap run` ───────────────────────────────────── *)

let sandbox_probe = {|mod SandboxProbe do
  needs IO.Console
  needs IO.FileRead
  needs IO.Process

  type Case = { caps : List(String), binary : String, args : List(String), facts : ForgeCapSandbox.CsFacts }

  pfn out(kind : String, text : String) : Unit do
    Authority.ignore(println(kind ++ " " ++ ForgeText.quoted(text)))
    ()
  end

  pfn shown(v : Option(String)) : String do Option.unwrap_or(v, "none") end

  pfn run(c : Case) : Unit do
    let f = c.facts
    out("case", string_join(c.caps, ","))
    out("profile", ForgeCapSandbox.profile(f, c.caps, c.binary))
    out("flags", string_join(ForgeCapSandbox.bwrap_flags(f, c.caps, c.binary), " "))
    List.each([ForgeCapSandbox.CsSbpl, ForgeCapSandbox.CsBwrap, ForgeCapSandbox.CsNone], fn b ->
      out("notes", string_join(ForgeCapSandbox.scope_notes(b, f, c.caps), "|"))
      out("command", shown(ForgeCapBinary.command(b, f, c.caps, c.binary, c.args, "/tmp/a b.sb"))))
  end

  pfn go(lines : List(String), c : Case) : Unit do
    let f = c.facts
    match lines do
      Nil -> ()
      Cons(l, rest) ->
        match List.map(ForgeText.split_on(l, 9), fn x -> ForgeFacts.unescape(x)) do
          ["parent", k, p] -> go(rest, { c with facts: { f with parents: Cons((k, p), f.parents) } })
          Cons("reads", ds) -> go(rest, { c with facts: { f with reads: Some(ds) } })
          Cons("writes", ds) -> go(rest, { c with facts: { f with writes: Some(ds) } })
          ["narrow-nothing"] -> go(rest, { c with facts: { f with reads: None, writes: None } })
          Cons("program", Cons(b, args)) -> go(rest, { c with binary: b, args: args })
          ["advisory", cap] ->
            List.each([ForgeCapSandbox.CsSbpl, ForgeCapSandbox.CsBwrap, ForgeCapSandbox.CsNone], fn b -> out("advisory", shown(ForgeCapSandbox.advisory(b, cap))))
            go(rest, c)
          Cons("run", caps) ->
            run({ c with caps: caps })
            go(rest, c)
          _ -> go(rest, c)
        end
    end
  end

  fn main() do
    match Authority.must(Process.argv()) do
      Cons(_, Cons(path, _)) ->
        match File.read(path) do
          Ok(Ok(text)) -> go(ForgeText.split_on(text, 10), { caps: Nil, binary: "", args: Nil, facts: { parents: Nil, reads: None, writes: None } })
          _ -> Authority.ignore(IO.warn("no cases"))
        end
      _ -> Authority.ignore(IO.warn("no file"))
    end
  end
end
|}

(* Every set of the capabilities with a rule of their own, with each kind of
   declared directory: a sandbox that is wider in one of them is a hole. *)
let test_sandbox_agrees () =
  let input = Buffer.create 1_000_000 and want = Buffer.create 10_000_000 in
  let line fields = Buffer.add_string input (String.concat "\t" (List.map field fields) ^ "\n") in
  let say kind text = Buffer.add_string want (Printf.sprintf "%s %S\n" kind text) in
  let module S = Cap_sandbox in
  let backends = [ S.Sbpl; S.Bwrap; S.Unavailable ] in
  List.iter (fun (k, _) -> List.iter (fun p -> if p <> k then line [ "parent"; k; p ]) (March_caps.Cap_lattice.cap_ancestors k)) March_caps.Cap_lattice.hierarchy;
  List.iter (fun cap ->
      line [ "advisory"; cap ];
      List.iter (fun b -> say "advisory" (match S.enforceability_on b cap with S.Enforced -> "none" | S.Advisory why -> why)) backends)
    (List.sort_uniq compare (List.map fst March_caps.Cap_lattice.hierarchy @ March_caps.Cap_symbols.all_caps @ [ "IO.Foreign"; "IO.Foreign.Blocking"; "IO.Database"; "LibC"; "gone"; "" ]));
  let caps = [ "IO"; "IO.Console"; "IO.FileRead"; "IO.FileWrite"; "IO.FileSystem"; "IO.Network"; "IO.NetConnect.TLS"; "IO.NetListen"; "IO.Process"; "IO.Gpu.Dispatch" ] in
  let sets = List.fold_left (fun acc c -> acc @ List.map (fun s -> s @ [ c ]) acc) [ [] ] caps in
  let r d = ("IO.FileRead", Some d) and w d = ("IO.FileWrite", Some d) in
  let declared =
    [ []; [ r "/srv/a" ]; [ w "/srv/b c" ]; [ r "/srv/a"; w "/srv/a/b"; w "/srv/'q\"\\" ]; [ ("IO.FileSystem", Some "/data") ]; [ r "/dev/shm/app"; w "/dev/dri/x" ];
      [ r "/"; ("IO.FileWrite", None) ]; [ r "/dev"; w "/dev/driver" ] ] in
  List.iteri (fun i scopes ->
      let binary = List.nth [ "/opt/app"; "./my app"; "/tmp/it's"; "" ] (i mod 4) and args = List.nth [ []; [ "a"; "b c"; "--x"; "" ] ] (i mod 2) in
      line [ "narrow-nothing" ]; line ("program" :: binary :: args);
      List.iter (fun (name, klass) -> Option.iter (fun ds -> line (name :: ds)) (S.class_scopes ~scopes klass)) [ ("reads", "IO.FileRead"); ("writes", "IO.FileWrite") ];
      List.iter (fun caps ->
          (* `run` and nothing is a set too: the empty one. *)
          line ("run" :: caps);
          say "case" (String.concat "," caps);
          say "profile" (S.profile_for ~scopes ~caps ~binary ());
          say "flags" (String.concat " " (S.bwrap_args ~binary ~scopes ~caps ()));
          List.iter (fun b ->
              say "notes" (String.concat "|" (S.scope_notes ~backend:b ~caps ~scopes ()));
              say "command" (Option.value ~default:"none" (S.command b ~scopes ~caps ~binary ~args ~profile:"/tmp/a b.sb" ())))
            backends)
        sets)
    declared;
  let dir = Lazy.force work in
  let file name = Filename.concat dir name in
  write (file "sandbox_probe.march") sandbox_probe;
  write (file "sandbox_cases.txt") (Buffer.contents input);
  let bin = compile ~name:"sandbox_probe_bin" (file "sandbox_probe.march") in
  let status = sh dir "%s sandbox_cases.txt > sandbox_out.txt 2> sandbox_err.txt" (Filename.quote bin) in
  if status <> 0 then Alcotest.failf "the probe exited with %d:\n%s" status (read (file "sandbox_err.txt"));
  let ours = String.split_on_char '\n' (Buffer.contents want) and theirs = String.split_on_char '\n' (read (file "sandbox_out.txt")) in
  if List.length ours < 8 * 1024 * 9 then Alcotest.failf "only %d lines" (List.length ours);
  let rec go case = function
    | a :: xs, b :: ys ->
      if a <> b then Alcotest.failf "with %s:\nOCaml %s\nMarch %s" case a b;
      go (if String.starts_with ~prefix:"case " a then a else case) (xs, ys)
    | [], [] -> ()
    | xs, ys -> Alcotest.failf "OCaml has %d more lines, March %d" (List.length xs) (List.length ys) in
  go "no capabilities" (ours, theirs)

(* ── `forge cap inspect` and `forge cap run` ──────────────────────────── *)

(* Programs for both commands.  They are shell scripts, and the symbols that
   `nm` finds in one are in the file beside it (each with the `_` that macOS
   puts in front), so that they can say anything and still run. *)
let cap_programs =
  let blob json =
    let n = String.length json in
    "MARCHCAP\x01" ^ String.init 4 (fun i -> Char.chr ((n lsr (8 * i)) land 255)) ^ json in
  let script = "#!/bin/sh\necho \"args: $*\"; echo \"grant: ${MARCH_GRANT-none}\"\nread -r l < /etc/passwd && echo can read || echo cannot read\n(echo x > \"$(dirname \"$0\")/written\") 2>/dev/null && echo can write || echo cannot write\n(echo x > \"$(dirname \"$0\")/own/written\") 2>/dev/null && echo can write own || echo cannot write own\n[ \"$1\" != fail ] || exit 7\n[ \"$1\" != die ] || kill -9 $$\nexit 0\n" in
  let marks = List.map (fun c -> "___march_cap_" ^ String.map (fun ch -> if ch = '.' then '_' else ch) c) in
  let by kind = List.map (fun (c, o) -> Printf.sprintf "___march_%s_%s__%s" kind (String.map (fun ch -> if ch = '.' then '_' else ch) c) o) in
  let shows cap = List.filteri (fun i _ -> i < 2) (List.filter_map (fun (s, c) -> if c = cap then Some ("_" ^ s) else None) March_caps.Cap_symbols.table) in
  let every = List.map (fun (s, _) -> "_" ^ s) March_caps.Cap_symbols.table in
  let uses = [ ("IO.Console", "App"); ("IO.FileRead", "App"); ("IO.FileRead", "My__Lib.Deep"); ("IO.FileRead", "App") ] in
  let plain = marks [ "IO.Console"; "IO.FileRead" ] @ shows "IO.FileRead" in
  [ ("plain", script, plain @ by "capfrom" uses @ by "capdecl" [ ("IO.Console", "App"); ("IO.FileRead", "App"); ("IO", "My__Lib.Deep") ]);
    ("undeclared", script, plain @ by "capfrom" uses @ by "capdecl" [ ("IO.Console", "App") ]);
    ("unattributed", script, marks [ "IO.Console"; "IO.NetConnect.TLS"; "IO.Clock" ] @ by "capfrom" [ ("IO.Console", "App") ] @ by "capdecl" [ ("IO.Console", "App") ]);
    ("unknown", script, marks [ "IO.Console" ] @ [ "___march_cap_IO_Teleport" ]); ("foreign", script, marks [ "IO.Console"; "IO.Foreign"; "IO.Foreign.Blocking" ]); ("foreign only", script, marks [ "IO.Foreign" ]);
    ("unstripped", script, marks [ "IO.Console" ] @ every); ("unmarked", script, every); ("stripped", script, []); ("no markers", script, shows "IO.FileWrite");
    ("writer", script, marks [ "IO.Console"; "IO.FileWrite" ]);
    ("scoped", script ^ blob "{\"v\":1,\"big\":123456789012345678901234567890,\"x\":1.50,\"scopes\":[{\"cap\":\"IO.FileWrite\",\"scope\":\"@DIR@/own\"}]}", marks [ "IO.Console"; "IO.FileWrite" ]);
    ("reads only", script ^ blob "{\"scopes\":[{\"cap\":\"IO.FileRead\",\"scope\":\"/srv/../etc\"},{\"cap\":\"IO.FileRead\",\"scope\":\"@DIR@\"}]}", marks [ "IO.FileRead" ]);
    ("unscoped", script ^ blob "{\"scopes\":[{\"cap\":\"IO.FileWrite\",\"scope\":null},{\"cap\":\"IO.FileRead\",\"scope\":\"/etc\"}]}", marks [ "IO.FileRead"; "IO.FileWrite" ]);
    ("bad scope", script ^ blob "{\"scopes\":[{\"cap\":\"IO.FileWrite\",\"scope\":\"own\"}]}", marks [ "IO.FileWrite" ]); ("bad json", script ^ blob "{\"scopes\"", marks [ "IO.Console" ]); ("a list", script ^ blob "[1, {\"a\": []}]", marks [ "IO.Console" ]);
    ("two blobs", script ^ blob "{}" ^ blob "{\"scopes\":[]}", plain); ("cut short", script ^ "MARCHCAP\x01\xff\xff\xff\x7f{", plain); ("name's \"q\"", script, plain) ]

let cap_forms =
  [ "inspect"; "inspect --json"; "inspect --strict"; "inspect --deny IO"; "inspect --deny IO.Network --deny IO.FileRead --deny IO.Console"; "inspect --allow-only IO.Console"; "inspect --allow-only IO.Console,IO.FileSystem"; "inspect --allow-only ''"; "inspect --allow-only IO --deny IO.Teleport";
    "inspect --allow-foreign --deny IO.Network"; "inspect --json --strict --allow-foreign --allow-only IO.Console"; "run @ a 'b  c'"; "run @ -- --x fail"; "run @ fail"; "run @ die"; "run --allow-only IO.Console"; "run --allow-only ''"; "run --allow-only IO.Console,IO.FileRead,IO.FileWrite"; "run --allow-only IO.FileSystem"; "run --allow-only IO"; "run --allow-only IO.Clock,IO.Gpu,gone" ]

let test_cap_binary_agrees () =
  let forge = Filename.quote (resolve "MARCH_TEST_FORGE_BIN") and march_forge = Filename.quote (forge_march_program ()) in
  let t = Unix.realpath (Filename.temp_dir "forge_march_capbin" "") in
  let q = Filename.quote in
  let has needle text = match Str.search_forward (Str.regexp_string needle) text 0 with _ -> true | exception Not_found -> false in
  let programs = Filename.concat t "programs" in
  ignore (Sys.command (Printf.sprintf "mkdir -p %s/own %s/tmp %s/bin %s/home" (q programs) (q t) (q t) (q t)));
  let exe path text = Out_channel.with_open_gen [ Open_wronly; Open_creat; Open_trunc; Open_binary ] 0o755 path (fun oc -> output_string oc text) in
  List.iter (fun (name, text, symbols) ->
      (* The directory's name changes the length of the blob that names it. *)
      let text =
        match Str.search_forward (Str.regexp_string "MARCHCAP\x01") text 0 with
        | at when has "@DIR@" text ->
          let json = Str.global_replace (Str.regexp_string "@DIR@") programs (String.sub text (at + 13) (String.length text - at - 13)) in
          let n = String.length json in
          String.sub text 0 (at + 9) ^ String.init 4 (fun i -> Char.chr ((n lsr (8 * i)) land 255)) ^ json
        | _ -> text
        | exception Not_found -> text in
      exe (Filename.concat programs name) text;
      write (Filename.concat programs (name ^ ".syms")) (String.concat "" (List.map (fun s -> "0000000000001000 T " ^ s ^ "\n") symbols)))
    cap_programs;
  exe (Filename.concat t "bin/nm") "#!/bin/sh\n[ -f \"$1.syms\" ] && exec cat \"$1.syms\"\nexit 1\n";
  exe (Filename.concat t "bin/march") (Printf.sprintf "#!/bin/sh\n[ ! -f %s/old ] || { echo \"march: $1: no such file\" >&2; exit 1; }\nif [ -f %s/short ]; then %s \"$@\" | grep -v '^end'; else exec %s \"$@\"; fi\n" (q t) (q t) (q (resolve "MARCH_TEST_BIN")) (q (resolve "MARCH_TEST_BIN")));
  let outcome form bin =
    ignore (sh programs "rm -f written own/written");
    let env = Printf.sprintf "HOME=%s/home TMPDIR=%s/tmp MARCH_GRANT='IO.Console, IO.Clock' FORGE_MARCH_BIN=%s PATH=%s/bin:\"$PATH\"" (q t) (q t) bin (q t) in
    let status, out, err = run_in t ("programs", env, forge ^ " cap " ^ form) in
    ignore (sh programs "{ ls ../tmp; ls written own; } > ../left.txt 2>&1");
    (status, out, err, read (Filename.concat t "left.txt")) in
  (* Installed is not enough: Ubuntu 24.04, GitHub's machines included, does not
     let bubblewrap make a user namespace.  Then no program runs, and both
     versions have to say so the same way. *)
  let can_confine = Cap_sandbox.backend <> Cap_sandbox.Bwrap || Sys.command "bwrap --ro-bind / / true > /dev/null 2>&1" = 0 in
  if not can_confine then prerr_endline "NOTE: bwrap cannot start on this machine, so no program ran inside the sandbox";
  let seen =
    List.map (fun w -> (w, ref 0))
      ([ "denied capability: IO.FileRead (via --deny IO)"; "not in --allow-only set"; "gate requires full coverage"; "pass --allow-foreign"; "no capability attribution"; "unattributed: IO.Clock"; "(none —"; "not listed: symbol"; "not listed: this binary"; "includes blocking"; "My__Lib.Deep"; "\"manifest\": null";
         "123456789012345678901234567890"; "manifest blobs found"; "malformed scope entry"; "invalid JSON"; "no such file"; "running with NO capabilities"; "is ADVISORY"; "IO_Teleport" ]
       @ match Cap_sandbox.backend with
         | Cap_sandbox.Unavailable -> [ "refusing to run unsandboxed" ]
         | _ when can_confine -> [ "can write own"; "cannot write own"; "args: a b  c"; "process exited 7"; "grant: IO.Console, IO.Clock"; "scoped to" ]
         | _ -> [ "bwrap: "; "scoped to" ]) in
  let compare_on form =
    let (_, out, err, _) as ocaml = outcome form "off" in
    check_same_outcome ("forge cap " ^ form) ocaml (outcome form march_forge);
    List.iter (fun (w, n) -> if has w out || has w err then incr n) seen in
  let form_on name form =
    let p = q ("./" ^ name) in
    match String.index_opt form '@' with
    | Some i -> String.sub form 0 i ^ p ^ String.sub form (i + 1) (String.length form - i - 1)
    | None -> form ^ " " ^ p in
  List.iter (fun (name, _, _) -> List.iter (fun form -> compare_on (form_on name form)) cap_forms) cap_programs;
  List.iter compare_on [ "inspect gone"; "run gone"; "inspect ."; "inspect" ];
  List.iter (fun (w, n) -> if !n = 0 then Alcotest.failf "no run printed %S" w) seen;
  (* A compiler without `cap-binary`: the OCaml code does it, once. *)
  write (Filename.concat t "old") "";
  List.iter compare_on [ "inspect --deny IO ./plain"; "run ./plain fail" ];
  Sys.remove (Filename.concat t "old");
  (* An answer that was cut short is no answer. *)
  write (Filename.concat t "short") "";
  List.iter (fun form ->
      let status, out, err, _ = outcome form march_forge in
      if status <> 1 || out <> "" || not (has "did not say what the binary holds" err) then Alcotest.failf "forge cap %s with a cut answer: exit %d\n%s%s" form status out err)
    [ "inspect ./plain"; "run ./plain" ];
  ignore (Sys.command (Printf.sprintf "rm -rf %s" (q t)))

(* ── The program itself ───────────────────────────────────────────────── *)

(* The compiler's check of its own reference counts, over the whole program.
   What it finds is a value released twice: the program may print the right
   thing and abort at the end, or not, so no comparison finds it for sure. *)
let test_program_counts_balance () =
  let sources = resolve "MARCH_TEST_FORGE_MARCH_DIR" in
  let selfhost = resolve "MARCH_TEST_SELFHOST_DIR" in
  let t = Filename.temp_dir "forge_march_verify" "" in
  let q = Filename.quote in
  let status, _, err =
    run_in t (".", Printf.sprintf "HOME=%s MARCH_STDLIB=%s MARCH_RUNTIME_DIR=%s MARCH_LIB_PATH=%s:%s" (q t) (q (resolve "MARCH_TEST_STDLIB_DIR")) (q (resolve "MARCH_TEST_RUNTIME_DIR")) (q sources) (q selfhost),
              Printf.sprintf "sh -c %s" (q (Printf.sprintf "mkdir w && cp %s w/ && cd w && %s --verify-tir --opt 2 --emit-llvm forge.march" (q (Filename.concat sources "forge.march")) (q (resolve "MARCH_TEST_BIN"))))) in
  if status <> 0 then
    Alcotest.failf "march --verify-tir ended with %d:\n%s" status
      (String.concat "\n" (List.filter (fun l -> Str.string_match (Str.regexp ".*rc-balance\\|.*error") l 0) (String.split_on_char '\n' err)));
  ignore (Sys.command (Printf.sprintf "rm -rf %s" (q t)))

(* MARCH_TEST_SHARD=K/N runs the cases whose number is K modulo N.  The dune
   rules run four shards at once: one after another the cases take most of an
   hour on a CI machine. *)
let shard cases =
  match Option.map (String.split_on_char '/') (Sys.getenv_opt "MARCH_TEST_SHARD") with
  | None | Some [ "" ] -> ("forge_march", cases)
  | Some [ k; n ] ->
    let k = int_of_string k and n = int_of_string n in
    (Printf.sprintf "forge_march_%d_of_%d" k n, List.filteri (fun i _ -> i mod n = k) cases)
  | Some _ -> failwith "MARCH_TEST_SHARD is not K/N"

let () =
  let name, cases = shard
        [ Alcotest.test_case "the transcript covers every kind of graph" `Quick test_transcript_has_content;
          Alcotest.test_case "forge in March agrees with forge in OCaml" `Slow test_port_agrees;
          Alcotest.test_case "the two forge programs print the same on the same projects" `Slow test_programs_agree;
          Alcotest.test_case "forge hands tree, why and licenses to the March program" `Slow test_handover;
          Alcotest.test_case "a release archive's forge runs its libexec/forge-march" `Slow test_release_layout;
          Alcotest.test_case "forge clean leaves the same on disk from both" `Slow test_clean_agrees;
          Alcotest.test_case "forge clean --cas empties the shared stores" `Slow test_clean_stores;
          Alcotest.test_case "forge format prints and writes the same from both" `Slow test_format_agrees;
          Alcotest.test_case "forge version leaves the same manifest and repository from both" `Slow test_version_agrees;
          Alcotest.test_case "forge init writes the same manifest from both" `Slow test_init_agrees;
          Alcotest.test_case "forge toolchain list, which, pin and uninstall do the same from both" `Slow test_toolchain_agrees;
          Alcotest.test_case "forge new writes the same project from both" `Slow test_new_agrees;
          Alcotest.test_case "forge check prints, caches and fails the same from both" `Slow test_check_agrees;
          Alcotest.test_case "forge run and forge compile do the same from both" `Slow test_run_agrees;
          Alcotest.test_case "forge build compiles, checks and fails the same from both" `Slow test_build_agrees;
          Alcotest.test_case "forge test and forge interactive do the same from both" `Slow test_test_agrees;
          Alcotest.test_case "forge bench compiles, runs and reports the same from both" `Slow test_bench_agrees;
          Alcotest.test_case "the hash of a package is the same from both" `Slow test_package_hash_agrees;
          Alcotest.test_case "forge check compares, repairs and refuses dependencies the same from both" `Slow test_deps_check_agrees;
          Alcotest.test_case "build, run, test, interactive and bench check dependencies the same from both" `Slow test_deps_check_everywhere_agrees;
          Alcotest.test_case "forge fix makes the same edits from both" `Slow test_fix_agrees;
          Alcotest.test_case "forge query asks the compiler the same from both" `Slow test_query_agrees;
          Alcotest.test_case "forge outdated asks the registry and reports the same from both" `Slow test_outdated_agrees;
          Alcotest.test_case "the version solver chooses and explains the same from both" `Slow test_solver_agrees;
          Alcotest.test_case "forge deps installs, locks and reports the same from both" `Slow test_deps_agrees;
          Alcotest.test_case "forge add, and what a change may bring in, is the same from both" `Slow test_add_agrees;
          Alcotest.test_case "installing, choosing and upgrading a toolchain is the same from both" `Slow test_install_agrees;
          Alcotest.test_case "installing, updating and checking tools is the same from both" `Slow test_archives_agree;
          Alcotest.test_case "C code and Rust crates give the compiler the same flags from both" `Slow test_ffi_agrees;
          Alcotest.test_case "what a build needs before its compile is prepared the same from both" `Slow test_prepare_agrees;
          Alcotest.test_case "a tool's tasks, forge doc and forge notebook run the same from both" `Slow test_tasks_agree;
          Alcotest.test_case "compiled runs, release tag and watch do the same from both" `Slow test_whole_agrees;
          Alcotest.test_case "Ctrl-C ends forge watch while a program runs" `Slow test_watch_interrupt;
          Alcotest.test_case "forge lint reports the same from both" `Slow test_lint_agrees;
          Alcotest.test_case "forge search and forge refactor do the same from both" `Slow test_search_and_refactor_agree;
          Alcotest.test_case "forge refine asks, reports and edits the same from both" `Slow test_refine_agrees;
          Alcotest.test_case "forge facts collects the same from both" `Slow test_facts_agree;
          Alcotest.test_case "forge impact gets the other version from a registry or a directory" `Slow test_impact_versions;
          Alcotest.test_case "forge cap query and coverage print the same from both" `Slow test_cap_agrees;
          Alcotest.test_case "forge ffi add-rust writes the same crate from both" `Slow test_add_rust_agrees;
          Alcotest.test_case "forge add chooses a release, and replaces an entry, the same from both" `Slow test_choice_agrees;
          Alcotest.test_case "a topology is checked, digested, exported and generated the same by both" `Slow test_topology_logic_agrees;
          Alcotest.test_case "forge topology check, export and gen do the same from both" `Slow test_topology_commands_agree;
          Alcotest.test_case "forge run builds, starts and reports a topology app the same from both" `Slow test_topology_run_agrees;
          Alcotest.test_case "forge release build lays out the same directory from both" `Slow test_release_build_agrees;
          Alcotest.test_case "forge deploy --plan prints the same from both" `Slow test_deploy_plan_agrees;
          Alcotest.test_case "forge phases serves the same from both, to this machine only" `Slow test_phases_agrees;
          Alcotest.test_case "the sandbox of forge cap run is the same from both" `Slow test_sandbox_agrees;
          Alcotest.test_case "forge cap inspect and run judge and confine the same from both" `Slow test_cap_binary_agrees;
          Alcotest.test_case "no value of the program is released twice" `Slow test_program_counts_balance ] in
  Alcotest.run name [ ("port", cases) ]
