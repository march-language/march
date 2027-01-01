(** The program a test run builds: an empty main module that loads every test
    file and helper as an ordinary module.

    The parser unwraps the file a program is built from: its declarations are
    the program's top level, and no other module can name all of them.  With a
    test file there, one test file would be special, whichever comes first.  So
    that file is put back into a module of its own, beside the others, and the
    main module has no code.  It exists only in memory: nothing is written to
    the project, and its name cannot be written in March.

    Only where it makes a difference ([needed]).  A few programs build when
    their code is the program's top level and not when it is in a module
    (specs/todos/2026-12-31-entry-and-module-differ.md), and a test file that
    no other module refers to runs the same either way. *)

module Ast = March_ast.Ast
module Entry = March_typecheck.Typecheck_entry

(** The empty main module's name. *)
let main_name = "$tests"

(** Whether [filename], parsed as [m], is loaded under an empty main.
    [running]: this is a test run ([march test], [--test]); any other mode only
    asks when the file has tests and no [main], so that `march --check` of a
    test file agrees with running it. *)
let applies ~running filename (m : Ast.module_) : bool =
  Entry.test_file_name filename
  && (running || (Entry.has_tests m.Ast.mod_decls && not (Entry.has_main m.Ast.mod_decls)))

let rec runs_tests (decls : Ast.decl list) : bool =
  Entry.has_tests decls
  || List.exists (function Ast.DMod (_, _, ds, _) -> runs_tests ds | _ -> false) decls

let needs_text (decls : Ast.decl list) =
  List.map (fun (p, scope) -> (List.map (fun (n : Ast.name) -> n.Ast.txt) p, scope))
    (March_ast.Cap_request.needs_of decls)

(** Whether the test file [entry] has to be a module of the program: another
    module refers to it, or another module with tests declares authority that
    [entry] does not, which the program would not ask for. *)
let needed (entry : Ast.module_) (imports : Ast.decl list) : bool =
  let own = needs_text entry.Ast.mod_decls in
  List.exists (function
      | Ast.DMod (_, _, ds, _) as d ->
        March_typecheck.Typecheck.mentions_module entry.Ast.mod_name.Ast.txt [ d ]
        || (runs_tests ds && List.exists (fun n -> not (List.mem n own)) (needs_text ds))
      | _ -> false) imports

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
