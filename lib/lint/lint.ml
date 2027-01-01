(** March lint — static analysis rule engine.

    Implements all coding-standard rules from docs/coding-standards.md.

    The rules read the tree the parser gives, not the desugared one: a finding
    is about what the programmer wrote.  (Desugaring adds functions nobody
    wrote, turns a pipeline into the nested calls [style/prefer-pipe] warns
    about, and renames a call inside a nested module, so that
    [dead-code/unused-private-fn] no longer saw it.)  Three rules also need
    types: [types_of] typechecks the desugared program, and a statement's type
    is looked up by its span.

    [forge lint] in March (forge/march/lint.march, lint_rules.march) is a port
    of this module, held equal by forge/test/test_lint_march.ml.  It asks
    [march lint-types] ([types_text] below) for the types. *)

module Ast = March_ast.Ast
module Tc  = March_typecheck.Typecheck
module Err = March_errors.Errors

(* ------------------------------------------------------------------ *)
(* Public types                                                        *)
(* ------------------------------------------------------------------ *)

type severity = Error | Warning | Hint

type diagnostic = {
  file     : string;
  line     : int;       (** 1-based *)
  col      : int;       (** 0-based *)
  end_line : int;
  end_col  : int;
  rule     : string;    (** slug, e.g. "naming/snake-case-functions" *)
  severity : severity;
  message  : string;
}

type rule_severity = RSError | RSWarning | RSHint | RSOff

(** Per-rule severity overrides, built by the caller from .march-lint.toml. *)
type config = {
  rules : (string, rule_severity) Hashtbl.t;
}

(* ------------------------------------------------------------------ *)
(* Default config (mirrors .march-lint.toml defaults)                 *)
(* ------------------------------------------------------------------ *)

let default_rules : (string * rule_severity) list = [
  "naming/snake-case-functions",         RSWarning;
  "naming/pascal-case-types",            RSWarning;
  "naming/pascal-case-modules",          RSWarning;
  "naming/pascal-case-constructors",     RSWarning;
  "style/prefer-match",                  RSHint;
  "style/extract-arm-branches",          RSHint;
  "style/prefer-pipe",                   RSHint;
  "style/no-boolean-literal-compare",    RSWarning;
  "style/de-morgan",                     RSHint;
  "style/doc-comment-public-fn",         RSHint;
  "style/annotate-public-fns",           RSHint;
  "style/state-bounds",                  RSHint;
  "safety/discard-result",               RSWarning;
  "safety/partial-let-pattern",          RSWarning;
  "safety/no-panic-in-lib",              RSWarning;
  "dead-code/unused-private-fn",         RSWarning;
  "dead-code/unreachable-after-diverge", RSWarning;
  "actors/handler-delegates-to-fn",      RSWarning;
  "actors/declare-message-type",         RSHint;
  "actors/no-spawn-in-handler",          RSWarning;
  "actors/annotate-state-fields",        RSWarning;
]

let default_config () =
  let tbl = Hashtbl.create 32 in
  List.iter (fun (rule, sev) -> Hashtbl.replace tbl rule sev) default_rules;
  { rules = tbl }

let all_rule_slugs = List.map fst default_rules

(** Resolve effective severity for a rule. None = disabled. *)
let effective_severity config rule =
  match Hashtbl.find_opt config.rules rule with
  | Some RSOff     -> None
  | Some RSError   -> Some Error
  | Some RSWarning -> Some Warning
  | Some RSHint    -> Some Hint
  | None           -> None

(* ------------------------------------------------------------------ *)
(* Internal helpers                                                    *)
(* ------------------------------------------------------------------ *)

let mk_diag file (sp : Ast.span) rule severity message =
  { file; line = sp.Ast.start_line; col = sp.Ast.start_col;
    end_line = sp.Ast.end_line; end_col = sp.Ast.end_col;
    rule; severity; message }

let emit acc file sp rule sev msg =
  acc := (mk_diag file sp rule sev msg) :: !acc

(* ---- Naming helpers ---- *)

