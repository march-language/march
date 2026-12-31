(* MARCH_UNITS: a program emitted as several LLVM units, compiled separately
   and linked (lib/tir/llvm_units.ml; package B3 of
   specs/plans/2026-12-21-compiler-speed-parallel-plan.md).

   With the switch unset a dev `--compile` build chooses the count from the
   program's size ([default_units] in bin/stage_backend.ml); the "default:" cases pin
   that rule's observable ends: a small program whole, a large one split,
   MARCH_UNITS=1 as the opt-out with its own cache entry.

   Each other case builds a small two-file program (an entry module and a `Helper`
   library module on MARCH_LIB_PATH) with the switch unset and set, and
   compares what a user can observe.  `MARCH_UNITS=module` puts each source
   file in its own unit, so the cases can assert where a function landed
   instead of trusting that some boundary was crossed.

   The corpus-wide version of "same output, same exit status" is
   scripts/units-oracle.sh; this file pins the invariants one at a time, and
   [modes] is the list a later package (B7) widens. *)

let compiler_exe =
  let exe_dir = Filename.dirname Sys.executable_name in
  Filename.concat exe_dir "../bin/main.exe"

(* The settings every behavioural case is run under. *)
let modes = [ "2"; "3"; "module"; "provenance" ]

let read_file path =
  try
    let ic = open_in_bin path in
    let s = really_input_string ic (in_channel_length ic) in
    close_in ic;
    s
  with Sys_error _ -> ""

let write_file path s = Out_channel.with_open_bin path (fun oc -> output_string oc s)

let contains hay needle =
  let n = String.length hay and m = String.length needle in
  let rec go i = i + m <= n && (String.sub hay i m = needle || go (i + 1)) in
  m = 0 || go 0

(* [lstat]: a symbolic link to a directory is removed, not emptied. *)
let rec rm_rf p =
  match (Unix.lstat p).Unix.st_kind with
  | Unix.S_DIR ->
    Array.iter (fun c -> rm_rf (Filename.concat p c)) (Sys.readdir p);
    (try Unix.rmdir p with Unix.Unix_error _ -> ())
  | _ -> (try Sys.remove p with Sys_error _ -> ())
  | exception Unix.Unix_error _ -> ()

let scratch_n = ref 0

(* A fresh directory that is also the private HOME, so no build sees another's
   caches (the CAS is <cwd>/.march/cas and ~/.march/cas). *)
let with_scratch f =
  incr scratch_n;
  let dir = Filename.concat (Filename.get_temp_dir_name ())
      (Printf.sprintf "march_units.%d.%d" (Unix.getpid ()) !scratch_n) in
  rm_rf dir;
  Unix.mkdir dir 0o755;
  Fun.protect ~finally:(fun () -> rm_rf dir) (fun () -> f dir)

let helper_src = {|mod Helper do
  type Shape = Circle(Int) | Rect(Int, Int) | Dot
  derive Eq for Shape

  fn area(s : Shape) : Int do
    match s do
      Circle(r) -> 3 * r * r
      Rect(w, h) -> w * h
      Dot -> 0
    end
  end

  fn total(xs : List(Shape), acc : Int) : Int do
    match xs do
      Nil -> acc
      Cons(s, rest) -> total(rest, acc + area(s))
    end
  end

  fn tag_of(n : Int) do
    if n > 1 do :big else :small end
  end

  fn same(a : Shape, b : Shape) : Bool do
    a == b
  end

  fn adder(n : Int) do
    fn x -> x + n
  end

  fn boom(n : Int) : Int do
    if n > 2 do panic("helper went boom") else n end
  end

  -- Not a tail call, and recursive: a frame of its own under the panic.
  fn deep(n : Int) : Int do
    if n <= 0 do boom(9) else 1 + deep(n - 1) end
  end

  -- Records released through an erased type: the runtime frees their String
  -- field only if this unit registered the shape's deep drop
  -- (test/native/erased_record_deep_release_probe.march).
  type Box = Bx(List(b))

  fn count_keep(rows : List(a), pred, n : Int) : Int do
    match rows do
    Nil -> n
    Cons(h, t) ->
      if pred(h) == true do count_keep(t, pred, n + 1)
      else count_keep(t, pred, n)
      end
    end
  end

  fn run_box(box, rows) do
    match box do
    Bx(preds) ->
      match preds do
      Cons(p, _) -> count_keep(rows, p, 0)
      Nil        -> 0 - 1
      end
    end
  end

  fn rows(i : Int) do
    Cons({ id: i, age: 30, name: "ann" ++ int_to_string(i) },
    Cons({ id: i + 1, age: 25, name: "bob" ++ int_to_string(i) }, Nil))
  end

  fn fresh(i : Int, acc : Int) : Int do
    if i <= 0 do acc
    else fresh(i - 1, acc + run_box(Bx(Cons(fn r -> r.age > 28, Nil)), rows(i)))
    end
  end

  fn leak_growth() : Int do
    let w = fresh(5, 0)
    let a0 = live_allocs()
    let x = fresh(200, 0)
    let a1 = live_allocs()
    a1 - a0 + (w - 5) + (x - 200)
  end
end
|}

let entry_src = {|mod UnitsProbe do
  needs IO.Console

  fn apply_twice(f, x : Int) : Int do
    f(f(x))
  end

  fn main() : Unit needs IO.Console do
    let shapes = Cons(Helper.Circle(2), Cons(Helper.Rect(3, 4), Cons(Helper.Dot, Nil)))
    println("total " ++ int_to_string(Helper.total(shapes, 0)))
    println("atom " ++ to_string(Helper.tag_of(5)) ++ " " ++ to_string(Helper.tag_of(0)) ++ " " ++ to_string(:local_only))
    println("same " ++ to_string(Helper.same(Helper.Rect(1, 2), Helper.Rect(1, 2))) ++ " " ++ to_string(Helper.Dot == Helper.Circle(1)))
    println("closure " ++ int_to_string(apply_twice(Helper.adder(10), 1)))
    println("mapped " ++ to_string(List.map(Cons(1, Cons(2, Cons(3, Nil))), fn x -> x * 2)))
    println("helper record growth " ++ int_to_string(Helper.leak_growth()))
    println("entry record growth " ++ int_to_string(own_growth()))
    ()
  end

  -- The helper's erased-record probe again, with a record shape of this
  -- file's own: whichever file is not in the first unit, its unit must
  -- register the drop.
  fn own_rows(i : Int) do
    Cons({ key: i, weight: 30, title: "t" ++ int_to_string(i) },
    Cons({ key: i + 1, weight: 25, title: "u" ++ int_to_string(i) }, Nil))
  end

  fn own_fresh(i : Int, acc : Int) : Int do
    if i <= 0 do acc
    else own_fresh(i - 1, acc + Helper.run_box(Helper.Bx(Cons(fn r -> r.weight > 28, Nil)), own_rows(i)))
    end
  end

  fn own_growth() : Int do
    let w = own_fresh(5, 0)
    let a0 = live_allocs()
    let x = own_fresh(200, 0)
    let a1 = live_allocs()
    a1 - a0 + (w - 5) + (x - 200)
  end
end
|}

