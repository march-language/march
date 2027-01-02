(* The dependency typecheck layer (specs/features/typecheck-layer.md;
   lib/typecheck/typecheck_layer.ml, [Typecheck.check_module_core]'s [?layer],
   bin/stage_typecheck.ml, lib/cas/tc_layer_store.ml).

   Every test drives the real compiler on a small program with two dependency
   roots and a project of its own, under a private HOME:

     <scratch>/deps/alpha/{alpha,unused}.march    dependency root 1
     <scratch>/deps/beta/beta.march               dependency root 2 (uses 1)
     <scratch>/app/entry.march                    the project's entry
     <scratch>/app/lib/helper.march               a project module

   What is pinned:
   - a build that makes the layer, one that finds it, and one with layers off
     print the same diagnostics (dependency ones included, with their paths
     and carets), accept or reject alike, and emit the same LLVM IR;
   - a stale layer is never used: an edited dependency source, a changed
     order of the dependency roots, a typing flag and a rebuilt compiler each
     miss;
   - those staleness tests can fail: with the dependency sources taken out of
     the key (MARCH_TYPECHECK_LAYERS_TEST_WEAK_KEY=decls) the edited
     dependency is NOT noticed, the program is wrongly accepted, and the
     verify mode catches it;
   - an edit of the project's own modules is a hit;
   - a dependency that refers to a project module turns the layer off;
   - two builders at once both succeed;
   - every module-level mutable cell of lib/typecheck is classified: in the
     layer's state, in its key, or listed here with the reason it is neither. *)

(* The scenarios run in child processes (see [results] at the end), so a
   failed check is a [Failure] whose text the parent can pass on. *)
let failf fmt = Printf.ksprintf failwith fmt
let chk_bool what (expected : bool) (actual : bool) =
  if expected <> actual then failf "%s\n   expected: %b\n   got:      %b" what expected actual
let chk_int what (expected : int) (actual : int) =
  if expected <> actual then failf "%s\n   expected: %d\n   got:      %d" what expected actual
let chk_string what (expected : string) (actual : string) =
  if not (String.equal expected actual) then
    failf "%s\n   expected:\n%s\n   got:\n%s" what expected actual
let chk_strings what (expected : string list) (actual : string list) =
  chk_string what (String.concat "\n" expected) (String.concat "\n" actual)

let compiler_exe =
  let exe_dir = Filename.dirname Sys.executable_name in
  Filename.concat exe_dir "../bin/main.exe"

let read_file path =
  try In_channel.with_open_bin path In_channel.input_all with Sys_error _ -> ""

let write_file path s =
  Out_channel.with_open_bin path (fun oc -> Out_channel.output_string oc s)

let contains hay needle =
  let n = String.length hay and m = String.length needle in
  let rec go i = i + m <= n && (String.sub hay i m = needle || go (i + 1)) in
  m = 0 || go 0

let rec rm_rf p =
  match Sys.is_directory p with
  | true ->
    Array.iter (fun c -> rm_rf (Filename.concat p c)) (Sys.readdir p);
    (try Unix.rmdir p with Unix.Unix_error _ -> ())
  | false -> (try Sys.remove p with Sys_error _ -> ())
  | exception Sys_error _ -> ()

let rec mkdir_p d =
  if not (Sys.file_exists d) then begin
    mkdir_p (Filename.dirname d);
    try Unix.mkdir d 0o755 with Unix.Unix_error (Unix.EEXIST, _, _) -> ()
  end

let alpha_src = {|-- A dependency module: types, a record, a generic function, and an import
-- it never uses, which is a warning whose span is in this file.
mod Alpha do
  import Alpha.Unused

  type Shape = Circle(Int) | Rect(Int, Int)

  type Point = { x : Int, y : Int }

  fn area(s : Shape) : Int do
    match s do
      Circle(r) -> 3 * r * r
      Rect(w, h) -> w * h
    end
  end

  fn origin() : Point do
    { x: 0, y: 0 }
  end

  fn shift(p : Point, dx : Int) : Point do
    { x: p.x + dx, y: p.y }
  end

  fn twice(f, v) do
    f(f(v))
  end

  fn label(n : Int) : String do
    "n=" ++ int_to_string(n)
  end
end
|}

let unused_src = {|mod Alpha.Unused do
  fn nothing() : Int do 0 end
end
|}

let beta_src = {|-- A second dependency root; it uses the first.
mod Beta do
  fn total(shapes : List(Alpha.Shape)) : Int do
    List.fold_left(shapes, 0, fn (acc, s) -> acc + Alpha.area(s))
  end

  fn describe(s : Alpha.Shape) : String do
    Alpha.label(Alpha.area(s))
  end

  fn pair(a, b) do
    (a, b)
  end
end
|}

let helper_src = {|-- A module of the project itself.
mod Helper do
  fn shapes() : List(Alpha.Shape) do
    [Alpha.Circle(2), Alpha.Rect(3, 4)]
  end

  fn report() : String do
    Beta.describe(Alpha.Rect(2, 5))
  end
end
|}

let entry_src = {|mod Entry do
  needs IO.Console

  fn main() do
    let p = Alpha.shift(Alpha.origin(), 7)
    let (a, _) = Beta.pair(Alpha.twice(fn n -> n + 1, p.x), "x")
    println(Helper.report())
    println(int_to_string(Beta.total(Helper.shapes()) + a))
  end
end
|}

(* One HOME for the whole suite, so the stdlib's own typecheck (seconds, and
   a process that does it builds no layer) happens once. *)
