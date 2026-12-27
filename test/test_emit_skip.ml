(* Emission left out for a unit the object store has
   (specs/progress/2026-12-26-emit-skip.md; lib/cas/unit_key.ml,
   lib/tir/llvm_units.ml, lib/tir/emit_trace.ml, bin/stage_backend.ml).

   A split dev build stores, with each unit's object, a RECORD under a key
   computed before the unit is emitted.  The next build does not emit a unit
   whose record and object it finds.  A key that covers too little links a
   stale object into a user's binary without ever showing its IR, so the
   cases here are about the key:

   - every field of the emitter context is hashed or is a unit's own
     ([Unit_key.ctx_split] has no wildcard; this checks its "own" list
     against [Llvm_ctx.unit_ctx]);
   - the key changes with each of its inputs, and does not change with
     another unit's body;
   - the type variables Mono leaves behind are renamed one-to-one, to names
     that do not depend on the type checker's counter ([Tvar_canon]);
   - over a sequence of edits (a body, a type, a function added and removed,
     a dependency, lines moved), units are left out, every build is the
     program the verifying build makes, MARCH_OBJECT_STORE_VERIFY finds every
     record to be the one emission gives, and no two different IR texts
     share a key and the answers of their traced reads;
   - that last check FAILS when an input is left out of the key on purpose
     (MARCH_EMIT_SKIP_WEAKEN), and the verify switch fails on a record that
     names another unit's text;
   - a unit is left out after a body edit and after an edit that moves
     lines, the program is the one a build without the store makes, and a
     unit whose object is gone is emitted after all;
   - the switches: MARCH_NO_EMIT_SKIP, MARCH_NO_OBJECT_STORE, MARCH_UNITS=1,
     and the `emit-skip(n/m)` stamp of --timings. *)

module Os = March_cas.Object_store
module Uk = March_cas.Unit_key
module T = March_tir
open Test_units
open Test_object_store

