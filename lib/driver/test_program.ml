(** The program a test run builds: an empty main module that loads every test
    file and helper as an ordinary module.

    The parser unwraps the file a program is built from: its declarations are
    the program's top level, and no other module can name all of them.  With a
    test file there, one test file would be special, whichever comes first.  So
    that file is put back into a module of its own, beside the others, and the
    main module has no code.  It exists only in memory: nothing is written to
    the project, and its name cannot be written in March. *)

module Ast = March_ast.Ast
module Entry = March_typecheck.Typecheck_entry

(** The empty main module's name. *)
let main_name = "$tests"

(** Whether [filename], parsed as [m], is loaded under an empty main.
    [running]: this is a test run ([march test], [--test]), where every file
    is; except the standard library's own ([stdlib]), which the program is
    made of already.  Any other mode asks when the file is a test file by name
    ([Entry.test_file]), so that `march --check` of one agrees with running
    it. *)
let applies ~running ~stdlib filename (m : Ast.module_) : bool =
  if running then not stdlib else Entry.test_file filename m.Ast.mod_decls

let rec runs_tests (decls : Ast.decl list) : bool =
  Entry.has_tests decls
  || List.exists (function Ast.DMod (_, _, ds, _) -> runs_tests ds | _ -> false) decls

(** [link entry imports] is the main module and what is beside it.  The
    authority of a test run is what its main module's `needs` line asks for
    ([Cap_request.test_request]), so that line has what every module with tests
    declares.  The code of each is held to its own line, as always. *)
let link (entry : Ast.module_) (imports : Ast.decl list) : Ast.module_ * Ast.decl list =
  (* Not [Ast.dummy_span]: a pass that knows no entry file takes every
     declaration for the entry's. *)
  let sp = { Ast.dummy_span with Ast.file = "<tests>" } in
  let own = Ast.DMod (entry.Ast.mod_name, Ast.Public, entry.Ast.mod_decls, entry.Ast.mod_name.Ast.span) in
  let needs = List.concat_map (function
      | Ast.DMod (_, _, ds, _) when ds == entry.Ast.mod_decls || runs_tests ds ->
        March_ast.Cap_request.needs_of ds
      | _ -> []) (imports @ [ own ]) in
  let text = List.map (fun (n : Ast.name) -> n.Ast.txt) in
  let needs = List.sort_uniq (fun (p, s) (p', s') -> compare (text p, s) (text p', s')) needs in
  ({ Ast.mod_name = { Ast.txt = main_name; span = sp };
     mod_decls = (if needs = [] then [] else [ Ast.DNeeds (needs, sp) ]) },
   imports @ [ own ])

(** `march test FILE` finds the shared helpers without a library path:
    `test_helpers.march` beside [filename] and in the directories above it, up
    to the one named `test`. *)
let helper_files filename : string list =
  let dir = Filename.dirname filename in
  let real = try Unix.realpath dir with Unix.Unix_error _ -> dir in
  let rec up dir =
    if Filename.basename dir = "test" || Filename.dirname dir = dir then [ dir ]
    else dir :: up (Filename.dirname dir) in
  let dirs = if List.mem "test" (String.split_on_char '/' real) then up real else [ dir ] in
  List.filter Sys.file_exists (List.map (fun d -> Filename.concat d "test_helpers.march") dirs)