let suite_root =
  lazy (
    let d = Filename.concat (Filename.get_temp_dir_name ())
        (Printf.sprintf "march_tclayer.%d.%d" (Unix.getpid ())
           (Hashtbl.hash (Unix.gettimeofday ()))) in
    mkdir_p (Filename.concat d "home");
    at_exit (fun () -> rm_rf d);
    d)

let home () = Filename.concat (Lazy.force suite_root) "home"
let layer_dir home = Filename.concat home ".march/cas/tclayers-v1"

(* The scenario this process runs: each has its own copy of the program.
   The working directory is in the layer key, so scenarios sharing the store
   never share a layer. *)
let scenario = ref 0

let with_project f =
  let dir = Filename.concat (Lazy.force suite_root) (Printf.sprintf "p%d" !scenario) in
  List.iter (fun (rel, src) ->
      let path = Filename.concat dir rel in
      mkdir_p (Filename.dirname path);
      write_file path src)
    [ "deps/alpha/alpha.march", alpha_src; "deps/alpha/unused.march", unused_src;
      "deps/beta/beta.march", beta_src; "app/lib/helper.march", helper_src;
      "app/entry.march", entry_src ];
  f dir

let default_lib_path = "../deps/alpha:../deps/beta:lib"

(* Run the compiler in <dir>/app.  Returns the exit code, what it printed
   without the [tclayer] lines, and those lines. *)
(* [layers] is MARCH_TYPECHECK_LAYERS; "eager" builds a missing layer at
   once, which is what most scenarios want of their first run. *)
let march ?(exe = compiler_exe) ?(home = home ()) ?(lib_path = default_lib_path) ?(env = [])
    ?(layers = "eager") ~dir (args : string list) : int * string * string list =
  let log = Filename.concat dir "run.log" in
  let cmd =
    Printf.sprintf
      "cd %s && env HOME=%s MARCH_LIB_PATH=%s MARCH_TYPECHECK_LAYERS=%s \
       MARCH_TYPECHECK_LAYERS_DEBUG=1 %s %s %s > %s 2>&1"
      (Filename.quote (Filename.concat dir "app")) (Filename.quote home)
      (Filename.quote lib_path) layers
      (String.concat " " (List.map (fun (k, v) -> k ^ "=" ^ Filename.quote v) env))
      (Filename.quote exe) (String.concat " " (List.map Filename.quote args))
      (Filename.quote log) in
  let rc = Sys.command cmd in
  let lines = String.split_on_char '\n' (read_file log) in
  let is_note l = String.length l >= 9 && String.sub l 0 9 = "[tclayer]" in
  (rc, String.concat "\n" (List.filter (fun l -> not (is_note l)) lines),
   List.filter is_note lines)

let notes_text notes = String.concat " | " notes
let has_note notes word = List.exists (fun l -> contains l ("[tclayer] " ^ word)) notes

(* The key in a "[tclayer] hit <key>" / "built <key>" line. *)
let key_of notes =
  List.find_map (fun l ->
      match String.split_on_char ' ' l with
      | [ _; ("hit" | "built"); k ] -> Some k
      | _ -> None) notes

(* The stdlib's typecheck environment has to be cached before a layer can be
   built: the process that typechecks the stdlib itself builds none. *)
let warm_home ~home =
  (* A directory of this HOME's own: a check of the same file in the same
     directory is a build-cache hit and typechecks nothing. *)
  let dir = Filename.concat home "warm" in
  mkdir_p (Filename.concat dir "app");
  write_file (Filename.concat dir "app/entry.march") "mod Entry do\n  fn main() do () end\nend\n";
  ignore (march ~home ~lib_path:"" ~layers:"0" ~dir [ "--check"; "entry.march" ])

let check_args = [ "--check"; "entry.march" ]

let expect_built what notes =
  chk_bool (what ^ ": the layer is built, not found (" ^ notes_text notes ^ ")")
    true (has_note notes "built" && not (has_note notes "hit"))

let expect_hit what notes =
  chk_bool (what ^ ": the layer is found (" ^ notes_text notes ^ ")")
    true (has_note notes "hit")

(* ── Off, cold and warm agree ────────────────────────────────────────── *)

let same_three ~dir what args =
  let (rc_off, out_off, notes_off) = march ~layers:"0" ~dir args in
  chk_strings (what ^ ": layers off says nothing about a layer") [] notes_off;
  let (rc_cold, out_cold, notes_cold) = march ~dir args in
  expect_built (what ^ ", first run") notes_cold;
  let (rc_warm, out_warm, notes_warm) = march ~dir args in
  expect_hit (what ^ ", second run") notes_warm;
  chk_string (what ^ ": cold output = layers-off output") out_off out_cold;
  chk_string (what ^ ": warm output = layers-off output") out_off out_warm;
  chk_int (what ^ ": cold exit status") rc_off rc_cold;
  chk_int (what ^ ": warm exit status") rc_off rc_warm;
  out_warm

let test_check_same () =
  with_project @@ fun dir ->
  let out = same_three ~dir "--check" check_args in
  (* The dependency's own warning is shown from a layer too, at the path the
     compiler was given and with its source line. *)
  chk_bool ("the dependency warning names its file:\n" ^ out) true
    (contains out "../deps/alpha/alpha.march");
  chk_bool ("the dependency warning shows its line:\n" ^ out) true
    (contains out "4 |   import Alpha.Unused")

