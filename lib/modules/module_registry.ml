(** Module export registry — maps module names to their exported bindings.
    Populated by loading stdlib .march files and by processing DMod declarations.
    Queried by typecheck, eval, and TIR lower when resolving qualified names. *)

open March_ast.Ast

type export_kind =
  | ExFn
  | ExType of int
  | ExRecord of int * (string * ty) list  (** arity, [(field_name, field_ty)] *)
  | ExCtor of string * int
  | ExValue
  | ExInterface of interface_def

type export_entry = {
  ex_name : string;
  ex_kind : export_kind;
  ex_public : bool;
  ex_fn : fn_def option;
  (** For an [ExFn] read from source: its definition, so the typechecker can
      give a call the function's annotated signature
      ([Typecheck_env.load_module_into_env]).  [None] for every other kind. *)
}

type module_exports = {
  me_name : string;
  me_entries : export_entry list;
}

(* ---- Global state ---- *)

(** The registry: module name → exports. *)
let registry : (string, module_exports) Hashtbl.t = Hashtbl.create 32

(** Modules currently being loaded (circular dependency sentinel). *)
let loading : (string, unit) Hashtbl.t = Hashtbl.create 4

(** Stdlib directory path, set by the compiler entry point. *)
let _stdlib_dir : string option ref = ref None

(** Lazily-built index of declared module name -> file path for every
    `.march` file directly inside the stdlib directory, keyed by the name
    after `mod ` on that file's first top-level module declaration (see the
    "one mod per file" convention).  Fallback for module names whose
    CamelCase->snake_case filename guess ([module_name_to_filename]) doesn't
    match the real file — e.g. all-caps acronym module names like `RRB`
    (declared in `rrb_vec.march`), which the guess mangles to `r_r_b.march`. *)
let _stdlib_index : (string, string) Hashtbl.t option ref = ref None
let _stdlib_module_names : (string * string list) option ref = ref None

(* ---- Public API ---- *)

let register name exports =
  Hashtbl.replace registry name exports

let lookup name =
  Hashtbl.find_opt registry name

let is_known_module name =
  Hashtbl.mem registry name || Hashtbl.mem loading name

let set_stdlib_dir dir =
  _stdlib_dir := Some dir

let reset () =
  Hashtbl.clear registry;
  Hashtbl.clear loading;
  _stdlib_dir := None;
  _stdlib_index := None;
  _stdlib_module_names := None

(* ---- Stdlib file discovery ---- *)

(** Convert CamelCase module name to snake_case .march filename.
    E.g. "HttpClient" → "http_client.march" *)
let module_name_to_filename name =
  let buf = Buffer.create (String.length name + 8) in
  String.iteri (fun i c ->
    if i > 0 && c >= 'A' && c <= 'Z' then begin
      Buffer.add_char buf '_';
      Buffer.add_char buf (Char.lowercase_ascii c)
    end else
      Buffer.add_char buf (Char.lowercase_ascii c)
  ) name;
  Buffer.add_string buf ".march";
  Buffer.contents buf

let read_file path =
  let ic = open_in_bin path in
  let n = in_channel_length ic in
  let b = Bytes.create n in
  really_input ic b 0 n;
  close_in ic;
  Bytes.to_string b

(** A real stdlib directory always contains [prelude.march] (every
    [stdlib_file_list] in bin/main.ml starts with it). Gating on that,
    rather than just "a directory named stdlib exists", avoids a false
    match on an unrelated same-named directory — e.g. `test/stdlib/`
    holds the stdlib test suite's `test_*.march` fixtures, not the real
    stdlib, and `Sys.file_exists "stdlib"` alone can't tell them apart
    when the compiler is invoked with CWD = `test/`. *)
let looks_like_stdlib_dir d =
  Sys.file_exists d && Sys.is_directory d
  && Sys.file_exists (Filename.concat d "prelude.march")

(* MARCH_STDLIB comes first, exactly as in [Toolchain.find_stdlib_dir].
   Without it the two resolvers disagreed whenever the override was the only
   way to find the stdlib -- `march` invoked through a PATH symlink, whose
   [Sys.executable_name] is the link's directory (forge's hermetic test
   toolchain does exactly this).  The eager stdlib then loaded from the
   override while this registry found none, and a scaffolded app failed to
   build with a repr-disagreement error on a stdlib module it never called
   (specs/progress/2026-09-18-module-registry-honours-march-stdlib.md). *)
let find_stdlib_dir () =
  match !_stdlib_dir with
  | Some d -> Some d
  | None ->
    match Sys.getenv_opt "MARCH_STDLIB" with
    | Some p when looks_like_stdlib_dir p -> Some p
    | _ ->
    let candidates = [
      (* Exe-relative candidates first — unambiguous regardless of CWD. *)
      Filename.concat (Filename.dirname Sys.executable_name) "../stdlib";
      Filename.concat (Filename.dirname Sys.executable_name) "../../stdlib";
      Filename.concat (Filename.dirname Sys.executable_name) "../../../stdlib";
      (* CWD-relative fallback last — works when invoked from the repo root. *)
      "stdlib";
    ] in
    List.find_opt looks_like_stdlib_dir candidates

