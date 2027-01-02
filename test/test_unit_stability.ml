(* Unit stability: after a small edit, how much of the emitted IR changes?

   Package M2 of specs/plans/2026-12-21-compiler-speed-parallel-plan.md.  The
   object store (package B5) skips emission and clang for a unit whose IR text
   did not change, so it pays only if a one-line edit changes the text of few
   units.  This test pins that number.

   The program is examples/topology_app (one source file over the stdlib and
   the generated session code), compiled as `forge` compiles it: with its
   topology digest, which makes the compiler generate `main`.  It is emitted
   with `--emit-llvm` under `MARCH_UNITS=module` (and, since package B4, under
   `MARCH_UNITS=provenance`), once as written and once after each of three
   edits:

     body    an expression inside one function changes
     string  one function prints a new string literal
     fn      a new function is added and called

   For each edit the test counts
     - units: the unit texts of the edited build that the base build does not
       have (compared as a multiset, so a unit that only moved does not count);
     - functions: the `define`s, over all units, whose text differs from the
       base build's function of the same name, or that the base build lacks.

   Both builds are counted: the dev build, and the `--hot-reload` build that
   `forge build` makes for an application with a `[hot-reload]` section.

   The pins are exact.  A count that goes UP is a regression: something
   outside the edited code now depends on it (a counter that numbers the
   whole program, a table laid out by position).  A count that goes DOWN is an
   improvement: lower the pin in the same change and say why in
   specs/progress/.  The functions count is the sensitive one: it moves when
   an edit renames a register or a string constant in a function it did not
   touch, even when both functions share a unit. *)

let compiler_exe =
  let exe_dir = Filename.dirname Sys.executable_name in
  Filename.concat exe_dir "../bin/main.exe"

(* examples/topology_app's source: beside the staged test tree under dune, or
   in the checkout when the runner is started by hand. *)
let fixture_path () =
  let exe_dir = Filename.dirname Sys.executable_name in
  let rel = "examples/topology_app/src/topology_app.march" in
  let candidates =
    [ Filename.concat exe_dir (Filename.concat ".." rel);
      Filename.concat exe_dir (Filename.concat "../../.." rel);
      rel ] in
  match List.find_opt Sys.file_exists candidates with
  | Some p -> p
  | None -> Alcotest.failf "cannot find %s (tried %s)" rel (String.concat ", " candidates)

let read_file path =
  let ic = open_in_bin path in
  Fun.protect ~finally:(fun () -> close_in ic)
    (fun () -> really_input_string ic (in_channel_length ic))

let write_file path s = Out_channel.with_open_bin path (fun oc -> output_string oc s)

let rec rm_rf p =
  match Sys.is_directory p with
  | true ->
    Array.iter (fun c -> rm_rf (Filename.concat p c)) (Sys.readdir p);
    (try Unix.rmdir p with Unix.Unix_error _ -> ())
  | false -> (try Sys.remove p with Sys_error _ -> ())
  | exception Sys_error _ -> ()