(* ── The emitter context: hashed, or a unit's own ───────────────────── *)

let test_ctx_classification () =
  let facts = T.Llvm_ctx.make_ctx () in
  let u = T.Llvm_ctx.unit_ctx facts in
  let own_f = Uk.ctx_own_containers facts and own_u = Uk.ctx_own_containers u in
  Alcotest.(check int) "the same fields" (List.length own_f) (List.length own_u);
  List.iteri (fun i (a, b) ->
      Alcotest.(check bool)
        (Printf.sprintf "own container %d is a different value in a unit's context \
                         (Unit_key.ctx_split leaves it out of the key; if units share it, \
                         it is an input nobody hashed)" i)
        true (a != b))
    (List.combine own_f own_u);
  Alcotest.(check (list (pair string string)))
    "a unit's context has the inputs of the prepass context"
    (List.map (fun (n, v) -> (n, March_cas.Blake3.hash_string v)) (Uk.ctx_parts facts))
    (List.map (fun (n, v) -> (n, March_cas.Blake3.hash_string v)) (Uk.ctx_parts u))

(* ── The key ────────────────────────────────────────────────────────── *)

let fn name ?(params = []) body : T.Tir.fn_def =
  { T.Tir.fn_name = name; fn_params = params; fn_ret_ty = T.Tir.TInt; fn_body = body;
    fn_kind = T.Tir.FnNormal }

let lit n = T.Tir.EAtom (T.Tir.ALit (March_ast.Ast.LitInt n))

let modul ?(types = []) fns : T.Tir.tir_module =
  let m = T.Lower.lower_module ~type_map:(Hashtbl.create 0)
      { March_ast.Ast.mod_name = { March_ast.Ast.txt = "K"; span = March_ast.Ast.dummy_span };
        mod_decls = [] } in
  { m with T.Tir.tm_fns = fns; tm_types = types }

let key_of ?weaken ?(extra = "x") ?(k = 1) ?(want = true) m (part : T.Tir.fn_def list) =
  let view = T.Llvm_prepass.unit_view (T.Llvm_prepass.prepass m) in
  Uk.make ?weaken ~extra view ~k ~want_fn_table:want ~fns:part ~groups:[]

let test_key () =
  let a = fn "a" (lit 1) and b = fn "b" (lit 2) in
  let base = key_of (modul [ a; b ]) [ b ] in
  Alcotest.(check bool) "a unit has a key" true (base <> None);
  let same what k = Alcotest.(check (option string)) what base k in
  let differs what k =
    Alcotest.(check bool) what true (k <> None && k <> base) in
  same "the same inputs give the same key" (key_of (modul [ a; b ]) [ b ]);
  same "another unit's body is not in the key" (key_of (modul [ fn "a" (lit 99); b ]) [ b ]);
  differs "the unit's own body" (key_of (modul [ a; fn "b" (lit 3) ]) [ fn "b" (lit 3) ]);
  differs "the unit number" (key_of ~k:2 (modul [ a; b ]) [ b ]);
  differs "whether the program has function tables" (key_of ~want:false (modul [ a; b ]) [ b ]);
  differs "the driver's switches" (key_of ~extra:"y" (modul [ a; b ]) [ b ]);
  differs "another function's signature"
    (key_of (modul [ fn "a" ~params:[ { T.Tir.v_name = "p"; v_ty = T.Tir.TInt; v_lin = T.Tir.Unr } ]
                       (lit 1); b ]) [ b ]);
  differs "a function added to the program" (key_of (modul [ a; b; fn "c" (lit 3) ]) [ b ]);
  differs "the order of the program's functions" (key_of (modul [ b; a ]) [ b ]);
  differs "a type added"
    (key_of (modul ~types:[ T.Tir.TDVariant ("Colour", [ "Red", []; "Green", [] ]) ] [ a; b ])
       [ b ]);
  (* Process state the emitter reads.  (Lowering resets some of it, so the
     module is made first.) *)
  let m = modul [ a; b ] in
  let with_state set unset what =
    set ();
    let k = Fun.protect ~finally:unset (fun () -> key_of m [ b ]) in
    differs what k in
  with_state (fun () -> T.Clo_flags.register "a" [ true ]) T.Clo_flags.reset
    "a borrowed-parameter row";
  with_state (fun () -> Hashtbl.replace T.Hot_reload.work_entry_fns "a" ())
    (fun () -> Hashtbl.remove T.Hot_reload.work_entry_fns "a") "a hot-reload work entry";
  with_state (fun () -> T.Tir_names.fn_local_counters := not !T.Tir_names.fn_local_counters)
    (fun () -> T.Tir_names.fn_local_counters := not !T.Tir_names.fn_local_counters)
    "the fresh-name numbering";
  (* The test hook does what it says: with the unit's own functions left
     out, an edited unit keeps its key. *)
  Alcotest.(check (option string)) "weakened: the unit's own body is not in the key"
    (key_of ~weaken:Uk.No_own (modul [ a; b ]) [ b ])
    (key_of ~weaken:Uk.No_own (modul [ a; fn "b" (lit 3) ]) [ fn "b" (lit 3) ])

(* ── Type-variable names that do not move with the checker's counter ── *)

let test_tvar_canon () =
  let tv n = T.Tir.TVar n in
  let var name ty = { T.Tir.v_name = name; v_ty = ty; v_lin = T.Tir.Unr } in
  (* [base]: the counter's value where the program's variables start. *)
  let program ?(extra = false) base =
    let v k = tv (Printf.sprintf "_%d" (base + k)) in
    let f = { (fn "f" ~params:[ var "p" (T.Tir.TCon ("List", [ v 0 ])); var "q" (tv "a") ]
                 (T.Tir.ELet (var "x" (v 1), T.Tir.EAtom (T.Tir.AVar (var "p" (T.Tir.TCon ("List", [ v 0 ])))),
                              T.Tir.EAlloc (T.Tir.TCon ("Box", [ v 1; tv "_" ]), []))))
              with T.Tir.fn_ret_ty = v 0 } in
    let g = fn "g" ~params:[ var "c" (T.Tir.TCon ("$Clo_g", [])) ]
        (T.Tir.EAtom (T.Tir.AVar (var "y" (v 2)))) in
    let early = fn "early" (T.Tir.EAtom (T.Tir.AVar (var "z" (tv "_7")))) in
    { T.Tir.tm_name = "K"; tm_fns = (if extra then [ early; f; g ] else [ f; g ]);
      tm_types = [ T.Tir.TDClosure ("$Clo_g", [ v 2; v 0 ]) ]; tm_externs = []; tm_exports = [];
      tm_tests = []; tm_io_fns = [] } in
  let m, n = T.Tvar_canon.run_counting (program 155432) in
  Alcotest.(check int) "three variables renamed" 3 n;
  let show (m : T.Tir.tir_module) =
    String.concat "\n" (List.map T.Pp.string_of_type_def m.T.Tir.tm_types
                        @ List.map T.Tir.show_fn_def m.T.Tir.tm_fns) in
  let text = show m in
  Alcotest.(check bool) "no name of the checker's is left" false
    (contains text "_155432" || contains text "_155433" || contains text "_155434");
  Alcotest.(check bool) "a declared parameter and the placeholder keep their names" true
    (contains text "TVar(a)" && contains text "TVar(_)");
  (* One-to-one, and the same everywhere: the three variables are still
     three, and the closure type's fields are g's and f's variables. *)
  let f = List.nth m.T.Tir.tm_fns 0 and g = List.nth m.T.Tir.tm_fns 1 in
  let v0 = f.T.Tir.fn_ret_ty in
  let v2 = match g.T.Tir.fn_body with
    | T.Tir.EAtom (T.Tir.AVar v) -> v.T.Tir.v_ty | _ -> Alcotest.fail "g's body" in
  let v1 = match f.T.Tir.fn_body with
    | T.Tir.ELet (x, _, _) -> x.T.Tir.v_ty | _ -> Alcotest.fail "f's body" in
  Alcotest.(check bool) "distinct variables stay distinct" true
    (v0 <> v1 && v1 <> v2 && v0 <> v2);
  Alcotest.(check bool) "a variable has one name in every definition" true
    (m.T.Tir.tm_types = [ T.Tir.TDClosure ("$Clo_g", [ v2; v0 ]) ]
     && (List.hd f.T.Tir.fn_params).T.Tir.v_ty = T.Tir.TCon ("List", [ v0 ]));
  (* The point: the result does not depend on where the counter stood. *)
  Alcotest.(check string) "another counter value gives the same module" text
    (show (T.Tvar_canon.run (program 90001)));
  (* And a function added before the others, with a variable of its own,
     does not rename theirs. *)
  let m' = T.Tvar_canon.run (program ~extra:true 155432) in
  Alcotest.(check string) "a new function does not rename the others' variables" text
    (show { m' with T.Tir.tm_fns = List.tl m'.T.Tir.tm_fns });
  Alcotest.(check bool) "only the checker's names are residual" true
    (T.Tvar_canon.is_residual "_12" && not (T.Tvar_canon.is_residual "_")
     && not (T.Tvar_canon.is_residual "a") && not (T.Tvar_canon.is_residual "_x1"))

(* Traced reads: recorded with their answers, and held only while every
   answer is the same. *)
let test_trace () =
  let value = ref 1 in
  T.Emit_trace.register "test.table" (fun k -> T.Emit_trace.digest (k, !value));
  let look k = T.Emit_trace.note "test.table" k (k, !value) in
  look "outside";
  let r = T.Emit_trace.create () in
  T.Emit_trace.with_recorder r (fun () -> look "a"; look "b"; look "a");
  let reads = T.Emit_trace.reads r in
  Alcotest.(check int) "two lookups recorded, once each, none from outside" 2 (List.length reads);
  Alcotest.(check bool) "they hold while the table answers the same" true
    (T.Emit_trace.holds reads);
  value := 2;
  Alcotest.(check bool) "and not once an answer changed" false (T.Emit_trace.holds reads);
  value := 1;
  Alcotest.(check bool) "a table nobody registered never holds" false
    (T.Emit_trace.holds [ ("test.unknown", "a", "0") ]);
  (* Source positions are traced. *)
  let r = T.Emit_trace.create () in
  T.Emit_trace.with_recorder r (fun () ->
      ignore (T.Provenance.effective_span "no_such_fn"); ignore (T.Provenance.find "no_such_fn"));
  Alcotest.(check bool) "Provenance lookups are recorded" true
    (List.exists (fun (t, k, _) -> t = "provenance.effective_span" && k = "no_such_fn")
       (T.Emit_trace.reads r)
     && List.exists (fun (t, _, _) -> t = "provenance.find") (T.Emit_trace.reads r))

(* ── Records in the store ───────────────────────────────────────────── *)

let records dir =
  let root = Filename.concat (store_root dir) "pre" in
  Array.to_list (try Sys.readdir root with Sys_error _ -> [||])
  |> List.concat_map (fun s ->
      let d = Filename.concat root s in
      Array.to_list (try Sys.readdir d with Sys_error _ -> [||])
      |> List.filter (fun n -> Filename.check_suffix n ".rec")
      |> List.map (fun n -> Filename.concat d n))
  |> List.sort compare

let test_records () =
  with_scratch @@ fun dir ->
  let t = open_at dir in
  let key = March_cas.Blake3.hash_string "a unit" in
  Alcotest.(check (option string)) "no record yet" None (Os.get_record t ~key);
  Os.put_record t ~key "payload one";
  Alcotest.(check (option string)) "stored" (Some "payload one") (Os.get_record t ~key);
  Os.put_record t ~key "payload two";
  Alcotest.(check (option string)) "replaced" (Some "payload two") (Os.get_record t ~key);
  (* A damaged record is no record, and goes. *)
  (match records dir with
   | [ path ] ->
     write_file path (read_file path ^ "x");
     Alcotest.(check (option string)) "a damaged record is not returned" None
       (Os.get_record t ~key);
     Alcotest.(check bool) "and is removed" false (Sys.file_exists path)
   | l -> Alcotest.failf "expected one record, found %d" (List.length l));
  (* The name of a text. *)
  let n = Os.ir_name "define void @f()" in
  Alcotest.(check bool) "a text's name reads back" true
    (Os.ir_name_of_string (Os.string_of_ir_name n) = Some n);
  Alcotest.(check string) "and gives the key the text gives"
    (Os.key ~ir:"define void @f()" ~fields:[ "cc", "clang" ])
    (Os.key_of_name ~ir:n ~fields:[ "cc", "clang" ]);
  (* The trim counts records and removes the oldest first. *)
  Os.put_record t ~key (String.make 4096 'r');
  let old = match records dir with [ p ] -> p | _ -> Alcotest.fail "one record" in
  Unix.utimes old 1000.0 1000.0;
  let key2 = March_cas.Blake3.hash_string "another unit" in
  Os.put_record t ~key:key2 (String.make 4096 's');
  ignore (Os.trim ~max_bytes:6000 t);
  Alcotest.(check (option string)) "the older record was trimmed" None (Os.get_record t ~key);
  Alcotest.(check bool) "the newer one stays" true (Os.get_record t ~key:key2 <> None)

(* ── The compiler ───────────────────────────────────────────────────── *)

let emit_skips log = count_sub log "MARCH_EMIT_SKIP: unit "

(* Body edits that keep every line where it was and every signature as it
   was: one literal each.  (An edit that changes what the optimiser makes of
   a function can change a signature, and then every unit is emitted.) *)
let body_edit src = replace_once src ~sub:"3 * r * r" ~by:"4 * r * r"
let entry_body_edit src = replace_once src ~sub:{|"closure "|} ~by:{|"Closure "|}
(* An edit that moves every later line of the entry file down. *)
let entry_lines_edit = with_new_string
(* A type gains a constructor nobody builds. *)
let type_edit src =
  replace_once
    (replace_once src ~sub:"type Shape = Circle(Int) | Rect(Int, Int) | Dot"
       ~by:"type Shape = Circle(Int) | Rect(Int, Int) | Dot | Line(Int)")
    ~sub:"      Dot -> 0\n" ~by:"      Dot -> 0\n      Line(n) -> n\n"

let write_entry dir s = write_file (Filename.concat dir "prog.march") s
let write_helper dir s = write_file (Filename.concat dir "lib/helper.march") s

(* The states a project goes through; each is built in turn in one HOME.
   Under `module` the dependency's file is the shared unit (it holds the
   program's first function), the entry file is unit 1, and the rest are the
   stdlib's. *)
let base_state = "base", (fun dir -> write_entry dir entry_src; write_helper dir helper_src)
let entry_body_state = "entry body", (fun dir -> write_entry dir (entry_body_edit entry_src))
let edit_sequence = [
  base_state;
  entry_body_state;
  "dependency body, and a type", (fun dir -> write_helper dir (type_edit (body_edit helper_src)));
  "new function, lines moved",
  (fun dir -> write_helper dir helper_src; write_entry dir (with_new_function entry_src));
  "base again", snd base_state;
]

type seq_result = {
  rows : (string * string * string * string) list;  (* key, reads, text, unit record *)
  left_out : int;        (* units the plain builds did not emit *)
  checked : int;         (* records the verifying builds compared *)
}

(* Build every state of [states]: plainly, where units are left out, unless
   [plain] is false; then under MARCH_OBJECT_STORE_VERIFY with every emitted
   unit logged (the verify switch bypasses the binary caches and emits
   everything).  The two builds of a state must be the same program. *)
let build_sequence ?(env = "") ?(plain = true) ~units ~flags states dir : seq_result =
  let logf = Filename.concat dir "keys.log" in
  let left_out = ref 0 and checked = ref 0 in
  List.iteri (fun i (what, apply) ->
      apply dir;
      let name = Printf.sprintf "MARCH_UNITS=%s %s, state %S" units flags what in
      if plain then begin
        rm_rf (Filename.concat dir ".march/cas/artifacts-v2");
        let _, _, log = build_counting ~env ~flags ~units ~dir (Printf.sprintf "plain%d" i) in
        left_out := !left_out + emit_skips log
      end;
      let _, _, log =
        build_counting
          ~env:(Printf.sprintf "MARCH_OBJECT_STORE_VERIFY=1 MARCH_EMIT_SKIP_LOG=%s %s"
                  (Filename.quote logf) env)
          ~flags ~units ~dir (Printf.sprintf "verified%d" i) in
      (match List.find_opt (fun l -> contains l "MARCH_EMIT_SKIP_VERIFY: ")
               (String.split_on_char '\n' log) with
       | Some l ->
         Scanf.sscanf l "MARCH_EMIT_SKIP_VERIFY: %d of %d" (fun n _ -> checked := !checked + n)
       | None -> Alcotest.failf "%s: no verify report:\n%s" name log);
      if plain then begin
        let (rc, out, _) = run ~dir (Printf.sprintf "plain%d" i)
        and (rc', out', _) = run ~dir (Printf.sprintf "verified%d" i) in
        Alcotest.(check (pair int string))
          (name ^ ": the build with units left out is the verified build") (rc', out') (rc, out)
      end)
    states;
  let rows =
    read_file logf |> String.split_on_char '\n'
    |> List.filter_map (fun l ->
        match String.split_on_char '\t' l with
        | [ key; reads; text; meta ] -> Some (key, reads, text, meta)
        | _ -> None) in
  { rows; left_out = !left_out; checked = !checked }

(* The rows whose (key, reads) another row has with another text or unit
   record: what a key with a hole produces. *)
let collisions rows =
  let seen = Hashtbl.create 64 in
  List.filter (fun (key, reads, text, meta) ->
      match Hashtbl.find_opt seen (key, reads) with
      | None -> Hashtbl.replace seen (key, reads) (text, meta); false
      | Some other -> other <> (text, meta))
    rows

(* Over the edit sequence: units are left out, each build is the program
   the verifying build makes, every record found is the one emission gives,
   and no two IR texts share a pre-emit key and its reads.  (Each state is
   two builds, and the compiler suite has a time budget: the sequence is
   kept to what changes a different input each time.) *)
let test_edit_sequence () =
  List.iter (fun (units, flags, states) ->
      let name = Printf.sprintf "MARCH_UNITS=%s %s" units flags in
      let r = with_scratch (fun dir ->
          project dir ~entry:entry_src;
          build_sequence ~units ~flags states dir) in
      Alcotest.(check bool) (Printf.sprintf "%s: units were left out (%d)" name r.left_out) true
        (r.left_out >= List.length states);
      Alcotest.(check bool) (Printf.sprintf "%s: records were checked (%d)" name r.checked) true
        (r.checked >= List.length states);
      (* The check below has something to compare: keys that came back, and
         units that had more than one text. *)
      let keys = List.map (fun (k, rd, _, _) -> (k, rd)) r.rows in
      Alcotest.(check bool) (name ^ ": some key was seen in more than one build") true
        (List.length (List.sort_uniq compare keys) < List.length keys);
      Alcotest.(check bool) (name ^ ": the edits changed some unit's text") true
        (List.length (List.sort_uniq compare (List.map (fun (_, _, t, _) -> t) r.rows)) >= 3);
      Alcotest.(check int) (name ^ ": no two IR texts share a pre-emit key") 0
        (List.length (collisions r.rows)))
    [ "module", "", edit_sequence ]

(* The check above FAILS on a key with a hole: the same builds with the
   unit's own functions left out of the key (the test hook; such a build
   reads and writes no record, so nothing wrong is ever linked). *)
let test_weakened_key_is_caught () =
  let r = with_scratch (fun dir ->
      project dir ~entry:entry_src;
      build_sequence ~env:"MARCH_EMIT_SKIP_WEAKEN=own" ~plain:false ~units:"module" ~flags:""
        [ base_state; entry_body_state ] dir) in
  Alcotest.(check bool) "with a unit's own functions left out of the key, two texts share one"
    true (collisions r.rows <> []);
  Alcotest.(check int) "and a weakened build read no record" 0 r.checked

(* A record that names another unit's text: what a hole in the key would
   leave in the store.  The verifying build fails and names the unit. *)
let test_verify_fails_on_a_wrong_record () =
  with_scratch @@ fun dir ->
  project dir ~entry:entry_src;
  let units = "module" in
  let _ = build_counting ~units ~dir "base" in
  (match records dir with
   | a :: b :: _ ->
     let ta = read_file a and tb = read_file b in
     write_file a tb; write_file b ta
   | l -> Alcotest.failf "expected two records, found %d" (List.length l));
  let log = Filename.concat dir "bad.log" in
  let rc = march ~env:"MARCH_OBJECT_STORE_VERIFY=1" ~units ~dir ~log "--compile -o bad prog.march" in
  Alcotest.(check int) ("a wrong record fails the verifying build:\n" ^ read_file log) 1 rc;
  Alcotest.(check bool) "with the unit and the reason named" true
    (contains (read_file log) "march: object store verify FAILED on unit"
     && contains (read_file log) "pre-emit record");
  Alcotest.(check bool) "and no binary" false (Sys.file_exists (Filename.concat dir "bad"))

(* After an edit to the entry file that moves lines, no other unit is
   emitted: no IR file, no clang.  A unit whose object is gone is emitted
   after all. *)
let test_units_are_left_out () =
  with_scratch @@ fun dir ->
  project dir ~entry:entry_src;
  let units = "module" in
  let n_units, _, log0 = build_counting ~units ~dir "base" in
  Alcotest.(check bool) "the program is split" true (n_units >= 3);
  Alcotest.(check int) "a cold build leaves nothing out" 0 (emit_skips log0);
  let (_, base_out, _) = run ~dir "base" in
  let n_files () = List.length (unit_files dir) in
  Alcotest.(check int) "a cold build writes every unit's IR" n_units (n_files ());
  (* The entry file is unit 1.  The shared unit (unit 0) is always emitted,
     and its text did not change, so the store has its object. *)
  write_entry dir (entry_lines_edit entry_src);
  let compiles, hits, log = build_counting ~units ~dir "edited" in
  Alcotest.(check int) ("clang runs on the entry file's unit only\n" ^ log) 1 compiles;
  Alcotest.(check int) "every other unit is a hit" (n_units - 1) hits;
  Alcotest.(check int) "and the units after the entry file's were not emitted" (n_units - 2)
    (emit_skips log);
  Alcotest.(check bool) "the entry file's unit has its IR file" true
    (Sys.file_exists (Filename.concat dir "prog.u1.ll"));
  Alcotest.(check bool) "a unit that was left out has none (not an earlier build's either)" true
    (not (Sys.file_exists (Filename.concat dir "prog.u2.ll")));
  must_build ~env:"MARCH_NO_OBJECT_STORE=1" ~units ~dir "edited_nostore";
  let (rc, out, _) = run ~dir "edited" and (rc', out', _) = run ~dir "edited_nostore" in
  Alcotest.(check (pair int string)) "the program a build without the store makes" (rc', out')
    (rc, out);
  (* The objects are gone, the records are not: every unit is emitted. *)
  write_entry dir entry_src;
  rm_rf (Filename.concat dir ".march/cas/artifacts-v2");
  List.iter Sys.remove (stored_objects dir);
  let compiles, hits, log = build_counting ~units ~dir "gone" in
  Alcotest.(check (pair int int)) "with the objects gone every unit is compiled" (n_units, 0)
    (compiles, hits);
  Alcotest.(check int) "and none is left out" 0 (emit_skips log);
  Alcotest.(check int) "and every unit's IR is written" n_units (n_files ());
  let (_, out, _) = run ~dir "gone" in
  Alcotest.(check string) "and the program is the first one" base_out out;
  Alcotest.(check (list string)) "no build directory is left" [] (tmp_leftovers dir)

let test_switches () =
  with_scratch @@ fun dir ->
  project dir ~entry:entry_src;
  let units = "module" in
  let n_units, _, _ = build_counting ~units ~dir "base" in
  let again ?(env = "") ?(units = units) out =
    rm_rf (Filename.concat dir ".march/cas/artifacts-v2");
    build_counting ~env ~flags:"--timings" ~units ~dir out in
  let _, hits, log = again "warm" in
  Alcotest.(check (pair int int)) "the same program again: every unit but the shared one is left out"
    (n_units, n_units - 1) (hits, emit_skips log);
  Alcotest.(check bool) "--timings shows how many" true
    (contains log (Printf.sprintf "emit-skip(%d/%d)" (n_units - 1) n_units)
     && contains log (Printf.sprintf "object-store(%d/%d)" n_units n_units));
  let compiles, hits, log = again ~env:"MARCH_NO_EMIT_SKIP=1" "noskip" in
  Alcotest.(check (triple int int int))
    "MARCH_NO_EMIT_SKIP: the store matches every text, and every unit was emitted"
    (0, n_units, 0) (compiles, hits, emit_skips log);
  Alcotest.(check int) "so every unit's IR is written" n_units (List.length (unit_files dir));
  let compiles, hits, log = again ~env:"MARCH_NO_OBJECT_STORE=1" "nostore" in
  Alcotest.(check (triple int int int)) "MARCH_NO_OBJECT_STORE: every unit is compiled"
    (n_units, 0, 0) (compiles, hits, emit_skips log);
  let _, hits, log = again ~units:"1" "one" in
  Alcotest.(check (pair int int)) "MARCH_UNITS=1: one unit, no store" (0, 0) (hits, emit_skips log);
  (* A `--hot-reload` server: its units are left out as a plain build's are
     (Test_object_store's hot-reload case compares such a server with the
     cold build's: manifest, symbols, output). *)
  let hr out = build_counting ~flags:"--hot-reload UnitsProbe" ~units ~dir out in
  let n_hr, _, _ = hr "server" in
  rm_rf (Filename.concat dir ".march/cas/artifacts-v2");
  let _, hits, log = hr "server_again" in
  Alcotest.(check (pair int int)) "--hot-reload: every unit but the shared one is left out"
    (n_hr, n_hr - 1) (hits, emit_skips log);
  List.iter (fun out ->
      let (_, a, _) = run ~dir "base" and (_, b, _) = run ~dir out in
      Alcotest.(check string) (out ^ " is the same program") a b)
    [ "warm"; "noskip"; "nostore"; "one" ]

let tests = [
  Alcotest.test_case "every emitter-context field is hashed or a unit's own" `Quick
    test_ctx_classification;
  Alcotest.test_case "key: every input changes it, another unit's body does not" `Quick test_key;
  Alcotest.test_case "residual type variables get names that do not move with the counter" `Quick
    test_tvar_canon;
  Alcotest.test_case "traced reads hold while the tables answer the same" `Quick test_trace;
  Alcotest.test_case "records: stored, replaced, damaged, trimmed" `Quick test_records;
  Alcotest.test_case
    "an edit sequence: units left out, records verified, no two IR texts share a key" `Slow
    test_edit_sequence;
  Alcotest.test_case "a key with a hole is caught: two texts share it" `Slow
    test_weakened_key_is_caught;
  Alcotest.test_case "MARCH_OBJECT_STORE_VERIFY fails on a record that names another text" `Slow
    test_verify_fails_on_a_wrong_record;
  Alcotest.test_case "units are left out after an edit; a missing object is emitted and built" `Slow
    test_units_are_left_out;
  Alcotest.test_case "MARCH_NO_EMIT_SKIP, MARCH_NO_OBJECT_STORE, MARCH_UNITS=1, --timings" `Slow
    test_switches;
]
