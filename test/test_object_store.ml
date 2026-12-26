(* The object store (lib/cas/object_store.ml; package B5 of
   specs/plans/2026-12-21-compiler-speed-parallel-plan.md).

   A split dev build links, for each unit whose key is stored, the stored
   object instead of compiling the unit.  A wrong key links a stale object
   into a user's binary, so the cases here are the plan's list, one failure
   mode each:

   - the key tells builds apart (IR text, sanitizer, debug, target CPU,
     working directory under -g) and `--rc-trace` never reaches the store;
   - two builds of one unit at once leave one valid object;
   - a trim after the objects are pinned does not break the link, and an
     entry evicted before it is pinned is built again, with nothing left over;
   - a damaged entry is rebuilt, never linked;
   - MARCH_ECHO_CC shows clang on one unit after a new-string and a
     new-function edit;
   - MARCH_OBJECT_STORE_VERIFY passes on honest entries and fails on a
     wrong one;
   - a `--hot-reload` server built from stored objects is the server a cold
     build makes.

   The library cases drive [March_cas.Object_store] with a stand-in for
   clang; the others run the real compiler on Test_units' two-file project
   under a private HOME. *)

module Os = March_cas.Object_store
open Test_units

let store_root dir = Filename.concat dir ".march/cas/objects-v1"

let open_at dir =
  match Os.open_store ~root:(Some (store_root dir)) () with
  | Some t -> t
  | None -> Alcotest.fail "cannot open a store in the scratch directory"

(* Every stored object under [dir]'s HOME, sorted. *)
let stored_objects dir =
  let root = store_root dir in
  let shards = try Sys.readdir root with Sys_error _ -> [||] in
  Array.to_list shards
  |> List.concat_map (fun s ->
      if String.length s <> 2 then []
      else
        let d = Filename.concat root s in
        Array.to_list (try Sys.readdir d with Sys_error _ -> [||])
        |> List.filter (fun n -> Filename.check_suffix n ".o")
        |> List.map (fun n -> Filename.concat d n))
  |> List.sort compare

let tmp_leftovers dir =
  Array.to_list (try Sys.readdir (Filename.concat (store_root dir) "tmp") with Sys_error _ -> [||])

(* Every stored object matches its checksum. *)
let all_valid dir =
  List.for_all (fun o ->
      let sum = String.trim (read_file (Filename.remove_extension o ^ ".sum")) in
      sum <> "" && Some sum = Os.digest_file o)
    (stored_objects dir)

(* A stand-in for clang: the "object" is the bytes [content]. *)
let fake_build ?(count = ref 0) content ~ll:_ ~obj =
  incr count;
  write_file obj content;
  true

let key_of ir = Os.key ~ir ~fields:[ "cc", "clang"; "flags", "-O0" ]

(* ── The key ────────────────────────────────────────────────────────── *)

let test_key () =
  let base = [ "compiler", "c1"; "cc-version", "v18"; "target", ""; "sanitize", "";
               "flags", "clang -O0 -c <ll> -o <o>" ] in
  let k = Os.key ~ir:"define void @f()" ~fields:base in
  Alcotest.(check int) "a key is 64 hex characters" 64 (String.length k);
  Alcotest.(check string) "the same inputs give the same key" k
    (Os.key ~ir:"define void @f()" ~fields:base);
  let differs what k' = Alcotest.(check bool) what true (k <> k') in
  differs "the IR text" (Os.key ~ir:"define void @g()" ~fields:base);
  differs "one more byte of IR" (Os.key ~ir:"define void @f() " ~fields:base);
  List.iter (fun (name, _) ->
      differs ("field " ^ name)
        (Os.key ~ir:"define void @f()"
           ~fields:(List.map (fun (n, v) -> if n = name then (n, v ^ "x") else (n, v)) base)))
    base;
  differs "a field added" (Os.key ~ir:"define void @f()" ~fields:(base @ [ "cwd", "/x" ]));
  (* Length-prefixed: moving a byte between two fields is another key. *)
  Alcotest.(check bool) "field boundaries are part of the key" true
    (Os.key ~ir:"" ~fields:[ "a", "bc"; "d", "" ] <> Os.key ~ir:"" ~fields:[ "a", "b"; "cd", "" ]);
  Alcotest.(check bool) "IR and fields do not run together" true
    (Os.key ~ir:"ab" ~fields:[ "c", "" ] <> Os.key ~ir:"a" ~fields:[ "bc", "" ])

(* ── find_or_build ──────────────────────────────────────────────────── *)

