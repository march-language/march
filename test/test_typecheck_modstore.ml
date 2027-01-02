(* The interface hash and the stored result of one module group, at the level
   of the library: [Typecheck_journal], [Typecheck_modstore] and
   [Typecheck.check_decls_stored], with a store that is a directory of this
   test's.  No driver, no stdlib.

   What is pinned:
   - which edits of a module keep its interface, so that the modules using it
     are taken from the store, and which change it;
   - after each edit, a check that takes modules from the store ends in the
     state a full one ends in: diagnostics in order, and every table, list and
     environment entry, type variables by number;
   - a stored file that is damaged is not read. *)

module Ast = March_ast.Ast
module Err = March_errors.Errors
module Tc = March_typecheck.Typecheck
module J = March_typecheck.Typecheck_journal
module MS = March_typecheck.Typecheck_modstore
module Layer = March_typecheck.Typecheck_layer

let parse (file, src) : Ast.decl =
  match March_parser.Parse.module_ ~filename:file src with
  | Ok m ->
    let m = March_desugar.Desugar.desugar_module m in
    Ast.DMod (m.Ast.mod_name, Ast.Public, m.Ast.mod_decls, m.Ast.mod_name.Ast.span)
  | Error _ -> Alcotest.failf "%s does not parse:\n%s" file src