let test_run_same () =
  with_project @@ fun dir ->
  let out = same_three ~dir "interpreted run" [ "entry.march" ] in
  chk_bool ("the program ran:\n" ^ out) true
    (contains out "n=10" && contains out "33")

let test_march_check_same () =
  with_project @@ fun dir ->
  ignore (same_three ~dir "march check" [ "check"; "entry.march"; "lib/helper.march" ])

let test_emit_llvm_same () =
  with_project @@ fun dir ->
  let ll = Filename.concat dir "app/entry.ll" in
  let emit layers =
    (try Sys.remove ll with Sys_error _ -> ());
    let (rc, out, notes) = march ~layers ~dir [ "--emit-llvm"; "entry.march" ] in
    if rc <> 0 then failf "--emit-llvm failed (rc=%d):\n%s" rc out;
    (Digest.to_hex (Digest.string (read_file ll)), notes) in
  let (off, _) = emit "0" in
  let (cold, notes_cold) = emit "eager" in
  expect_built "--emit-llvm, first run" notes_cold;
  let (warm_ir, notes_warm) = emit "eager" in
  expect_hit "--emit-llvm, second run" notes_warm;
  chk_string "cold IR = layers-off IR" off cold;
  chk_string "warm IR = layers-off IR" off warm_ir

(* The parts of a split build's pre-emit keys (Unit_key) that describe the
   whole program must not depend on whether a layer was used: the first builds
   after a dependency changes go from no layer to a layer, and a part that
   moved made each of them emit every unit.  The program's IO module names
   did, being listed in the order the modules were checked. *)
let test_emit_key_same () =
  with_project @@ fun dir ->
  List.iter (fun (rel, name, cap) ->
      write_file (Filename.concat dir rel)
        (Printf.sprintf "mod %s do\n  needs %s\n  fn id(n : Int) : Int do n end\nend\n" name cap))
    [ "deps/alpha/clock.march", "DepClock", "IO.Clock"; "deps/beta/files.march", "DepFiles", "IO.FileRead";
      "app/lib/app_rand.march", "AppRand", "IO.Random"; "app/lib/app_clock.march", "AppClock", "IO.Clock" ];
  (* One output path for every build: a MARCH_* variable is in the layer key. *)
  let out = Filename.concat dir "parts" in
  let parts i layers =
    (* Another literal, so no build is answered from the artifact cache; a
       body is not among the parts. *)
    write_file (Filename.concat dir "app/entry.march")
      (Str.global_replace (Str.regexp_string ", 7)") (Printf.sprintf ", %d)" (70 + i)) entry_src
       (* Only a module the program refers to is in the list. *)
       |> Str.global_replace (Str.regexp_string "println(Helper.report())")
         "println(int_to_string(DepClock.id(AppRand.id(DepFiles.id(AppClock.id(1))))))");
    (try Sys.remove out with Sys_error _ -> ());
    let (rc, text, notes) =
      (* The project's modules first: that is the order a check without a
         layer takes them in, and with one the dependencies come first. *)
      march ~layers ~lib_path:"lib:../deps/alpha:../deps/beta"
        ~env:[ "MARCH_UNITS", "2"; "MARCH_EMIT_SKIP_DEBUG", out ] ~dir
        [ "--compile"; "-o"; "prog"; "entry.march" ] in
    if rc <> 0 then failf "--compile failed (rc=%d):\n%s" rc text;
    let t = read_file out in
    if t = "" then failf "no pre-emit key was computed (build %d)" i;
    (t, notes) in
  let (off, _) = parts 1 "0" in
  let (cold, notes_cold) = parts 2 "eager" in
  expect_built "first layered build" notes_cold;
  let (warm, notes_warm) = parts 3 "eager" in
  expect_hit "second layered build" notes_warm;
  chk_string "key parts, layer built = layers off" off cold;
  chk_string "key parts, layer used = layers off" off warm

let test_emit_core_ast_same () =
  with_project @@ fun dir ->
  (* The inferred types of the project's own file.  A build that makes the
     layer and one that finds it must print the same bytes. *)
  let run () = march ~dir [ "--emit-core-ast"; "entry.march" ] in
  let (rc1, out1, notes1) = run () in
  expect_built "--emit-core-ast, first run" notes1;
  let (rc2, out2, notes2) = run () in
  expect_hit "--emit-core-ast, second run" notes2;
  chk_int "exit status" rc1 rc2;
  chk_string "the same core AST cold and warm" out1 out2

let test_verify_mode () =
  with_project @@ fun dir ->
  let (rc, out, notes) = march ~layers:"verify" ~dir check_args in
  chk_int ("verify mode accepts the program:\n" ^ out) 0 rc;
  chk_bool ("verify mode compared the two checks: " ^ notes_text notes) true
    (has_note notes "verify: identical")

(* ── A stale layer is never used ─────────────────────────────────────── *)