(** Scan the first top-level `mod <Name> do` declaration out of a `.march`
    source string, without a full parse — just enough to index the file by
    its real declared module name. *)
let top_level_mod_name_of_source src =
  let lines = String.split_on_char '\n' src in
  List.find_map (fun line ->
    let line = String.trim line in
    let prefix = "mod " in
    if String.length line > String.length prefix
       && String.sub line 0 (String.length prefix) = prefix then
      let rest = String.sub line (String.length prefix)
          (String.length line - String.length prefix) in
      match String.index_opt rest ' ' with
      | Some i -> Some (String.sub rest 0 i)
      | None -> None
    else None
  ) lines

(** Build (once, cached) an index of every `.march` file directly inside
    [dir], keyed by its real declared module name (see
    [top_level_mod_name_of_source]) — a fallback for module names whose
    naming-convention filename guess doesn't exist (e.g. acronym names). *)
let build_stdlib_index dir =
  let tbl = Hashtbl.create 128 in
  (try
     Array.iter (fun name ->
       if Filename.check_suffix name ".march" then
         let path = Filename.concat dir name in
         try
           match top_level_mod_name_of_source (read_file path) with
           | Some mname -> if not (Hashtbl.mem tbl mname) then Hashtbl.add tbl mname path
           | None -> ()
         with Sys_error _ -> ()
     ) (Sys.readdir dir)
   with Sys_error _ -> ());
  tbl

let stdlib_index dir =
  match !_stdlib_index with
  | Some t -> t
  | None ->
    let t = build_stdlib_index dir in
    _stdlib_index := Some t;
    t

let declared_module_of_file path =
  try top_level_mod_name_of_source (read_file path) with Sys_error _ -> None

let stdlib_module_names () =
  match find_stdlib_dir (), !_stdlib_module_names with
  | None, _ -> []
  | Some dir, Some (d, names) when d = dir -> names
  | Some dir, _ ->
    let entries = try Sys.readdir dir with Sys_error _ -> [||] in
    Array.sort compare entries;
    let name entry =
      if not (Filename.check_suffix entry ".march") then None
      else match declared_module_of_file (Filename.concat dir entry) with
        | Some _ as m -> m
        | None ->
          let parts = String.split_on_char '_' (Filename.chop_suffix entry ".march") in
          Some (String.concat "" (List.map String.capitalize_ascii parts))
    in
    let names = List.filter_map name (Array.to_list entries) in
    _stdlib_module_names := Some (dir, names);
    names

let find_stdlib_file mod_name =
  match find_stdlib_dir () with
  | None -> None
  | Some dir ->
    let fname = module_name_to_filename mod_name in
    let path = Filename.concat dir fname in
    (* The filename guess only counts when that file really declares
       [mod_name]: `Bigint` guesses `bigint.march`, which declares `BigInt`,
       and accepting it registered BigInt's exports under the misspelled
       name — the typechecker passed `Bigint.from_int`, compiled code ran
       it, and the interpreter died "unbound variable: Bigint.from_int". *)
    if Sys.file_exists path && declared_module_of_file path = Some mod_name
    then Some path
    else Hashtbl.find_opt (stdlib_index dir) mod_name

(* ---- Qualifying an exported record's field types ---- *)

(** The names of the types [decls] declares at its own level (not in nested
    modules). *)
let declared_type_names (decls : decl list) : string list =
  List.filter_map (function
    | DType (_, tname, _, _, _) | DAlwaysLinearType (_, _, tname, _, _, _) ->
      Some tname.txt
    | _ -> None) decls

(** Rewrite every BARE reference in [ty] to one of [siblings] (types the
    defining module declares) as [mod_name.Name].

    A record's field types are stored as surface syntax and expanded wherever
    the record is used, so an exported record's `table : Table` was resolved in
    the REFERRING module's scope: a referrer with its own `type Table` got its
    own type substituted into the field (#1199).  Qualifying the reference
    when the record is exported pins it to the defining module's type. *)
let qualify_sibling_types ~(mod_name : string) ~(siblings : string list)
    (ty : ty) : ty =
  let rec go = function
    | TyCon (n, args) ->
      let n' =
        if not (String.contains n.txt '.') && List.mem n.txt siblings
        then { n with txt = mod_name ^ "." ^ n.txt } else n in
      TyCon (n', List.map go args)
    | TyVar _ as t -> t
    | TyArrow (a, b) -> TyArrow (go a, go b)
    | TyTuple ts -> TyTuple (List.map go ts)
    | TyRecord flds -> TyRecord (List.map (fun (n, t) -> (n, go t)) flds)
    | TyLinear (l, t) -> TyLinear (l, go t)
    | TyScoped t -> TyScoped (go t)
    | TyNeeds (t, es) -> TyNeeds (go t, es)
    | (TyNat _ | TyChan _) as t -> t
    | TyNatOp (op, a, b) -> TyNatOp (op, go a, go b)
    | TyRefine (t, b, e) -> TyRefine (go t, b, e)
  in
  if siblings = [] then ty else go ty

(* ---- Extracting exports from parsed declarations ---- *)

(** Extract public exports from a list of declarations (the body of a module). *)
let extract_exports (mod_name : string) (decls : decl list) : module_exports =
  let siblings = declared_type_names decls in
  let entries = List.concat_map (fun decl ->
    match decl with
    | DFn (fdef, _) ->
      let vis = fdef.fn_vis in
      [{ ex_name = fdef.fn_name.txt;
         ex_kind = ExFn;
         ex_public = vis = Public; ex_fn = Some fdef }]
    | DLet (vis, bind, _) ->
      let name = match bind.bind_pat with
        | PatVar n -> n.txt
        | _ -> "_"
      in
      [{ ex_name = name; ex_kind = ExValue; ex_public = vis = Public; ex_fn = None }]
    | DTransitions _ -> []
    | DType (vis, tname, tparams, tdef, _)
    | DAlwaysLinearType (_, vis, tname, tparams, tdef, _) ->
      let arity = List.length tparams in
      let type_entry = match tdef with
        | TDRecord fields ->
          let field_pairs = List.map (fun (f : field) ->
              (f.fld_name.txt, qualify_sibling_types ~mod_name ~siblings f.fld_ty)) fields in
          { ex_name = tname.txt; ex_kind = ExRecord (arity, field_pairs);
            ex_public = vis = Public; ex_fn = None }
        | _ ->
          { ex_name = tname.txt; ex_kind = ExType arity; ex_public = vis = Public; ex_fn = None }
      in
      (* A `ptype`'s and an `opaque type`'s constructors (the parser marks each
         variant Private) are listed, for the [private_constructor] error, but
         never cross the module boundary ([Typecheck_env.load_module_into_env]):
         `Mod.Ctor(...)` from outside would build or open a value the module
         keeps invariants on, with argument types this bridge cannot even check
         (it carries only the arity).  That is how `Udp.UdpSocket(5)` forged a
         socket from an integer (ocap phase 2).  A `ptype`'s used to cross
         (specs/progress/2026-12-22-stdlib-ptype-constructors-usable-everywhere.md).
         Five stdlib `ptype`s still let theirs cross, qualified: the parser
         leaves those variants Public ([ptype_with_api_ctors], parser.mly). *)
      let ctor_entries = match tdef with
        | TDVariant ctors ->
          List.map (fun (v : variant) ->
            { ex_name = v.var_name.txt;
              ex_kind = ExCtor (tname.txt, List.length v.var_args);
              ex_public = v.var_vis = Public; ex_fn = None }) ctors
        | _ -> []
      in
      type_entry :: ctor_entries
    | DInterface (idef, _) ->
      [{ ex_name = idef.iface_name.txt;
         ex_kind = ExInterface idef;
         ex_public = true; ex_fn = None }]
    | _ -> []
  ) decls in
  { me_name = mod_name; me_entries = entries }

(* ---- Loading and parsing ---- *)

let parse_file path src =
  let lexbuf = Lexing.from_string src in
  lexbuf.Lexing.lex_curr_p <-
    { lexbuf.Lexing.lex_curr_p with Lexing.pos_fname = path };
  try
    Ok (March_parser.Parse.module_of_lexbuf lexbuf)
  with _ -> Error (Printf.sprintf "Failed to parse %s" path)

let ensure_loaded mod_name =
  match Hashtbl.find_opt registry mod_name with
  | Some exports -> Some exports
  | None ->
    if Hashtbl.mem loading mod_name then
      (* Circular dependency — return empty placeholder *)
      Some { me_name = mod_name; me_entries = [] }
    else
      match find_stdlib_file mod_name with
      | None -> None
      | Some path ->
        Hashtbl.add loading mod_name ();
        let result =
          try
            let src = read_file path in
            match parse_file path src with
            | Error _ ->
              Hashtbl.remove loading mod_name;
              None
            | Ok ast ->
              let ast = March_desugar.Desugar.desugar_module ast in
              let exports = extract_exports mod_name ast.mod_decls in
              Hashtbl.remove loading mod_name;
              register mod_name exports;
              Some exports
          with _ ->
            Hashtbl.remove loading mod_name;
            None
        in
        result
