(** March search index — Hoogle-style search for March functions and types.

    Supports three query modes:
    - Name search: fuzzy + substring matching using Levenshtein distance
    - Type signature search: string-based component matching
    - Doc keyword search: full-text keyword search over doc strings

    The index is built from parsed AST declarations and cached as JSON at
    [.march/search-index.json]. *)

module Ast = March_ast.Ast
module TC  = March_typecheck.Typecheck

(* ------------------------------------------------------------------ *)
(* Types                                                               *)
(* ------------------------------------------------------------------ *)

type kind = Fn | Type_ | Constructor | Lemma

type entry = {
  name        : string;
  module_name : string;
  kind        : kind;
  signature   : string;
  doc         : string option;
  file        : string;
  line        : int;
  params      : (string * string) list;
  return_type : string option;
  law         : (string * string list) option;
    (** A [Lemma]'s theorem as written and the functions it calls. *)
}

type ref_entry = {
  callee : string;   (* qualified name of the referenced declaration *)
  caller : string;   (* qualified name of the enclosing declaration *)
  kind   : string;   (* "call" | "ctor" | "type" *)
  file   : string;
  line   : int;
}

type index = {
  entries      : entry list;
  references   : (string, ref_entry list) Hashtbl.t;
  version      : int;
  generated_at : string;
}

(** The [index.version] a freshly-[build_index]'d index carries. Bumped
    whenever the on-disk cache's shape OR CONTENT SEMANTICS changes in a way
    an old cache can't satisfy — a cache reader (see [forge/lib/cmd_search.ml]'s
    [load_or_build_index]) MUST compare a loaded index's [version] against
    this constant and treat a mismatch as a cache miss (rebuild), or a stale
    pre-existing cache from before the bump silently keeps serving without
    the new data forever.

    Bumped to 3 for the structural [--type] rewrite: the JSON *schema* (the
    [references] table added at version 2) didn't change again, but the
    *content* of stored strings did — every AST-fallback entry (constructors,
    plus any fn whose span misses [type_map]) now stores canonicalized
    [a]/[b]/[c] type-variable names instead of author-written ones. A
    version-2 cache built by a pre-rewrite binary still loads (same shape)
    but its strings don't match structural queries, so `--type` silently
    returns "no results found" (exit 0) forever until `--rebuild` is passed
    by hand. Don't repeat the mistake of reasoning "schema is unchanged, no
    bump needed" — a content-format change is just as cache-poisoning as a
    schema change and must bump this constant too.

    Bumped to 4 for lemmas: an `@[lemma]` is a [Lemma] entry carrying its
    theorem ([law]), so `--law` and a name search can find it. *)
let current_index_version = 4