let test_find_or_build () =
  with_scratch @@ fun dir ->
  let t = open_at dir in
  let key = key_of "unit one" in
  let count = ref 0 in
  let dest = Filename.concat dir "a.o" in
  (match Os.find_or_build t ~key ~dest ~build:(fake_build ~count "OBJECT-ONE") with
   | Ok Os.Built -> ()
   | _ -> Alcotest.fail "the first lookup builds");
  Alcotest.(check string) "the build has its object" "OBJECT-ONE" (read_file dest);
  let dest2 = Filename.concat dir "b.o" in
  (match Os.find_or_build t ~key ~dest:dest2 ~build:(fake_build ~count "OBJECT-ONE") with
   | Ok Os.Hit -> ()
   | _ -> Alcotest.fail "the second lookup is a hit");
  Alcotest.(check int) "the unit was compiled once" 1 !count;
  Alcotest.(check string) "the hit is the stored object" "OBJECT-ONE" (read_file dest2);
  Alcotest.(check int) "one object is stored" 1 (List.length (stored_objects dir));
  Alcotest.(check (list string)) "no build directory is left" [] (tmp_leftovers dir);
  (* A build that fails stores nothing and leaves nothing. *)
  let key2 = key_of "unit two" in
  (match Os.find_or_build t ~key:key2 ~dest ~build:(fun ~ll:_ ~obj:_ -> false) with
   | Error _ -> ()
   | Ok _ -> Alcotest.fail "a failed compile is an error");
  Alcotest.(check int) "still one object" 1 (List.length (stored_objects dir));
  Alcotest.(check (list string)) "no build directory after a failure" [] (tmp_leftovers dir);
  (* The copy path (a store on another filesystem) gives the same bytes. *)
  let dest3 = Filename.concat dir "c.o" in
  (match Os.find_or_build ~force_copy:true t ~key ~dest:dest3 ~build:(fake_build ~count "X") with
   | Ok Os.Hit -> ()
   | _ -> Alcotest.fail "the copy path is a hit too");
  Alcotest.(check string) "copied object" "OBJECT-ONE" (read_file dest3)

(* A stored object that is not what its checksum says (a torn write, a disk
   error, an editor) is removed and the unit is built again. *)
let test_damaged_entry_is_rebuilt () =
  with_scratch @@ fun dir ->
  let t = open_at dir in
  let key = key_of "unit" in
  let dest = Filename.concat dir "a.o" in
  ignore (Os.find_or_build t ~key ~dest ~build:(fake_build "GOOD-OBJECT"));
  let entry = Os.entry_path t key in
  Unix.chmod entry 0o644;
  write_file entry "GOOD-OBJ";
  let count = ref 0 in
  (match Os.find_or_build t ~key ~dest ~build:(fake_build ~count "GOOD-OBJECT") with
   | Ok Os.Built -> ()
   | _ -> Alcotest.fail "a truncated object is not a hit");
  Alcotest.(check string) "the build got the rebuilt object" "GOOD-OBJECT" (read_file dest);
  Alcotest.(check bool) "the store holds a valid object again" true (all_valid dir);
  (* An object without a checksum is not trusted either. *)
  Sys.remove (Os.sum_path t key);
  (match Os.find_or_build t ~key ~dest ~build:(fake_build ~count "GOOD-OBJECT") with
   | Ok Os.Built -> ()
   | _ -> Alcotest.fail "an object with no checksum is not a hit");
  Alcotest.(check int) "built twice" 2 !count;
  Alcotest.(check bool) "valid again" true (all_valid dir)

(* ── Two builds of one unit at once ─────────────────────────────────── *)

let test_concurrent_builders () =
  with_scratch @@ fun dir ->
  let t = open_at dir in
  let key = key_of "shared unit" in
  let content = String.concat "" (List.init 20000 (fun i -> Printf.sprintf "%08d" i)) in
  flush stdout; flush stderr;
  let children = List.init 4 (fun i ->
      match Unix.fork () with
      | 0 ->
        let t = open_at dir in
        let dest = Filename.concat dir (Printf.sprintf "child%d.o" i) in
        let build ~ll:_ ~obj =
          (* Slow enough that the builds overlap. *)
          Unix.sleepf 0.2;
          write_file obj content;
          true in
        let ok =
          match Os.find_or_build t ~key ~dest ~build with
          | Ok _ -> read_file dest = content
          | Error _ -> false in
        Unix._exit (if ok then 0 else 1)
      | pid -> pid) in
  List.iter (fun pid ->
      match Unix.waitpid [] pid with
      | _, Unix.WEXITED 0 -> ()
      | _ -> Alcotest.fail "a concurrent builder failed or got the wrong object")
    children;
  Alcotest.(check int) "one object is stored" 1 (List.length (stored_objects dir));
  Alcotest.(check bool) "and it is valid" true (all_valid dir);
  Alcotest.(check string) "with the unit's bytes" content (read_file (Os.entry_path t key));
  Alcotest.(check (list string)) "no build directory is left" [] (tmp_leftovers dir)