let panic_entry_src = {|mod UnitsPanic do
  needs IO.Console

  -- Recursive and not a tail call: a frame of the entry file's own.
  fn outer(n : Int) : Int do
    if n <= 0 do Helper.deep(3) else 1 + outer(n - 1) end
  end

  fn main() : Unit needs IO.Console do
    println("before")
    println(int_to_string(outer(2)))
    ()
  end
end
|}

let test_entry_src = {|mod UnitsTests do
  test "helper area" do
    assert Helper.area(Helper.Rect(2, 5)) == 10
  end

  test "helper atoms" do
    assert Helper.tag_of(9) == :big
  end

  test "a failing one" do
    assert Helper.area(Helper.Dot) == 1
  end
end
|}

(* Lay out a project: lib/helper.march and the entry file. *)
let project dir ~entry =
  let lib = Filename.concat dir "lib" in
  Unix.mkdir lib 0o755;
  write_file (Filename.concat lib "helper.march") helper_src;
  write_file (Filename.concat dir "prog.march") entry

(* Run the compiler in [dir] with [units] (None: MARCH_UNITS unset).  The log
   goes to a file, never a pipe: a piped `--compile` can hang. *)
let march ?(env = "") ?units ~dir ~log args =
  let units_env = match units with
    | None -> "-u MARCH_UNITS"
    | Some u -> "MARCH_UNITS=" ^ Filename.quote u in
  let cmd = Printf.sprintf
      "cd %s && env %s HOME=%s MARCH_LIB_PATH=%s %s %s %s > %s 2>&1"
      (Filename.quote dir) units_env (Filename.quote dir)
      (Filename.quote (Filename.concat dir "lib")) env
      (Filename.quote compiler_exe) args (Filename.quote log) in
  Sys.command cmd

let must_build ?env ?units ~dir ?(flags = "") out =
  let log = Filename.concat dir (out ^ ".build.log") in
  let rc = march ?env ?units ~dir ~log (Printf.sprintf "--compile %s -o %s prog.march" flags out) in
  if rc <> 0 then
    Alcotest.failf "MARCH_UNITS=%s: build failed (rc=%d):\n%s"
      (Option.value ~default:"(unset)" units) rc (read_file log)

(* (exit status, stdout, stderr) of [dir]/[exe]. *)
let run ~dir exe =
  let o = Filename.concat dir (exe ^ ".out") and e = Filename.concat dir (exe ^ ".err") in
  let rc = Sys.command (Printf.sprintf "cd %s && ./%s > %s 2> %s < /dev/null"
      (Filename.quote dir) exe (Filename.quote o) (Filename.quote e)) in
  (rc, read_file o, read_file e)

(* The IR files a build left for prog.march: prog.ll, then prog.u<k>.ll. *)
let unit_files dir =
  let first = Filename.concat dir "prog.ll" in
  let rec more k =
    let f = Filename.concat dir (Printf.sprintf "prog.u%d.ll" k) in
    if Sys.file_exists f then f :: more (k + 1) else [] in
  if Sys.file_exists first then first :: more 1 else []

let lines s = String.split_on_char '\n' s

(* The index of the unit that defines LLVM function [name]; fails unless
   exactly one does. *)
let defining_unit files name =
  let is_def line =
    String.length line > 7 && String.sub line 0 7 = "define "
    && contains line ("@" ^ name ^ "(") in
  let hits = List.filteri (fun _ f -> List.exists is_def (lines (read_file f))) files in
  match hits with
  | [ f ] ->
    let rec idx i = function
      | [] -> assert false
      | x :: _ when x = f -> i
      | _ :: r -> idx (i + 1) r in
    idx 0 files
  | l -> Alcotest.failf "%s is defined in %d units, expected exactly one" name (List.length l)

let emit_units ?(flags = "") ~dir units =
  List.iter (fun f -> Sys.remove f) (unit_files dir);
  let log = Filename.concat dir "emit.log" in
  let rc = march ?units ~dir ~log (Printf.sprintf "--emit-llvm %s prog.march" flags) in
  if rc <> 0 then Alcotest.failf "--emit-llvm failed (rc=%d):\n%s" rc (read_file log);
  unit_files dir

(* ── Placement and cross-unit declares ─────────────────────────────── *)