let is_snake_case s =
  String.length s > 0 &&
  (let c = s.[0] in c >= 'a' && c <= 'z' || c = '_') &&
  String.for_all (fun c ->
    (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c = '_') s

let is_pascal_case s =
  String.length s > 0 &&
  (let c = s.[0] in c >= 'A' && c <= 'Z') &&
  String.for_all (fun c ->
    (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
    (c >= '0' && c <= '9') || c = '_') s

let to_snake_case name =
  let buf = Buffer.create (String.length name + 4) in
  String.iteri (fun i c ->
    if i > 0 && c >= 'A' && c <= 'Z' then begin
      Buffer.add_char buf '_';
      Buffer.add_char buf (Char.lowercase_ascii c)
    end else
      Buffer.add_char buf (Char.lowercase_ascii c)
  ) name;
  Buffer.contents buf

(* ---- Type helpers ---- *)

let rec ty_root = function
  | Tc.TCon (name, _)              -> Some name
  | Tc.TVar { contents = Tc.Link t } -> ty_root t
  | Tc.TLin (_, t)                 -> ty_root t
  | _                              -> None

let is_result_ty ty = ty_root ty = Some "Result"
let is_never_ty  ty = ty_root ty = Some "Never"

(* ---- AST structure helpers ---- *)

(** The operands of a [++] chain, left to right; [[e]] for anything else. *)
let rec concat_operands = function
  | Ast.EApp (Ast.EVar { txt = "++"; _ }, [ l; r ], _) -> concat_operands l @ concat_operands r
  | e -> [ e ]

(** Nesting depth of EApp chains (used for prefer-pipe).  A [++] chain counts
    as one call however long it is: a pipeline would not make it shorter. *)
let rec app_depth = function
  | Ast.EApp (Ast.EVar { txt = "++"; _ }, [ _; _ ], _) as e ->
    1 + List.fold_left (fun m a -> max m (app_depth a)) 0 (concat_operands e)
  | Ast.EApp (fn, args, _) ->
    let fn_d   = app_depth fn in
    let arg_d  = List.fold_left (fun m a -> max m (app_depth a)) 0 args in
    1 + max fn_d arg_d
  | _ -> 0

(** The expressions directly inside one, in source order.  Every walk below
    goes through this function.  It has no wildcard case on purpose: the rules
    used to end in [_ -> ()], and so never looked inside a lambda, after a
    [let?], or in a [match do]. *)
let children : Ast.expr -> Ast.expr list = function
  | Ast.ELit _ | Ast.EVar _ | Ast.EHole _ | Ast.EResultRef _ | Ast.EDbg (None, _) -> []
  | Ast.EApp (fn, args, _) -> fn :: args
  | Ast.ECon (_, xs, _) | Ast.EAtom (_, xs, _) | Ast.ETuple (xs, _) | Ast.EBlock (xs, _) -> xs
  | Ast.ELam (_, body, _) | Ast.ELetFn (_, _, _, body, _) -> [ body ]
  | Ast.ELet (b, _) -> [ b.Ast.bind_expr ]
  | Ast.EMatch (s, arms, _) ->
    s :: List.concat_map (fun a -> Option.to_list a.Ast.branch_guard @ [ a.Ast.branch_body ]) arms
  | Ast.ECond (arms, _) -> List.concat_map (fun (c, e) -> [ c; e ]) arms
  | Ast.EIf (c, t, e, _) -> [ c; t; e ]
  | Ast.ERestrict (es, b, _) -> es @ [ b ]
  | Ast.EMock (es, h, b, _) -> es @ [ h; b ]
  | Ast.ERecord (fs, _) -> List.map snd fs
  | Ast.ERecordUpdate (b, fs, _) -> b :: List.map snd fs
  | Ast.EPipe (a, b, _) | Ast.ESend (a, b, _) | Ast.ELetQ (_, a, b, _) | Ast.ELetStar (_, a, b, _) -> [ a; b ]
  | Ast.EField (e, _, _) | Ast.EAnnot (e, _, _) | Ast.ESpawn (e, _) | Ast.EDbg (Some e, _) | Ast.EAssert (e, _)
  | Ast.ESigil (_, e, _) | Ast.ERefineMsg (e, _, _) -> [ e ]
  | Ast.EProof (p, _) -> Ast.proof_children p

(** True if the expression body of a match arm is "complex":
    contains a nested match, an if/else, or > 3 let bindings. *)
let arm_body_is_complex body =
  let lets = ref 0 in
  let branches = ref false in
  let rec walk = function
    | Ast.EMatch _ | Ast.ECond _ -> branches := true
    | Ast.EIf (_, _, Ast.EBlock (_, _), _) -> branches := true  (* if with else *)
    | Ast.EIf (_, _, Ast.EIf _, _)         -> branches := true  (* else-if chain *)
    | Ast.ELet _    -> incr lets
    | Ast.ELetQ (_, _, rest, _) | Ast.ELetStar (_, _, rest, _) -> incr lets; walk rest
    | Ast.EBlock (xs, _) -> List.iter walk xs
    | _ -> ()
  in
  walk body;
  !branches || !lets > 3

(** [Some "A.B"] when the expression is a module path. *)
let rec module_path = function
  | Ast.ECon (n, [], _) -> Some n.Ast.txt
  | Ast.EField (e, n, _) -> Option.map (fun p -> p ^ "." ^ n.Ast.txt) (module_path e)
  | _ -> None

(** Collect every name referenced inside an expression — both direct calls
    [f(x)] and bare references [map(f, xs)] / [x |> f].  A bare [EVar] is
    indistinguishable from a value reference here; that's fine, since we
    only consult these names against a known set of private function names.
    [A.B.f] is collected as "A.B.f". *)
let collect_call_names expr =
  let acc = ref [] in
  let rec walk e =
    match e with
    | Ast.EVar n -> acc := n.Ast.txt :: !acc
    | Ast.EField (inner, n, _) when module_path inner <> None ->
      acc := (Option.get (module_path inner) ^ "." ^ n.Ast.txt) :: !acc
    | Ast.ESpawn _ -> acc := "spawn" :: !acc; List.iter walk (children e)
    | _ -> List.iter walk (children e)
  in
  walk expr;
  !acc

(** Every expression a clause evaluates: default arguments, guard, body. *)
let clause_exprs (cl : Ast.fn_clause) =
  List.filter_map (function Ast.FPDefault (_, e) -> Some e | _ -> None) cl.Ast.fc_params
  @ Option.to_list cl.Ast.fc_guard
  @ [ cl.Ast.fc_body ]

(** Every expression the declarations run, in source order, and whether it is
    part of a test. *)
let rec code_of ?(test = false) decls =
  let here = List.map (fun e -> (test, e)) in
  let fn (f : Ast.fn_def) = here (List.concat_map clause_exprs f.Ast.fn_clauses) in
  List.concat_map
    (function
      | Ast.DFn (f, _) -> fn f
      | Ast.DLet (_, b, _) -> here [ b.Ast.bind_expr ]
      | Ast.DMod (_, _, inner, _) | Ast.DDescribe (_, inner, _) -> code_of ~test inner
      | Ast.DActor (_, _, a, _) ->
        here
          ((match a.Ast.actor_supervise with
            | Some sc -> List.concat_map (fun (f : Ast.supervise_field) -> f.Ast.sf_init_args) sc.Ast.sc_fields
            | None -> [])
           @ [ a.Ast.actor_init ]
           @ List.map (fun (h : Ast.actor_handler) -> h.Ast.ah_body) (Ast.actor_body_handlers a)
           @ (match a.Ast.actor_migrate with Some (_, e) -> [ e ] | None -> []))
      | Ast.DInterface (i, _) -> here (List.filter_map (fun (m : Ast.method_decl) -> m.Ast.md_default) i.Ast.iface_methods)
      | Ast.DImpl (i, _) -> List.concat_map (fun (_, f) -> fn f) i.Ast.impl_methods
      | Ast.DApp (a, _) -> here ((a.Ast.app_body :: Option.to_list a.Ast.app_on_start) @ Option.to_list a.Ast.app_on_stop)
      | Ast.DTest (t, _) -> [ (true, t.Ast.test_body) ]
      | Ast.DSetup (e, _) | Ast.DSetupAll (e, _) -> [ (true, e) ]
      | Ast.DType _ | Ast.DAlwaysLinearType _ | Ast.DTransitions _ | Ast.DProtocol _ | Ast.DSig _ | Ast.DExtern _
      | Ast.DUse _ | Ast.DAlias _ | Ast.DNeeds _ | Ast.DProofCap _ | Ast.DOpts _ | Ast.DDeriving _ | Ast.DSatisfy _ -> [])
    decls

(** The function a collected name could be: the last part of a qualified one. *)
let unqualified name =
  if name <> "" && name.[0] >= 'A' && name.[0] <= 'Z' then
    match String.rindex_opt name '.' with
    | Some i -> String.sub name (i + 1) (String.length name - i - 1)
    | None -> name
  else name

(** Count else-if nesting depth (0 = plain if/else, 1+ = has else-if chains). *)
let rec elseif_depth = function
  | Ast.EIf (_, _, (Ast.EIf _ as e), _) -> 1 + elseif_depth e
  | _ -> 0

(* ------------------------------------------------------------------ *)
(* Naming rules                                                        *)
(* ------------------------------------------------------------------ *)

let check_naming ~config ~file ~acc decls =
  let r_fn  = "naming/snake-case-functions" in
  let r_ty  = "naming/pascal-case-types" in
  let r_mod = "naming/pascal-case-modules" in
  let r_con = "naming/pascal-case-constructors" in
  let rec walk = function
    | Ast.DFn (fn, _) ->
      let name = fn.Ast.fn_name.Ast.txt in
      (match effective_severity config r_fn with
       | Some sev when not (is_snake_case name) ->
         emit acc file fn.Ast.fn_name.Ast.span r_fn sev
           (Printf.sprintf "function `%s` should be snake_case; rename to `%s`"
              name (to_snake_case name))
       | _ -> ())

    | Ast.DTransitions _ -> ()
    | Ast.DType (_, tname, _, td, _)
    | Ast.DAlwaysLinearType (_, _, tname, _, td, _) ->
      (match effective_severity config r_ty with
       | Some sev when not (is_pascal_case tname.Ast.txt) ->
         emit acc file tname.Ast.span r_ty sev
           (Printf.sprintf "type `%s` should be PascalCase" tname.Ast.txt)
       | _ -> ());
      (match td, effective_severity config r_con with
       | Ast.TDVariant variants, Some sev ->
         List.iter (fun (v : Ast.variant) ->
             if not (is_pascal_case v.Ast.var_name.Ast.txt) then
               emit acc file v.Ast.var_name.Ast.span r_con sev
                 (Printf.sprintf "constructor `%s` should be PascalCase"
                    v.Ast.var_name.Ast.txt)
           ) variants
       | _ -> ())

    | Ast.DMod (mname, _, inner, _) ->
      (match effective_severity config r_mod with
       | Some sev when not (is_pascal_case mname.Ast.txt) ->
         emit acc file mname.Ast.span r_mod sev
           (Printf.sprintf "module `%s` should be PascalCase" mname.Ast.txt)
       | _ -> ());
      List.iter walk inner

    | Ast.DActor (_, aname, adef, _) ->
      (match effective_severity config r_mod with
       | Some sev when not (is_pascal_case aname.Ast.txt) ->
         emit acc file aname.Ast.span r_mod sev
           (Printf.sprintf "actor `%s` should be PascalCase" aname.Ast.txt)
       | _ -> ());
      (* Check handler body naming — functions inside handlers *)
      List.iter (fun (h : Ast.actor_handler) ->
          ignore h   (* nested fns inside handlers are checked by outer walk *)
        ) adef.Ast.actor_handlers

    | _ -> ()
  in
  List.iter walk decls

(* ------------------------------------------------------------------ *)
(* Style rules                                                         *)
(* ------------------------------------------------------------------ *)

(** Walk all expressions in decls, checking style rules.
    [bounds] is what [unstated_bounds] found, by the span of the function's
    name. *)
let check_style ~config ~file ~acc ~bounds decls =
  let r_match = "style/prefer-match" in
  let r_arm   = "style/extract-arm-branches" in
  let r_pipe  = "style/prefer-pipe" in
  let r_bool  = "style/no-boolean-literal-compare" in
  let r_dm    = "style/de-morgan" in
  let r_doc   = "style/doc-comment-public-fn" in
  let r_ann   = "style/annotate-public-fns" in
  let r_bound = "style/state-bounds" in

  let rec walk_decl = function
    | Ast.DFn (fn, _) ->
      (match effective_severity config r_doc with
       | Some sev when fn.Ast.fn_vis = Ast.Public && fn.Ast.fn_doc = None ->
         emit acc file fn.Ast.fn_name.Ast.span r_doc sev
           (Printf.sprintf "public function `%s` has no doc comment"
              fn.Ast.fn_name.Ast.txt)
       | _ -> ());
      (match effective_severity config r_ann with
       | Some sev when fn.Ast.fn_vis = Ast.Public && fn.Ast.fn_ret_ty = None ->
         emit acc file fn.Ast.fn_name.Ast.span r_ann sev
           (Printf.sprintf "public function `%s` has no return type annotation"
              fn.Ast.fn_name.Ast.txt)
       | _ -> ());
      (match effective_severity config r_bound, List.assoc_opt fn.Ast.fn_name.Ast.span bounds with
       | Some sev, Some text ->
         emit acc file fn.Ast.fn_name.Ast.span r_bound sev
           (Printf.sprintf "public function `%s` %s" fn.Ast.fn_name.Ast.txt text)
       | _ -> ())

    | Ast.DMod (_, _, inner, _) -> List.iter walk_decl inner

    | _ -> ()
  in

  let rec walk_expr expr =
    match expr with

    (* prefer-match: 2+ else-if branches *)
    | Ast.EIf (cond, then_, else_, sp) ->
      (if elseif_depth (Ast.EIf (cond, then_, else_, sp)) >= 1 then
         match effective_severity config r_match with
         | Some sev ->
           emit acc file sp r_match sev
             "prefer `match` over if/else-if chain with two or more branches"
         | None -> ());
      (* NOTE: the former [style/no-redundant-else] rule (flag `else` after a
         Never-typed then-branch) was RETIRED — March `if` is an EXPRESSION
         whose `else` is mandatory, so there is no valid else-less form to
         suggest; the rule advised code that does not parse.  An else-less
         statement-position `if` would be a language change (out of scope). *)
      List.iter walk_expr (children expr)

    (* extract-arm-branches *)
    | Ast.EMatch (_, arms, _) ->
      List.iter (fun (a : Ast.branch) ->
          (if arm_body_is_complex a.Ast.branch_body then
             match effective_severity config r_arm with
             | Some sev ->
               emit acc file (Tc.span_of_expr a.Ast.branch_body) r_arm sev
                 "match arm has complex body; extract logic to a private multi-head function"
             | None -> ())
        ) arms;
      List.iter walk_expr (children expr)

    (* All EApp cases: check specific patterns then recurse *)
    | Ast.EApp (fn, args, sp) as e ->
      (* prefer-pipe *)
      (if app_depth e >= 3 then
         match effective_severity config r_pipe with
         | Some sev ->
           emit acc file sp r_pipe sev
             "three or more nested function calls; prefer pipeline style with |>"
         | None -> ());
      (* no-boolean-literal-compare *)
      (match fn, args with
       | Ast.EVar op, [_; Ast.ELit (Ast.LitBool _, bsp)]
       | Ast.EVar op, [Ast.ELit (Ast.LitBool _, bsp); _]
         when op.Ast.txt = "==" || op.Ast.txt = "!=" ->
         (match effective_severity config r_bool with
          | Some sev ->
            emit acc file bsp r_bool sev
              "comparing to a boolean literal; use the expression directly (or negate with !)"
          | None -> ())
       | _ -> ());
      (* de-morgan: !(a && b)  !(a || b); the parser reads `!e` as `not(e)` *)
      (match fn, args with
       | Ast.EVar neg, [Ast.EApp (Ast.EVar op, [_; _], _)]
         when neg.Ast.txt = "not" && (op.Ast.txt = "&&" || op.Ast.txt = "||") ->
         let dual = if op.Ast.txt = "&&" then "||" else "&&" in
         (match effective_severity config r_dm with
          | Some sev ->
            emit acc file sp r_dm sev
              (Printf.sprintf "De Morgan: `!(a %s b)` can be written as `!a %s !b`"
                 op.Ast.txt dual)
          | None -> ())
       | Ast.EVar op,
         [Ast.EApp (Ast.EVar neg1, [_], _); Ast.EApp (Ast.EVar neg2, [_], _)]
         when neg1.Ast.txt = "not" && neg2.Ast.txt = "not" &&
              (op.Ast.txt = "&&" || op.Ast.txt = "||") ->
         let dual = if op.Ast.txt = "&&" then "||" else "&&" in
         (match effective_severity config r_dm with
          | Some sev ->
            emit acc file sp r_dm sev
              (Printf.sprintf "De Morgan: `!a %s !b` can be written as `!(a %s b)`"
                 op.Ast.txt dual)
          | None -> ())
       | _ -> ());
      (* The links of a [++] chain are one call: walk its operands. *)
      (match concat_operands e with
       | [ _ ] -> walk_expr fn; List.iter walk_expr args
       | operands -> List.iter walk_expr operands)

    | _ -> List.iter walk_expr (children expr)
  in
  List.iter walk_decl decls;
  List.iter (fun (_, e) -> walk_expr e) (code_of decls)

(* ------------------------------------------------------------------ *)
(* Safety rules                                                        *)
(* ------------------------------------------------------------------ *)

(** True if [filename] looks like a library file (not app entry, not test).

    A file is treated as a test — and therefore exempt from library-only rules
    such as [safety/no-panic-in-lib] — when its basename ends in [_test.march]
    OR it lives under a [test]/[tests] directory. [forge lint] scans both [lib/]
    and [test/], passing full paths, so the enclosing directory is the more
    reliable signal: a plain [test/foo.march] carries no [_test] suffix. *)
let is_lib_file filename =
  let base = Filename.basename filename in
  let is_test_file = Filename.check_suffix base "_test.march" in
  let under_test_dir =
    Filename.dirname filename
    |> String.split_on_char '/'
    |> List.exists (fun c -> c = "test" || c = "tests")
  in
  not is_test_file && not under_test_dir && base <> "main.march"

(** The constructors a file declares: [true] for the only one of its type. *)
let declared_constructors decls =
  let sole : (string, bool) Hashtbl.t = Hashtbl.create 16 in
  let rec walk = function
    | Ast.DType (_, _, _, Ast.TDVariant vs, _) | Ast.DAlwaysLinearType (_, _, _, _, Ast.TDVariant vs, _) ->
      List.iter
        (fun (v : Ast.variant) ->
          let name = v.Ast.var_name.Ast.txt in
          let before = Option.value ~default:false (Hashtbl.find_opt sole name) in
          Hashtbl.replace sole name (before || List.length vs = 1))
        vs
    | Ast.DMod (_, _, inner, _) -> List.iter walk inner
    | _ -> ()
  in
  List.iter walk decls;
  sole

(** Whether some value of the pattern's type does not match it.  A constructor
    from another file is taken to match: its type is not known here. *)
let rec is_partial_pat sole pat =
  let any = List.exists (is_partial_pat sole) in
  match pat with
  | Ast.PatWild _ | Ast.PatVar _ | Ast.PatOr _ -> false
  | Ast.PatLit _ | Ast.PatAtom _ -> true
  | Ast.PatCon (name, args) ->
    let n = unqualified name.Ast.txt in
    (match Hashtbl.find_opt sole n with
     | Some only -> not only
     | None -> List.mem n [ "Some"; "None"; "Ok"; "Err"; "Cons"; "Nil" ])
    || any args
  | Ast.PatTuple (ps, _) -> any ps
  | Ast.PatRecord (fs, _) -> any (List.map snd fs)
  | Ast.PatAs (p, _, _) -> is_partial_pat sole p

let check_safety ~config ~file ~acc ~type_map decls =
  let r_result  = "safety/discard-result" in
  let r_partial = "safety/partial-let-pattern" in
  let r_panic   = "safety/no-panic-in-lib" in
  let sole = declared_constructors decls in
  let check_pat pat sp =
    if is_partial_pat sole pat then
      match effective_severity config r_partial with
      | Some sev ->
        emit acc file sp r_partial sev
          "partial let pattern will panic if value doesn't match; use match instead"
      | None -> ()
  in

  let rec walk_expr ~lib expr =
    (match expr with

    (* discard-result: non-last EApp in a block with Result type *)
    | Ast.EBlock (xs, _) ->
      let n = List.length xs in
      List.iteri (fun i e ->
          (match e with
           | Ast.EApp _ when i < n - 1 ->
             let sp = Tc.span_of_expr e in
             (match Hashtbl.find_opt type_map sp with
              | Some ty when is_result_ty ty ->
                (match effective_severity config r_result with
                 | Some sev ->
                   emit acc file sp r_result sev
                     "Result value discarded; bind it, propagate with ?, or match both arms"
                 | None -> ())
              | _ -> ())
           | _ -> ())
        ) xs

    | Ast.ELet (b, sp) -> check_pat b.Ast.bind_pat sp
    | Ast.ELetQ (pat, _, _, sp) | Ast.ELetStar (pat, _, _, sp) -> check_pat pat sp

    (* no-panic-in-lib *)
    | Ast.EApp (Ast.EVar fn, _, sp) when fn.Ast.txt = "panic" && lib ->
      (match effective_severity config r_panic with
       | Some sev ->
         emit acc file sp r_panic sev
           "panic in library code; return Result or Option instead"
       | None -> ())

    | _ -> ());
    List.iter (walk_expr ~lib) (children expr)
  in

  let rec top_lets = function
    | Ast.DLet (_, b, sp) -> check_pat b.Ast.bind_pat sp
    | Ast.DMod (_, _, inner, _) | Ast.DDescribe (_, inner, _) -> List.iter top_lets inner
    | _ -> ()
  in
  List.iter top_lets decls;
  let lib = is_lib_file file in
  List.iter (fun (test, e) -> walk_expr ~lib:(lib && not test) e) (code_of decls)

(* ------------------------------------------------------------------ *)
(* Dead code rules                                                     *)
(* ------------------------------------------------------------------ *)

let check_dead_code ~config ~file ~acc ~type_map decls =
  let r_diverge = "dead-code/unreachable-after-diverge" in
  let r_unused  = "dead-code/unused-private-fn" in

  (* unreachable-after-diverge: in EBlock, if a non-last expr has type Never,
     the remaining expressions are unreachable. *)
  let rec walk_expr expr =
    (match expr with
     | Ast.EBlock (xs, _) ->
       ignore
         (List.fold_left
            (fun diverged e ->
              (if diverged then
                 match effective_severity config r_diverge with
                 | Some sev ->
                   emit acc file (Tc.span_of_expr e) r_diverge sev
                     "unreachable code after diverging call"
                 | None -> ());
              diverged
              || match Hashtbl.find_opt type_map (Tc.span_of_expr e) with
                 | Some ty -> is_never_ty ty
                 | None -> false)
            false xs)
     | _ -> ());
    List.iter walk_expr (children expr)
  in
  List.iter (fun (_, e) -> walk_expr e) (code_of decls);

  (* unused-private-fn: collect pfns, collect reachable names, report gaps.
     Reachability roots = bodies of anything that's "called from outside":
     public fns, tests, setup blocks, actor handlers, top-level lets, app/init. *)
  let private_fns : (string, Ast.span) Hashtbl.t = Hashtbl.create 16 in
  let roots       : Ast.expr list ref = ref [] in

  let add_root e = roots := e :: !roots in

  let rec collect_decl = function
    | Ast.DFn (fn, _) ->
      if fn.Ast.fn_vis = Ast.Private then
        Hashtbl.replace private_fns fn.Ast.fn_name.Ast.txt fn.Ast.fn_name.Ast.span
      else
        List.iter (fun cl -> List.iter add_root (clause_exprs cl)) fn.Ast.fn_clauses
    | Ast.DMod (_, _, inner, _) | Ast.DDescribe (_, inner, _) -> List.iter collect_decl inner
    | d -> List.iter (fun (_, e) -> add_root e) (code_of [ d ])
  in
  List.iter collect_decl decls;

  if Hashtbl.length private_fns > 0 then begin
    (* BFS/DFS reachability: start from public function bodies, follow calls *)
    let reachable = Hashtbl.create 16 in
    let worklist  = Queue.create () in
    (* Seed with names referenced from any reachability root *)
    let push e = List.iter (fun name -> Queue.push (unqualified name) worklist) (collect_call_names e) in
    List.iter push !roots;
    while not (Queue.is_empty worklist) do
      let name = Queue.pop worklist in
      if not (Hashtbl.mem reachable name) then begin
        Hashtbl.replace reachable name ();
        (* If this is a private fn, also collect its body's calls *)
        if Hashtbl.mem private_fns name then begin
          (* Re-walk decls to find the body — simple linear scan is fine for lint *)
          let rec find_body = function
            | Ast.DFn (fn, _) when fn.Ast.fn_name.Ast.txt = name ->
              List.iter (fun cl -> List.iter push (clause_exprs cl)) fn.Ast.fn_clauses
            | Ast.DMod (_, _, inner, _)   -> List.iter find_body inner
            | Ast.DDescribe (_, inner, _) -> List.iter find_body inner
            | _ -> ()
          in
          List.iter find_body decls
        end
      end
    done;
    (* Report private fns not in reachable set *)
    match effective_severity config r_unused with
    | Some sev ->
      Hashtbl.iter (fun name sp ->
          if not (Hashtbl.mem reachable name) then
            emit acc file sp r_unused sev
              (Printf.sprintf "private function `%s` is never called" name)
        ) private_fns
    | None -> ()
  end

(* ------------------------------------------------------------------ *)
(* Actor rules                                                         *)
(* ------------------------------------------------------------------ *)

(** Check if a type decl named after [actor_name] (or [actor_name ^ "Msg"])
    appears in the same decl list, immediately before [actor_idx]. *)
let has_message_type_decl decls actor_idx =
  let n = List.length decls in
  let arr = Array.of_list decls in
  (* Look within a window of 3 decls before the actor *)
  let lo = max 0 (actor_idx - 3) in
  let result = ref false in
  for i = lo to min (actor_idx - 1) (n - 1) do
    (match arr.(i) with
     | Ast.DType _ | Ast.DAlwaysLinearType _ | Ast.DTransitions _ -> result := true
     | _ -> ())
  done;
  !result

(** The first type variable in a type. *)
let rec type_variable = function
  | Ast.TyVar n -> Some n.Ast.txt
  | Ast.TyCon (_, ts) | Ast.TyTuple ts -> List.find_map type_variable ts
  | Ast.TyArrow (a, b) | Ast.TyNatOp (_, a, b) -> List.find_map type_variable [ a; b ]
  | Ast.TyRecord fs -> List.find_map (fun (_, t) -> type_variable t) fs
  | Ast.TyLinear (_, t) | Ast.TyScoped t | Ast.TyNeeds (t, _) | Ast.TyRefine (t, _, _) -> type_variable t
  | Ast.TyNat _ | Ast.TyChan _ -> None

let rec check_actors ~config ~file ~acc decls =
  let r_delegate   = "actors/handler-delegates-to-fn" in
  let r_msg_type   = "actors/declare-message-type" in
  let r_no_spawn   = "actors/no-spawn-in-handler" in
  let r_state_ann  = "actors/annotate-state-fields" in

  List.iteri (fun idx decl ->
      match decl with
      | Ast.DActor (_, aname, adef, _) ->

        (* declare-message-type: check for an adjacent type decl *)
        (if List.length adef.Ast.actor_handlers >= 2 then
           match effective_severity config r_msg_type with
           | Some sev when not (has_message_type_decl decls idx) ->
             emit acc file aname.Ast.span r_msg_type sev
               (Printf.sprintf
                  "actor `%s` has no adjacent message type declaration; add `type %sMsg = ...` before this actor"
                  aname.Ast.txt aname.Ast.txt)
           | _ -> ());

        (* annotate-state-fields *)
        (* The parser refuses a field without a type, but takes a type variable,
           which says nothing about the type: an actor has no type parameters. *)
        (match effective_severity config r_state_ann with
         | Some sev ->
           List.iter (fun (f : Ast.field) ->
               match type_variable f.Ast.fld_ty with
               | Some v ->
                 emit acc file f.Ast.fld_name.Ast.span r_state_ann sev
                   (Printf.sprintf "the type of actor state field `%s` is not given: `%s` is a type variable"
                      f.Ast.fld_name.Ast.txt v)
               | None -> ()
             ) adef.Ast.actor_state
         | None -> ());

        (* Check each handler *)
        List.iter (fun (h : Ast.actor_handler) ->

            (* handler-delegates-to-fn *)
            (if arm_body_is_complex h.Ast.ah_body then
               match effective_severity config r_delegate with
               | Some sev ->
                 emit acc file h.Ast.ah_msg.Ast.span r_delegate sev
                   (Printf.sprintf
                      "handler `on %s` has complex body; extract logic to a private function"
                      h.Ast.ah_msg.Ast.txt)
               | None -> ());

            (* no-spawn-in-handler *)
            (let calls = collect_call_names h.Ast.ah_body in
             if List.mem "spawn" calls || List.mem "spawn_actor" calls then
               match effective_severity config r_no_spawn with
               | Some sev ->
                 emit acc file h.Ast.ah_msg.Ast.span r_no_spawn sev
                   (Printf.sprintf
                      "handler `on %s` spawns an actor; move spawning to init or supervision config"
                      h.Ast.ah_msg.Ast.txt)
               | None -> ())

          ) adef.Ast.actor_handlers

      | Ast.DMod (_, _, inner, _) -> check_actors ~config ~file ~acc inner
      | _ -> ()
    ) decls

(* ------------------------------------------------------------------ *)
(* Parsing and typechecking a source file                              *)
(* ------------------------------------------------------------------ *)

let parse ~filename ~src =
  Result.map_error
    (fun diags -> let d : Err.diagnostic = List.hd diags in (d.span, d.message))
    (March_parser.Parse.module_ ~filename ~stuck:"parse error" src)

(* The letters a signature uses for its type variables, by id: an annotation
   beside the type it was read as. *)
let rec written_vars acc (ann : Ast.ty) (ty : Tc.ty) =
  match ann, Tc.repr ty with
  | (Ast.TyRefine (a, _, _) | Ast.TyLinear (_, a) | Ast.TyNeeds (a, _) | Ast.TyScoped a), _ ->
    written_vars acc a ty
  | _, (Tc.TLin (_, t) | Tc.TRefine (t, _, _)) -> written_vars acc ann t
  | Ast.TyVar v, Tc.TVar { contents = Tc.Unbound (id, _) } ->
    if List.mem_assoc id acc then acc else (id, v.Ast.txt) :: acc
  | Ast.TyCon (_, xs), Tc.TCon (_, ts) | Ast.TyTuple xs, Tc.TTuple ts
    when List.length xs = List.length ts -> List.fold_left2 written_vars acc xs ts
  | Ast.TyArrow (a, b), Tc.TArrow (t, u) -> written_vars (written_vars acc a t) b u
  | _ -> acc

(* The interfaces [name] `requires`, and those they require. *)
let rec required (env : Tc.env) seen name =
  match Tc.StrMap.find_opt name env.Tc.interfaces with
  | None -> seen
  | Some i ->
    List.fold_left
      (fun seen ((n : Ast.name), _) ->
        if List.mem n.Ast.txt seen then seen else required env (n.Ast.txt :: seen) n.Ast.txt)
      seen i.Ast.iface_superclasses

(** What [style/state-bounds] says about a function, after its name, if its
    body needs a bound that its signature does not state.  A caller whose type
    has no such impl is refused, so the bound is part of the function's
    interface.  A [Num] bound is not reported: March has no way to write one. *)
let unstated_bound (env : Tc.env) (fd : Ast.fn_def) (scheme : Tc.scheme) : string option =
  let constraints, ty = match scheme with Tc.Mono t -> ([], t) | Tc.Poly (_, cs, t) -> (cs, t) in
  let is_iface n = Tc.StrMap.mem n env.Tc.interfaces in
  (* The signature's letters by id, and the value parameters whose type is a
     bare variable, for `when Eq(x)` with [x] a parameter. *)
  let written, values =
    List.fold_left
      (fun acc (c : Ast.fn_clause) ->
        let rec go (vars, values) ps t =
          match ps, Tc.repr t with
          | p :: ps, Tc.TArrow (a, b) ->
            let name, ann =
              match p with
              | Ast.FPNamed q | Ast.FPDefault (q, _) -> (Some q.Ast.param_name.Ast.txt, q.Ast.param_ty)
              | Ast.FPPat (Ast.PatVar n) -> (Some n.Ast.txt, None)
              | Ast.FPPat _ -> (None, None) in
            let vars = match ann with Some ann -> written_vars vars ann a | None -> vars in
            let values =
              match name, Tc.repr a with
              | Some n, Tc.TVar { contents = Tc.Unbound (id, _) } -> (n, id) :: values
              | _ -> values in
            go (vars, values) ps b
          | [], _ -> ((match fd.Ast.fn_ret_ty with Some ann -> written_vars vars ann t | None -> vars), values)
          | _ -> (vars, values)
        in
        go acc c.Ast.fc_params ty)
      ([], []) fd.Ast.fn_clauses in
  let named v =
    match List.find_opt (fun (_, w) -> w = v) written with
    | Some (id, _) -> Some id
    | None -> List.assoc_opt v values in
  (* What the signature states.  Read from the source: the checker ignores a
     bracketed bound of a function with several heads or a value guard
     (specs/todos/2027-01-01-annotations-dropped-with-several-heads.md). *)
  let stated =
    List.filter_map
      (function (v, Ast.TyCon (n, [])) -> Option.map (fun id -> (id, n.Ast.txt)) (named v.Ast.txt) | _ -> None)
      fd.Ast.fn_bounds
    @ (match fd.Ast.fn_clauses with
       | [ { Ast.fc_guard = Some (Ast.ECon (n, args, _)); _ } ] when is_iface n.Ast.txt ->
         List.filter_map
           (function Ast.EVar v -> Option.map (fun id -> (id, n.Ast.txt)) (named v.Ast.txt) | _ -> None) args
       | _ -> [])
  in
  (* A variable outside the function's type is none of its callers'. *)
  let rec occurs id t =
    match Tc.repr t with
    | Tc.TVar { contents = Tc.Unbound (i, _) } -> i = id
    | Tc.TCon (_, ts) | Tc.TTuple ts -> List.exists (occurs id) ts
    | Tc.TArrow (a, b) -> occurs id a || occurs id b
    | Tc.TRecord fs -> List.exists (fun (_, t) -> occurs id t) fs
    | Tc.TLin (_, t) | Tc.TRefine (t, _, _) -> occurs id t
    | _ -> false in
  let needed =
    List.filter_map
      (function
        | Tc.CInterface (n, t) ->
          (match Tc.repr t with
           | Tc.TVar { contents = Tc.Unbound (id, _) } when occurs id ty -> Some (id, n)
           | _ -> None)
        | _ -> None)
      constraints in
  let implied_by (id, n) (id', n') = id = id' && n <> n' && List.mem n (required env [] n') in
  let missing =
    List.filter (fun b -> not (List.mem b stated || List.exists (implied_by b) (stated @ needed))) needed in
  if missing = [] then None
  else begin
    (* The other variables get letters the signature does not use. *)
    Tc.reset_tvar_display_names ();
    List.iter (fun (id, v) -> Hashtbl.replace March_typecheck.Typecheck_types._tvar_names id v) written;
    let taken = ref (List.map snd written) in
    let rec letter i =
      let v = String.make 1 (Char.chr (97 + (i mod 26))) ^ (if i < 26 then "" else string_of_int (i / 26)) in
      if List.mem v !taken then letter (i + 1) else (taken := v :: !taken; v) in
    let rec give t =
      match Tc.repr t with
      | Tc.TVar { contents = Tc.Unbound (id, _) } ->
        if not (Hashtbl.mem March_typecheck.Typecheck_types._tvar_names id) then Hashtbl.replace March_typecheck.Typecheck_types._tvar_names id (letter 0)
      | Tc.TCon (_, ts) | Tc.TTuple ts -> List.iter give ts
      | Tc.TArrow (a, b) -> give a; give b
      | Tc.TRecord fs -> List.iter (fun (_, t) -> give t) fs
      | Tc.TLin (_, t) | Tc.TRefine (t, _, _) -> give t
      | _ -> ()
    in
    give ty;
    let missing =
      List.sort_uniq compare (List.map (fun (id, n) -> (Tc.pp_ty (Tc.TVar (ref (Tc.Unbound (id, 0)))), n)) missing) in
    let rec listed = function
      | [] -> "" | [ x ] -> x | [ x; y ] -> x ^ " and " ^ y | x :: r -> x ^ ", " ^ listed r in
    let add =
      match missing, fd.Ast.fn_bounds, fd.Ast.fn_clauses with
      | [ (v, n) ], [], [ { Ast.fc_guard = None; _ } ] -> Printf.sprintf "add `when %s(%s)`" n v
      | _ ->
        Printf.sprintf "add `%s` in brackets after its name"
          (String.concat ", "
             (List.map (fun (v, n) -> v ^ " : " ^ n) missing)
           |> fun s -> "[" ^ s ^ "]")
    in
    let unnamed =
      List.sort_uniq compare
        (List.filter (fun v -> not (List.exists (fun (_, w) -> w = v) written)) (List.map fst missing)) in
    Some
      (Printf.sprintf "needs %s, which its signature does not state; %s%s"
         (listed (List.map (fun (v, n) -> Printf.sprintf "`%s(%s)`" n v) missing))
         (if unnamed = [] then ""
          else
            Printf.sprintf "its type is `%s`: write %s in the parameter types and "
              (Tc.pp_ty ty) (listed (List.map (fun v -> "`" ^ v ^ "`") unnamed)))
         add)
  end

(* [unstated_bound] of every public function of the file, by the span of its
   name. *)
let unstated_bounds (env : Tc.env) (raw : Ast.module_) : (Ast.span * string) list =
  let rec go prefix acc decls =
    List.fold_left
      (fun acc d ->
        match d with
        | Ast.DFn (fd, _) when fd.Ast.fn_vis = Ast.Public ->
          (match Option.bind (Tc.StrMap.find_opt (prefix ^ fd.Ast.fn_name.Ast.txt) env.Tc.vars) (unstated_bound env fd) with
           | Some text -> (fd.Ast.fn_name.Ast.span, text) :: acc
           | None -> acc)
        | Ast.DMod (n, _, inner, _) -> go (prefix ^ n.Ast.txt ^ ".") acc inner
        | _ -> acc)
      acc decls
  in
  List.rev (go "" [] raw.Ast.mod_decls)

(** The type of each expression of a parsed file, by span, and the bounds its
    public functions do not state.  The file is checked alone, so a call into
    another module has no known type, and brings no bound. *)
let types_of (raw : Ast.module_) =
  let desugared = March_desugar.Desugar.desugar_module ~errors:(Err.create ()) raw in
  let _, type_map, env = Tc.check_module_full desugared in
  (type_map, unstated_bounds env raw)

(** What [march lint-types LIST] prints: for each file in order, [file N]
    (from 0), then one line for each expression whose type is [Result] or
    [Never], with its span: [result L C EL EC], [never L C EL EC].  Then
    [bound L C EL EC TEXT] for each public function with a bound that it does
    not state: the span of its name, and what [style/state-bounds] says after
    the name.  Fields are separated by tabs.  A file that does not parse has
    only its [file] line. *)
let types_text (files : string list) : string =
  let b = Buffer.create 4096 in
  Buffer.add_string b "lint-types 1\n";
  List.iteri
    (fun i filename ->
      Printf.bprintf b "file\t%d\n" i;
      let src = In_channel.with_open_bin filename In_channel.input_all in
      match parse ~filename ~src with
      | Result.Error _ -> ()
      | Result.Ok raw ->
        let type_map, bounds = types_of raw in
        let line (sp : Ast.span) ty acc =
          let kind = if is_result_ty ty then "result" else if is_never_ty ty then "never" else "" in
          if kind = "" || sp.Ast.file <> filename then acc
          else (sp.Ast.start_line, sp.Ast.start_col, sp.Ast.end_line, sp.Ast.end_col, kind) :: acc
        in
        List.iter
          (fun (l, c, el, ec, kind) -> Printf.bprintf b "%s\t%d\t%d\t%d\t%d\n" kind l c el ec)
          (List.sort_uniq compare (Hashtbl.fold line type_map []));
        List.iter
          (fun ((sp : Ast.span), text) ->
            Printf.bprintf b "bound\t%d\t%d\t%d\t%d\t%s\n" sp.Ast.start_line sp.Ast.start_col sp.Ast.end_line
              sp.Ast.end_col text)
          bounds)
    files;
  Buffer.contents b

(* ------------------------------------------------------------------ *)
(* Top-level entry point                                               *)
(* ------------------------------------------------------------------ *)

(** Check a single source file and return diagnostics.
    Parse errors are returned as a single diagnostic with rule "parse/error". *)
let check_file ~config ~filename ~src : diagnostic list =
  match parse ~filename ~src with
  | Result.Error (span, msg) -> [ mk_diag filename span "parse/error" Error msg ]
  | Result.Ok raw ->
    let acc = ref [] in
    let type_map, bounds = types_of raw in
    let decls = raw.Ast.mod_decls in
    check_naming    ~config ~file:filename ~acc decls;
    check_style     ~config ~file:filename ~acc ~bounds decls;
    check_safety    ~config ~file:filename ~acc ~type_map decls;
    check_dead_code ~config ~file:filename ~acc ~type_map decls;
    check_actors    ~config ~file:filename ~acc decls;
    List.sort (fun a b ->
        let c = compare a.line b.line in
        if c <> 0 then c else compare a.col b.col
      ) !acc

let rule_severity_of_string = function
  | "error"   -> Some RSError
  | "warning" -> Some RSWarning
  | "hint"    -> Some RSHint
  | "off"     -> Some RSOff
  | _         -> None

let severity_name = function Error -> "error" | Warning -> "warning" | Hint -> "hint"