(* What `forge topology check` writes to .forge/topology.json for
   examples/topology_app/topology.toml.  The compiler checks every name in it
   against the program, so a fixture that moves away from it fails the build
   here, with the compiler's message. *)
let topology_digest = {|{"version":1,"env":null,"sources":["topology.toml"],"roles":[{"name":"Echo.Server","protocol":"Echo","role":"Server","body":"TopologyApp.Back.serve_one","actor":null,"capacity":8,"place":null,"set":false},{"name":"Count.Counter","protocol":"Count","role":"Counter","body":null,"actor":"TopologyApp.Back.CounterActor","capacity":8,"place":null,"set":false}],"pools":[{"name":"back","start":"TopologyApp.Back.start","serves":["Echo.Server","Count.Counter"],"serves_all":false,"initiates":null,"caps":["IO.Console"],"isolate":false,"public":[],"main":null,"replicas":null,"hosts":[]},{"name":"front","start":"TopologyApp.Front.start","serves":[],"serves_all":false,"initiates":null,"caps":null,"isolate":false,"public":[],"main":null,"replicas":null,"hosts":[]}],"drain":{"soft_ms":2000,"hard_ms":5000},"backend":null}
|}

(* Replace the one occurrence of [needle]; a recipe that no longer applies
   must fail the test, not compare the program with itself. *)
let replace_once ~what (s : string) ~(needle : string) ~(by : string) : string =
  let n = String.length needle and l = String.length s in
  let rec find i acc =
    if i + n > l then List.rev acc
    else if String.sub s i n = needle then find (i + n) (i :: acc)
    else find (i + 1) acc in
  match find 0 [] with
  | [ i ] -> String.sub s 0 i ^ by ^ String.sub s (i + n) (l - i - n)
  | hits ->
    Alcotest.failf "edit recipe `%s`: expected one occurrence of %S in the fixture, found %d"
      what needle (List.length hits)

(* The three edits, each to code in `TopologyApp.Back`. *)
let recipes : (string * (string -> string)) list =
  [ "body", (fun s ->
        replace_once ~what:"body" s ~needle:"n * env.factor" ~by:"(n + 1) * env.factor + n");
    "string", (fun s ->
        replace_once ~what:"string" s
          ~needle:"      println(\"back: hook ran\")\n"
          ~by:"      println(\"back: hook ran\")\n      println(\"back: a new string\")\n");
    "fn", (fun s ->
        replace_once ~what:"fn" s
          ~needle:"      { factor: 10 }\n"
          ~by:"      { factor: extra_factor(9) }\n    end\n\n\
              \    fn extra_factor(n : Int) : Int do\n      n + 1\n") ]

(* ── Reading the emitted units ─────────────────────────────────────── *)

let unit_files dir =
  let first = Filename.concat dir "topology_app.ll" in
  let rec more k =
    let f = Filename.concat dir (Printf.sprintf "topology_app.u%d.ll" k) in
    if Sys.file_exists f then f :: more (k + 1) else [] in
  if Sys.file_exists first then first :: more 1 else []

(* The name a `define` line defines: the text between the first '@' and the
   '(' that opens the parameter list.  A quoted name keeps its quotes. *)
let define_name (line : string) : string =
  match String.index_opt line '@' with
  | None -> line
  | Some a ->
    let n = String.length line in
    let stop =
      if a + 1 < n && line.[a + 1] = '"' then
        (match String.index_from_opt line (a + 2) '"' with Some q -> q + 1 | None -> n)
      else (match String.index_from_opt line a '(' with Some p -> p | None -> n) in
    String.sub line a (stop - a)

(* Every function a unit text defines, name and full text (`define` line to
   the closing brace). *)
let functions_of (text : string) : (string * string) list =
  let out = ref [] and cur = ref None in
  List.iter (fun line ->
      match !cur with
      | None ->
        if String.length line > 7 && String.sub line 0 7 = "define " then begin
          let b = Buffer.create 1024 in
          Buffer.add_string b line; Buffer.add_char b '\n';
          cur := Some (define_name line, b)
        end
      | Some (name, b) ->
        Buffer.add_string b line; Buffer.add_char b '\n';
        if line = "}" then begin
          out := (name, Buffer.contents b) :: !out;
          cur := None
        end)
    (String.split_on_char '\n' text);
  List.rev !out

type build = {
  units : string list;                       (* the unit texts, in unit order *)
  fns : (string, string) Hashtbl.t;          (* every define, by name *)
}

let load_build dir : build =
  let units = List.map read_file (unit_files dir) in
  let fns = Hashtbl.create 4096 in
  List.iter (fun u ->
      List.iter (fun (n, t) ->
          (* A `linkonce_odr` helper is defined in every unit that asks for
             it; the copies of one build are the same text, keep one. *)
          if not (Hashtbl.mem fns n) then Hashtbl.replace fns n t)
        (functions_of u))
    units;
  { units; fns }

type counts = { n_units : int; units_changed : int; fns_changed : int; changed_names : string list }

let compare_builds (base : build) (edited : build) : counts =
  let left : (string, int ref) Hashtbl.t = Hashtbl.create 64 in
  List.iter (fun u ->
      let d = Digest.string u in
      match Hashtbl.find_opt left d with
      | Some r -> incr r
      | None -> Hashtbl.replace left d (ref 1))
    base.units;
  let units_changed =
    List.fold_left (fun acc u ->
        match Hashtbl.find_opt left (Digest.string u) with
        | Some r when !r > 0 -> decr r; acc
        | _ -> acc + 1)
      0 edited.units in
  let changed_names =
    Hashtbl.fold (fun n t acc ->
        match Hashtbl.find_opt base.fns n with
        | Some t0 when String.equal t0 t -> acc
        | _ -> n :: acc)
      edited.fns []
    |> List.sort String.compare in
  { n_units = List.length edited.units; units_changed;
    fns_changed = List.length changed_names; changed_names }

(* ── Building ──────────────────────────────────────────────────────── *)

(* Start `march --emit-llvm` on [dir]/topology_app.march; the log goes to a
   file.  Each variant has its own directory and they share a private HOME,
   which only holds the stdlib front-end caches. *)
let start_emit ~home ~units ~flags dir : int =
  let log = Filename.concat dir "emit.log" in
  let cmd = Printf.sprintf
      "cd %s && exec env -u MARCH_LIB_PATH -u MARCH_FN_LOCAL_COUNTERS -u MARCH_UNITS_JOBS \
       HOME=%s MARCH_UNITS=%s %s --emit-llvm --topology topology.json %s \
       topology_app.march > %s 2>&1"
      (Filename.quote dir) (Filename.quote home) units (Filename.quote compiler_exe) flags
      (Filename.quote log) in
  Unix.create_process "/bin/sh" [| "/bin/sh"; "-c"; cmd |] Unix.stdin Unix.stdout Unix.stderr

let wait_ok ~what dir pid =
  match snd (Unix.waitpid [] pid) with
  | Unix.WEXITED 0 -> ()
  | _ ->
    Alcotest.failf "%s: --emit-llvm failed:\n%s" what
      (try read_file (Filename.concat dir "emit.log") with Sys_error _ -> "(no log)")

(* Emit the fixture and its three edits with [flags]; the counts per recipe,
   and the base build's unit count. *)
let measure ~units ~flags : int * (string * counts) list =
  let src = read_file (fixture_path ()) in
  let root = Filename.concat (Filename.get_temp_dir_name ())
      (Printf.sprintf "march_unit_stability.%d.%d" (Unix.getpid ()) (Hashtbl.hash (units, flags))) in
  rm_rf root;
  Unix.mkdir root 0o755;
  Fun.protect ~finally:(fun () -> rm_rf root) @@ fun () ->
  let home = Filename.concat root "home" in
  Unix.mkdir home 0o755;
  let variants = ("base", src) :: List.map (fun (name, edit) -> (name, edit src)) recipes in
  let started =
    List.map (fun (name, text) ->
        let dir = Filename.concat root name in
        Unix.mkdir dir 0o755;
        write_file (Filename.concat dir "topology_app.march") text;
        write_file (Filename.concat dir "topology.json") topology_digest;
        (name, dir, start_emit ~home ~units ~flags dir))
      variants in
  List.iter (fun (name, dir, pid) -> wait_ok ~what:name dir pid) started;
  let builds = List.map (fun (name, dir, _) -> (name, load_build dir)) started in
  let base = List.assoc "base" builds in
  if List.length base.units < 2 then
    Alcotest.failf "MARCH_UNITS=%s emitted %d unit(s); the test needs a split build"
      units (List.length base.units);
  (List.length base.units,
   List.filter_map (fun (name, b) ->
       if name = "base" then None else Some (name, compare_builds base b))
     builds)

(* ── The pins ──────────────────────────────────────────────────────── *)

(* (recipe, units changed, functions changed).  Measured 2026-12-24, after
   package B2b (specs/progress/2026-12-24-emitter-counters-per-function.md);
   the counts before it are in specs/progress/2026-12-24-unit-stability-test.md.

   What is left, in each case, is inside the edited source file's own units:
   the function edited, its lifted lambdas, the callers it is inlined into
   (their text holds a copy), and the functions of the same unit whose string
   constants were renumbered (`@.str44`: string constants number per unit).
   Two units, not one, because the generated `main` and the session glue it
   calls sit in the first unit, and they inline the edited code.  No unit of
   another source file changes. *)
let dev_pins = [ "body", 2, 9; "string", 2, 9; "fn", 1, 4 ]
let hot_reload_pins = [ "body", 2, 6; "string", 2, 12; "fn", 2, 14 ]

let check_pins ?(units = "module") ~label ~flags pins () =
  let n_units, got = measure ~units ~flags in
  let report =
    String.concat "\n" (List.map (fun (name, c) ->
        Printf.sprintf "  %-6s units changed %d of %d, functions changed %d%s" name
          c.units_changed c.n_units c.fns_changed
          (if c.fns_changed <= 12 then " (" ^ String.concat ", " c.changed_names ^ ")" else ""))
        got) in
  Printf.printf "unit stability, %s build (%d units):\n%s\n%!" label n_units report;
  let unit_mode = units in
  List.iter (fun (name, units, fns) ->
      let c = List.assoc name got in
      if c.units_changed <> units || c.fns_changed <> fns then
        Alcotest.failf
          "%s build, `%s` edit: %d unit(s) and %d function(s) changed; the pins are %d and %d.\n\
           More than the pin is a stability regression (find what now depends on the edit: \
           diff the unit files of two `MARCH_UNITS=%s march --emit-llvm` runs).  \
           Fewer is an improvement: lower the pin in test/test_unit_stability.ml.\n%s"
          label name c.units_changed c.fns_changed units fns unit_mode report)
    pins

(* The provenance partition (package B4): two units, the program's and the
   stdlib's.  The fixture's edits are all in the program, so the pin that
   matters is the first number: ONE unit changes, the program's, and the
   stdlib's unit is byte for byte the base build's.  That is the object the
   store (B5) reuses.  The functions that change are all in the program's
   unit, and more of them than under `module`, because string constants
   number per unit and this unit holds the whole program.  Measured
   2026-12-24 (specs/progress/2026-12-24-units-by-provenance.md).

   Raised by two the same day (87 to 89, 82 to 84) when `Crypto.secure_compare`
   lost its nested loop: the lifted `diff_count` and `count_extra` are
   top-level functions, so each gets an ownership specialization (`$own`),
   and those are emitted in the program's unit, where their string constants
   renumber with the edit.  The stdlib's unit is still byte for byte the base
   build's.  See specs/todos/2026-12-24-own-specializations-in-program-unit.md.

   Raised by one on 2026-12-25 (89 to 90, 84 to 85) when `Msgpack`'s fix-form
   headers changed from `int_or(160, len)` to `160 + len`.  `+` is checked,
   and its overflow call names a source-position string constant.
   `Msgpack.str_bytes$own0` inlines the header writer and is emitted in the
   program's unit, as every `$own` copy is, so that constant renumbers with
   the edit.  No function was added to the unit.

   Raised by five in the dev build (90 to 95, 85 to 90) and by three, five and
   five in the hot-reload one on 2026-12-30, when a record update of a dying
   base became a call of a synthesized `__upd$..` function
   (specs/progress/2026-12-30-record-update-in-place.md).  Each is emitted in
   the program's unit, and its copying branch names the record's shape
   constant (`@.str694`), which renumbers with the edit.

   Lowered the same day, when `Map`, `Set` and `HashMap` began to call
   `Hamt`'s bitmap and list helpers instead of private copies: fewer
   functions in the program's unit.

   Raised by three on 2026-12-31 (89 to 92, 84 to 87) when `Authority`'s
   layered check was split into testing each layer (`layer_verdicts`) and
   deciding from the verdicts (specs/progress/2026-12-31-authority-grant-laws.md).
   The new top-level functions get ownership specializations
   (`covering_mock$own0`, `is_mock$own0`, `is_mock_layer$own0`,
   `layer_verdicts$own1_2_4` and its `$dps` twin; `mock_in$own0_1_3` is
   gone), emitted in the program's unit as every `$own` copy is, where their
   string constants renumber with the edit.  The stdlib's unit is still byte
   for byte the base build's.  Same cause as the first raise above:
   specs/todos/2026-12-24-own-specializations-in-program-unit.md. *)
(* 2026-12-31: 89/84 and 26/63/65 before `Map`'s trie code lost its closures
   and inner loops (specs/progress/2026-12-31-map-lookup-laws.md): the
   program's unit holds fewer of `Map`'s functions for an edit to renumber.
   Merged with `Authority`'s three above: 89 - 10 + 3 and 84 - 10 + 3. *)
(* 2027-01-01: raised by seven (82 to 89, 77 to 84) when `Map.node_fold`'s
   two loops became the top-level `fold_pairs` and `fold_children`
   (specs/progress/2027-01-01-map-remove-entries-merge.md).  `fold_pairs`
   gets an ownership specialization (`$own1`) per instance, seven in this
   program, and those are emitted in the program's unit, as every `$own`
   copy is (specs/todos/2026-12-24-own-specializations-in-program-unit.md).
   The stdlib's unit lost 45 functions (the closures of the old loops and of
   `entries`) and is still byte for byte the base build's. *)
(* 2027-01-01: 82/77 before `Authority.admits` compared paths as directory
   prefixes (specs/progress/2027-01-01-authority-path-host-walk-laws.md): one
   fewer of its functions is emitted in the program's unit.
   Merged with `Map`'s seven above: 89 - 1 and 84 - 1. *)
let provenance_dev_pins = [ "body", 1, 88; "string", 1, 83; "fn", 1, 4 ]
let provenance_hot_reload_pins = [ "body", 1, 19; "string", 1, 62; "fn", 1, 64 ]

let tests =
  [ Alcotest.test_case "provenance, dev build: only the program's unit changes" `Slow
      (check_pins ~units:"provenance" ~label:"provenance dev" ~flags:"" provenance_dev_pins);
    Alcotest.test_case "provenance, hot-reload build: only the program's unit changes" `Slow
      (check_pins ~units:"provenance" ~label:"provenance hot-reload"
         ~flags:"--hot-reload TopologyApp" provenance_hot_reload_pins);
    Alcotest.test_case "dev build: units and functions an edit changes" `Slow
      (check_pins ~label:"dev" ~flags:"" dev_pins);
    Alcotest.test_case "hot-reload build: units and functions an edit changes" `Slow
      (check_pins ~label:"hot-reload" ~flags:"--hot-reload TopologyApp" hot_reload_pins) ]