let ref_kind_to_string = function
  | `Call    -> "call"
  | `Ctor    -> "ctor"
  | `TypeRef -> "type"

(** Group a flat list of ref_entry into the callee-keyed table [index.references] expects. *)
let references_of_list (refs : ref_entry list) : (string, ref_entry list) Hashtbl.t =
  let tbl : (string, ref_entry list) Hashtbl.t = Hashtbl.create 64 in
  List.iter (fun (r : ref_entry) ->
      let existing = Option.value ~default:[] (Hashtbl.find_opt tbl r.callee) in
      Hashtbl.replace tbl r.callee (r :: existing)
    ) refs;
  tbl

let callers_of (idx : index) (callee : string) : ref_entry list =
  Option.value ~default:[] (Hashtbl.find_opt idx.references callee)

(* ------------------------------------------------------------------ *)
(* Levenshtein distance                                                *)
(* ------------------------------------------------------------------ *)

let levenshtein s t =
  let n = String.length s and m = String.length t in
  if n = 0 then m
  else if m = 0 then n
  else begin
    let d = Array.make_matrix (n + 1) (m + 1) 0 in
    for i = 0 to n do d.(i).(0) <- i done;
    for j = 0 to m do d.(0).(j) <- j done;
    for i = 1 to n do
      for j = 1 to m do
        let cost = if s.[i-1] = t.[j-1] then 0 else 1 in
        d.(i).(j) <-
          min (min (d.(i-1).(j) + 1) (d.(i).(j-1) + 1))
              (d.(i-1).(j-1) + cost)
      done
    done;
    d.(n).(m)
  end

(* ------------------------------------------------------------------ *)
(* AST surface-type pretty printer                                     *)
(* ------------------------------------------------------------------ *)

(** Create a printer that assigns clean variable names (a, b, c, …) in order
    of first appearance among an AST type's surface `TyVar` names, shared
    across multiple calls — so all parts of one signature (e.g. a function's
    params and its return type, or a variant's args listed twice) use the
    same name mapping. Mirrors [make_ty_printer] below, but keyed by the
    author-written variable text rather than a unification-engine id. *)
let make_ast_ty_printer () : Ast.ty -> string =
  let tbl  : (string, string) Hashtbl.t = Hashtbl.create 8 in
  let next = ref 0 in
  let varname txt =
    match Hashtbl.find_opt tbl txt with
    | Some n -> n
    | None ->
      let n = if !next < 26 then String.make 1 (Char.chr (97 + !next))
              else "t" ^ string_of_int (!next - 25) in
      incr next; Hashtbl.add tbl txt n; n
  in
  let rec go = function
    | Ast.TyCon ({txt; _}, []) -> txt
    | Ast.TyCon ({txt; _}, args) ->
      txt ^ "(" ^ String.concat ", " (List.map go args) ^ ")"
    | Ast.TyVar {txt; _} -> varname txt
    | Ast.TyArrow (a, b) ->
      let a_str = match a with
        | Ast.TyArrow _ -> "(" ^ go a ^ ")"
        | _ -> go a
      in
      a_str ^ " -> " ^ go b
    | Ast.TyTuple ts ->
      "(" ^ String.concat ", " (List.map go ts) ^ ")"
    | Ast.TyRecord fields ->
      "{ " ^
      String.concat ", "
        (List.map (fun ({Ast.txt; _}, t) -> txt ^ ": " ^ go t) fields)
      ^ " }"
    | Ast.TyLinear (_, t) | Ast.TyScoped t | Ast.TyNeeds (t, _) -> go t
    | Ast.TyNat n -> string_of_int n
    | Ast.TyNatOp _ -> "_"
    | Ast.TyChan _ -> "Chan"
    | Ast.TyRefine (base, _, _) -> go base
  in
  go

(** Standalone entry point: renders one type with a fresh (single-call)
    name table. Call sites that print several parts of the SAME signature
    must instead share one [make_ast_ty_printer ()] closure — see
    [collect_entries] below. *)
let pp_ast_ty (ty : Ast.ty) : string = make_ast_ty_printer () ty

(* ------------------------------------------------------------------ *)
(* Canonical type printer (clean a/b/c variable names)                *)
(* ------------------------------------------------------------------ *)

(** Create a printer that assigns clean variable names (a, b, c, …) in order
    of first appearance, shared across multiple calls — so all parts of one
    function signature use the same name mapping. *)
let make_ty_printer () : TC.ty -> string =
  let tbl  : (int, string) Hashtbl.t = Hashtbl.create 8 in
  let next = ref 0 in
  let varname id =
    match Hashtbl.find_opt tbl id with
    | Some n -> n
    | None ->
      let n = if !next < 26 then String.make 1 (Char.chr (97 + !next))
              else "t" ^ string_of_int (!next - 25) in
      incr next; Hashtbl.add tbl id n; n
  in
  let rec go ty =
    match TC.repr ty with
    | TC.TVar r ->
      (match !r with
       | TC.Unbound (id, _) -> varname id
       | TC.Link t          -> go t)
    | TC.TCon (name, [])   -> name
    | TC.TCon (name, args) ->
      name ^ "(" ^ String.concat ", " (List.map go args) ^ ")"
    | TC.TArrow (a, b) ->
      let a_str = match TC.repr a with
        | TC.TArrow _ -> "(" ^ go a ^ ")"
        | _           -> go a
      in
      a_str ^ " -> " ^ go b
    | TC.TTuple []  -> "()"
    | TC.TTuple ts  -> "(" ^ String.concat ", " (List.map go ts) ^ ")"
    | TC.TRecord flds ->
      "{ " ^ String.concat ", " (List.map (fun (n, t) -> n ^ ": " ^ go t) flds) ^ " }"
    | TC.TLin (_, t)        -> go t
    | TC.TRefine (base, _,_)-> go base
    | TC.TError             -> "<error>"
    | _                     -> TC.pp_ty ty
  in
  go

let pp_ty_canonical (ty : TC.ty) : string = make_ty_printer () ty

(* ------------------------------------------------------------------ *)
(* Index building from AST declarations                                *)
(* ------------------------------------------------------------------ *)

(** [pp] must be shared with whoever prints this function's return type
    (see the [Ast.DFn] case in [collect_entries]), so a type variable that
    appears in both a parameter and the return type gets the same letter. *)
let extract_fn_params (pp : Ast.ty -> string) (fn : Ast.fn_def) : (string * string) list =
  match fn.fn_clauses with
  | [] -> []
  | clause :: _ ->
    List.map (function
      | Ast.FPNamed p ->
        (p.param_name.txt,
         match p.param_ty with Some t -> pp t | None -> "_")
      | Ast.FPDefault (p, _) ->
        (p.param_name.txt,
         match p.param_ty with Some t -> pp t | None -> "_")
      | Ast.FPPat (Ast.PatVar n) -> (n.txt, "_")
      | Ast.FPPat _ -> ("_", "_")
    ) clause.fc_params

(** Split a curried arrow type into [n] parameter types + a return type. *)
let rec split_arrows n ty =
  let ty = TC.repr ty in
  if n = 0 then ([], ty)
  else match ty with
  | TC.TArrow (a, b) ->
    let (rest, ret) = split_arrows (n - 1) b in
    (TC.repr a :: rest, ret)
  | _ -> ([], ty)

(** Resolve inferred param types + return type from the type_map.
    Falls back to AST-annotated strings when the span isn't in the map. *)
let rec has_error ty =
  match TC.repr ty with
  | TC.TError         -> true
  | TC.TCon (_, args) -> List.exists has_error args
  | TC.TArrow (a, b)  -> has_error a || has_error b
  | TC.TTuple ts      -> List.exists has_error ts
  | TC.TRecord flds   -> List.exists (fun (_, t) -> has_error t) flds
  | TC.TLin (_, t)    -> has_error t
  | _                 -> false

let resolve_fn_types type_map (fn : Ast.fn_def) (ast_params : (string * string) list) ast_ret =
  match Hashtbl.find_opt type_map fn.fn_name.span with
  | None -> (ast_params, ast_ret)
  | Some fn_ty when has_error fn_ty -> (ast_params, ast_ret)
  | Some fn_ty ->
    let n = List.length ast_params in
    let (param_tys, ret_ty) = split_arrows n fn_ty in
    (* One shared printer so variable names are consistent across params and return. *)
    let pp = make_ty_printer () in
    let params = List.mapi (fun i (name, ast_ty) ->
      let ty = match List.nth_opt param_tys i with
        | Some t -> pp t
        | None   -> ast_ty
      in
      (name, ty)
    ) ast_params in
    let ret = Some (pp ret_ty) in
    (params, ret)

let make_fn_signature ~module_name (fn : Ast.fn_def) (params : (string * string) list) (ret : string option) =
  let prefix = if module_name = "" then "" else module_name ^ "." in
  let param_sig =
    String.concat ", " (List.map (fun (n, t) -> n ^ ": " ^ t) params)
  in
  prefix ^ fn.fn_name.txt ^
  "(" ^ param_sig ^ ")" ^
  (match ret with Some r -> " -> " ^ r | None -> "")

(* Source texts already read, for lemma theorems (one read per file). *)
let source_texts : (string, string) Hashtbl.t = Hashtbl.create 16

let source_text file =
  match Hashtbl.find_opt source_texts file with
  | Some t -> t
  | None ->
    let t = try In_channel.with_open_bin file In_channel.input_all with Sys_error _ -> "" in
    Hashtbl.replace source_texts file t;
    t

(* An `@[lemma]`'s theorem as written and the functions it calls. *)
let law_of ~file (fn : Ast.fn_def) : (string * string list) option =
  if not (List.mem "lemma" fn.fn_attrs) then None
  else
    match March_ast.Lemma_source.parts (source_text file) fn with
    | Some (_, theorem) -> Some (theorem, March_ast.Lemma_source.calls theorem)
    | None -> None

let rec collect_entries ~module_name ~file ~type_map acc (decl : Ast.decl) =
  match decl with
  | Ast.DFn (fn, span) ->
    (* One shared table so an AST-fallback variable name (e.g. the `a` in
       `xs: List(a)`) matches the same letter if it recurs in the return
       type — mirrors the TC-side sharing in [resolve_fn_types] below. *)
    let ast_pp = make_ast_ty_printer () in
    let ast_params = extract_fn_params ast_pp fn in
    let ast_ret = Option.map ast_pp fn.fn_ret_ty in
    let (params, ret) = resolve_fn_types type_map fn ast_params ast_ret in
    let signature = make_fn_signature ~module_name fn params ret in
    let law = law_of ~file fn in
    let entry = {
      name        = fn.fn_name.txt;
      module_name;
      kind        = (if law = None then Fn else Lemma);
      signature;
      doc         = fn.fn_doc;
      file;
      line        = span.Ast.start_line;
      params;
      return_type = ret;
      law;
    } in
    entry :: acc

  | Ast.DTransitions _ -> []
  | Ast.DType (_, name, _, typedef, span)
  | Ast.DAlwaysLinearType (_, _, name, _, typedef, span) ->
    let prefix = if module_name = "" then "" else module_name ^ "." in
    let type_entry = {
      name        = name.txt;
      module_name;
      kind        = Type_;
      signature   = prefix ^ name.txt;
      doc         = None;
      file;
      line        = span.Ast.start_line;
      params      = [];
      return_type = None;
      law         = None;
    } in
    let ctor_entries = match typedef with
      | Ast.TDVariant variants ->
        List.map (fun (v : Ast.variant) ->
          (* Shared table: args_str and params both render v.var_args, and
             must agree on the letter assigned to each variable. *)
          let pp = make_ast_ty_printer () in
          let args_str =
            if v.var_args = [] then ""
            else "(" ^ String.concat ", " (List.map pp v.var_args) ^ ")"
          in
          { name        = v.var_name.txt;
            module_name;
            kind        = Constructor;
            signature   = prefix ^ v.var_name.txt ^ args_str;
            doc         = None;
            file;
            line        = v.var_name.span.Ast.start_line;
            params      = List.mapi (fun i t -> (string_of_int i, pp t)) v.var_args;
            return_type = Some name.txt;
            law         = None;
          }
        ) variants
      | _ -> []
    in
    ctor_entries @ (type_entry :: acc)

  | Ast.DMod (mname, _, decls, _) ->
    let sub =
      if module_name = "" then mname.txt
      else module_name ^ "." ^ mname.txt
    in
    List.fold_left (collect_entries ~module_name:sub ~file ~type_map) acc decls

  | _ -> acc

(** Build an index from parsed decl lists, enriched with inferred types
    from an optional typechecker type_map. *)
let build_index (decl_lists : Ast.decl list list) ~(source_files : string list)
    ?(type_map = Hashtbl.create 0) () : index =
  let tm = type_map in
  let entries =
    List.fold_left2
      (fun acc decls file ->
        List.fold_left (collect_entries ~module_name:"" ~file ~type_map:tm) acc decls)
      []
      decl_lists
      source_files
  in
  let now =
    let t  = Unix.gettimeofday () in
    let tm = Unix.gmtime t in
    Printf.sprintf "%04d-%02d-%02dT%02d:%02d:%02dZ"
      (tm.Unix.tm_year + 1900) (tm.Unix.tm_mon + 1) tm.Unix.tm_mday
      tm.Unix.tm_hour tm.Unix.tm_min tm.Unix.tm_sec
  in
  { entries; references = Hashtbl.create 0; version = current_index_version; generated_at = now }

(* ------------------------------------------------------------------ *)
(* Stdlib loading (mirrors lsp/lib/analysis.ml)                       *)
(* ------------------------------------------------------------------ *)

let find_stdlib_dir () =
  match Sys.getenv_opt "MARCH_STDLIB" with
  | Some d when d <> "" && Sys.file_exists d -> Some d
  | _ ->
  let exe_dir = Filename.dirname Sys.executable_name in
  let candidates = [
    Filename.concat exe_dir "../stdlib";
    Filename.concat exe_dir "../../stdlib";
    Filename.concat exe_dir "../share/march/stdlib";
    Filename.concat exe_dir "../share/march";
    "stdlib";
  ] in
  List.find_opt Sys.file_exists candidates

let parse_file path =
  let src =
    try
      let ic = open_in path in
      let n  = in_channel_length ic in
      let buf = Bytes.create n in
      really_input ic buf 0 n;
      close_in ic;
      Bytes.to_string buf
    with Sys_error _ -> ""
  in
  if src = "" then []
  else
    let lexbuf = Lexing.from_string src in
    lexbuf.Lexing.lex_curr_p <-
      { lexbuf.Lexing.lex_curr_p with Lexing.pos_fname = path };
    (try
       let m = March_parser.Parse.module_of_lexbuf lexbuf in
       let m = March_desugar.Desugar.desugar_module m in
       let basename = Filename.basename path in
       if basename = "prelude.march" then
         (match m.Ast.mod_decls with
          | [Ast.DMod (_, _, inner, _)] -> inner
          | decls -> decls)
       else
         [Ast.DMod (m.Ast.mod_name, Ast.Public, m.Ast.mod_decls, Ast.dummy_span)]
     with _ -> [])

(** Load and parse all stdlib .march files. Returns (decl_lists, paths). *)
let load_stdlib () : Ast.decl list list * string list =
  match find_stdlib_dir () with
  | None -> ([], [])
  | Some stdlib_dir ->
    let all_files =
      try
        Sys.readdir stdlib_dir
        |> Array.to_list
        |> List.filter (fun f -> Filename.check_suffix f ".march")
        |> List.sort String.compare
      with Sys_error _ -> []
    in
    let prelude = "prelude.march" in
    let rest = List.filter (fun f -> f <> prelude) all_files in
    let ordered = if List.mem prelude all_files then prelude :: rest else rest in
    let paths = List.map (fun name -> Filename.concat stdlib_dir name) ordered in
    let decls = List.map parse_file paths in
    (decls, paths)

(** Synthetic outer module name [typecheck_decls] wraps every decl list in
    (below) so [TC.check_module_with_refs] has a single module to check.
    Every actual stdlib/project file is itself wrapped in its own [DMod] by
    [parse_file], so this name is invisible almost everywhere — EXCEPT
    [prelude.march], whose decls [parse_file] deliberately unwraps to
    top-level (prelude names are meant to be bare, unqualified), which
    leaves them checked with [env.current_module] equal to THIS synthetic
    name rather than a real module. Without stripping it back out here, a
    prelude-defined fn/ctor/type reference would surface as a callee/caller
    like "__stdlib__.map" instead of the correct bare "map". *)
let synthetic_module_name = "__stdlib__"

(** Strip a leading [synthetic_module_name ^ "."] qualifier some
    [TC.ref_record]'s [callee]/[caller] may carry (see [synthetic_module_name]),
    so it never leaks into a user-visible reference string. *)
let unqualify_synthetic_module (s : string) : string =
  let prefix = synthetic_module_name ^ "." in
  let plen = String.length prefix in
  if s = synthetic_module_name then ""
  else if String.length s > plen && String.sub s 0 plen = prefix then
    String.sub s plen (String.length s - plen)
  else s

(** Typecheck a flat list of stdlib decls and return the span→type map plus
    the reference table (calls/ctor uses/type refs) recorded along the way. *)
let typecheck_decls (all_decls : Ast.decl list)
    : (Ast.span, TC.ty) Hashtbl.t * ref_entry list =
  let synth : Ast.module_ = {
    mod_name  = { txt = synthetic_module_name; span = Ast.dummy_span };
    mod_decls = all_decls;
  } in
  let (_errors, type_map, tc_refs) = TC.check_module_with_refs synth in
  let refs = List.map (fun (r : TC.ref_record) ->
      { callee = unqualify_synthetic_module r.callee;
        caller = unqualify_synthetic_module r.caller;
        kind = ref_kind_to_string r.ref_kind;
        file = r.ref_file; line = r.ref_line }
    ) tc_refs in
  (type_map, refs)

(** Build a search index from all stdlib files, with typechecker-inferred types. *)
let build_stdlib_index () : index =
  let (decl_lists, source_files) = load_stdlib () in
  let (type_map, refs) = typecheck_decls (List.concat decl_lists) in
  let idx = build_index decl_lists ~source_files ~type_map () in
  { idx with references = references_of_list refs }

(** Build an index from all .march files found in [dirs] (non-recursive). *)
let build_index_from_dirs (dirs : string list) : index =
  let march_files_in dir =
    try
      Sys.readdir dir
      |> Array.to_list
      |> List.filter (fun f -> Filename.check_suffix f ".march")
      |> List.sort String.compare
      |> List.map (Filename.concat dir)
    with Sys_error _ -> []
  in
  let paths = List.concat_map march_files_in dirs in
  let decls = List.map parse_file paths in
  let (type_map, refs) = typecheck_decls (List.concat decls) in
  let idx = build_index decls ~source_files:paths ~type_map () in
  { idx with references = references_of_list refs }

(** Merge two indices into one. *)
let merge_indices (a : index) (b : index) : index =
  let merged = Hashtbl.copy a.references in
  Hashtbl.iter (fun k v ->
      let existing = Option.value ~default:[] (Hashtbl.find_opt merged k) in
      Hashtbl.replace merged k (v @ existing)
    ) b.references;
  { a with entries = a.entries @ b.entries; references = merged }

(* ------------------------------------------------------------------ *)
(* Search helpers                                                      *)
(* ------------------------------------------------------------------ *)

let normalize s = String.lowercase_ascii s

let contains_substr haystack needle =
  let hn = String.length haystack and nn = String.length needle in
  if nn = 0 then true
  else if nn > hn then false
  else begin
    let found = ref false in
    let i = ref 0 in
    while !i <= hn - nn && not !found do
      if String.sub haystack !i nn = needle then found := true;
      incr i
    done;
    !found
  end

(* ------------------------------------------------------------------ *)
(* Search functions                                                    *)
(* ------------------------------------------------------------------ *)

(* Does [e]'s theorem call [ql] (normalized; bare, or qualified as written)? *)
let law_calls (e : entry) (ql : string) : bool =
  match e.law with
  | None -> false
  | Some (_, calls) ->
    List.exists
      (fun c ->
        let c = normalize c in
        c = ql
        || (match String.rindex_opt c '.' with
            | Some k -> String.sub c (k + 1) (String.length c - k - 1) = ql
            | None -> false))
      calls

(* [s] lowercased with every space removed, so `rev(rev(xs))` matches
   `rev( rev(xs) )`. *)
let squash s = String.concat "" (String.split_on_char ' ' (normalize s))

(* ── Search by a law's shape ───────────────────────────────────────────

   A query such as `f(f(x)) == x` is a pattern over theorems: a one-letter
   callee (`f`, `g`, `h`) stands for any function, consistently; any other
   identifier stands for any subterm, consistently; longer callee names,
   constructors, literals and operators match themselves (a callee by its
   last segment, so `reverse` matches `List.reverse`).  `==` and `!=` match
   either way round.  A query matches a theorem, or one `&&` conjunct of it.
   So `f(f(x)) == x` finds `reverse(reverse(xs)) == xs` and
   `negate(negate(n)) == n`. *)

let parse_expr (s : string) : Ast.expr option =
  match March_parser.Parse.expr s with Ok e -> Some e | Error _ -> None | exception _ -> None

let last_seg s = match String.rindex_opt s '.' with Some i -> String.sub s (i + 1) (String.length s - i - 1) | None -> s

(* A span-free rendering, to decide that two subterms are the same. *)
let rec canon (e : Ast.expr) : string =
  match e with
  | Ast.EVar n -> last_seg n.Ast.txt
  | Ast.ELit (l, _) -> (match l with
      | Ast.LitInt n -> string_of_int n
      | Ast.LitBool b -> string_of_bool b
      | Ast.LitString s -> "\"" ^ s ^ "\""
      | _ -> "<lit>")
  | Ast.ECon (c, args, _) -> last_seg c.Ast.txt ^ "(" ^ String.concat "," (List.map canon args) ^ ")"
  | Ast.EApp (f, args, _) -> canon f ^ "(" ^ String.concat "," (List.map canon args) ^ ")"
  | Ast.ETuple (es, _) -> "(" ^ String.concat "," (List.map canon es) ^ ")"
  | Ast.EField (r, n, _) -> canon r ^ "." ^ n.Ast.txt
  | _ -> "<expr>"

let is_fn_var s = String.length s = 1 && s.[0] >= 'a' && s.[0] <= 'z'

let is_ident s = s <> "" && (match s.[0] with 'a' .. 'z' | '_' -> true | _ -> false)

let head_name (f : Ast.expr) = match f with
  | Ast.EVar n -> Some n.Ast.txt
  | Ast.EField _ -> Some (canon f)
  | _ -> None

(* Bindings: term variables to [canon] text, function variables to names. *)
let rec shape_match terms fns (p : Ast.expr) (t : Ast.expr) =
  match p, t with
  | Ast.EVar v, _ when is_ident v.Ast.txt && not (String.contains v.Ast.txt '.') -> (
    let c = canon t in
    match List.assoc_opt v.Ast.txt terms with
    | None -> Some ((v.Ast.txt, c) :: terms, fns)
    | Some c0 -> if c0 = c then Some (terms, fns) else None)
  | Ast.ELit (l1, _), Ast.ELit (l2, _) -> if l1 = l2 then Some (terms, fns) else None
  | Ast.ECon (c1, a1, _), Ast.ECon (c2, a2, _) ->
    if last_seg c1.Ast.txt = last_seg c2.Ast.txt && List.length a1 = List.length a2 then args terms fns a1 a2 else None
  | Ast.EApp (f1, a1, _), Ast.EApp (f2, a2, _) when List.length a1 = List.length a2 -> (
    match head_name f1, head_name f2 with
    | Some n1, Some n2 ->
      let alt () =
        (* `==` / `!=` are symmetric. *)
        match n1, a1, a2 with
        | ("==" | "!="), [ x; y ], [ u; v ] when n1 = n2 -> args terms fns [ x; y ] [ v; u ]
        | _ -> None
      in
      let head =
        if is_fn_var n1 then
          match List.assoc_opt n1 fns with
          | None -> if is_ident (last_seg n2) then Some (terms, (n1, last_seg n2) :: fns) else None
          | Some n -> if n = last_seg n2 then Some (terms, fns) else None
        else if last_seg n1 = last_seg n2 then Some (terms, fns)
        else None
      in
      (match Option.bind head (fun (terms, fns) -> args terms fns a1 a2) with
       | Some r -> Some r
       | None -> if head = None then None else alt ())
    | _ -> None)
  | _ -> None

and args terms fns a1 a2 =
  List.fold_left2 (fun acc p t -> Option.bind acc (fun (terms, fns) -> shape_match terms fns p t)) (Some (terms, fns)) a1 a2

let rec conjuncts (e : Ast.expr) =
  match e with
  | Ast.EApp (Ast.EVar { Ast.txt = "&&"; _ }, [ a; b ], _) -> conjuncts a @ conjuncts b
  | e -> [ e ]

(** Does the theorem text [theorem] have the shape [pattern] (whole, or one
    conjunct)? *)
let has_shape (pattern : Ast.expr) (theorem : string) : bool =
  match parse_expr theorem with
  | None -> false
  | Some t -> List.exists (fun c -> shape_match [] [] pattern c <> None) (t :: conjuncts t)

(* A query is a shape when it parses as a call or an operator application:
   a bare word is a name or a phrase, not a pattern. *)
let shape_of_query (q : string) : Ast.expr option =
  match parse_expr q with
  | Some (Ast.EApp _ as e) -> Some e
  | _ -> None

(** Search the theorems of lemmas: a lemma matches when its theorem contains
    [phrase] (ignoring case and spaces), has the shape [phrase] when it is
    an expression ([has_shape]), or calls a function named [phrase]. *)
let search_laws (idx : index) (phrase : string) : (entry * float) list =
  let q = squash phrase in
  if q = "" then []
  else
    let shape = shape_of_query phrase in
    List.filter_map
      (fun e ->
        match e.law with
        | None -> None
        | Some (theorem, _) ->
          if contains_substr (squash theorem) q then Some (e, 1.0)
          else if (match shape with Some p -> has_shape p theorem | None -> false) then Some (e, 0.95)
          else if law_calls e (normalize (String.trim phrase)) then Some (e, 0.9)
          else None)
      idx.entries
    |> List.sort (fun (_, s1) (_, s2) -> compare s2 s1)

(** [s] lowercased with every [.] read as [_], so a qualified name and the
    builtin it wraps compare equal: [Task.poll] and [task_poll]. *)
let qualified_key (s : string) : string =
  String.map (fun c -> if c = '.' then '_' else c) (normalize s)

(** Search by function/type name.  Uses substring + Levenshtein fuzzy match,
    plus an exact match on the module-qualified name ([Task.await], or the
    builtin spelling [task_await]). *)
let search_name (idx : index) (query : string) : (entry * float) list =
  if String.length query = 0 then
    List.map (fun e -> (e, 1.0)) idx.entries
  else begin
    let ql = normalize query in
    let qk = qualified_key query in
    List.filter_map (fun entry ->
      let nl = normalize entry.name in
      if nl = ql then
        Some (entry, 1.0)
      else if entry.module_name <> ""
           && qualified_key (entry.module_name ^ "." ^ entry.name) = qk then
        Some (entry, 0.95)
      else if law_calls entry ql then
        (* A lemma whose theorem calls the function searched for. *)
        Some (entry, 0.75)
      else if contains_substr nl ql then
        Some (entry, 0.8)
      else begin
        let dist = levenshtein ql nl in
        let max_len = max (String.length ql) (String.length nl) in
        let threshold = max 1 (max_len / 3) in
        if dist <= threshold then
          Some (entry, 1.0 -. float_of_int dist /. float_of_int max_len)
        else
          None
      end
    ) idx.entries
    |> List.sort (fun (_, s1) (_, s2) -> compare s2 s1)
  end

(** A parsed `--type` query.  A leading `->` means "match the return type at
    any arity" and is kept as a distinct constructor rather than collapsed
    into an empty argument list, because a genuine zero-argument query
    ([QFull ([], _)]) must match ONLY zero-argument entries. *)
type type_query =
  | QFull of string list * string   (** canonical arg types, canonical return type *)
  | QReturnOnly of string           (** `-> T` form: canonical return type, any arity *)

(** Flatten a (right-associative) curried arrow type into its argument types
    and final return type: [A -> B -> C] becomes [([A; B], C)]. *)
let flatten_arrow (ty : Ast.ty) : Ast.ty list * Ast.ty =
  let rec go acc = function
    | Ast.TyArrow (a, b) -> go (a :: acc) b
    | t -> (List.rev acc, t)
  in
  go [] ty

let parse_ty_query_string (s : string) : Ast.ty =
  let lexbuf = Lexing.from_string s in
  March_parser.Parse.ty_of_lexbuf lexbuf

(** Parse a type query, canonicalizing every part through one shared
    variable-renaming table so `a` denotes the same variable everywhere in the
    query (mirrors the discipline in [make_ast_ty_printer] / [collect_entries]).

    A query beginning with `->` is a return-type-only query, matched at any
    arity. This is a distinct constructor rather than an empty argument list,
    because a zero-argument query also has no arguments and must NOT match at
    any arity. *)
let parse_type_query (q : string) : (type_query, string) result =
  let trimmed = String.trim q in
  try
    if String.length trimmed >= 2 && String.sub trimmed 0 2 = "->" then begin
      let rest = String.trim (String.sub trimmed 2 (String.length trimmed - 2)) in
      let ty = parse_ty_query_string rest in
      let pp = make_ast_ty_printer () in
      Ok (QReturnOnly (pp ty))
    end else begin
      let ty = parse_ty_query_string trimmed in
      let (arg_tys, ret_ty) = flatten_arrow ty in
      let pp = make_ast_ty_printer () in
      let args = List.map pp arg_tys in
      let ret = pp ret_ty in
      Ok (QFull (args, ret))
    end
  with _ ->
    Error (Printf.sprintf
      "could not parse type query: %S \
       (hint: query arguments are separated by `->`, not `,` — search results \
       print params comma-separated, e.g. `List.map(xs: List(a), f: a -> b) -> \
       List(b)`, but the equivalent --type query is \
       `List(a) -> (a -> b) -> List(b)`, with every argument AND the return \
       type chained by `->`; a leading `-> T` matches the return type alone \
       at any arity)"
      q)

(** Re-canonicalize a stored return-type string IN ISOLATION: reparse it and
    reprint it with a fresh variable-name table, so its variables are
    renumbered from `a` in first-appearance order within just that type —
    independent of whatever letters they held in the full signature they
    were originally printed from.

    This exists because [entry.return_type] is canonicalized alongside its
    function's parameters (one shared [make_ty_printer]/[make_ast_ty_printer]
    table per [resolve_fn_types]/[collect_entries] call — see those), so its
    first variable is often NOT `a` (e.g. `Option.map : (a -> b), Option(a)
    -> Option(b)` stores return type `Option(b)`). A [QReturnOnly] query,
    canonicalized alone, always starts its first variable at `a`. Comparing
    the two directly would make such entries permanently unmatchable by any
    query spelling. Re-deriving an alpha-equivalent form of just the return
    type closes that gap.

    Returns [None] if the stored string fails to reparse (should not happen
    for anything [search.ml] itself produced, but a corrupt/foreign cache
    entry shouldn't crash search). *)
let canonicalize_return_type_alone (s : string) : string option =
  try
    let ty = parse_ty_query_string s in
    let pp = make_ast_ty_printer () in
    Some (pp ty)
  with _ -> None

(** Search by type signature: structural matching against each entry's
    [params]/[return_type], positional and arity-sensitive — not substring
    matching against the printed signature. *)
let search_type (idx : index) (type_query : string) : (entry * float) list =
  if String.length type_query = 0 then [] else
  match parse_type_query type_query with
  | Error _ -> []
  | Ok (QReturnOnly ret) ->
    (* [ret] was canonicalized alone (see [parse_type_query]), so an entry's
       return type must ALSO be re-canonicalized alone before comparing —
       NOT compared as stored, which is canonicalized jointly with the
       entry's params and so may carry different variable letters for an
       alpha-equivalent type. This must stay scoped to [QReturnOnly]: full
       [QFull] matching below intentionally keeps the joint (whole-signature)
       canonicalization, because there a variable's identity across params
       AND return type is meaningful (`List(a) -> a` must NOT match an entry
       whose return type is `List(a) -> b`). *)
    List.filter_map (fun entry ->
      match entry.return_type with
      | Some r ->
        (match canonicalize_return_type_alone r with
         | Some r' when r' = ret -> Some (entry, 1.0)
         | _ -> None)
      | None -> None
    ) idx.entries
  | Ok (QFull (args, ret)) ->
    List.filter_map (fun entry ->
      if List.length args = List.length entry.params
         && List.for_all2 (fun a (_, t) -> a = t) args entry.params
         && (match entry.return_type with Some r -> r = ret | None -> false)
      then Some (entry, 1.0)
      else None
    ) idx.entries

(** Search by keyword in doc strings. *)
let search_docs (idx : index) (keywords : string) : (entry * float) list =
  if String.length keywords = 0 then [] else
  let ql = normalize keywords in
  let parts =
    String.split_on_char ' ' ql
    |> List.filter (fun s -> s <> "")
  in
  if parts = [] then [] else
  List.filter_map (fun entry ->
    match entry.doc with
    | None -> None
    | Some doc ->
      let doc_l = normalize doc in
      let matched = List.filter (fun p -> contains_substr doc_l p) parts in
      let n_matched = List.length matched in
      if n_matched = 0 then None
      else
        let score = float_of_int n_matched /. float_of_int (List.length parts) in
        Some (entry, score)
  ) idx.entries
  |> List.sort (fun (_, s1) (_, s2) -> compare s2 s1)

(** Combined search: AND-semantics across all specified modes.
    If no mode is specified, returns all entries. *)
let search_combined (idx : index)
    ?(name : string option)
    ?(type_sig : string option)
    ?(doc_query : string option)
    ?(law_query : string option)
    () : (entry * float) list =
  match name, type_sig, doc_query, law_query with
  | None, None, None, None ->
    List.map (fun e -> (e, 1.0)) idx.entries
  | _ ->
    (* Build score maps for each active mode *)
    let make_map results =
      let tbl = Hashtbl.create 64 in
      List.iter (fun (e, s) ->
        let key = (e.module_name, e.name, e.line) in
        Hashtbl.replace tbl key (e, s)
      ) results;
      tbl
    in
    let name_tbl  = Option.map (fun q -> make_map (search_name idx q)) name in
    let type_tbl  = Option.map (fun q -> make_map (search_type idx q)) type_sig in
    let doc_tbl   = Option.map (fun q -> make_map (search_docs idx q)) doc_query in
    let law_tbl   = Option.map (fun q -> make_map (search_laws idx q)) law_query in
    List.filter_map (fun entry ->
      let key = (entry.module_name, entry.name, entry.line) in
      let score = ref 0.0 in
      let count = ref 0 in
      let pass  = ref true in
      let check tbl_opt =
        match tbl_opt with
        | None -> ()
        | Some tbl ->
          (match Hashtbl.find_opt tbl key with
           | None -> pass := false
           | Some (_, s) -> score := !score +. s; incr count)
      in
      check name_tbl;
      check type_tbl;
      check doc_tbl;
      check law_tbl;
      if !pass && !count > 0 then
        Some (entry, !score /. float_of_int !count)
      else None
    ) idx.entries
    |> List.sort (fun (_, s1) (_, s2) -> compare s2 s1)

(** Resolve [query] (bare or qualified) to every matching entry's qualified
    name, then return their combined caller list. Bare names may match
    entries in more than one module; all matches are merged rather than
    treated as an error, consistent with [search_name]'s existing UX. *)
let search_callers (idx : index) (query : string) : ref_entry list =
  let qualified_of (e : entry) =
    if e.module_name = "" then e.name else e.module_name ^ "." ^ e.name
  in
  let candidates =
    if String.contains query '.' then [query]
    else
      idx.entries
      |> List.filter (fun e -> e.name = query)
      |> List.map qualified_of
      (* A type and a same-named constructor (the common `type Foo = Foo(...)`
         newtype pattern — ~80 occurrences in the real stdlib) are separate
         [entries] that qualify to the same name. Without deduping, [callers_of]
         gets called twice for that one qualified name and every reference to
         it is double-counted in the output. *)
      |> List.sort_uniq String.compare
  in
  List.concat_map (callers_of idx) candidates

let format_ref_entry (r : ref_entry) : string =
  Printf.sprintf "%s  %s:%d  (%s)" r.caller r.file r.line r.kind

let format_references_plain (refs : ref_entry list) : unit =
  if refs = [] then print_endline "no references found"
  else List.iter (fun r -> print_endline (format_ref_entry r)) refs

let format_references_colored (refs : ref_entry list) : unit =
  if refs = [] then Printf.printf "\027[2mno references found\027[0m\n"
  else begin
    let bold = "\027[1m" and dim = "\027[2m" and reset = "\027[0m" in
    List.iter (fun r ->
        Printf.printf "%s%s%s  %s%s:%d%s  %s(%s)%s\n"
          bold r.caller reset dim r.file r.line reset dim r.kind reset
      ) refs
  end

(* ------------------------------------------------------------------ *)
(* JSON serialization                                                  *)
(* ------------------------------------------------------------------ *)

let kind_to_string = function
  | Fn          -> "fn"
  | Type_       -> "type"
  | Constructor -> "constructor"
  | Lemma       -> "lemma"

let kind_of_string = function
  | "type"        -> Type_
  | "constructor" -> Constructor
  | "lemma"       -> Lemma
  | _             -> Fn

let entry_to_json (e : entry) : Yojson.Basic.t =
  `Assoc [
    "name",        `String e.name;
    "module",      `String e.module_name;
    "kind",        `String (kind_to_string e.kind);
    "signature",   `String e.signature;
    "doc",         (match e.doc with None -> `Null | Some s -> `String s);
    "file",        `String e.file;
    "line",        `Int e.line;
    "params",      `List (List.map (fun (n, t) ->
                     `Assoc ["name", `String n; "type", `String t]) e.params);
    "return_type", (match e.return_type with None -> `Null | Some s -> `String s);
    "law",         (match e.law with
                    | None -> `Null
                    | Some (t, calls) ->
                      `Assoc [ "theorem", `String t; "calls", `List (List.map (fun c -> `String c) calls) ]);
  ]

let entry_of_json (j : Yojson.Basic.t) : entry =
  let open Yojson.Basic.Util in
  { name        = j |> member "name"   |> to_string;
    module_name = j |> member "module" |> to_string;
    kind        = j |> member "kind"   |> to_string |> kind_of_string;
    signature   = j |> member "signature" |> to_string;
    doc         = j |> member "doc"    |> to_string_option;
    file        = j |> member "file"   |> to_string;
    line        = j |> member "line"   |> to_int;
    params      = (j |> member "params" |> to_list
                   |> List.map (fun p ->
                       (p |> member "name" |> to_string,
                        p |> member "type" |> to_string)));
    return_type = j |> member "return_type" |> to_string_option;
    law         = (match j |> member "law" with
                   | `Null -> None
                   | l ->
                     Some (l |> member "theorem" |> to_string,
                           l |> member "calls" |> to_list |> List.map to_string));
  }

let ref_entry_to_json (r : ref_entry) : Yojson.Basic.t =
  `Assoc [
    "caller", `String r.caller;
    "file",   `String r.file;
    "line",   `Int r.line;
    "kind",   `String r.kind;
  ]

let ref_entry_of_json (callee : string) (j : Yojson.Basic.t) : ref_entry =
  let open Yojson.Basic.Util in
  { callee;
    caller = j |> member "caller" |> to_string;
    file   = j |> member "file"   |> to_string;
    line   = j |> member "line"   |> to_int;
    kind   = j |> member "kind"   |> to_string;
  }

let index_to_json (idx : index) : string =
  let refs_json : Yojson.Basic.t =
    `Assoc (Hashtbl.fold (fun callee entries acc ->
        (callee, `List (List.map ref_entry_to_json entries)) :: acc
      ) idx.references [])
  in
  let j : Yojson.Basic.t = `Assoc [
    "version",      `Int idx.version;
    "generated_at", `String idx.generated_at;
    "entries",      `List (List.map entry_to_json idx.entries);
    "references",   refs_json;
  ] in
  Yojson.Basic.pretty_to_string j

let index_from_json (s : string) : index =
  let open Yojson.Basic.Util in
  let j = Yojson.Basic.from_string s in
  let references =
    match j |> member "references" with
    | `Null -> Hashtbl.create 0  (* old cache predating this field *)
    | refs_json ->
      let tbl = Hashtbl.create 64 in
      (match refs_json with
       | `Assoc kvs ->
         List.iter (fun (callee, entries_json) ->
             let entries = entries_json |> to_list |> List.map (ref_entry_of_json callee) in
             Hashtbl.replace tbl callee entries
           ) kvs
       | _ -> ());
      tbl
  in
  { version      = j |> member "version"      |> to_int;
    generated_at = j |> member "generated_at" |> to_string;
    entries      = j |> member "entries"      |> to_list |> List.map entry_of_json;
    references;
  }

(* ------------------------------------------------------------------ *)
(* Output formatting                                                   *)
(* ------------------------------------------------------------------ *)

(* A lemma's law and the functions it is about: `law: P  (about: f, g)`. *)
let law_line (e : entry) : string option =
  match e.law with
  | None -> None
  | Some (theorem, calls) ->
    Some
      (Printf.sprintf "law: %s%s" theorem
         (if calls = [] then "" else "  (about: " ^ String.concat ", " calls ^ ")"))

(** Format an entry as plain text (no color). Used for piped/LLM output. *)
let format_entry (e : entry) : string =
  let loc = Printf.sprintf "%s:%d" e.file e.line in
  let name_part =
    if e.module_name = "" then e.name
    else e.module_name ^ "." ^ e.name
  in
  let headline = Printf.sprintf "%s  %s  %s" name_part e.signature loc in
  let headline =
    match law_line e with Some l -> headline ^ "\n  " ^ l | None -> headline in
  match e.doc with
  | None     -> headline
  | Some doc ->
    let first = match String.split_on_char '\n' doc with l :: _ -> l | [] -> "" in
    if first = "" then headline else headline ^ "\n  " ^ first

(** Format results as colored cards for terminal output. *)
let format_results_colored (results : (entry * float) list) : unit =
  if results = [] then
    Printf.printf "\027[2mno results found\027[0m\n"
  else begin
    let cyan  = "\027[36m" in
    let bold  = "\027[1m"  in
    let green = "\027[32m" in
    let dim   = "\027[2m"  in
    let reset = "\027[0m"  in
    let term_width =
      match Sys.getenv_opt "COLUMNS" with
      | Some s -> (try int_of_string s with _ -> 80)
      | None   -> 80
    in
    List.iter (fun ((e : entry), _) ->
      let loc = Printf.sprintf "%s:%d" (Filename.basename e.file) e.line in
      let name_visible =
        (if e.module_name = "" then "" else e.module_name ^ ".") ^ e.name
      in
      let name_colored =
        if e.module_name = "" then
          Printf.sprintf "%s%s%s" bold e.name reset
        else
          Printf.sprintf "%s%s%s.%s%s%s" cyan e.module_name reset bold e.name reset
      in
      let gap = max 2 (term_width - String.length name_visible - String.length loc) in
      Printf.printf "%s%s%s%s%s\n"
        name_colored (String.make gap ' ') dim loc reset;
      Printf.printf "  %s%s%s\n" green e.signature reset;
      (match law_line e with
       | Some l -> Printf.printf "  %s\n" l
       | None -> ());
      (match e.doc with
       | None -> ()
       | Some d ->
         let first = match String.split_on_char '\n' d with l :: _ -> l | [] -> "" in
         if first <> "" then Printf.printf "  %s%s%s\n" dim first reset);
      print_newline ()
    ) results
  end

(** Format results as plain text for piped/LLM/tool output. *)
let format_results_plain (results : (entry * float) list) : unit =
  if results = [] then
    print_endline "no results found"
  else
    List.iter (fun (e, _) ->
      print_endline (format_entry e);
      print_newline ()
    ) results