let test_module_split_places_files_apart () =
  with_scratch @@ fun dir ->
  project dir ~entry:entry_src;
  let files = emit_units ~dir (Some "module") in
  Alcotest.(check bool) "more than one unit was emitted" true (List.length files > 1);
  let helper = defining_unit files "Helper.total" in
  (* The entry file's `main`, emitted as @march_main. *)
  let caller = defining_unit files "march_main" in
  Alcotest.(check bool) "Helper.total and the entry file's main are in different units"
    true (helper <> caller);
  let caller_ir = read_file (List.nth files caller) in
  (* The entry unit calls Helper.total: it must declare it, with the
     definition's signature, and not define it. *)
  let def_line =
    List.find (fun l -> String.length l > 7 && String.sub l 0 7 = "define "
                        && contains l "@Helper.total(")
      (lines (read_file (List.nth files helper))) in
  let decl_line =
    match List.find_opt (fun l -> String.length l > 8 && String.sub l 0 8 = "declare "
                                  && contains l "@Helper.total(") (lines caller_ir) with
    | Some l -> l
    | None -> Alcotest.fail "the calling unit has no declare for Helper.total" in
  let ret_of line kw =
    let rest = String.sub line (String.length kw) (String.length line - String.length kw) in
    String.trim (String.sub rest 0 (String.index rest '@')) in
  Alcotest.(check string) "the declare's return type is the definition's"
    (ret_of def_line "define ") (ret_of decl_line "declare ");
  (* Program-wide tables live in the first unit only. *)
  List.iteri (fun i f ->
      let ir = read_file f in
      if i > 0 then begin
        Alcotest.(check bool) (Printf.sprintf "unit %d defines no entry point" i) false
          (contains ir "define i32 @main(");
        Alcotest.(check bool) (Printf.sprintf "unit %d carries no capability marker" i) false
          (contains ir "@__march_cap_");
        Alcotest.(check bool) (Printf.sprintf "unit %d has an init function" i) true
          (contains ir (Printf.sprintf "define hidden void @march_unit_init.%d()" i));
        Alcotest.(check bool) (Printf.sprintf "unit %d registers its own function table" i) true
          (contains ir (Printf.sprintf "@march_fn_table.%d" i))
      end else begin
        Alcotest.(check bool) "the first unit defines main" true (contains ir "define i32 @main(");
        List.iteri (fun k _ ->
            if k > 0 then
              Alcotest.(check bool) (Printf.sprintf "main calls unit %d's init" k) true
                (contains ir (Printf.sprintf "  call void @march_unit_init.%d()\n" k)))
          files
      end)
    files

let test_count_split_is_deterministic () =
  with_scratch @@ fun dir ->
  project dir ~entry:entry_src;
  let snapshot () = List.map read_file (emit_units ~dir (Some "3")) in
  let a = snapshot () in
  let b = snapshot () in
  Alcotest.(check int) "three units" 3 (List.length a);
  Alcotest.(check bool) "two emissions give the same unit texts" true (a = b)

(* ── The default and the fallbacks ─────────────────────────────────── *)

let single_unit_ir ?flags ~dir units =
  match emit_units ?flags ~dir units with
  | [ f ] -> read_file f
  | l -> Alcotest.failf "expected one unit, got %d" (List.length l)

let test_unset_and_one_are_the_same () =
  with_scratch @@ fun dir ->
  project dir ~entry:entry_src;
  let unset = single_unit_ir ~dir None in
  let one = single_unit_ir ~dir (Some "1") in
  Alcotest.(check bool) "MARCH_UNITS=1 emits the IR an unset switch does" true (unset = one);
  Alcotest.(check bool) "one unit has no init function" false (contains unset "march_unit_init");
  Alcotest.(check bool) "one unit has no linkonce_odr helper" false (contains unset "linkonce_odr")

(* A build that must stay one unit ignores the switch: same IR as unset. *)
let fallback_case flags () =
  with_scratch @@ fun dir ->
  project dir ~entry:entry_src;
  let unset = single_unit_ir ~flags ~dir None in
  let forced = single_unit_ir ~flags ~dir (Some "2") in
  Alcotest.(check bool) (flags ^ ": MARCH_UNITS=2 changes nothing") true (unset = forced);
  let forced = single_unit_ir ~flags ~dir (Some "module") in
  Alcotest.(check bool) (flags ^ ": MARCH_UNITS=module changes nothing") true (unset = forced);
  let forced = single_unit_ir ~flags ~dir (Some "provenance") in
  Alcotest.(check bool) (flags ^ ": MARCH_UNITS=provenance changes nothing") true (unset = forced)

let test_bad_value_is_refused () =
  with_scratch @@ fun dir ->
  project dir ~entry:entry_src;
  let log = Filename.concat dir "bad.log" in
  let rc = march ~units:"lots" ~dir ~log "--compile -o out prog.march" in
  Alcotest.(check int) "a value that is not a unit count exits 2" 2 rc;
  Alcotest.(check bool) "and says what is accepted" true
    (contains (read_file log) "MARCH_UNITS must be")

(* ── Behaviour ──────────────────────────────────────────────────────── *)

let test_same_output () =
  with_scratch @@ fun dir ->
  project dir ~entry:entry_src;
  must_build ~dir "ref";
  let (rc0, out0, _) = run ~dir "ref" in
  Alcotest.(check int) "the one-unit build exits 0" 0 rc0;
  Alcotest.(check bool) "it names an atom only the helper module mentions" true
    (contains out0 "atom :big :small :local_only");
  Alcotest.(check bool) ("no record leaks with one unit: " ^ out0) true
    (contains out0 "helper record growth 0" && contains out0 "entry record growth 0");
  List.iter (fun u ->
      must_build ~units:u ~dir ("split_" ^ u);
      let (rc, out, _) = run ~dir ("split_" ^ u) in
      Alcotest.(check int) (Printf.sprintf "MARCH_UNITS=%s: exit status" u) rc0 rc;
      Alcotest.(check string) (Printf.sprintf "MARCH_UNITS=%s: stdout" u) out0 out)
    modes

(* A panic raised in one unit under a caller in another: the report names the
   same location and the same frames as the one-unit build's (each unit
   registers its own function table). *)
let test_panic_report_across_units () =
  with_scratch @@ fun dir ->
  project dir ~entry:panic_entry_src;
  must_build ~dir "ref";
  let (rc0, out0, err0) = run ~dir "ref" in
  Alcotest.(check bool) "the one-unit build panics" true (rc0 <> 0);
  Alcotest.(check bool) ("its report has the message: " ^ err0) true
    (contains err0 "helper went boom");
  (* A frame from each file, so with `module` one is in a unit other than
     the first whichever way the files were ordered. *)
  Alcotest.(check bool) ("its report lists the helper's frame: " ^ err0) true
    (contains err0 "fn deep(");
  Alcotest.(check bool) ("and the entry file's: " ^ err0) true
    (contains err0 "fn outer(");
  List.iter (fun u ->
      must_build ~units:u ~dir ("split_" ^ u);
      let (rc, out, err) = run ~dir ("split_" ^ u) in
      Alcotest.(check int) (Printf.sprintf "MARCH_UNITS=%s: exit status" u) rc0 rc;
      Alcotest.(check string) (Printf.sprintf "MARCH_UNITS=%s: stdout" u) out0 out;
      Alcotest.(check string) (Printf.sprintf "MARCH_UNITS=%s: the panic report" u) err0 err)
    modes

let test_test_runner () =
  with_scratch @@ fun dir ->
  project dir ~entry:test_entry_src;
  must_build ~dir ~flags:"--test" "ref";
  let (rc0, out0, err0) = run ~dir "ref" in
  Alcotest.(check bool) "the one-unit test binary fails (one test fails on purpose)" true (rc0 <> 0);
  List.iter (fun u ->
      must_build ~units:u ~dir ~flags:"--test" ("split_" ^ u);
      let (rc, out, err) = run ~dir ("split_" ^ u) in
      Alcotest.(check int) (Printf.sprintf "MARCH_UNITS=%s: exit status" u) rc0 rc;
      Alcotest.(check string) (Printf.sprintf "MARCH_UNITS=%s: stdout" u) out0 out;
      Alcotest.(check string) (Printf.sprintf "MARCH_UNITS=%s: stderr" u) err0 err)
    modes

(* Capability by absence: the markers of a split build are the one-unit
   build's, no more (a unit must not drag in what the program never calls). *)
let cap_markers ir =
  List.filter_map (fun l ->
      if String.length l > 13 && String.sub l 0 13 = "@__march_cap_" then
        Some (String.sub l 0 (String.index l ' '))
      else None) (lines ir)
  |> List.sort_uniq String.compare

let test_capability_markers () =
  with_scratch @@ fun dir ->
  project dir ~entry:entry_src;
  let unset = cap_markers (single_unit_ir ~dir None) in
  Alcotest.(check bool) "the program has the console capability" true
    (List.mem "@__march_cap_IO_Console" unset);
  Alcotest.(check bool) "and not the network one" false
    (List.exists (fun m -> contains m "Net") unset);
  List.iter (fun u ->
      let files = emit_units ~dir (Some u) in
      let got = cap_markers (String.concat "\n" (List.map read_file files)) in
      Alcotest.(check (list string)) (Printf.sprintf "MARCH_UNITS=%s: capability markers" u)
        unset got)
    modes

(* A hot-reload server build: slots, their hashes and names are published
   from the first unit for functions that live in others. *)
let test_hot_reload_slots () =
  with_scratch @@ fun dir ->
  project dir ~entry:entry_src;
  let flags = "--hot-reload Helper" in
  let publishes ir =
    List.filter (fun l -> contains l "call i32 @march_dispatch_publish(") (lines ir)
    |> List.sort String.compare in
  let names ir =
    List.filter (fun l -> contains l "@.hr_name" && contains l "constant") (lines ir)
    |> List.sort String.compare in
  let unset = single_unit_ir ~flags ~dir None in
  Alcotest.(check bool) "Helper's functions are slots" true (publishes unset <> []);
  List.iter (fun u ->
      let files = emit_units ~flags ~dir (Some u) in
      Alcotest.(check bool) (Printf.sprintf "MARCH_UNITS=%s: split" u) true (List.length files > 1);
      let first = read_file (List.hd files) in
      Alcotest.(check (list string)) (Printf.sprintf "MARCH_UNITS=%s: slot publishes" u)
        (publishes unset) (publishes first);
      Alcotest.(check (list string)) (Printf.sprintf "MARCH_UNITS=%s: slot names" u)
        (names unset) (names first);
      List.iteri (fun i f ->
          if i > 0 then
            Alcotest.(check bool) (Printf.sprintf "unit %d publishes no slot" i) false
              (contains (read_file f) "@march_dispatch_publish(ptr"))
        files;
      must_build ~units:u ~dir ~flags ("hr_" ^ u);
      let (rc, out, _) = run ~dir ("hr_" ^ u) in
      Alcotest.(check int) (Printf.sprintf "MARCH_UNITS=%s: the hot-reload build runs" u) 0 rc;
      Alcotest.(check bool) (Printf.sprintf "MARCH_UNITS=%s: and prints the total" u) true
        (contains out "total 24"))
    [ "2"; "module"; "provenance" ]

(* ── The provenance partition (package B4) ──────────────────────────── *)

(* The functions each unit defines, by LLVM name, in the order of the text.
   A [linkonce_odr] helper is defined by every unit that asks for one, and
   the tables' end markers and init functions are per unit by construction:
   none of them is a function the partition places. *)
let unit_members file =
  List.filter_map (fun line ->
      if String.length line > 7 && String.sub line 0 7 = "define "
         && not (contains line "linkonce_odr") then
        match String.index_opt line '@' with
        | None -> None
        | Some i ->
          let rest = String.sub line (i + 1) (String.length line - i - 1) in
          let name =
            if rest <> "" && rest.[0] = '"' then
              (match String.index_from_opt rest 1 '"' with
               | Some q -> String.sub rest 1 (q - 1) | None -> rest)
            else (match String.index_opt rest '(' with
                | Some q -> String.sub rest 0 q | None -> rest) in
          if contains name "march_unit_init." || contains name "march_text_end"
             || contains name "__march_rc_" || contains name "..march_i63" then None
          else Some name
      else None)
    (lines (read_file file))

(* name -> unit index, over every unit of a build. *)
let membership files =
  let tbl = Hashtbl.create 256 in
  List.iteri (fun k f -> List.iter (fun n -> Hashtbl.replace tbl n k) (unit_members f)) files;
  tbl

(* Where the partition puts things: the program's own code and everything
   made for it in the first (shared) unit, stdlib-only code in the second. *)
let test_provenance_placement () =
  with_scratch @@ fun dir ->
  project dir ~entry:entry_src;
  let files = emit_units ~dir (Some "provenance") in
  Alcotest.(check int) "two units: the program's and the stdlib's" 2 (List.length files);
  let program = unit_members (List.nth files 0) and stdlib = unit_members (List.nth files 1) in
  let in_program what pred =
    Alcotest.(check bool) (what ^ " is in the program's unit") true (List.exists pred program);
    Alcotest.(check bool) (what ^ " is not in the stdlib's unit") false (List.exists pred stdlib) in
  in_program "a library function" (fun n -> n = "Helper.total");
  in_program "an entry-file function" (fun n -> n = "own_fresh");
  in_program "a lambda of the library" (fun n -> contains n "$apply$" && contains n "Helper_adder");
  in_program "a library generic's instance" (fun n -> contains n "Helper.count_keep$");
  (* `List.map` is the stdlib's, but this instance is specialised for a
     lambda of `main`. *)
  in_program "a stdlib generic specialised for a program lambda"
    (fun n -> contains n "List.map" && contains n "main");
  in_program "the drop of a program type" (fun n -> contains n "__drop" && contains n "Shape");
  (* A record shape nobody declared: it exists because the program uses it. *)
  in_program "the drop of an anonymous record" (fun n -> contains n "__drop$R3_");
  Alcotest.(check bool) "the stdlib's unit has functions" true (stdlib <> []);
  List.iter (fun n ->
      List.iter (fun mark ->
          if contains n mark then
            Alcotest.failf "%s is in the stdlib's unit but names the program's %s" n mark)
        [ "Helper"; "Shape"; "Bx"; "own_"; "_main" ])
    stdlib;
  Alcotest.(check bool) "a stdlib function used by the program is in the stdlib's unit" true
    (List.exists (fun n -> contains n "println") stdlib);
  Alcotest.(check bool) "a stdlib lambda is in the stdlib's unit" true
    (List.exists (fun n -> contains n "$apply$") stdlib)

(* An actor's glue (handlers, dispatch, spawn, the state drop) follows the
   actor's declaration: a program actor's is the program's. *)
let actor_entry_src = {|mod UnitsActor do
  needs IO.Console

  actor Tally do
    state { seen : List(String) }
    init  { seen: Nil }
    on Note(s : String) do
      { seen: Cons(s, state.seen) }
    end
  end

  fn main() : Unit needs IO.Console do
    let t = spawn(Tally)
    send(t, Note("a"))
    println("total " ++ int_to_string(Helper.total(Cons(Helper.Circle(2), Nil), 0)))
    ()
  end
end
|}

let test_provenance_actor_glue () =
  with_scratch @@ fun dir ->
  project dir ~entry:actor_entry_src;
  let files = emit_units ~dir (Some "provenance") in
  Alcotest.(check int) "two units" 2 (List.length files);
  let program = unit_members (List.nth files 0) and stdlib = unit_members (List.nth files 1) in
  let tally l = List.filter (fun n -> contains n "Tally") l in
  Alcotest.(check bool) "the actor's dispatch is in the program's unit" true
    (List.mem "Tally_dispatch" program);
  Alcotest.(check bool) "so is the rest of its glue" true (List.length (tally program) > 1);
  Alcotest.(check (list string)) "nothing of the actor is in the stdlib's unit" [] (tally stdlib);
  must_build ~units:"provenance" ~dir "actor_p";
  let (rc, out, _) = run ~dir "actor_p" in
  Alcotest.(check int) "it runs" 0 rc;
  Alcotest.(check bool) "and prints" true (contains out "total 12")

(* Replace the first [needle] of [s]; fails when it is absent, so an edit
   recipe cannot silently stop editing. *)
let replace_once s ~needle ~by =
  let n = String.length needle and l = String.length s in
  let rec find i =
    if i + n > l then Alcotest.failf "edit recipe: %S not found" needle
    else if String.sub s i n = needle then i else find (i + 1) in
  let i = find 0 in
  String.sub s 0 i ^ by ^ String.sub s (i + n) (l - i - n)

(* Three edits of lib/helper.march (the recipes of M2,
   test/test_unit_stability.ml: a body edit, a new string, a new function). *)
let helper_edits = [
  "body edit",
  (fun s -> replace_once s ~needle:"Circle(r) -> 3 * r * r" ~by:"Circle(r) -> 3 * r * r + 1");
  "new string",
  (fun s -> replace_once s ~needle:{|name: "ann" ++ int_to_string(i)|}
      ~by:{|name: "ann" ++ "-zed-" ++ int_to_string(i)|});
  "new function",
  (fun s ->
     let s = replace_once s ~needle:"  fn tag_of(n : Int) do"
         ~by:"  fn widen(n : Int, k : Int) : Int do
    if k <= 0 do n else widen(n + k, k - 1) end
  end

  fn tag_of(n : Int) do" in
     replace_once s ~needle:"Rect(w, h) -> w * h" ~by:"Rect(w, h) -> widen(w * h, w)");
]

let sorted_members file = List.sort String.compare (unit_members file)

(* Membership is a function of where code came from: after an edit to one
   module no function is in another unit than before, and the other unit's
   function list is the same. *)
let test_provenance_membership_is_stable () =
  with_scratch @@ fun dir ->
  project dir ~entry:entry_src;
  let helper = Filename.concat (Filename.concat dir "lib") "helper.march" in
  let base_files = emit_units ~dir (Some "provenance") in
  Alcotest.(check int) "two units" 2 (List.length base_files);
  let base = membership base_files in
  let base_stdlib = sorted_members (List.nth base_files 1) in
  let base_program = sorted_members (List.nth base_files 0) in
  List.iter (fun (what, edit) ->
      write_file helper (edit helper_src);
      let files = emit_units ~dir (Some "provenance") in
      Alcotest.(check int) (what ^ ": two units") 2 (List.length files);
      Hashtbl.iter (fun name k ->
          match Hashtbl.find_opt base name with
          | Some k0 when k0 <> k ->
            Alcotest.failf "%s: %s moved from unit %d to unit %d" what name k0 k
          | _ -> ())
        (membership files);
      Alcotest.(check (list string)) (what ^ ": the stdlib unit's functions are the same")
        base_stdlib (sorted_members (List.nth files 1));
      let program = sorted_members (List.nth files 0) in
      if what = "new function" then
        Alcotest.(check bool) (what ^ ": the new function is in the program's unit") true
          (List.mem "Helper.widen" program)
      else
        Alcotest.(check (list string)) (what ^ ": the program unit's functions are the same")
          base_program program)
    helper_edits

(* The count partition is the contrast: it cuts by position, so one new
   function moves others across the cut.  Pinned so the stability case above
   cannot pass for a reason that has nothing to do with provenance. *)
let test_count_membership_moves () =
  with_scratch @@ fun dir ->
  project dir ~entry:entry_src;
  let helper = Filename.concat (Filename.concat dir "lib") "helper.march" in
  let base = membership (emit_units ~dir (Some "3")) in
  let (_, edit) = List.nth helper_edits 2 in
  write_file helper (edit helper_src);
  let moved = ref 0 in
  Hashtbl.iter (fun name k ->
      match Hashtbl.find_opt base name with
      | Some k0 when k0 <> k -> incr moved
      | _ -> ())
    (membership (emit_units ~dir (Some "3")));
  Alcotest.(check bool) "MARCH_UNITS=3: a new function moves other functions" true (!moved > 0)

(* Hot reload identity does not depend on the partition: the slot manifest a
   server build writes (slot names, impl and ABI hashes) is byte for byte the
   one-unit build's, so a `--compile-so` patch (always one unit) that loads
   into one loads into the other. *)
let test_provenance_hot_reload_manifest () =
  with_scratch @@ fun dir ->
  project dir ~entry:entry_src;
  let flags = "--hot-reload Helper" in
  (* Every line but the artifact key, which says how the binary was built
     (it carries `units=provenance`), not what a patch must match. *)
  let identity m =
    String.concat "\n" (List.filter (fun l -> not (contains l "# cas_hash ")) (lines m)) in
  let manifest units out =
    must_build ?units ~dir ~flags out;
    let m = read_file (Filename.concat dir (out ^ ".hcr_manifest")) in
    Alcotest.(check bool) (out ^ ": the server build wrote a slot manifest") true (m <> "");
    identity m in
  let unset = manifest None "srv_one" in
  let split = manifest (Some "provenance") "srv_prov" in
  Alcotest.(check string) "the provenance build's manifest is the one-unit build's" unset split;
  (* The patch: one unit whatever the switch says, and the same manifest. *)
  let patch units out =
    let log = Filename.concat dir (out ^ ".log") in
    let rc = march ?units ~dir ~log
        (Printf.sprintf "--compile --compile-so %s -o %s prog.march" flags out) in
    if rc <> 0 then Alcotest.failf "patch build failed (rc=%d):\n%s" rc (read_file log);
    identity (read_file (Filename.concat dir (out ^ ".hcr_manifest"))) in
  let p_unset = patch None "patch_one.so" in
  let p_split = patch (Some "provenance") "patch_prov.so" in
  Alcotest.(check bool) "the patch wrote a manifest" true (p_unset <> "");
  Alcotest.(check string) "a patch built under the switch has the same manifest" p_unset p_split

(* ── A unit that fails to compile ───────────────────────────────────── *)

(* A `clang` first on PATH that refuses the second unit, prints a diagnostic,
   and passes everything else to the real one. *)
let test_failed_unit_fails_the_build () =
  with_scratch @@ fun dir ->
  project dir ~entry:entry_src;
  let bin = Filename.concat dir "fakebin" in
  Unix.mkdir bin 0o755;
  let real =
    let ic = Unix.open_process_in "command -v clang" in
    let p = try input_line ic with End_of_file -> "" in
    ignore (Unix.close_process_in ic);
    p in
  if real = "" then Alcotest.fail "no clang on PATH";
  write_file (Filename.concat bin "clang") (Printf.sprintf
    "#!/bin/sh\nfor a in \"$@\"; do case \"$a\" in *.u1.tmp.ll|*.u1.*march_unit.ll) echo 'fake-clang: error: unit one is broken' >&2; exit 7;; esac; done\nexec %s \"$@\"\n"
    (Filename.quote real));
  Unix.chmod (Filename.concat bin "clang") 0o755;
  let log = Filename.concat dir "fail.log" in
  let env = Printf.sprintf "PATH=%s" (Filename.quote (bin ^ ":" ^ Sys.getenv "PATH")) in
  let rc = march ~env ~units:"3" ~dir ~log "--compile -o broken prog.march" in
  let out = read_file log in
  Alcotest.(check int) ("the build exits 1:\n" ^ out) 1 rc;
  Alcotest.(check bool) "clang's diagnostic for the unit is shown" true
    (contains out "fake-clang: error: unit one is broken");
  Alcotest.(check bool) "march names the unit that failed" true
    (contains out "march: clang failed (exit 7) on unit 1 of 3");
  Alcotest.(check bool) "no binary is left" false
    (Sys.file_exists (Filename.concat dir "broken"));
  let leftovers =
    Array.to_list (Sys.readdir dir)
    |> List.filter (fun f -> contains f ".tmp.") in
  Alcotest.(check (list string)) "no temporary file is left" [] leftovers;
  (* The same program builds once clang works again: nothing was cached. *)
  must_build ~units:"3" ~dir "fixed";
  let (rc, _, _) = run ~dir "fixed" in
  Alcotest.(check int) "and the rebuilt program runs" 0 rc

(* B3p: unit compiles run side by side.  Two units fail; with three jobs
   both were started, both are named, and their diagnostics come out in unit
   order whatever order the compiles finished in.  With one job the build
   stops at the first. *)
let test_parallel_failures () =
  with_scratch @@ fun dir ->
  project dir ~entry:entry_src;
  let bin = Filename.concat dir "fakebin" in
  Unix.mkdir bin 0o755;
  let real =
    let ic = Unix.open_process_in "command -v clang" in
    let p = try input_line ic with End_of_file -> "" in
    ignore (Unix.close_process_in ic);
    p in
  if real = "" then Alcotest.fail "no clang on PATH";
  (* Unit 1 fails late and unit 2 at once, so unit 2 finishes first. *)
  write_file (Filename.concat bin "clang") (Printf.sprintf
    "#!/bin/sh\nfor a in \"$@\"; do case \"$a\" in\n\
     *.u1.tmp.ll|*.u1.*march_unit.ll) sleep 1; echo 'fake-clang: error: unit one is broken' >&2; exit 7;;\n\
     *.u2.tmp.ll|*.u2.*march_unit.ll) echo 'fake-clang: error: unit two is broken' >&2; exit 9;;\n\
     esac; done\nexec %s \"$@\"\n"
    (Filename.quote real));
  Unix.chmod (Filename.concat bin "clang") 0o755;
  let path = Printf.sprintf "PATH=%s" (Filename.quote (bin ^ ":" ^ Sys.getenv "PATH")) in
  let index_of hay needle =
    let n = String.length hay and m = String.length needle in
    let rec go i = if i + m > n then -1 else if String.sub hay i m = needle then i else go (i + 1) in
    go 0 in
  let log = Filename.concat dir "par.log" in
  let rc = march ~env:(path ^ " MARCH_UNITS_JOBS=3") ~units:"3" ~dir ~log
      "--compile -o broken prog.march" in
  let out = read_file log in
  Alcotest.(check int) ("three jobs: the build exits 1:\n" ^ out) 1 rc;
  let one = index_of out "unit one is broken" and two = index_of out "unit two is broken" in
  Alcotest.(check bool) "both diagnostics are shown" true (one >= 0 && two >= 0);
  Alcotest.(check bool) "in unit order" true (one < two);
  Alcotest.(check bool) "both units are named" true
    (contains out "march: clang failed (exit 7) on unit 1 of 3"
     && contains out "march: clang failed (exit 9) on unit 2 of 3");
  Alcotest.(check bool) "no binary is left" false
    (Sys.file_exists (Filename.concat dir "broken"));
  Alcotest.(check (list string)) "no temporary file is left" []
    (Array.to_list (Sys.readdir dir) |> List.filter (fun f -> contains f ".tmp."));
  let rc = march ~env:(path ^ " MARCH_UNITS_JOBS=1") ~units:"3" ~dir ~log
      "--compile -o broken prog.march" in
  let out = read_file log in
  Alcotest.(check int) ("one job: the build exits 1:\n" ^ out) 1 rc;
  Alcotest.(check bool) "one job: the first failure is reported" true
    (contains out "march: clang failed (exit 7) on unit 1 of 3");
  Alcotest.(check bool) "one job: the next unit was never started" false
    (contains out "unit two is broken")

(* Serial and parallel unit compiles give programs that behave alike. *)
let test_jobs_same_output () =
  with_scratch @@ fun dir ->
  project dir ~entry:entry_src;
  must_build ~env:"MARCH_UNITS_JOBS=1" ~units:"4" ~dir "serial";
  let (rc0, out0, _) = run ~dir "serial" in
  rm_rf (Filename.concat dir ".march");
  must_build ~env:"MARCH_UNITS_JOBS=4" ~units:"4" ~dir "parallel";
  let (rc, out, _) = run ~dir "parallel" in
  Alcotest.(check int) "exit status" rc0 rc;
  Alcotest.(check string) "stdout" out0 out;
  Alcotest.(check int) "and it is 0" 0 rc


(* ── The default split (MARCH_UNITS unset) ──────────────────────────── *)

(* A program large enough for the default rule to split it
   ([default_units] in bin/stage_backend.ml: one unit per 2500 of TIR weight, so two
   units from 5000).  Each function is recursive, so the dev pipeline keeps
   it as a function of its own. *)
let big_src =
  let n = 280 in
  let b = Buffer.create 65536 in
  Buffer.add_string b "mod BigUnits do\n  needs IO.Console\n\n";
  for i = 1 to n do
    Printf.bprintf b
      "  fn g%d(n : Int, acc : Int) : Int do\n\
      \    if n <= 0 do acc + %d else g%d(n - 1, acc * 3 + n - %d) end\n\
      \  end\n\n" i i i i
  done;
  Buffer.add_string b "  fn main() : Unit needs IO.Console do\n    let t = 0\n";
  for i = 1 to n do Printf.bprintf b "    let t = t + g%d(2, 1)\n" i done;
  Buffer.add_string b "    println(\"sum \" ++ int_to_string(t))\n    ()\n  end\nend\n";
  Buffer.contents b

let clear_units dir = List.iter Sys.remove (unit_files dir)

let cached ~dir out = contains (read_file (Filename.concat dir (out ^ ".build.log"))) "(cached)"

let test_default_keeps_a_small_program_whole () =
  with_scratch @@ fun dir ->
  project dir ~entry:entry_src;
  must_build ~dir "small";
  Alcotest.(check int) "a small program builds as one unit with the switch unset" 1
    (List.length (unit_files dir));
  let ir = read_file (Filename.concat dir "prog.ll") in
  Alcotest.(check bool) "and has no unit init function" false (contains ir "march_unit_init")

let test_default_splits_a_large_program () =
  with_scratch @@ fun dir ->
  project dir ~entry:big_src;
  must_build ~dir "auto";
  let n_auto = List.length (unit_files dir) in
  Alcotest.(check bool)
    (Printf.sprintf "a large program is split with the switch unset (%d units)" n_auto)
    true (n_auto >= 2 && n_auto <= 8);
  Alcotest.(check bool) "a first build is not a cache hit" false (cached ~dir "auto");
  let (rc0, out0, _) = run ~dir "auto" in
  Alcotest.(check int) "the split build exits 0" 0 rc0;
  Alcotest.(check bool) ("and prints its sum: " ^ out0) true (contains out0 "sum ");
  (* The opt-out: one unit, and not the split build's cached binary. *)
  clear_units dir;
  must_build ~units:"1" ~dir "one";
  Alcotest.(check bool) "MARCH_UNITS=1 is not served the split build's artifact" false
    (cached ~dir "one");
  Alcotest.(check int) "MARCH_UNITS=1 builds one unit" 1 (List.length (unit_files dir));
  let (rc, out, _) = run ~dir "one" in
  Alcotest.(check int) "MARCH_UNITS=1: exit status" rc0 rc;
  Alcotest.(check string) "MARCH_UNITS=1: stdout" out0 out;
  (* Each setting finds its own entry again. *)
  must_build ~dir "auto2";
  Alcotest.(check bool) "an unset rebuild is a cache hit" true (cached ~dir "auto2");
  must_build ~units:"1" ~dir "one2";
  Alcotest.(check bool) "a MARCH_UNITS=1 rebuild is a cache hit" true (cached ~dir "one2");
  let same a b = read_file (Filename.concat dir a) = read_file (Filename.concat dir b) in
  Alcotest.(check bool) "the unset hit is the split binary" true (same "auto" "auto2");
  Alcotest.(check bool) "the MARCH_UNITS=1 hit is the one-unit binary" true (same "one" "one2");
  Alcotest.(check bool) "and the two differ" false (same "auto" "one");
  (* `--emit-llvm` alone still writes one file. *)
  Alcotest.(check int) "--emit-llvm writes one unit with the switch unset" 1
    (List.length (emit_units ~dir None))

(* The rest of the default's contract, on one large program in one
   directory (each scratch directory compiles the runtime again, so the
   cases share it): the builds that keep one unit keep it with the switch
   unset, a hot-reload server build is split and behaves as the one-unit
   server does, and a second directory with its own cache splits the same
   way and emits the same text. *)
let test_default_fallbacks_hot_reload_determinism () =
  with_scratch @@ fun dir ->
  project dir ~entry:big_src;
  List.iter (fun flags ->
      clear_units dir;
      must_build ~dir ~flags "out";
      Alcotest.(check int) (flags ^ ": one unit with the switch unset") 1
        (List.length (unit_files dir)))
    [ "--opt 2"; "--rc-trace"; "--debug-info" ];
  (* Hot reload. *)
  let flags = "--hot-reload BigUnits" in
  clear_units dir;
  must_build ~units:"1" ~dir ~flags "hr_one";
  Alcotest.(check int) "hot reload, MARCH_UNITS=1: one unit" 1 (List.length (unit_files dir));
  let publishes () =
    List.filter (fun l -> contains l "call i32 @march_dispatch_publish(")
      (lines (String.concat "\n" (List.map read_file (unit_files dir))))
    |> List.sort String.compare in
  let p_one = publishes () in
  Alcotest.(check bool) "the module's functions are slots" true (p_one <> []);
  let (rc0, out0, _) = run ~dir "hr_one" in
  clear_units dir;
  must_build ~dir ~flags "hr_auto";
  Alcotest.(check bool) "a hot-reload build is split with the switch unset" true
    (List.length (unit_files dir) >= 2);
  Alcotest.(check (list string)) "the same slot publishes" p_one (publishes ());
  let (rc, out, _) = run ~dir "hr_auto" in
  Alcotest.(check int) "hot reload: exit status" rc0 rc;
  Alcotest.(check int) "and it is 0" 0 rc;
  Alcotest.(check string) "hot reload: stdout" out0 out;
  (* Determinism across directories and caches. *)
  clear_units dir;
  must_build ~dir "auto";
  let a = List.map read_file (unit_files dir) in
  let b =
    with_scratch @@ fun dir2 ->
    project dir2 ~entry:big_src;
    must_build ~dir:dir2 "auto";
    List.map read_file (unit_files dir2) in
  Alcotest.(check bool) "split" true (List.length a >= 2);
  Alcotest.(check int) "two builds: the same number of units" (List.length a) (List.length b);
  Alcotest.(check bool) "two builds: the same unit texts" true (a = b)

(* ── Units emitted in parallel ─────────────────────────────────────── *)

(* The unit files of `--emit-llvm` under [units], emitted by [jobs] processes,
   and the compiler's log. *)
let emit_with_jobs ?(flags = "") ?(debug = "trace") ~dir ~jobs units =
  List.iter (fun f -> Sys.remove f) (unit_files dir);
  let log = Filename.concat dir "emit_jobs.log" in
  let env = Printf.sprintf "MARCH_UNITS_EMIT_JOBS=%d MARCH_UNITS_EMIT_DEBUG=%s" jobs debug in
  let rc = march ~env ~units ~dir ~log (Printf.sprintf "--emit-llvm %s prog.march" flags) in
  if rc <> 0 then
    Alcotest.failf "MARCH_UNITS=%s, %d emit jobs: --emit-llvm failed (rc=%d):\n%s"
      units jobs rc (read_file log);
  (List.map read_file (unit_files dir), read_file log)

(* Serial emission is the reference: with several emit jobs every unit file
   must be the same bytes.  Also checks that the children really ran (the
   comparison is empty if emission quietly stayed in one process). *)
let test_parallel_emit_same_text () =
  List.iter (fun (flags, entry, settings) ->
      with_scratch @@ fun dir ->
      project dir ~entry;
      List.iter (fun u ->
          let what = Printf.sprintf "MARCH_UNITS=%s %s" u flags in
          let serial, serial_log = emit_with_jobs ~flags ~dir ~jobs:1 u in
          Alcotest.(check bool) (what ^ ": split") true (List.length serial > 1);
          Alcotest.(check bool) (what ^ ": one job starts no child") false
            (contains serial_log "[units] emit:");
          List.iter (fun jobs ->
              let par, log = emit_with_jobs ~flags ~dir ~jobs u in
              Alcotest.(check bool)
                (Printf.sprintf "%s, %d jobs: the units were emitted in children" what jobs)
                true (contains log "children, ok");
              Alcotest.(check int) (Printf.sprintf "%s, %d jobs: unit count" what jobs)
                (List.length serial) (List.length par);
              List.iteri (fun i (a, b) ->
                  if not (String.equal a b) then
                    Alcotest.failf "%s, %d jobs: unit %d differs from serial emission" what jobs i)
                (List.combine serial par))
            [ 2; 4 ])
        settings)
    (* The test module's functions all come from one file. *)
    [ "", entry_src, modes; "--hot-reload Helper", entry_src, modes;
      "--test", test_entry_src, [ "2"; "3" ] ]

(* A child that dies: the build still succeeds, from this process, with the
   same text. *)
let test_parallel_emit_falls_back () =
  with_scratch @@ fun dir ->
  project dir ~entry:entry_src;
  let serial, _ = emit_with_jobs ~dir ~jobs:1 "3" in
  let par, log = emit_with_jobs ~debug:"fail" ~dir ~jobs:4 "3" in
  Alcotest.(check bool) "the failure was noticed" true
    (contains log "children, failed; emitting in this process");
  Alcotest.(check bool) "same units as serial emission" true (serial = par);
  (* --verify-tir keeps emission in one process: its findings accumulate
     there as units are emitted. *)
  let verified, vlog = emit_with_jobs ~flags:"--verify-tir" ~dir ~jobs:4 "3" in
  Alcotest.(check bool) "--verify-tir starts no child" false (contains vlog "[units] emit:");
  Alcotest.(check bool) "--verify-tir: same units" true (serial = verified)

let tests = [
  Alcotest.test_case "module split: caller and callee in different units" `Quick
    test_module_split_places_files_apart;
  Alcotest.test_case "count split is deterministic" `Quick test_count_split_is_deterministic;
  Alcotest.test_case "provenance: the program's code and the stdlib's are apart" `Quick
    test_provenance_placement;
  Alcotest.test_case "provenance: actor glue follows the actor" `Slow test_provenance_actor_glue;
  Alcotest.test_case "provenance: membership is stable under edits" `Quick
    test_provenance_membership_is_stable;
  Alcotest.test_case "count split: membership moves under an edit" `Quick
    test_count_membership_moves;
  Alcotest.test_case "provenance: hot-reload manifest is the one-unit build's" `Slow
    test_provenance_hot_reload_manifest;
  Alcotest.test_case "unset and MARCH_UNITS=1 emit the same IR" `Quick
    test_unset_and_one_are_the_same;
  Alcotest.test_case "release build ignores the switch" `Quick (fallback_case "--opt 2");
  Alcotest.test_case "--rc-trace stays one unit" `Quick (fallback_case "--rc-trace");
  Alcotest.test_case "--debug-info stays one unit" `Quick (fallback_case "--debug-info");
  Alcotest.test_case "--compile-so patch stays one unit" `Quick
    (fallback_case "--hot-reload Helper --compile-so");
  Alcotest.test_case "a bad MARCH_UNITS value is refused" `Quick test_bad_value_is_refused;
  Alcotest.test_case "default: a small program stays one unit" `Slow
    test_default_keeps_a_small_program_whole;
  Alcotest.test_case "default: a large program is split, MARCH_UNITS=1 opts out, separate cache entries"
    `Slow test_default_splits_a_large_program;
  Alcotest.test_case "default: release, --rc-trace and --debug-info stay one unit; hot reload splits; two builds agree"
    `Slow test_default_fallbacks_hot_reload_determinism;
  Alcotest.test_case "same output and exit status" `Slow test_same_output;
  Alcotest.test_case "panic report across units" `Slow test_panic_report_across_units;
  Alcotest.test_case "test runner across units" `Slow test_test_runner;
  Alcotest.test_case "capability markers are the one-unit build's" `Quick
    test_capability_markers;
  Alcotest.test_case "hot-reload slots across units" `Slow test_hot_reload_slots;
  Alcotest.test_case "a failed unit compile fails the build" `Slow
    test_failed_unit_fails_the_build;
  Alcotest.test_case "parallel unit compiles: every failure reported, in unit order" `Slow
    test_parallel_failures;
  Alcotest.test_case "serial and parallel unit compiles agree" `Slow test_jobs_same_output;
  Alcotest.test_case "units emitted in parallel are the serial text" `Slow
    test_parallel_emit_same_text;
  Alcotest.test_case "parallel emission falls back to this process" `Slow
    test_parallel_emit_falls_back;
]