(* ── Trim ───────────────────────────────────────────────────────────── *)

let test_trim_after_pin () =
  List.iter (fun force_copy ->
      with_scratch @@ fun dir ->
      let t = open_at dir in
      let key = key_of "unit" in
      let dest = Filename.concat dir "pinned.o" in
      ignore (Os.find_or_build t ~key ~dest:(Filename.concat dir "first.o") ~build:(fake_build "PINNED-OBJECT"));
      Alcotest.(check bool) "pinned from the store" true (Os.find ~force_copy t ~key ~dest);
      let removed, _ = Os.trim ~max_bytes:0 t in
      Alcotest.(check int) "the trim removed the entry" 1 removed;
      Alcotest.(check (list string)) "the store is empty" [] (stored_objects dir);
      Alcotest.(check string) "the pinned object is still whole" "PINNED-OBJECT" (read_file dest))
    [ false; true ]

let test_evicted_before_pin () =
  with_scratch @@ fun dir ->
  let t = open_at dir in
  let key = key_of "unit" in
  let dest = Filename.concat dir "a.o" in
  ignore (Os.find_or_build t ~key ~dest ~build:(fake_build "THE-OBJECT"));
  Sys.remove dest;
  let count = ref 0 and evicted = ref 0 in
  let on_entry_seen () = evicted := fst (Os.trim ~max_bytes:0 t) in
  (match Os.find_or_build ~on_entry_seen t ~key ~dest ~build:(fake_build ~count "THE-OBJECT") with
   | Ok Os.Built -> ()
   | Ok Os.Hit -> Alcotest.fail "an evicted entry cannot be a hit"
   | Error m -> Alcotest.failf "the lookup must fall back to a build: %s" m);
  Alcotest.(check int) "the entry was evicted between the lookup and the pin" 1 !evicted;
  Alcotest.(check int) "the unit was built again" 1 !count;
  Alcotest.(check string) "the build has its object" "THE-OBJECT" (read_file dest);
  Alcotest.(check int) "and it is stored again" 1 (List.length (stored_objects dir));
  Alcotest.(check bool) "valid" true (all_valid dir);
  Alcotest.(check (list string)) "no build directory is left" [] (tmp_leftovers dir)

let test_trim_is_lru () =
  with_scratch @@ fun dir ->
  let t = open_at dir in
  let blob c = String.make 1000 c in
  let add name c age =
    let key = key_of name in
    ignore (Os.find_or_build t ~key ~dest:(Filename.concat dir (name ^ ".o")) ~build:(fake_build (blob c)));
    let now = Unix.gettimeofday () in
    Unix.utimes (Os.entry_path t key) (now -. age) (now -. age);
    key in
  let old = add "old" 'a' 3000.0 in
  let mid = add "mid" 'b' 2000.0 in
  let recent = add "new" 'c' 1000.0 in
  Alcotest.(check (pair int int)) "under the limit nothing is removed" (0, 0)
    (Os.trim ~max_bytes:5000 t);
  (* A hit makes [old] the most recently used. *)
  Alcotest.(check bool) "hit" true (Os.find t ~key:old ~dest:(Filename.concat dir "again.o"));
  (* 3000 bytes against a limit of 2600: down to four fifths, 2080, so one
     object goes, and it is the least recently used. *)
  let removed, freed = Os.trim ~max_bytes:2600 t in
  Alcotest.(check (pair int int)) "one object removed" (1, 1000) (removed, freed);
  Alcotest.(check bool) "the least recently used one" false (Sys.file_exists (Os.entry_path t mid));
  Alcotest.(check bool) "its checksum too" false (Sys.file_exists (Os.sum_path t mid));
  Alcotest.(check bool) "the one just used stays" true (Sys.file_exists (Os.entry_path t old));
  Alcotest.(check bool) "the newest stays" true (Sys.file_exists (Os.entry_path t recent));
  Alcotest.(check (pair int int)) "stats" (2, 2000) (Os.stats t);
  (* A build directory whose process is gone is swept; a live one is not. *)
  let tmp = Filename.concat (store_root dir) "tmp" in
  let dead = Filename.concat tmp "999999999.1.u0.0123456789abcdef" in
  let live = Filename.concat tmp (Printf.sprintf "%d.77.u0.0123456789abcdef" (Unix.getpid ())) in
  Unix.mkdir dead 0o755; write_file (Filename.concat dead "march_unit.o") "x";
  Unix.mkdir live 0o755;
  ignore (Os.trim ~max_bytes:5000 t);
  Alcotest.(check bool) "a dead process's build directory is removed" false (Sys.file_exists dead);
  Alcotest.(check bool) "a live process's is kept" true (Sys.file_exists live)