(* Build the layer; its key.  ("off, cold and warm" above pins that the next
   run of the same program finds it, so a later miss is the edit's doing.) *)
let prime ?(args = check_args) ~dir () =
  let (rc, out, n) = march ~dir args in
  chk_int ("the program is accepted before the edit:\n" ^ out) 0 rc;
  expect_built "priming run" n;
  Option.get (key_of n)

let replace_in path ~from ~by =
  let s = read_file path in
  if not (contains s from) then failf "%s does not contain %S" path from;
  let n = String.length from in
  let rec go i =
    if String.sub s i n = from then
      String.sub s 0 i ^ by ^ String.sub s (i + n) (String.length s - i - n)
    else go (i + 1) in
  write_file path (go 0)

(* `label` returns Int: `Beta.describe`, which declares String, no longer
   typechecks.  Same line and column for every other declaration. *)
let break_dependency ~dir =
  replace_in (Filename.concat dir "deps/alpha/alpha.march")
    ~from:"fn label(n : Int) : String do\n    \"n=\" ++ int_to_string(n)"
    ~by:"fn label(n : Int) : Int do\n    n + 0"

let test_dependency_edit_misses () =
  with_project @@ fun dir ->
  let key = prime ~dir () in
  break_dependency ~dir;
  let (rc_off, out_off, _) = march ~layers:"0" ~dir check_args in
  chk_bool ("layers off rejects the edited program:\n" ^ out_off) true (rc_off <> 0);
  let (rc, out, notes) = march ~dir check_args in
  chk_bool
    ("the old layer is not used after a dependency edit: " ^ notes_text notes) false
    (List.exists (fun l -> contains l key) notes);
  chk_int "same verdict as layers off" rc_off rc;
  chk_string "same diagnostics as layers off" out_off out

(* The red proof for the test above: take the dependency sources out of the
   key and the same edit goes unnoticed. *)
let test_weak_key_is_stale () =
  with_project @@ fun dir ->
  let weak = [ "MARCH_TYPECHECK_LAYERS_TEST_WEAK_KEY", "decls" ] in
  let (rc0, _, n0) = march ~env:weak ~dir check_args in
  expect_built "weak key, first run" n0;
  chk_int "accepted before the edit" 0 rc0;
  break_dependency ~dir;
  let (rc_off, _, _) = march ~layers:"0" ~env:weak ~dir check_args in
  chk_bool "layers off rejects the edited program" true (rc_off <> 0);
  let (rc, out, notes) = march ~env:weak ~dir check_args in
  expect_hit "weak key, after the edit (the stale layer)" notes;
  chk_int
    ("with the dependency sources out of the key the broken program is accepted:\n" ^ out) 0 rc;
  (* ... and the verify mode does not let that through. *)
  let (rc_v, out_v, _) = march ~layers:"verify" ~env:weak ~dir check_args in
  chk_int ("verify mode exits 3 on the stale layer:\n" ^ out_v) 3 rc_v;
  chk_bool ("verify mode says what differs:\n" ^ out_v) true
    (contains out_v "differs from the whole-program typecheck")

let test_root_order_misses () =
  with_project @@ fun dir ->
  let key = prime ~dir () in
  let (rc, _, notes) = march ~lib_path:"../deps/beta:../deps/alpha:lib" ~dir check_args in
  chk_int "still accepted" 0 rc;
  chk_bool ("another order of the dependency roots is another layer: "
                         ^ notes_text notes) false
    (List.exists (fun l -> contains l key) notes)

let test_flag_misses () =
  with_project @@ fun dir ->
  let key = prime ~dir () in
  (* --no-cap-strict turns the typecheck-side capability ceiling off. *)
  let (_, _, notes) = march ~dir ("--no-cap-strict" :: check_args) in
  chk_bool ("a typing flag is another layer: " ^ notes_text notes) false
    (List.exists (fun l -> contains l key) notes);
  (* ... and so is a variable the compiler reads. *)
  let (_, _, notes) = march ~env:[ "MARCH_SOME_FUTURE_SWITCH", "1" ] ~dir check_args in
  chk_bool ("a MARCH_* variable is another layer: " ^ notes_text notes) false
    (List.exists (fun l -> contains l key) notes)

let test_compiler_rebuild_misses () =
  with_project @@ fun dir ->
  (* Both compilers are told where the stdlib and runtime are, so the only
     thing that differs between the two runs is the executable's bytes. *)
  let exe_dir = Filename.dirname compiler_exe in
  let env = [ "MARCH_STDLIB", Filename.concat exe_dir "../stdlib";
              "MARCH_RUNTIME_DIR", Filename.concat exe_dir "../runtime" ] in
  (* Two runs: the stdlib named another way is typechecked again (no layer),
     then the layer is built. *)
  ignore (march ~env ~dir check_args);
  let (_, _, n) = march ~env ~dir check_args in
  expect_built "the unchanged compiler" n;
  let key = Option.get (key_of n) in
  let rebuilt = Filename.concat dir "march-rebuilt" in
  write_file rebuilt (read_file compiler_exe ^ "\n");
  Unix.chmod rebuilt 0o755;
  (* Twice: the first run of a new compiler typechecks the stdlib itself and
     builds no layer. *)
  let (rc1, out1, n1) = march ~exe:rebuilt ~env ~dir check_args in
  let (rc2, _, n2) = march ~exe:rebuilt ~env ~dir check_args in
  chk_int ("the rebuilt compiler works:\n" ^ out1) 0 rc1;
  chk_int "and again" 0 rc2;
  chk_bool
    ("a compiler with other bytes does not use the old layer: " ^ notes_text (n1 @ n2)) false
    (List.exists (fun l -> contains l key) (n1 @ n2));
  expect_built "the rebuilt compiler's second run" n2

(* ── What hits, and what turns the layer off ─────────────────────────── *)

let test_project_edit_hits () =
  with_project @@ fun dir ->
  let run = [ "entry.march" ] in
  let key = prime ~args:run ~dir () in
  (* A body edit that also moves every later line of both files. *)
  replace_in (Filename.concat dir "app/lib/helper.march")
    ~from:"    Beta.describe(Alpha.Rect(2, 5))"
    ~by:"    let s = Alpha.Rect(2, 6)\n    Beta.describe(s)";
  replace_in (Filename.concat dir "app/entry.march")
    ~from:"    println(Helper.report())"
    ~by:"    println(\"start\")\n    println(Helper.report())";
  let (rc, out, notes) = march ~dir run in
  chk_int ("the edited program runs:\n" ^ out) 0 rc;
  chk_bool ("the new value is computed:\n" ^ out) true
    (contains out "start" && contains out "n=12");
  chk_bool ("an edit of the project's own modules finds the same layer: "
                         ^ notes_text notes) true
    (List.exists (fun l -> contains l ("hit " ^ key)) notes)

(* The default policy: the second build with the same dependencies makes the
   layer, so dependencies that change on every build never get one. *)
let test_second_build_makes_layer () =
  with_project @@ fun dir ->
  let run () = march ~layers:"1" ~dir check_args in
  let (rc1, out1, n1) = run () in
  chk_bool ("the first build makes no layer: " ^ notes_text n1) true
    (has_note n1 "off: the first build with these dependencies");
  let (rc2, out2, n2) = run () in
  expect_built "the second build" n2;
  let (rc3, out3, n3) = run () in
  expect_hit "the third build" n3;
  chk_int "second exit status" rc1 rc2;
  chk_int "third exit status" rc1 rc3;
  chk_string "second output" out1 out2;
  chk_string "third output" out1 out3;
  (* A comment added to a dependency changes nothing the typechecker is
     given: still a hit. *)
  let alpha = Filename.concat dir "deps/alpha/alpha.march" in
  write_file alpha (read_file alpha ^ "-- a comment\n");
  let (_, _, n) = run () in
  expect_hit "after a comment-only edit of a dependency" n;
  (* A dependency really edited before every build: never a layer. *)
  List.iter (fun (from, by) ->
      replace_in alpha ~from ~by;
      let (_, _, n) = run () in
      chk_bool (Printf.sprintf "dependency edit %s: no layer is built (%s)" by (notes_text n))
        true (has_note n "off: the first build with these dependencies"))
    [ "3 * r * r", "4 * r * r"; "4 * r * r", "5 * r * r" ]

let test_dependency_names_project () =
  with_project @@ fun dir ->
  (* `Extra` is the project's and uses no dependency; `Beta` calls it. *)
  write_file (Filename.concat dir "app/lib/extra.march")
    "mod Extra do\n  fn word() : String do \"extra\" end\nend\n";
  replace_in (Filename.concat dir "deps/beta/beta.march")
    ~from:"  fn pair(a, b) do"
    ~by:"  fn leak() : String do\n    Extra.word()\n  end\n\n  fn pair(a, b) do";
  replace_in (Filename.concat dir "app/entry.march")
    ~from:"    println(Helper.report())"
    ~by:"    println(Beta.leak())\n    println(Helper.report())";
  let (rc_off, out_off, _) = march ~layers:"0" ~dir check_args in
  let (rc, out, notes) = march ~dir check_args in
  chk_bool ("a dependency that names a project module turns the layer off: "
                         ^ notes_text notes) true
    (has_note notes "off: dependency module `Beta` refers to `Extra`");
  chk_int "same verdict as layers off" rc_off rc;
  chk_string "same diagnostics as layers off" out_off out;
  (* ... and so does a cycle between the two sides. *)
  replace_in (Filename.concat dir "deps/beta/beta.march") ~from:"Extra.word()"
    ~by:"Helper.report()";
  let (rc_off, out_off, _) = march ~layers:"0" ~dir check_args in
  let (rc, out, notes) = march ~dir check_args in
  chk_bool ("a cycle through a project module turns the layer off: "
                         ^ notes_text notes) true
    (has_note notes "off: dependency module `Beta` and `Helper`");
  chk_int "cycle: same verdict as layers off" rc_off rc;
  chk_string "cycle: same diagnostics as layers off" out_off out

let test_no_dependencies_no_layer () =
  with_project @@ fun dir ->
  (* Everything under the project's own directory: nothing is a dependency. *)
  let app = Filename.concat dir "app" in
  List.iter (fun (from, to_) ->
      write_file (Filename.concat app to_) (read_file (Filename.concat dir from)))
    [ "deps/alpha/alpha.march", "lib/alpha.march"; "deps/alpha/unused.march", "lib/unused.march";
      "deps/beta/beta.march", "lib/beta.march" ];
  let (rc, out, notes) = march ~lib_path:"lib" ~dir check_args in
  chk_int ("accepted:\n" ^ out) 0 rc;
  chk_strings "no layer is asked for" [] notes

let test_three_builders () =
  with_project @@ fun dir ->
  (* A store of its own, so "one layer, no temporary file" is this test's. *)
  let home = Filename.concat dir "home" in
  mkdir_p home;
  warm_home ~home;
  let app = Filename.concat dir "app" in
  let cmd i =
    Printf.sprintf
      "(cd %s && env HOME=%s MARCH_LIB_PATH=%s MARCH_TYPECHECK_LAYERS=eager \
       MARCH_TYPECHECK_LAYERS_DEBUG=1 %s --check entry.march \
       > %s 2>&1; echo $? > %s)"
      (Filename.quote app) (Filename.quote home) (Filename.quote default_lib_path)
      (Filename.quote compiler_exe)
      (Filename.quote (Filename.concat dir (Printf.sprintf "c%d.log" i)))
      (Filename.quote (Filename.concat dir (Printf.sprintf "c%d.rc" i))) in
  ignore (Sys.command (String.concat " & " (List.map cmd [ 1; 2; 3 ]) ^ " & wait"));
  let strip s =
    String.concat "\n" (List.filter (fun l -> not (contains l "[tclayer]"))
                          (String.split_on_char '\n' s)) in
  let out i = strip (read_file (Filename.concat dir (Printf.sprintf "c%d.log" i))) in
  List.iter (fun i ->
      chk_string (Printf.sprintf "builder %d exits 0" i) "0"
        (String.trim (read_file (Filename.concat dir (Printf.sprintf "c%d.rc" i))));
      chk_string (Printf.sprintf "builder %d prints what builder 1 does" i)
        (out 1) (out i)) [ 1; 2; 3 ];
  let files =
    try Array.to_list (Sys.readdir (layer_dir home))
    with Sys_error _ ->
      failf "no layer store was made; the builders said:\n%s"
        (String.concat "\n---\n" (List.map (fun i ->
             read_file (Filename.concat dir (Printf.sprintf "c%d.log" i))) [ 1; 2; 3 ])) in
  chk_int ("one layer is stored: " ^ String.concat " " files) 1
    (List.length (List.filter (fun n -> Filename.check_suffix n ".layer") files));
  chk_bool "no temporary file is left" false
    (List.exists (fun n -> Filename.check_suffix n ".tmp") files);
  let (_, _, notes) = march ~home ~dir check_args in
  expect_hit "a fourth build" notes

(* ── Every mutable cell of the typechecker is classified ─────────────────

   The layer is the state the check of the dependency modules ends in.  A
   module-level table that pass 1 or pass 2 fills and that is in neither the
   layer's state nor (for an input) its key is a table the layer forgets.
   This reads lib/typecheck/*.ml for module-level `ref` and `Hashtbl.create`
   bindings and fails on one that is not listed below.  Adding a cell means
   deciding which it is:

     State   written by pass 1 / pass 2, read later: [Typecheck.layer_capture]
             and [layer_install] carry it
     Key     an input of the check: [Typecheck.layer_key] or
             [Typecheck_nominal.layer_key_view] digests it
     Skip    neither, with the reason *)

type cls = State | Key | Skip of string

let classified : (string * cls) list = [
  (* capture.ml, capture_fix.ml *)
  "lint_bare_callbacks", Key;
  "cache", Skip "memo of source lines";
  (* tc_prof.ml *)
  "last", Skip "profiler"; "sections", Skip "profiler"; "by_file", Skip "profiler";
  "depth", Skip "profiler";
  (* typecheck.ml *)
  "suppress_whole_record_use", Skip "scratch, restored by its user";
  "deferred_pending", Skip "scratch, restored by its user";
  "wildcard_sink", Skip "scratch, restored by its user";
  "untyped_reply_handlers", State;
  "untyped_form_actors", State;
  "untyped_form_calls", State;
  "variant_ctor_order", State;
  "pending_suggest_need", Skip "scratch, restored by its user";
  "cap_module_let_names", State;
  "cap_fn_leaves", State;
  "cap_discard_sites", State;
  "cap_block_tail_leaves", State;
  "stdlib_only_call_spans", State;
  "field_access_keys", State;
  "field_call_arities", State;
  "field_fn_values", State;
  "vault_type_map", Skip "memo on the type map's identity; set again at the end of the check";
  "dump_role_authority", Key;
  "last_role_solve", Skip "memo keyed by physical identity; an installed layer misses and re-solves";
  "last_nonexhaustive_match_spans", Skip "a result, set at the end of the check from the env";
  "stdlib_seed", Skip "set by the driver with the stdlib seed, which the key names";
  "last_with_env_final", Skip "check_module_with_env only";
  "capture_escape_hook", Skip "a hook";
  (* typecheck_builtins.ml *)
  "stdlib_source_files", Key;
  "cap_strict_ceiling", Key;
  "stdlib_roots", Key;
  "stdlib_realpath", Skip "a hook";
  "under_root_memo", Skip "memo of stdlib_roots";
  "stdlib_source_set", Skip "memo of stdlib_source_files";
  "stdlib_test_memo", Skip "memo of stdlib_roots";
  (* typecheck_caps.ml *)
  "closure_views", Skip "statistics"; "closure_lookups", Skip "statistics";
  "closure_fallbacks", Skip "statistics"; "closure_stats_registered", Skip "statistics";
  (* typecheck_env.ml *)
  "cap_solve_generation", Skip "bumped by layer_install: the capability tables are new objects";
  "offer_catchall_depth", Skip "scratch, restored by its user";
  "vault_pin_frames", Skip "scratch, restored by its user";
  "test_build", Key;
  "builtin_type_keys", Skip "filled once from a static table";
  "ctor_index_cache", Skip "memo keyed by the identity of env.ctors";
  "registry_fn_scheme", Skip "a hook";
  "early", Skip "one table per check: [finish_early] has resolved every name bound to an entry";
  "early_shape_of", Skip "a hook";
  "program_private_ctors", Key;
  (* typecheck_exhaustive.ml, typecheck_modcaps.ml *)
  "send_roots_for_tests", Skip "test knob with no writer";
  "proof_based_panic_surface", Key;
  "building", Skip "Typecheck_entry: a program it refuses uses no layer";
  "listed_files", Skip "Typecheck_entry: a program it refuses uses no layer";
  (* typecheck_journal.ml: what the module store records while one group is checked *)
  "recording", Skip "module store: off outside one group"; "watched", Skip "module store: set per group";
  "merging", Skip "module store: set per group"; "merged", Skip "module store: set per group";
  "log", Skip "module store: set per group"; "broken", Skip "module store: set per group";
  "record_names", Skip "module store: set per group"; "displayed", Skip "module store: set per group";
  (* typecheck_nominal.ml: computed from the whole program before pass 1 *)
  "refs", Key; "user_reserved_refs", Key; "current_entry", Key; "arity_tbl", Key;
  "short_tbl", Key; "std_identity_tbl", Key;
  "std_ref_tbl", Skip "the stdlib's references, from the seed the key names";
  "used_use_spans", State;
  "display_short", Key; "qualified_display", Skip "scratch, restored by its user";
  "base_shadow_tbl", Key; "record_refs", Key; "record_short", Key; "ambiguous_refs", Key;
  (* typecheck_reorder.ml *)
  "order_trace_unit", Skip "MARCH_TC_ORDER_TRACE only, which turns layers off";
  "order_placeholders", State; "order_ph_by_short", State;
  "order_prebound", State;
  "last_dep_groups", Skip "set by each reorder_decls call and read straight after";
  (* typecheck_retire.ml, typecheck_suggest.ml *)
  "src_cache", Skip "memo of source lines"; "source_cache", Skip "memo of source text";
  (* typecheck_types.ml *)
  "_counter", State; "_tvar_names", State; "_tvar_ctr", State; "_record_names", State;
  (* typecheck_unify.ml *)
  "cap_fix_source", Skip "memo of source lines";
  "cap_result_rhs", State;
  "expanding_records", Skip "scratch, restored by its user";
  "record_home_defs", State;
  "expanding_aliases", Skip "scratch, restored by its user";
  "expand_record_ref", Skip "a hook";
]

let test_cells_classified () =
  let dir = Filename.concat (Filename.dirname Sys.executable_name) "../lib/typecheck" in
  let files =
    try List.filter (fun f -> Filename.check_suffix f ".ml") (Array.to_list (Sys.readdir dir))
    with Sys_error _ -> [] in
  if files = [] then failf "no typechecker sources under %s" dir;
  let re =
    Str.regexp
      "^let +\\([a-z_][A-Za-z0-9_']*\\)[^=\n]*= *\\(ref\\b\\|Hashtbl\\.create\\|Stack\\.create\\|Queue\\.create\\)" in
  let found = ref [] in
  List.iter (fun f ->
      let src = read_file (Filename.concat dir f) in
      let rec go pos =
        match Str.search_forward re src pos with
        | exception Not_found -> ()
        | i -> found := (Str.matched_group 1 src, f) :: !found; go (i + 1) in
      go 0) files;
  chk_bool "the scan finds the typechecker's cells" true (List.length !found > 60);
  let unknown =
    List.filter (fun (name, _) -> not (List.mem_assoc name classified)) !found in
  if unknown <> [] then
    failf
      "module-level mutable cells of lib/typecheck with no entry in test/test_typecheck_layer.ml's \
       [classified] (is it layer state, a key input, or neither?): %s"
      (String.concat ", " (List.map (fun (n, f) -> n ^ " (" ^ f ^ ")") unknown));
  (* Every State cell is named in the capture and in the install. *)
  let tc = read_file (Filename.concat dir "typecheck.ml") in
  let between a b =
    match Str.search_forward (Str.regexp_string a) tc 0 with
    | exception Not_found -> ""
    | i ->
      (match Str.search_forward (Str.regexp_string b) tc i with
       | exception Not_found -> ""
       | j -> String.sub tc i (j - i)) in
  let capture = between "let layer_capture" "let layer_install"
  and install = between "let layer_install" "let check_module_core" in
  List.iter (fun (name, cls) ->
      if cls = State then begin
        chk_bool (name ^ " is captured into the layer") true (contains capture name);
        chk_bool (name ^ " is installed from the layer") true (contains install name)
      end) classified

(* The same for the store of project modules ([Typecheck.check_decls_stored]):
   what the check of one module leaves in a State cell above, or in a table or
   list of the environment, is in [store_tables] or [store_lists], or is listed
   here with how it is carried. *)
let stored_otherwise = [
  "_counter", "the numbers made are counted (s_ids)";
  "_tvar_ctr", "s_letters";
  "_record_names", "the registrations are repeated (s_record_names)";
  "cap_discard_sites", "stored with its diagnostics list replaced";
  "order_placeholders", "filled in pass 1, which always runs";
  "order_prebound", "MARCH_TC_ORDER_TRACE only, which turns layers off";
  (* env *)
  "pending_constraints", "empty between groups, or the group is not stored";
  "pending_fields", "empty between groups, or the group is not stored";
  "current_decl", "unchanged by a group, or it is not stored";
  "import_tracker", "s_imports";
  "offer_conts", "unchanged by a group, or it is not stored";
]

let test_module_store_cells () =
  let dir = Filename.concat (Filename.dirname Sys.executable_name) "../lib/typecheck" in
  let tc = read_file (Filename.concat dir "typecheck.ml") in
  let section =
    let find s from = Str.search_forward (Str.regexp_string s) tc from in
    match find "let store_tables (e : env)" 0 with
    | exception Not_found -> failf "no store_tables in typecheck.ml"
    | i -> String.sub tc i (find "let module_world" i - i) in
  let env_src = read_file (Filename.concat dir "typecheck_env.ml") in
  let env_type =
    let i = Str.search_forward (Str.regexp "^type env = {") env_src 0 in
    String.sub env_src i (Str.search_forward (Str.regexp "^}") env_src i - i) in
  let env_cells = ref [] in
  let re = Str.regexp "^  \\([a-z_]+\\) *:[^;]*\\(Hashtbl\\.t\\| ref\\);" in
  let rec go pos = match Str.search_forward re env_type pos with
    | exception Not_found -> ()
    | i -> env_cells := Str.matched_group 1 env_type :: !env_cells; go (i + 1) in
  go 0;
  chk_bool "the scan finds the environment's tables" true (List.length !env_cells > 40);
  let cells = List.filter_map (fun (n, c) -> if c = State then Some n else None) classified in
  let missing =
    List.filter (fun n ->
        not (List.mem_assoc n stored_otherwise) && not (contains section ("\"" ^ n ^ "\"")))
      (cells @ !env_cells) in
  if missing <> [] then
    failf "not in Typecheck.store_tables or store_lists, nor in [stored_otherwise]: %s. A stored \
           module would lose what its check writes there (specs/features/typecheck-module-store.md)."
      (String.concat ", " missing)

(* ── Running the scenarios ───────────────────────────────────────────────
   Each compiler run here takes seconds (it typechecks and proves a real
   program) and there are about fifty, so the scenarios run in child
   processes, four at a time.  The first Slow case to run starts them all;
   each case then reports its own scenario. *)

let scenarios : (string * (unit -> unit)) list = [
  "--check: off, cold and warm print the same", test_check_same;
  "interpreted run: off, cold and warm agree", test_run_same;
  "march check: off, cold and warm print the same", test_march_check_same;
  "--emit-llvm: off, cold and warm emit the same IR", test_emit_llvm_same;
  "split build: off, cold and warm have the same pre-emit key parts", test_emit_key_same;
  "--emit-core-ast: cold and warm print the same types", test_emit_core_ast_same;
  "verify mode passes", test_verify_mode;
  "stale: an edited dependency misses", test_dependency_edit_misses;
  "stale: with the sources out of the key, the edit is not noticed", test_weak_key_is_stale;
  "stale: another order of the dependency roots misses", test_root_order_misses;
  "stale: a typing flag or MARCH_* variable misses", test_flag_misses;
  "stale: a rebuilt compiler misses", test_compiler_rebuild_misses;
  "an edit of the project's own modules hits", test_project_edit_hits;
  "a dependency that names a project module: layer off", test_dependency_names_project;
  "no dependency roots: no layer", test_no_dependencies_no_layer;
  "by default the second build makes the layer", test_second_build_makes_layer;
  "three builders at once", test_three_builders;
]

(* Each scenario's name, and why it failed if it did.  Also used by
   test_typecheck_modules.ml. *)
let run_scenarios ~(tag : string) (scenarios : (string * (unit -> unit)) list)
    : (string * string option) list =
    if not (Sys.file_exists compiler_exe) then
      List.map (fun (name, _) -> (name, Some ("compiler not found at " ^ compiler_exe))) scenarios
    else begin
      let root = Lazy.force suite_root in
      warm_home ~home:(home ());
      let fail_file i = Filename.concat root (Printf.sprintf "%s%d.fail" tag i) in
      let start i f =
        flush stdout; flush stderr;
        match Unix.fork () with
        | 0 ->
          scenario := i;
          (try f ()
           with e ->
             write_file (fail_file i)
               (match e with Failure m -> m | e -> Printexc.to_string e));
          Unix._exit 0
        | pid -> pid in
      let rec run running pending =
        match running, pending with
        | [], [] -> ()
        | _, (i, f) :: rest when List.length running < 4 -> run (start i f :: running) rest
        | _ ->
          let (pid, _) = Unix.wait () in
          run (List.filter (fun p -> p <> pid) running) pending in
      run [] (List.mapi (fun i (_, f) -> (i + 1, f)) scenarios);
      List.mapi (fun i (name, _) ->
          let f = fail_file (i + 1) in
          (name, if Sys.file_exists f then Some (read_file f) else None)) scenarios
    end

let results : (string * string option) list Lazy.t = lazy (run_scenarios ~tag:"layer" scenarios)

let tests =
  Alcotest.test_case "every mutable cell of the typechecker is classified" `Quick
    test_cells_classified
  :: Alcotest.test_case "every one of them is in the module store" `Quick test_module_store_cells
  :: List.map (fun (name, _) ->
      Alcotest.test_case name `Slow (fun () ->
          match List.assoc name (Lazy.force results) with
          | None -> ()
          | Some why -> Alcotest.fail why)) scenarios
