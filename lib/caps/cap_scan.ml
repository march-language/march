(** What a source file says about capabilities, read from its syntax alone: the
    `needs`, `always_linear`, `transitions` and `proof cap` declarations, and who
    calls whom, for `forge cap query` and `forge cap coverage`.  `march cap-scan`
    prints it for the forge written in March (forge/march/cmd_cap.march), and
    forge's own fallback (forge/lib/cmd_cap.ml) calls it directly. *)

module Ast = March_ast.Ast

let parse_module path : (string * Ast.decl list, string) result =
  try
    let ic  = open_in path in
    let src = really_input_string ic (in_channel_length ic) in
    close_in ic;
    let lexbuf = Lexing.from_string src in
    lexbuf.Lexing.lex_curr_p <-
      { lexbuf.Lexing.lex_curr_p with Lexing.pos_fname = path };
    let m = March_parser.Parse.module_of_lexbuf lexbuf in
    Ok (m.Ast.mod_name.Ast.txt, m.Ast.mod_decls)
  with
  | Sys_error msg -> Error msg
  | exn -> Error (Printexc.to_string exn)

(* ── Calls ────────────────────────────────────────────────────────────── *)

(** The name `A.B.f` an expression spells, if it is one. A module name parses as a
    constructor without arguments. *)
let rec dotted_name (e : Ast.expr) : string option =
  match e with
  | Ast.EVar n | Ast.ECon (n, [], _) -> Some n.Ast.txt
  | Ast.EField (m, f, _) -> Option.map (fun m -> m ^ "." ^ f.Ast.txt) (dotted_name m)
  | _ -> None

(** Collect direct function-call names from an expression. *)
let rec calls_in_expr acc (e : Ast.expr) =
  let acc = match e with
    | Ast.EApp (f, _, _) -> Option.to_list (dotted_name f) @ acc
    | _ -> acc
  in
  match e with
  | Ast.EApp (f, args, _)      -> List.fold_left calls_in_expr (calls_in_expr acc f) args
  | Ast.ELet (b, _)            -> calls_in_expr acc b.Ast.bind_expr
  | Ast.EBlock (es, _)         -> List.fold_left calls_in_expr acc es
  | Ast.EMatch (s, brs, _)     ->
    let acc = calls_in_expr acc s in
    List.fold_left (fun a br -> calls_in_expr a br.Ast.branch_body) acc brs
  | Ast.EIf (c, t, f, _)       ->
    calls_in_expr (calls_in_expr (calls_in_expr acc c) t) f
  | Ast.EPipe (x, y, _)
  | Ast.ESend (x, y, _)        -> calls_in_expr (calls_in_expr acc x) y
  | Ast.ETuple (es, _)
  | Ast.EAtom (_, es, _)
  | Ast.ECon (_, es, _)        -> List.fold_left calls_in_expr acc es
  | Ast.ERecord (fs, _)        -> List.fold_left (fun a (_, e) -> calls_in_expr a e) acc fs
  | Ast.ERecordUpdate (e, fs, _) ->
    List.fold_left (fun a (_, e) -> calls_in_expr a e) (calls_in_expr acc e) fs
  | Ast.EField (e, _, _) | Ast.EAnnot (e, _, _)
  | Ast.ESpawn (e, _)   | Ast.EAssert (e, _)   -> calls_in_expr acc e
  | Ast.ELam (_, b, _)  | Ast.ELetFn (_, _, _, b, _) -> calls_in_expr acc b
  | _ -> acc

let fn_body_calls (fn : Ast.fn_def) : string list =
  List.concat_map (fun (cl : Ast.fn_clause) -> calls_in_expr [] cl.Ast.fc_body)
    fn.Ast.fn_clauses

(** What a name used inside the module [prefix] ("A.B") can mean: the name
    itself, a member of B in A, of A, or of a module in [imports] (`use M.*`), or
    with its first part spelled out ([short]: `use Long.Name`, `alias`). Names
    that turn out to be no function are ignored by the walk over the calls. *)
let meanings ~prefix ~imports ~short name =
  let spelled_out =
    match String.index_opt name '.' with
    | None -> []
    | Some i ->
      let rest = String.sub name i (String.length name - i) in
      List.filter_map (fun (s, long) -> if s = String.sub name 0 i then Some (long ^ rest) else None) short in
  let rec enclosing p =
    if p = "" then []
    else (p ^ "." ^ name) :: enclosing (match String.rindex_opt p '.' with Some i -> String.sub p 0 i | None -> "")
  in
  (name :: enclosing prefix) @ List.map (fun m -> m ^ "." ^ name) imports @ spelled_out

(* ── A file ───────────────────────────────────────────────────────────── *)

type entry =
  | Needs of string                        (** a capability, without its scope *)
  | Always_linear of string
  | Transitions of string                  (** the handle; its [Step]s follow *)
  | Step of { resource : string; from : string; to_ : string; via : string }
  | Proof_cap of string
  | Fn of { name : string; calls : string list }    (** its full name, and what each name it calls can mean *)
  | Test of { name : string; calls : string list }

(** The declarations of a module and of the modules inside it, in order. *)
let entries ~(name : string) (decls : Ast.decl list) : entry list =
  let dotted path = String.concat "." (List.map (fun (n : Ast.name) -> n.txt) path) in
  let last path = (List.nth path (List.length path - 1)).Ast.txt in
  let imported =
    List.filter_map (function Ast.DUse ({ use_sel = UseSingle; _ }, _) -> None
                            | Ast.DUse ({ use_path; _ }, _) -> Some (dotted use_path) | _ -> None) in
  let shortened =
    List.filter_map (function Ast.DUse ({ use_path = _ :: _ as p; use_sel = UseSingle }, _) -> Some (last p, dotted p)
                            | Ast.DAlias (a, _) -> Some (a.Ast.alias_name.txt, dotted a.alias_path) | _ -> None) in
  let rec walk ~prefix ~imports ~short decls =
    let imports = imported decls @ imports and short = shortened decls @ short in
    let resolved calls = List.sort_uniq String.compare (List.concat_map (meanings ~prefix ~imports ~short) calls) in
    List.concat_map (function
        | Ast.DNeeds (paths, _) -> List.map (fun (path, _scope) -> Needs (dotted path)) paths
        | Ast.DAlwaysLinearType (_, _, n, _, _, _) -> [ Always_linear n.Ast.txt ]
        | Ast.DTransitions (n, arms, _) ->
          Transitions n.Ast.txt
          :: List.map (fun (a : Ast.transition) ->
              Step { resource = a.tr_resource.txt; from = a.tr_from.txt; to_ = a.tr_to.txt; via = a.tr_via.txt }) arms
        | Ast.DProofCap (n, _, _) -> [ Proof_cap n.Ast.txt ]
        | Ast.DFn (fn, _) -> [ Fn { name = prefix ^ "." ^ fn.Ast.fn_name.Ast.txt; calls = resolved (fn_body_calls fn) } ]
        | Ast.DTest (td, _) -> [ Test { name = td.Ast.test_name; calls = resolved (calls_in_expr [] td.Ast.test_body) } ]
        | Ast.DMod (n, _, inner, _) -> walk ~prefix:(prefix ^ "." ^ n.Ast.txt) ~imports ~short inner
        | Ast.DDescribe (_, inner, _) -> walk ~prefix ~imports ~short inner
        | _ -> [])
      decls
  in
  walk ~prefix:name ~imports:[] ~short:[] decls

let scan path : (entry list, string) result =
  Result.map (fun (name, decls) -> entries ~name decls) (parse_module path)

(* ── `march cap-scan` ─────────────────────────────────────────────────── *)

let magic = "march-cap-scan 1"

(* A line of fields, escaped as `march facts` does it. *)
let line fields =
  let escaped f =
    let b = Buffer.create (String.length f) in
    String.iter (function
        | '\t' -> Buffer.add_string b "\\t"
        | '\n' -> Buffer.add_string b "\\n"
        | '\\' -> Buffer.add_string b "\\\\"
        | c -> Buffer.add_char b c) f;
    Buffer.contents b in
  String.concat "\t" (List.map escaped fields) ^ "\n"

let fields = function
  | Needs c -> [ "needs"; c ]
  | Always_linear n -> [ "always_linear"; n ]
  | Transitions n -> [ "transitions"; n ]
  | Step { resource; from; to_; via } -> [ "step"; resource; from; to_; via ]
  | Proof_cap n -> [ "proof_cap"; n ]
  | Fn { name; calls } -> "fn" :: name :: calls
  | Test { name; calls } -> "test" :: name :: calls

(** The files, one after another: `file PATH` and a line for each entry, or
    `error PATH MESSAGE` for a file that does not parse. *)
let text (files : string list) : string =
  let one path =
    match scan path with
    | Error msg -> line [ "error"; path; msg ]
    | Ok es -> line [ "file"; path ] ^ String.concat "" (List.map (fun e -> line (fields e)) es) in
  magic ^ "\n" ^ String.concat "" (List.map one files)