(* `forge clean --cas` removes the store of the user it runs as. *)
let test_forge_clean () =
  with_scratch @@ fun dir ->
  let t = open_at dir in
  ignore (Os.find_or_build t ~key:(key_of "unit") ~dest:(Filename.concat dir "a.o")
            ~build:(fake_build "OBJECT"));
  Alcotest.(check int) "one object is stored" 1 (List.length (stored_objects dir));
  let home = Sys.getenv_opt "HOME" in
  Unix.putenv "HOME" dir;
  Fun.protect ~finally:(fun () -> Option.iter (Unix.putenv "HOME") home)
    (fun () ->
       Alcotest.(check (option string)) "the store is under HOME"
         (Some (store_root dir)) (Os.root ());
       March_forge.Cmd_clean.clean_object_store ());
  Alcotest.(check bool) "forge clean --cas removed the store" false
    (Sys.file_exists (store_root dir))

(* ── The compiler ───────────────────────────────────────────────────── *)

let count_sub hay needle =
  let n = String.length hay and m = String.length needle in
  let rec go i acc =
    if i + m > n then acc
    else if String.sub hay i m = needle then go (i + m) (acc + 1)
    else go (i + 1) acc in
  go 0 0

(* Build under MARCH_ECHO_CC and return (unit compiles, store hits, log). *)
let build_counting ?(env = "") ?(flags = "") ~units ~dir out =
  let log = Filename.concat dir (out ^ ".cc.log") in
  let rc = march ~env:("MARCH_ECHO_CC=1 " ^ env) ~units ~dir ~log
      (Printf.sprintf "--compile %s -o %s prog.march" flags out) in
  let text = read_file log in
  if rc <> 0 then Alcotest.failf "build of %s failed (rc=%d):\n%s" out rc text;
  let compiles =
    String.split_on_char '\n' text
    |> List.filter (fun l -> contains l "MARCH_CC_CMD: " && contains l " -c ")
    |> List.length in
  (compiles, count_sub text "MARCH_OBJ_HIT: ", text)

let replace_once s ~sub ~by =
  let n = String.length s and m = String.length sub in
  let rec go i =
    if i + m > n then Alcotest.failf "edit: %S not found" sub
    else if String.sub s i m = sub then String.sub s 0 i ^ by ^ String.sub s (i + m) (n - i - m)
    else go (i + 1) in
  go 0