let in_child (f : unit -> 'a) : 'a =
  let (r, w) = Unix.pipe () in
  flush stdout; flush stderr;
  match Unix.fork () with
  | 0 ->
    Unix.close r;
    let oc = Unix.out_channel_of_descr w in
    let v = match f () with v -> Ok v | exception e -> Error (Printexc.to_string e) in
    Marshal.to_channel oc v [];
    flush oc;
    Unix._exit 0
  | pid ->
    Unix.close w;
    let v : ('a, string) result = Marshal.from_channel (Unix.in_channel_of_descr r) in
    Unix.close r;
    ignore (Unix.waitpid [] pid);
    (match v with Ok v -> v | Error e -> Alcotest.failf "the check raised %s" e)

let read path = In_channel.with_open_bin path In_channel.input_all
let write path s = Out_channel.with_open_bin path (fun oc -> Out_channel.output_string oc s)

type outcome = { notes : string list; state : string list; errors : int }

(* Check [modules] under an empty entry module, in a process of its own; the
   first is the dependency.  With [store], on top of stored results. *)
let check ?(store = true) ~dir (modules : (string * string) list) : outcome =
  in_child @@ fun () ->
  let decls = List.map parse modules in
  let dep = fst (List.hd modules) in
  let seed_env = let (_, _, e) = Tc.check_module_core
      { Ast.mod_name = { Ast.txt = "Seed"; span = Ast.dummy_span }; mod_decls = [] } in e in
  let notes = ref [] in
  let path key ext = Filename.concat dir (MS.digest key ^ ext) in
  let layer = {
    Layer.lh_modules =
      (if not store then None
       else Some {
           Layer.ms_find = (fun k -> let p = path k ".m" in if Sys.file_exists p then Some (read p) else None);
           ms_put = (fun k s -> write (path k ".m") s);
           ms_note = (fun s -> notes := s :: !notes) });
    lh_is_layer = (fun d -> Layer.decl_file d = dep);
    lh_obtain = (fun ~key ~build ->
        let p = path key ".layer" in
        if not (Sys.file_exists p) then
          in_child (fun () -> match build () with Ok b -> write p b | Error e -> failwith e);
        Ok (read p));
    lh_note = (fun s -> failwith ("no layer: " ^ s)) } in
  let m = { Ast.mod_name = { Ast.txt = "Entry"; span = Ast.dummy_span }; mod_decls = decls } in
  let (errors, _, env) = Tc.check_module_core ~seed_env ~layer m in
  { notes = List.rev !notes;
    errors = List.length (List.filter (fun (d : Err.diagnostic) -> d.Err.severity = Err.Error)
                            errors.Err.diagnostics);
    state =
      List.mapi (fun i (d : Err.diagnostic) ->
          Printf.sprintf "D %d %s:%d:%d %s" i d.Err.span.Ast.file d.Err.span.Ast.start_line
            d.Err.span.Ast.start_col d.Err.message) errors.Err.diagnostics
      @ List.sort compare (Tc.store_state_lines env) }

let dep = ("dep.march", "mod Dep do\n  fn keep(x) do x end\nend\n")

let used = {|mod Used do
  type Size = Small | Large(Int)

  fn inferred(x) do x + 1 end

  fn declared(x : Int) : Int do x end

  fn both(f, a, b) do f(a, b) end

  @[deprecated("old one")]
  fn old(x : Int) : Int do x end

  pfn hidden(x) do x end

  always_linear type Ticket = Ticket(Int)
  fn take(n : Int) : Ticket do Ticket(n) end
  fn give(t : Ticket) : Int do match t do Ticket(n) -> n end end
end
|}

let user = {|mod User do
  fn go() : Int do Used.inferred(1) + Used.declared(2) + Used.old(3) end
  fn call() : Int do Used.both(fn (a, b) -> a + b, 1, 2) end
  fn ticket() : Int do Used.give(Used.take(1)) end
  fn generic(x) do Dep.keep((x, Used.both)) end
end
|}

(* Uses `User` but not `Used`: whether it is checked again shows that reuse
   stops where an interface did not change. *)
let far = {|mod Far do
  fn go() : Int do User.go() end
end
|}

let counter = {|mod Count do
  actor Counter do
    state { value : Int }
    init { value: 0 }
    on Add(n : Int) do { state with value: state.value + n } end
  end
end
|}

let program ~used = [ dep; ("used.march", used); ("user.march", user); ("far.march", far); ("count.march", counter) ]

let replace ~from ~by s =
  match Str.search_forward (Str.regexp_string from) s 0 with
  | exception Not_found -> Alcotest.failf "no %S to replace" from
  | i -> String.sub s 0 i ^ by ^ String.sub s (i + String.length from) (String.length s - i - String.length from)

(* (edit, the modules checked again beside `Used` itself) *)
let edits : (string * (string -> string) * string list) list =
  let r from by = replace ~from ~by in
  let everything = [ "Count"; "Far"; "User" ] in
  [ "nothing", Fun.id, [];
    "a literal", r "x + 1" "x + 2", [];
    "a local", r "do match t do Ticket(n) -> n end end" "do match t do Ticket(m) -> m end end", [];
    (* A warning about a callback names the parameter it is passed for. *)
    "a parameter's name", r "fn declared(x : Int) : Int do x end" "fn declared(y : Int) : Int do y end", [ "User" ];
    "a line above", r "  fn declared" "  -- a comment\n\n  fn declared", [];
    "a private function", r "pfn hidden(x) do x end" "pfn hidden(x) do (x, x) end", [];
    "one more private function", r "  pfn hidden" "  pfn other(x) do [x] end\n  pfn hidden", [];
    "the annotation a parameter already had", r "fn inferred(x) do" "fn inferred(x : Int) do", [];
    "an inferred type", r "x + 1" "(x + 1, x)", [ "User" ];
    "a declared type", r "fn declared(x : Int) : Int do x end" "fn declared(x : Int) : String do \"s\" end", [ "User" ];
    "a new public function", r "  fn declared" "  fn more(x) do x end\n  fn declared", [ "User" ];
    "a name", r "fn declared" "fn renamed", [ "User" ];
    "how a callback is called", r "do f(a, b) end" "do\n    let g = f(a)\n    g(b)\n  end", [ "User" ];
    "a deprecation message", r "old one" "another one", [ "User" ];
    "a constructor", r "| Large(Int)" "| Large(Int) | Huge", everything;
    "a type's being linear", r "always_linear type Ticket" "type Ticket", everything;
    "a module-level let", r "  fn declared" "  let three = 3\n  fn declared", [ "Count"; "Far"; "User" ] ]

let named prefix notes =
  List.filter_map (fun l ->
      if String.starts_with ~prefix l then
        let n = String.length prefix in
        let rest = String.sub l n (String.length l - n) in
        Some (match String.index_opt rest ':' with Some i -> String.sub rest 0 i | None -> rest)
      else None) notes
  |> List.sort compare

let with_dir f =
  let dir = Filename.temp_dir "march_modstore" "" in
  Fun.protect (fun () -> f dir) ~finally:(fun () ->
      Array.iter (fun n -> Sys.remove (Filename.concat dir n)) (Sys.readdir dir); Unix.rmdir dir)

let same_state what (full : outcome) (reusing : outcome) =
  if full.state <> reusing.state then begin
    let only a b = List.filter (fun l -> not (List.mem l b)) a in
    let show l = String.concat "\n" (List.filteri (fun i _ -> i < 10) l) in
    Alcotest.failf "%s: the state differs\nonly in the full check:\n%s\nonly with the store:\n%s" what
      (show (only full.state reusing.state)) (show (only reusing.state full.state))
  end

let test_edits () =
  with_dir @@ fun dir ->
  let first = check ~dir (program ~used) in
  Alcotest.(check int) "the program is accepted" 0 first.errors;
  Alcotest.(check (list string)) "every module is stored" [] (named "not stored " first.notes);
  Alcotest.(check (list string)) "and was checked" [ "Count"; "Far"; "Used"; "User" ] (named "checked " first.notes);
  List.iter (fun (what, edit, again) ->
      (* From the first program each time. *)
      ignore (check ~dir (program ~used));
      let edited = program ~used:(edit used) in
      let reusing = check ~dir edited in
      let expected = List.sort compare (if what = "nothing" then again else "Used" :: again) in
      Alcotest.(check (list string)) (what ^ ": what is checked again") expected (named "checked " reusing.notes);
      same_state what (check ~store:false ~dir edited) reusing) edits

(* A name is also looked up in the modules around the one that writes it: `C.f`
   in `App.B` is `App.C.f`, a module that `App.B` never writes in full. *)
let test_short_sibling_names () =
  with_dir @@ fun dir ->
  let c body = ("c.march", "mod App.C do\n  fn f(x) do " ^ body ^ " end\nend\n") in
  let program body =
    [ dep; c body; ("b.march", "mod App.B do\n  fn go(x) do C.f(x) end\nend\n") ] in
  let first = check ~dir (program "x + 1") in
  Alcotest.(check int) "the program is accepted" 0 first.errors;
  Alcotest.(check (list string)) "every module is stored" [] (named "not stored " first.notes);
  let edited = program "(x + 1, x)" in
  let reusing = check ~dir edited in
  same_state "the type of App.C.f" (check ~store:false ~dir edited) reusing;
  Alcotest.(check (list string)) "both are checked again" [ "App.B"; "App.C" ] (named "checked " reusing.notes);
  let body = check ~dir (program "(1 + x, x)") in
  Alcotest.(check (list string)) "an edit of a body" [ "App.C" ] (named "checked " body.notes)

(* `<` on a generic parameter puts an [Ord] constraint in the function's inferred
   scheme: an edit of the body alone, with the same type, makes a call in
   another module an error. *)
let test_constraint_from_a_body () =
  with_dir @@ fun dir ->
  let program cond =
    [ dep;
      ("c.march", "mod C do\n  fn pick(x, y) do if " ^ cond ^ " do x else y end end\nend\n");
      ("b.march", "mod B do\n  type Blob = Blob(Int)\n  fn go() do C.pick(Blob(1), Blob(2)) end\nend\n") ] in
  let first = check ~dir (program "true") in
  Alcotest.(check int) "the program is accepted" 0 first.errors;
  let edited = program "x < y" in
  let reusing = check ~dir edited in
  Alcotest.(check int) "the call is now refused" 1 reusing.errors;
  same_state "the constraint of C.pick" (check ~store:false ~dir edited) reusing;
  Alcotest.(check (list string)) "both are checked again" [ "B"; "C" ] (named "checked " reusing.notes)

(* The state comparison can fail: a stored result put in the place of one made
   from another source is noticed. *)
let test_comparison_can_fail () =
  with_dir @@ fun dir ->
  Unix.putenv "MARCH_TYPECHECK_MODULES_TEST_OMIT" "schemes";
  Fun.protect ~finally:(fun () -> Unix.putenv "MARCH_TYPECHECK_MODULES_TEST_OMIT" "-") @@ fun () ->
  ignore (check ~dir (program ~used));
  let edited = program ~used:(replace ~from:"x + 1" ~by:"(x + 1, x)" used) in
  let reusing = check ~dir edited and full = check ~store:false ~dir edited in
  Alcotest.(check (list string)) "only the edited module is checked" [ "Used" ] (named "checked " reusing.notes);
  Alcotest.(check bool) "and the states differ" true (reusing.state <> full.state)

let test_file () =
  let h = { MS.h_deps = [ "A" ]; h_key = "k"; h_interface = "i"; h_global = ""; h_caps = [] } in
  let body = Marshal.to_string [ 1; 2; 3 ] [] in
  let whole = MS.to_file h body in
  (match MS.of_file whole with
   | Some (h', at) ->
     Alcotest.(check bool) "the header" true (h = h');
     Alcotest.(check string) "the body" body (String.sub whole at (String.length whole - at))
   | None -> Alcotest.fail "a whole file is not read");
  for n = 0 to String.length whole - 1 do
    if MS.of_file (String.sub whole 0 n) <> None then Alcotest.failf "a file cut at %d is read" n;
    let b = Bytes.of_string whole in
    Bytes.set b n (Char.chr (Char.code (Bytes.get b n) lxor 1));
    if MS.of_file (Bytes.to_string b) <> None then Alcotest.failf "a file altered at %d is read" n
  done

let test_foreign_file () =
  let files = Hashtbl.create 8 in
  List.iter (fun f -> Hashtbl.replace files f ()) [ "lib/a.march"; "x/lib/a.march"; "lib/p.march.html"; "lib/own.march" ];
  let look s = MS.foreign_file ~own:[ "lib/own.march" ] ~files s in
  Alcotest.(check (option string)) "its own file" None (look "..lib/own.march..");
  Alcotest.(check (option string)) "no project file" None (look "/dep/lib/other.march");
  Alcotest.(check (option string)) "another" (Some "lib/a.march") (look "lib/own.march \001lib/a.march");
  Alcotest.(check (option string)) "the longest name is the one meant" (Some "x/lib/a.march") (look "x/lib/a.march");
  Alcotest.(check (option string)) "a preprocessed file" (Some "lib/p.march.html") (look "..lib/p.march.html..")

let test_journal () =
  let t : (string, int) Hashtbl.t = Hashtbl.create 8 and merging : (string, int) Hashtbl.t = Hashtbl.create 8 in
  Hashtbl.replace t "same" 1;
  Hashtbl.replace merging "there" 1;
  let tables = [| Obj.magic t; Obj.magic merging |] and kinds = [| false; true |] in
  let ops f = snd (J.record ~tables ~merging:kinds f) in
  (match ops (fun () ->
       J.Hashtbl.replace t "same" 1; J.Hashtbl.replace t "a" 1; J.Hashtbl.replace t "a" 2) with
   | Ok [ (0, ops) ] ->
     Alcotest.(check int) "a write of the value that is there counts" 3 (Array.length ops);
     let fresh : (string, int) Hashtbl.t = Hashtbl.create 8 in
     J.replay (Obj.magic fresh) ops;
     Alcotest.(check (list (pair string int))) "replayed" [ ("a", 2); ("same", 1) ]
       (List.sort compare (Hashtbl.fold (fun k v l -> (k, v) :: l) fresh []))
   | _ -> Alcotest.fail "the writes were not recorded");
  let refused what f = match ops f with
    | Error _ -> () | Ok _ -> Alcotest.failf "%s can be replayed" what in
  refused "adding to another module's entry" (fun () -> J.Hashtbl.replace merging "there" 2);
  refused "clearing a table" (fun () -> J.Hashtbl.reset t);
  match ops (fun () -> J.Hashtbl.replace merging "new" 1; J.Hashtbl.replace merging "new" 2) with
  | Ok [ (1, _) ] -> () | _ -> Alcotest.fail "an entry of its own is refused"

(* [map_diff] skips what two maps share; here it is held to a plain walk of
   both, over random additions, rebindings and removals. *)
let test_map_diff () =
  let module M = March_typecheck.Typecheck_env.StrMap in
  Alcotest.(check bool) "Map's nodes are as expected" true (Lazy.force MS.shape_ok);
  let st = Random.State.make [| 7 |] in
  let key () = Printf.sprintf "k%d" (Random.State.int st 3000) in
  let base = ref M.empty in
  for _ = 1 to 2000 do base := M.add (key ()) (ref 0) !base done;
  for round = 1 to 300 do
    let b = ref !base in
    for _ = 1 to Random.State.int st 12 do
      let k = key () in
      match Random.State.int st 4 with
      | 0 -> b := M.remove k !b
      | 1 -> (match M.find_opt k !b with Some v -> b := M.add k v !b | None -> ())
      | _ -> b := M.add k (ref round) !b
    done;
    let plain =
      List.sort compare (List.map fst (M.bindings (M.merge (fun _ x y -> match x, y with
          | Some x, Some y when x == y -> None | None, None -> None | _ -> Some ()) !base !b))) in
    let found = MS.map_diff !base !b in
    Alcotest.(check (list string)) "the keys that differ" plain (List.map fst found);
    if not (List.for_all (fun (k, v) -> match v, M.find_opt k !b with
        | Some v, Some w -> v == w | None, None -> true | _ -> false) found) then
      Alcotest.fail "a key has another map's value";
    if round mod 3 = 0 then base := !b
  done

let tests = [
  Alcotest.test_case "the difference of two maps" `Quick test_map_diff;
  Alcotest.test_case "which edits change a module's interface, and the same state after each" `Quick test_edits;
  Alcotest.test_case "a sibling written by its short name" `Quick test_short_sibling_names;
  Alcotest.test_case "a constraint that comes from a body" `Quick test_constraint_from_a_body;
  Alcotest.test_case "a stale result shows in the comparison" `Quick test_comparison_can_fail;
  Alcotest.test_case "a damaged file is not read" `Quick test_file;
  Alcotest.test_case "positions in other files are found" `Quick test_foreign_file;
  Alcotest.test_case "writes are recorded and done again" `Quick test_journal;
]
