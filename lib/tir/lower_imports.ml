(** What a `use` / `import` / `alias` binds, for lowering.

    The typechecker binds an import's names in declaration order
    ([Typecheck.check_decl]'s [DUse] arm): a later import replaces an earlier
    one, a nested module's import replaces the one it inherits, the selector
    decides which members come in, a private member never does, an
    `@[stdlib_internal]` one only for the standard library, and the module's
    own fns are never rebound.  Lowering has to pick the same function for a
    bare name, so every import in the program goes through [bind] here, at the
    entry level, in a nested module and around an impl body alike.

    The members come from the declarations, not from the functions lowered so
    far: under the REPL JIT an imported stdlib module is lowered only once
    something names it. *)

module Ast = March_ast.Ast

type visibility = Public | Private | Stdlib_only

type member = {
  short  : string;   (** relative to the imported module: [f], [Sub.f] *)
  target : string;   (** the TIR name the fn is defined under *)
  vis    : visibility;
}

(** Module path with its trailing dot ([A.B.]) -> every fn and module-level
    `let` below it, in declaration order. *)
type index = (string, member list) Hashtbl.t

let fn_visibility (def : Ast.fn_def) =
  if def.fn_vis = Ast.Private then Private
  else if List.mem "stdlib_internal" def.fn_attrs
       && March_typecheck.Typecheck_builtins.span_is_stdlib def.fn_name.span
  then Stdlib_only
  else Public

let build_index (decls : Ast.decl list) : index =
  let acc : (string, member list ref) Hashtbl.t = Hashtbl.create 512 in
  let add ~in_library prefix (n : Ast.name) vis =
    let qualified = prefix ^ n.txt in
    (* An entry-file fn whose qualified name the stdlib also has is defined
       under its own name ([Lower_state._entry_builtin_shadows]), and so is
       a library module's fn named like an interface method. *)
    let target =
      if String.equal n.span.file !Lower_state._entry_file then
        Option.value ~default:qualified
          (Hashtbl.find_opt !Lower_state._entry_builtin_shadows qualified)
      else if in_library then
        Option.value ~default:qualified
          (Hashtbl.find_opt !Lower_state._library_shadows qualified)
      else qualified in
    let rec under i =
      match String.index_from_opt qualified i '.' with
      | None -> ()
      | Some dot ->
        let m = String.sub qualified 0 (dot + 1) in
        let short = String.sub qualified (dot + 1) (String.length qualified - dot - 1) in
        let cell = match Hashtbl.find_opt acc m with
          | Some c -> c
          | None -> let c = ref [] in Hashtbl.replace acc m c; c in
        cell := { short; target; vis } :: !cell;
        under (dot + 1)
    in
    under 0
  in
  (* [in_library]: below a top-level module of a file that is neither the
     entry nor the stdlib's, the one whose span picks the table its
     definitions are lowered with ([Lower_state.with_decl_builtin_shadows]). *)
  let rec walk ~in_library prefix decls =
    let add = add ~in_library in
    List.iter (fun d -> match d with
        | Ast.DFn (def, _) when prefix <> "" -> add prefix def.fn_name (fn_visibility def)
        | Ast.DLet (vis, { bind_pat = Ast.PatVar n; _ }, _) when prefix <> "" ->
          add prefix n (if vis = Ast.Private then Private else Public)
        | Ast.DMod (name, _, inner, sp) ->
          let in_library =
            if prefix <> "" then in_library
            else Hashtbl.length !Lower_state._library_shadows > 0
                 && sp.Ast.file <> !Lower_state._entry_file
                 && Lower_state.decl_is_library d in
          walk ~in_library (prefix ^ name.txt ^ ".") inner
        | _ -> ()) decls
  in
  walk ~in_library:false "" decls;
  (* `use Entry.f`: the entry's fns are top-level declarations here, not
     members of a [DMod]. *)
  List.iter (fun d -> match d with
      | Ast.DFn (def, _) ->
        (match !Lower_state._entry_module with
         | "" -> ()
         | entry ->
           let short = def.fn_name.txt in
           (match Hashtbl.find_opt Lower_state._entry_members (entry ^ "." ^ short) with
            | Some (target, false)
              when String.equal def.fn_name.span.file !Lower_state._entry_file ->
              let m = entry ^ "." in
              let cell = match Hashtbl.find_opt acc m with
                | Some c -> c
                | None -> let c = ref [] in Hashtbl.replace acc m c; c in
              cell := { short; target; vis = fn_visibility def } :: !cell
            | _ -> ()))
      | _ -> ()) decls;
  let index = Hashtbl.create (Hashtbl.length acc) in
  Hashtbl.iter (fun m cell -> Hashtbl.replace index m (List.rev !cell)) acc;
  index

let members (index : index) m = Option.value ~default:[] (Hashtbl.find_opt index m)

(** Whether [qualified] ([A.B.f]) is a member, whoever may name it. *)
let declares (index : index Lazy.t) : string -> bool =
  let names = lazy (
    let t = Hashtbl.create 4096 in
    Hashtbl.iter (fun m ms ->
        List.iter (fun x -> Hashtbl.replace t (m ^ x.short) ()) ms) (Lazy.force index);
    t) in
  fun qualified -> Hashtbl.mem (Lazy.force names) qualified

let path_string (path : Ast.name list) =
  String.concat "." (List.map (fun (n : Ast.name) -> n.txt) path)

(** The entry-module fns that some declaration of the program refers to
    through the entry's name: `Entry.f` left qualified by desugar, or an
    import or alias of the entry, which may bring in any of them.  The stdlib
    never names a user's module. *)
let qualified_entry_refs (m : Ast.module_) : string list =
  let prefix = m.mod_name.txt ^ "." in
  let n = String.length prefix in
  let entry_fns = List.filter_map (function
      | Ast.DFn (def, sp) when String.equal sp.Ast.file !Lower_state._entry_file ->
        Some def.fn_name.txt
      | _ -> None) m.mod_decls in
  let found : (string, unit) Hashtbl.t = Hashtbl.create 8 in
  let whole = ref false in
  let expr e =
    ignore (March_ast.Calls.exists_subexpr (function
        | Ast.EVar v when String.starts_with ~prefix v.txt ->
          Hashtbl.replace found (String.sub v.txt n (String.length v.txt - n)) ();
          false
        | _ -> false) e) in
  let path (p : Ast.name list) =
    if String.equal (path_string p) m.mod_name.txt then whole := true in
  let fn (def : Ast.fn_def) =
    List.iter (fun (c : Ast.fn_clause) ->
        List.iter (function Ast.FPDefault (_, e) -> expr e | _ -> ()) c.fc_params;
        expr c.fc_body; Option.iter expr c.fc_guard) def.fn_clauses in
  let rec decl (d : Ast.decl) = match d with
    | Ast.DFn (def, _) -> fn def
    | Ast.DLet (_, b, _) -> expr b.bind_expr
    | Ast.DUse (u, _) -> path u.use_path
    | Ast.DAlias (a, _) -> path a.alias_path
    | Ast.DMod (_, _, ds, _) | Ast.DDescribe (_, ds, _) -> List.iter decl ds
    | Ast.DImpl (i, _) -> List.iter (fun (_, def) -> fn def) i.impl_methods
    | Ast.DInterface (i, _) ->
      List.iter (fun (md : Ast.method_decl) -> Option.iter expr md.md_default)
        i.iface_methods
    | Ast.DActor (_, _, a, _) ->
      expr a.actor_init;
      Option.iter (fun (_, e) -> expr e) a.actor_migrate;
      Option.iter expr a.actor_invariant;
      Option.iter (fun (sc : Ast.supervise_config) ->
          List.iter (fun (sf : Ast.supervise_field) -> List.iter expr sf.sf_init_args)
            sc.sc_fields) a.actor_supervise;
      List.iter (fun (h : Ast.actor_handler) ->
          expr h.ah_body; Option.iter expr h.ah_ensures)
        (Option.to_list a.actor_on_stop @ a.actor_handlers)
    | Ast.DApp (a, _) ->
      expr a.app_body; Option.iter expr a.app_on_start; Option.iter expr a.app_on_stop
    | Ast.DTest (t, _) -> expr t.test_body
    | Ast.DSetup (e, _) | Ast.DSetupAll (e, _) -> expr e
    | Ast.DType _ | Ast.DAlwaysLinearType _ | Ast.DSig _ | Ast.DProtocol _
    | Ast.DTransitions _ | Ast.DExtern _ | Ast.DNeeds _ | Ast.DProofCap _
    | Ast.DOpts _ | Ast.DDeriving _ | Ast.DSatisfy _ -> ()
  in
  List.iter (fun d ->
      let file = March_typecheck.Typecheck_layer.decl_file d in
      if not (March_typecheck.Typecheck_builtins.file_is_stdlib file)
      || String.equal file !Lower_state._entry_file
      then decl d) m.mod_decls;
  if !whole then entry_fns else List.filter (Hashtbl.mem found) entry_fns

(** Fill [Lower_state._entry_members] for the program [m].  [others]: the
    declarations lowered beside it (the stdlib's, under the REPL JIT). *)
let note_entry_members ~(others : Ast.decl list) (m : Ast.module_) =
  Hashtbl.reset Lower_state._entry_members;
  Lower_state._entry_module := m.mod_name.txt;
  let same_name = List.concat_map (function
      | Ast.DMod (n, _, inner, _) when String.equal n.txt m.mod_name.txt ->
        Lower_decls.direct_def_names inner
      | _ -> []) (others @ m.mod_decls) in
  if m.mod_name.txt <> "" then
    List.iter (function
        | Ast.DFn (def, sp) when String.equal sp.Ast.file !Lower_state._entry_file ->
          let f = def.fn_name.txt in
          let target = Option.value ~default:f
              (Hashtbl.find_opt !Lower_state._entry_builtin_shadows f) in
          Hashtbl.replace Lower_state._entry_members (m.mod_name.txt ^ "." ^ f)
            (target, List.mem f same_name)
        | _ -> ()) m.mod_decls

(* A fn with default arguments is its `foo$n`s, and a selector names `foo`. *)
let selected (sel : Ast.use_selector) short =
  let short = match Tir_names.parse_default_arg short with Some (base, _) -> base | None -> short in
  let named ns = List.exists (fun (n : Ast.name) -> String.equal n.txt short) ns in
  match sel with
  | Ast.UseAll -> true
  | Ast.UseNames ns -> named ns
  | Ast.UseExcept ns -> not (named ns)
  | Ast.UseSingle -> false

(** [(short, target)] for each fn the `use` written at [at] brings in, from
    the module of that path below [under]. *)
let imported ?(under = "") (index : index) (ud : Ast.use_decl) (at : Ast.span) =
  List.filter_map (fun m ->
      let visible = match m.vis with
        | Public -> true
        | Private -> false
        | Stdlib_only -> March_typecheck.Typecheck_builtins.span_may_name_internal at in
      if visible && selected ud.use_sel m.short then Some (m.short, m.target) else None)
    (members index (under ^ path_string ud.use_path ^ "."))

(** One module level's import state while its declarations are walked. *)
type level = {
  env    : Lower_state.env;     (** [current_module_aliases] is this level's own table *)
  prefix : string;              (** [""] at the entry level, else [A.B.] *)
  own    : string list;         (** bare names this level defines *)
  global : bool;                (** also feed the program-global fallback tables *)
  mutable submodules : string list;  (** nested modules declared so far *)
}

(** The level of a nested module.  Its table starts as a copy of its
    parent's, minus the names the module defines: those shadow an inherited
    import for the module's own children too. *)
let nested_level ~global (parent : Lower_state.env) ~prefix ~own : level =
  let table = Hashtbl.copy parent.current_module_aliases in
  List.iter (Hashtbl.remove table) own;
  { env = { parent with current_module_aliases = table; mod_prefix = prefix };
    prefix; own; global; submodules = [] }

let drop_matching table keep_out =
  let doomed = Hashtbl.fold (fun k _ acc -> if keep_out k then k :: acc else acc) table [] in
  List.iter (Lower_state.drop_module_import table) doomed

(** A nested module declared at this level: [Sub.f] is its [f] from here on,
    whatever [Sub] an earlier import brought in. *)
let declare_submodule (l : level) (name : string) =
  l.submodules <- name :: l.submodules;
  let p = name ^ "." in
  drop_matching l.env.current_module_aliases (String.starts_with ~prefix:p)

let set_module_alias (l : level) short full_path =
  Lower_state.set_lexical_module_alias l.env short full_path;
  if l.global && not (Hashtbl.mem !Lower_state._module_aliases short) then
    Lower_state.set_module_alias short full_path

(** `alias A.B as S`: [S.member] means [A.B.member], whether or not [A.B] has
    been lowered yet. *)
let bind_alias (index : index) (l : level) (ad : Ast.alias_decl) =
  let full_path = path_string ad.alias_path in
  let short = ad.alias_name.txt in
  let table = l.env.current_module_aliases in
  (* An earlier `use M.*` may have bound [S.member] exactly, and exact entries
     are consulted first; the alias is the later binding. *)
  List.iter (fun m ->
      let k = short ^ "." ^ m.short in
      if Hashtbl.mem table k then Lower_state.drop_module_import table k)
    (members index (full_path ^ "."));
  set_module_alias l short full_path

(** `use` / `import`, written at [sp]. *)
let bind_use (index : index) (l : level) (ud : Ast.use_decl) (sp : Ast.span) =
  let path = path_string ud.use_path in
  match ud.use_sel with
  | Ast.UseSingle ->
    (* A dotted `use A.B` makes [B.member] mean [A.B.member] (the
       typechecker's [UseSingle] re-export); a single segment binds nothing. *)
    (match List.rev ud.use_path with
     | last :: _ :: _ -> set_module_alias l last.Ast.txt path
     | _ -> ())
  | Ast.UseAll | Ast.UseNames _ | Ast.UseExcept _ ->
    let bind (short, target) =
      if not (List.mem short l.own) then begin
        Lower_state.note_alias_candidate short target;
        if l.global && not (Hashtbl.mem !Lower_state._use_aliases short) then
          Lower_state.set_use_alias short target;
        Lower_state.set_module_import l.env.current_module_aliases short target
      end
    in
    List.iter bind (imported index ud sp);
    (* A module nested here, before the `use`, is the innermost one of its
       name, so its members win over a top-level module's. *)
    (match ud.use_path with
     | head :: _ when l.prefix <> "" && List.mem head.Ast.txt l.submodules ->
       List.iter bind (imported ~under:l.prefix index ud sp)
     | _ -> ())