let with_new_string src =
  replace_once src ~sub:{|    println("total " ++|}
    ~by:{|    println("a string this program did not have")
    println("total " ++|}

let with_new_function src =
  replace_once
    (replace_once src ~sub:{|    println("total " ++|}
       ~by:{|    println("extra " ++ int_to_string(extra_term(4)))
    println("total " ++|})
    ~sub:{|  fn apply_twice(f, x : Int) : Int do|}
    ~by:{|  fn extra_term(n : Int) : Int do
    if n > 100 do n else n * 3 + 1 end
  end

  fn apply_twice(f, x : Int) : Int do|}

(* After a new-string and a new-function edit to the entry file, clang runs
   on one unit: the one that holds the entry file's code. *)
let test_edit_compiles_one_unit () =
  List.iter (fun units ->
      with_scratch @@ fun dir ->
      project dir ~entry:entry_src;
      let n_units, hits0, _ = build_counting ~units ~dir "base" in
      Alcotest.(check bool) (units ^ ": the program is split") true (n_units >= 2);
      Alcotest.(check int) (units ^ ": a cold store has no hits") 0 hits0;
      let (_, base_out, _) = run ~dir "base" in
      List.iter (fun (what, edit, extra_line) ->
          write_file (Filename.concat dir "prog.march") (edit entry_src);
          let compiles, hits, log = build_counting ~units ~dir ("edit_" ^ what) in
          Alcotest.(check int)
            (Printf.sprintf "%s, new %s: clang runs on one unit\n%s" units what log) 1 compiles;
          Alcotest.(check int) (Printf.sprintf "%s, new %s: the rest are hits" units what)
            (n_units - 1) hits;
          let (rc, out, _) = run ~dir ("edit_" ^ what) in
          Alcotest.(check int) "the edited program runs" 0 rc;
          Alcotest.(check bool) "and prints the new line" true (contains out extra_line);
          Alcotest.(check bool) "and everything it printed before" true
            (List.for_all (fun l -> contains out l) (String.split_on_char '\n' base_out)))
        [ "string", with_new_string, "a string this program did not have";
          "function", with_new_function, "extra 13" ];
      (* Back to the first text: every unit is stored. *)
      write_file (Filename.concat dir "prog.march") entry_src;
      rm_rf (Filename.concat dir ".march/cas/artifacts-v2");
      let compiles, hits, _ = build_counting ~units ~dir "back" in
      Alcotest.(check (pair int int)) (units ^ ": the first text again compiles nothing")
        (0, n_units) (compiles, hits);
      let (_, out, _) = run ~dir "back" in
      Alcotest.(check string) "and is the first program" base_out out;
      Alcotest.(check bool) "every stored object is valid" true (all_valid dir);
      Alcotest.(check (list string)) "no build directory is left" [] (tmp_leftovers dir))
    [ "provenance"; "module" ]

(* Builds that must not share objects.  Each row is built after the plain
   dev build, in the same HOME: nothing may be a hit, and the row's own
   second build (binary caches removed) is all hits. *)
let test_key_variants () =
  with_scratch @@ fun dir ->
  project dir ~entry:entry_src;
  let units = "provenance" in
  let n_units, _, _ = build_counting ~units ~dir "plain" in
  let (_, plain_out, _) = run ~dir "plain" in
  let drop_binaries () =
    rm_rf (Filename.concat dir ".march/cas/artifacts-v2") in
  let machine =
    let ic = Unix.open_process_in "uname -m" in
    let m = try input_line ic with End_of_file -> "" in
    ignore (Unix.close_process_in ic);
    m in
  let cpu = if machine = "x86_64" then Some "x86-64-v2" else None in
  let variant ?(runs = true) what ~env ~flags =
    let compiles, hits, log = build_counting ~env ~flags ~units ~dir ("v_" ^ what) in
    Alcotest.(check (pair int int))
      (Printf.sprintf "%s: no unit comes from another build's objects\n%s" what log)
      (n_units, 0) (compiles, hits);
    (if runs then
       let (rc, out, err) = run ~dir ("v_" ^ what) in
       Alcotest.(check int) (what ^ " runs:\n" ^ err) 0 rc;
       Alcotest.(check string) (what ^ " prints the same") plain_out out);
    drop_binaries ();
    let compiles, hits, _ = build_counting ~env ~flags ~units ~dir ("v2_" ^ what) in
    Alcotest.(check (pair int int)) (what ^ ": its own rebuild is all hits") (0, n_units)
      (compiles, hits) in
  variant "sanitizer" ~env:"MARCH_SANITIZE=1" ~flags:"";
  variant "tsan" ~runs:false ~env:"MARCH_SANITIZE=thread" ~flags:"";
  variant "debug" ~env:"" ~flags:"--debug";
  (match cpu with
   | Some c -> variant "target-cpu" ~env:"" ~flags:("--target-cpu " ^ c)
   | None -> ());
  variant "hot-reload" ~env:"" ~flags:"--hot-reload UnitsProbe";
  (* The plain build's objects are still there and still its own. *)
  drop_binaries ();
  let compiles, hits, _ = build_counting ~units ~dir "plain2" in
  Alcotest.(check (pair int int)) "the plain build is all hits again" (0, n_units) (compiles, hits);
  (* Under -g the working directory is part of the key. *)
  let other = Filename.concat dir "elsewhere" in
  Unix.mkdir other 0o755;
  project other ~entry:entry_src;
  let log = Filename.concat other "cc.log" in
  let cmd = Printf.sprintf
      "cd %s && env MARCH_UNITS=%s MARCH_ECHO_CC=1 HOME=%s MARCH_LIB_PATH=%s %s --compile --debug -o dbg prog.march > %s 2>&1"
      (Filename.quote other) units (Filename.quote dir) (Filename.quote (Filename.concat other "lib"))
      (Filename.quote compiler_exe) (Filename.quote log) in
  Alcotest.(check int) "debug build in another directory" 0 (Sys.command cmd);
  Alcotest.(check int) "shares no debug object with the first directory" 0
    (count_sub (read_file log) "MARCH_OBJ_HIT: ");
  (* --rc-trace is one unit: it neither reads nor writes the store. *)
  let before = stored_objects dir in
  let log = Filename.concat dir "rct.log" in
  let rc = march ~env:"MARCH_ECHO_CC=1" ~units ~dir ~log "--compile --rc-trace -o rct prog.march" in
  Alcotest.(check int) ("--rc-trace builds:\n" ^ read_file log) 0 rc;
  Alcotest.(check int) "--rc-trace takes nothing from the store" 0
    (count_sub (read_file log) "MARCH_OBJ_HIT: ");
  Alcotest.(check (list string)) "and stores nothing" before (stored_objects dir);
  (* MARCH_NO_OBJECT_STORE compiles every unit.  (It shares the binary
     cache with a store build: the program is the same.) *)
  drop_binaries ();
  let compiles, hits, _ = build_counting ~env:"MARCH_NO_OBJECT_STORE=1" ~units ~dir "nostore" in
  Alcotest.(check (pair int int)) "MARCH_NO_OBJECT_STORE compiles every unit" (n_units, 0)
    (compiles, hits);
  Alcotest.(check (list string)) "and stores nothing" before (stored_objects dir);
  let (_, out, _) = run ~dir "nostore" in
  Alcotest.(check string) "same program" plain_out out

(* Three compilers build the same program at once into one empty store.
   The library path is relative: an absolute one is in the IR text (panic
   locations), so each directory would have keys of its own. *)
let test_concurrent_compiles () =
  with_scratch @@ fun dir ->
  let units = "provenance" in
  let dirs = List.map (fun n ->
      let d = Filename.concat dir n in
      Unix.mkdir d 0o755;
      project d ~entry:entry_src;
      d) [ "one"; "two"; "three" ] in
  let pids = List.map (fun d ->
      let cmd = Printf.sprintf
          "cd %s && env MARCH_UNITS=%s MARCH_ECHO_CC=1 HOME=%s MARCH_LIB_PATH=lib %s --compile -o prog prog.march > build.log 2>&1"
          (Filename.quote d) units (Filename.quote dir) (Filename.quote compiler_exe) in
      Unix.create_process "/bin/sh" [| "/bin/sh"; "-c"; cmd |] Unix.stdin Unix.stdout Unix.stderr)
      dirs in
  List.iter2 (fun pid d ->
      match Unix.waitpid [] pid with
      | _, Unix.WEXITED 0 -> ()
      | _ -> Alcotest.failf "a concurrent build failed:\n%s" (read_file (Filename.concat d "build.log")))
    pids dirs;
  let outs = List.map (fun d -> let (rc, out, _) = run ~dir:d "prog" in (rc, out)) dirs in
  Alcotest.(check bool) "every binary runs and prints the same" true
    (List.for_all (fun (rc, out) -> rc = 0 && out = snd (List.hd outs) && out <> "") outs);
  (* One more build tells how many units there are: all hits. *)
  let d = Filename.concat dir "four" in
  Unix.mkdir d 0o755;
  project d ~entry:entry_src;
  let log = Filename.concat d "build.log" in
  let cmd = Printf.sprintf
      "cd %s && env MARCH_UNITS=%s MARCH_ECHO_CC=1 HOME=%s MARCH_LIB_PATH=lib MARCH_OBJECT_STORE_VERIFY=1 %s --compile -o prog prog.march > %s 2>&1"
      (Filename.quote d) units (Filename.quote dir) (Filename.quote compiler_exe) (Filename.quote log) in
  Alcotest.(check int) ("a verifying build passes:\n" ^ read_file log) 0 (Sys.command cmd);
  let hits = count_sub (read_file log) "MARCH_OBJ_HIT: " in
  Alcotest.(check bool) "it found every unit stored" true (hits >= 2);
  Alcotest.(check int) "one object per unit is stored" hits (List.length (stored_objects dir));
  Alcotest.(check bool) "each valid" true (all_valid dir);
  Alcotest.(check (list string)) "no build directory is left" [] (tmp_leftovers dir)

(* The build pauses once its objects are pinned; the store is emptied from
   this process; the build then links and the program runs. *)
let test_trim_between_pin_and_link () =
  with_scratch @@ fun dir ->
  project dir ~entry:entry_src;
  let units = "provenance" in
  let n_units, _, _ = build_counting ~units ~dir "base" in
  let (_, base_out, _) = run ~dir "base" in
  rm_rf (Filename.concat dir ".march/cas/artifacts-v2");
  Alcotest.(check int) "the store is warm" n_units (List.length (stored_objects dir));
  let gate = Filename.concat dir "gate" in
  let cmd = Printf.sprintf
      "cd %s && env MARCH_UNITS=%s MARCH_ECHO_CC=1 MARCH_OBJECT_STORE_TEST_PAUSE=%s HOME=%s MARCH_LIB_PATH=%s %s --compile -o paused prog.march > paused.log 2>&1"
      (Filename.quote dir) units (Filename.quote gate) (Filename.quote dir)
      (Filename.quote (Filename.concat dir "lib")) (Filename.quote compiler_exe) in
  let pid = Unix.create_process "/bin/sh" [| "/bin/sh"; "-c"; cmd |] Unix.stdin Unix.stdout Unix.stderr in
  let waited = ref 0 in
  while not (Sys.file_exists (gate ^ ".pinned")) && !waited < 3000 do
    Unix.sleepf 0.05; incr waited
  done;
  Alcotest.(check bool) "the build reached the pause" true (Sys.file_exists (gate ^ ".pinned"));
  let removed, _ = Os.trim ~max_bytes:0 (open_at dir) in
  Alcotest.(check int) "the trim emptied the store" n_units removed;
  Alcotest.(check (list string)) "nothing is stored" [] (stored_objects dir);
  write_file (gate ^ ".go") "";
  (match Unix.waitpid [] pid with
   | _, Unix.WEXITED 0 -> ()
   | _ -> Alcotest.failf "the paused build failed:\n%s" (read_file (Filename.concat dir "paused.log")));
  Alcotest.(check int) "every unit was a hit before the trim" n_units
    (count_sub (read_file (Filename.concat dir "paused.log")) "MARCH_OBJ_HIT: ");
  let (rc, out, _) = run ~dir "paused" in
  Alcotest.(check int) "the program linked from pinned objects runs" 0 rc;
  Alcotest.(check string) "and is the same program" base_out out;
  let leftovers =
    Array.to_list (Sys.readdir dir) |> List.filter (fun f -> contains f ".tmp.") in
  Alcotest.(check (list string)) "the pins were released" [] leftovers

(* A damaged stored object: rebuilt, not linked. *)
let test_damaged_object_is_not_linked () =
  with_scratch @@ fun dir ->
  project dir ~entry:entry_src;
  let units = "provenance" in
  let n_units, _, _ = build_counting ~units ~dir "base" in
  let (_, base_out, _) = run ~dir "base" in
  rm_rf (Filename.concat dir ".march/cas/artifacts-v2");
  List.iter (fun o ->
      Unix.chmod o 0o644;
      let s = read_file o in
      write_file o (String.sub s 0 (String.length s / 2))) (stored_objects dir);
  let compiles, hits, _ = build_counting ~units ~dir "healed" in
  Alcotest.(check (pair int int)) "every truncated object is rebuilt" (n_units, 0) (compiles, hits);
  let (rc, out, _) = run ~dir "healed" in
  Alcotest.(check int) "the program runs" 0 rc;
  Alcotest.(check string) "and is the same program" base_out out;
  Alcotest.(check bool) "the store is valid again" true (all_valid dir)

(* The verify switch: every stored object is compared with a fresh compile.
   An entry that is well-formed but not what clang builds from the unit (what
   a hole in the key would produce) fails the build. *)
let test_verify_switch () =
  with_scratch @@ fun dir ->
  project dir ~entry:entry_src;
  let units = "provenance" in
  let n_units, _, _ = build_counting ~units ~dir "base" in
  (* It bypasses the binary caches, so no artifact has to be removed. *)
  let compiles, hits, log = build_counting ~env:"MARCH_OBJECT_STORE_VERIFY=1" ~units ~dir "verified" in
  Alcotest.(check (pair int int)) "verify compiles every unit, all of them stored"
    (n_units, n_units) (compiles, hits);
  Alcotest.(check bool) "and reports them identical" true
    (contains log (Printf.sprintf "MARCH_OBJ_VERIFY: %d of %d units" n_units n_units));
  (* Swap two entries' objects, checksums included: each is a real object
     with a valid checksum, under the wrong key. *)
  (match stored_objects dir with
   | a :: b :: _ ->
     let swap x y =
       let tmp = x ^ ".swap" in
       Sys.rename x tmp; Sys.rename y x; Sys.rename tmp y in
     swap a b;
     swap (Filename.remove_extension a ^ ".sum") (Filename.remove_extension b ^ ".sum")
   | _ -> Alcotest.fail "expected two stored objects");
  let log = Filename.concat dir "bad.log" in
  let rc = march ~env:"MARCH_OBJECT_STORE_VERIFY=1" ~units ~dir ~log "--compile -o bad prog.march" in
  Alcotest.(check int) ("a wrong object fails the verifying build:\n" ^ read_file log) 1 rc;
  Alcotest.(check bool) "with the unit named" true
    (contains (read_file log) "march: object store verify FAILED on unit");
  Alcotest.(check bool) "and no binary" false (Sys.file_exists (Filename.concat dir "bad"))

(* A `--hot-reload` server linked from stored objects publishes the slots,
   writes the manifest and prints the output of the server a cold build
   makes; and a patch (`--compile-so`, one unit) does not touch the store. *)
let test_hot_reload () =
  with_scratch @@ fun dir ->
  project dir ~entry:entry_src;
  let units = "provenance" in
  let flags = "--hot-reload UnitsProbe" in
  let n_units, _, _ = build_counting ~flags ~units ~dir "cold" in
  (* Without its `# cas_hash` line, which is the build's cache key. *)
  let manifest out =
    read_file (Filename.concat dir (out ^ ".hcr_manifest"))
    |> String.split_on_char '\n'
    |> List.filter (fun l -> not (String.starts_with ~prefix:"# cas_hash " l))
    |> String.concat "\n" in
  let cold_manifest = manifest "cold" in
  Alcotest.(check bool) "the server wrote a manifest" true (cold_manifest <> "");
  let (_, cold_out, _) = run ~dir "cold" in
  rm_rf (Filename.concat dir ".march/cas/artifacts-v2");
  let compiles, hits, _ = build_counting ~flags ~units ~dir "warm" in
  Alcotest.(check (pair int int)) "the same server again compiles nothing" (0, n_units)
    (compiles, hits);
  Alcotest.(check string) "same manifest" cold_manifest (manifest "warm");
  let (rc, warm_out, _) = run ~dir "warm" in
  Alcotest.(check int) "the server from stored objects runs" 0 rc;
  Alcotest.(check string) "same output" cold_out warm_out;
  let symbols exe =
    let f = Filename.concat dir (exe ^ ".syms") in
    ignore (Sys.command (Printf.sprintf "nm %s 2>/dev/null | sed 's/^[0-9a-f]* *//' | sort > %s"
                           (Filename.quote (Filename.concat dir exe)) (Filename.quote f)));
    read_file f in
  Alcotest.(check string) "same symbols" (symbols "cold") (symbols "warm");
  (* An edit: the server is rebuilt from the changed units only, and its
     manifest is the one a build without the store writes. *)
  write_file (Filename.concat dir "prog.march") (with_new_function entry_src);
  let compiles, hits, _ = build_counting ~flags ~units ~dir "edited" in
  Alcotest.(check bool)
    (Printf.sprintf "the edit compiles some units (%d) and takes the rest (%d) from the store"
       compiles hits) true (compiles >= 1 && compiles + hits = n_units && hits >= 1);
  must_build ~env:"MARCH_NO_OBJECT_STORE=1" ~units ~dir ~flags "edited_nostore";
  Alcotest.(check string) "the edited server's manifest is the no-store build's"
    (manifest "edited_nostore") (manifest "edited");
  let (_, a, _) = run ~dir "edited" and (_, b, _) = run ~dir "edited_nostore" in
  Alcotest.(check string) "and its output" b a;
  (* A patch is one unit. *)
  let before = stored_objects dir in
  let log = Filename.concat dir "patch.log" in
  let rc = march ~env:"MARCH_ECHO_CC=1" ~units ~dir ~log
      "--compile --compile-so --hot-reload UnitsProbe -o patch.so prog.march" in
  Alcotest.(check int) ("the patch builds:\n" ^ read_file log) 0 rc;
  Alcotest.(check int) "a patch takes nothing from the store" 0
    (count_sub (read_file log) "MARCH_OBJ_HIT: ");
  Alcotest.(check (list string)) "and stores nothing" before (stored_objects dir)

let tests = [
  Alcotest.test_case "key: every input changes it" `Quick test_key;
  Alcotest.test_case "find_or_build: miss builds, hit pins, failure stores nothing" `Quick
    test_find_or_build;
  Alcotest.test_case "a damaged entry is rebuilt" `Quick test_damaged_entry_is_rebuilt;
  Alcotest.test_case "two concurrent builds of one unit leave one valid object" `Quick
    test_concurrent_builders;
  Alcotest.test_case "trim after pinning: the pinned object stays whole" `Quick test_trim_after_pin;
  Alcotest.test_case "eviction before pinning: the unit is built again" `Quick
    test_evicted_before_pin;
  Alcotest.test_case "trim removes the least recently used first" `Quick test_trim_is_lru;
  Alcotest.test_case "forge clean --cas removes the store" `Quick test_forge_clean;
  Alcotest.test_case "new-string and new-function edits compile one unit" `Slow
    test_edit_compiles_one_unit;
  Alcotest.test_case "sanitizer, debug, target and hot-reload builds share no object; --rc-trace bypasses"
    `Slow test_key_variants;
  Alcotest.test_case "concurrent compiles into one store" `Slow test_concurrent_compiles;
  Alcotest.test_case "trim between pinning and the link" `Slow test_trim_between_pin_and_link;
  Alcotest.test_case "a damaged stored object is rebuilt, not linked" `Slow
    test_damaged_object_is_not_linked;
  Alcotest.test_case "MARCH_OBJECT_STORE_VERIFY passes on honest objects and fails on a wrong one"
    `Slow test_verify_switch;
  Alcotest.test_case "hot reload: a server from stored objects is the cold build's" `Slow
    test_hot_reload;
]
