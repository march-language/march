(** Pattern-match compilation: decision-tree matrix compiler, guards, join
    points, and pattern-tag encoding (Wave 3 Task 9: split out of [Lower]).

    Moved verbatim from lower.ml's match-lowering section. These functions
    were originally part of lower.ml's single big [let rec ... and ...]
    chain together with [lower_expr]; two call directions exist between
    that chain and this module:
      - INTO this module: lower.ml's [EBlock]/[ELet] arm calls
        [collect_pat_names] (a pure function of [Ast.pattern] — no cycle);
        its [EMatch] arm calls [lower_match].
      - OUT of this module, back into [lower_expr]: [lower_branch_body_with_pat]
        and the guarded-match path in [lower_match] both call [lower_expr] to
        lower branch bodies/guards.
    That second direction is a genuine (small: 3 call sites) mutual-recursion
    edge back into lower.ml's [lower_expr]. Rather than leaving the whole
    match-compilation cluster in lower.ml (the plan's boundary explicitly
    assigns it here) or duplicating [lower_expr] to dodge the cycle
    (forbidden), the cycle is broken with a forward reference — the same
    idiom lower.ml already uses for [_ensure_module_lowered]:
    [_lower_expr_ref] is a mutable function pointer, installed once by
    lower.ml (via [Lower_match.install_lower_expr]) right after [lower_expr]
    is defined. This is a pure wiring change (an indirect call through a ref
    cell instead of a direct same-file call) — it does not alter any
    lowering decision or the TIR produced. *)

module Ast = March_ast.Ast

(** Forward reference to [Lower.lower_expr] ([env -> Ast.expr -> Tir.expr]),
    installed once lower.ml has defined [lower_expr] (mirrors
    [Lower_state._ensure_module_lowered]'s wiring). Breaks the
    lower.ml <-> lower_match.ml mutual-recursion cycle described in this
    file's module doc without duplicating [lower_expr] here or leaving this
    cluster in lower.ml. *)
let _lower_expr_ref : (Lower_state.env -> Ast.expr -> Tir.expr) ref =
  ref (fun _ _ -> failwith "lower_match: lower_expr not yet installed")

let install_lower_expr (f : Lower_state.env -> Ast.expr -> Tir.expr) : unit =
  _lower_expr_ref := f

let lower_expr (env : Lower_state.env) (e : Ast.expr) : Tir.expr =
  !_lower_expr_ref env e

(** True if [pat] matches everything without discriminating (wildcard / var / as-var). *)
let rec is_trivial_pat : Ast.pattern -> bool = function
  | Ast.PatWild _ | Ast.PatVar _ -> true
  | Ast.PatAs (p, _, _) -> is_trivial_pat p
  | _ -> false

(** True if [pat] contains an or-pattern anywhere.  Used by [lower_match] to
    decide whether an arm body needs hoisting into a shared join point:
    [expand_or_rows] (below) splits a row headed by an or-pattern into one
    row per alternative, all referencing the SAME lowered body expression, so
    without hoisting that body would be duplicated once per alternative in
    the emitted decision tree. *)
let rec pat_has_or : Ast.pattern -> bool = function
  | Ast.PatOr _ -> true
  | Ast.PatAs (p, _, _) -> pat_has_or p
  | Ast.PatCon (_, ps) | Ast.PatAtom (_, ps, _) | Ast.PatTuple (ps, _) ->
    List.exists pat_has_or ps
  | Ast.PatRecord (fs, _) -> List.exists (fun (_, p) -> pat_has_or p) fs
  | Ast.PatWild _ | Ast.PatVar _ | Ast.PatLit _ -> false

(** Wrap [body] with bindings from a trivial pattern on [scrut].
    Handles PatVar (bind), PatWild (no-op), PatAs (bind outer name + recurse). *)
let rec bind_trivial_pat (env : Lower_state.env) (scrut : Tir.atom) (pat : Ast.pattern) (body : Tir.expr) : Tir.expr =
  match pat with
  | Ast.PatWild _ -> body
  | Ast.PatVar n ->
    (* Use the typechecker's type for this variable (via its source span) so that
       field accesses on pattern-matched records resolve to the correct offsets.
       Without this, record field lookups fall back to index 0 for all fields. *)
    let resolved_ty = Lower_state.ty_of_span env n.span in
    let v : Tir.var = { v_name = n.txt; v_ty = resolved_ty; v_lin = Tir.Unr } in
    Tir.ELet (v, Tir.EAtom scrut, body)
  | Ast.PatAs (inner, n, _) ->
    let v : Tir.var = { v_name = n.txt; v_ty = Lower_state.ty_of_span env n.span; v_lin = Tir.Unr } in
    let named_body = Tir.ELet (v, Tir.EAtom scrut, body) in
    bind_trivial_pat env scrut inner named_body
  | _ -> body

(** Format an [Ast.span] as "file:line:col" for a fail-loudly diagnostic. *)
let string_of_pat_span (sp : Ast.span) : string =
  Printf.sprintf "%s:%d:%d" sp.Ast.file sp.Ast.start_line sp.Ast.start_col

(** Extract the span of any pattern, for fail-loudly diagnostics. *)
let span_of_pat : Ast.pattern -> Ast.span = function
  | Ast.PatWild sp         -> sp
  | Ast.PatVar  name       -> name.Ast.span
  | Ast.PatCon  (name, _)  -> name.Ast.span
  | Ast.PatAtom (_, _, sp) -> sp
  | Ast.PatTuple (_, sp)   -> sp
  | Ast.PatLit  (_, sp)    -> sp
  | Ast.PatRecord (_, sp)  -> sp
  | Ast.PatAs   (_, _, sp) -> sp
  | Ast.PatOr   (_, sp)    -> sp

(** Return the string tag and sub-pattern list for a pattern that discriminates.
    PatCon → (tag, subs); PatTuple → ("$Tuple", subs); PatLit → (repr, []).
    Returns None for trivial patterns.

    [br_tag] namespace (see also llvm_emit.ml's [emit_case] decoder, which
    must be kept in sync with every case below):
      - ADT ctor / atom-ctor tags  → bare or dotted name, first char 'A'-'Z'
        (e.g. "Some", "Inline.Text")
      - Tuple                      → "$TupleN"           (leading '$')
      - Int literal                → decimal digits, optional leading '-'
      - Bool literal                → "true" / "false"   (lowercase)
      - String literal              → "\"..\""            (leading '"')
      - Atom literal / pattern     → ":name"             (leading ':')
      - Float literal (NEW)        → "#<hex-float>"      (leading '#') —
        see below. *)
let pat_tag_and_subs (env : Lower_state.env) (scrut : Tir.atom) (pat : Ast.pattern)
  : (string * Ast.pattern list) option =
  match pat with
  | Ast.PatCon ({ txt = tag; span = pat_span }, subs) ->
    (* A NESTED constructor pattern's scrutinee is a sub-pattern variable that
       [compile_matrix] minted with [unknown_ty] whenever any row binds that
       field to a plain name (see [field_ty_at]: a concrete type there would
       elide the uniform->natural untag at the name's rebinding).  With the
       scrutinee type erased, codegen had only the BARE tag to go on, and
       [Llvm_data.ctor_entry]'s ".<Ctor>" suffix resolver picks between every
       type declaring that ctor name by arity, then by hashtable order: a user
       `type Tree = Leaf | Node(..)` matched `Node(Leaf, _, Leaf)` against
       stdlib OrderedMap.Tree's `Leaf` tag, so the arm never fired (compiled
       only; the interpreter was right).  The typechecker recorded this
       pattern's own type at its span; when the scrutinee var carries no type,
       use that one for the tag resolution below, and qualify a bare tag with
       it ("Tree.Leaf") so codegen's [qualified_br_key] resolves the ctor by
       type exactly as it does for a top-level scrutinee.  The sub-variable's
       own [v_ty] is left erased, so the rebinding untag is unaffected. *)
    let erased_scrut_ty =
      match scrut with
      | Tir.AVar { Tir.v_ty = Tir.TCon _; _ } -> None
      | Tir.AVar _ ->
        (match Lower_state.ty_of_span env pat_span with
         | Tir.TCon _ as t -> Some t
         | _ -> None)
      | _ -> None
    in
    let scrut = match erased_scrut_ty, scrut with
      | Some t, Tir.AVar v -> Tir.AVar { v with Tir.v_ty = t }
      | _ -> scrut
    in
    (* Keep the constructor pattern's FULL text (e.g. "Inline.Text", "T.B").
       A type-qualified pattern carries its own disambiguating qualifier; codegen
       (qualified_br_key in llvm_emit) resolves it to the right ctor_info key.
       Stripping to the bare name here loses that qualifier, so a bare ctor name
       that collides with another type's constructor (e.g. stdlib Xml.XmlNode.Text)
       resolves ambiguously to the wrong tag when the scrutinee type was not
       propagated to codegen.

       Collision-conditional module qualification (Task 4 of
       docs/superpowers/plans/2026-07-21-ctor-module-identity.md — the
       pattern-side counterpart of Task 3's [ECon]/[EAlloc] fix in
       [Lower.lower_expr]): a BARE tag (no '.' — the user wrote a plain
       `Shared`, not a qualified `DcA.Thing.Shared`) matched against a
       scrutinee whose [Tir.ty] is a colliding [TCon(type_name, _)] (per
       the whole plan's "TCon stays bare" invariant, [type_name] alone
       cannot distinguish DcA.Thing from DcB.Thing) is qualified here by
       [env.mod_prefix] — the LEXICAL enclosing module of the match
       expression THIS pattern belongs to — into the SAME
       "Mod.Type.Ctor" form Task 3 already produces for construction.
       Once qualified upstream (here, before this pattern ever becomes a
       TIR [branch.br_tag]), [llvm_case.ml]'s [qualified_br_key] takes its
       exact-match [Hashtbl.mem ctx.Llvm_ctx.ctor_info br_tag] branch —
       already correct, no change needed there. Gated on membership in the
       NARROW [Lower_state.shared_ctor_collision_tbl] (Task 5.5 — public,
       impl-bearing collisions only, mirrors Task 3's [ECon] gate exactly),
       NOT the broad [Collision_set.is_colliding]: a stdlib structural-interop
       [ptype] (two [ptype Seq(a) = Seq(a)] declarations relied on for a
       cross-module hand-off) collides by [Collision_set]'s measure but must
       NOT be qualified here — construction (in the producing module) and this
       consuming pattern must both stay bare so they agree via [ctor_entry]'s
       suffix resolver rather than qualifying to two DIFFERENT modules. A
       non-colliding (or non-public / impl-less colliding) type's tag is
       unconditionally the old bare form, so ordinary programs are
       byte-identical.

       A QUALIFIED tag the user wrote directly (already contains '.') is
       NOT necessarily already in the "Mod.Type.Ctor" form [qualified_br_key]
       exact-matches: the documented qualified-pattern syntax
       (specs/lang/pattern-matching.md "Qualified Constructor Patterns",
       `Http.Ok(resp)` / `Json.Ok(data)`) writes a MODULE prefix, i.e. TWO
       segments ("B.Ok"), while construction above produces THREE
       ("B.Result.Ok") — a bare string compare between those never
       succeeds, so a spec-legal qualified pattern on a public, impl-bearing
       double collision silently mismatched every arm (P0:
       builtin-ctor-collision-gap, 2026-07-22). Try the qualifier
       (everything before the LAST '.') as a MODULE prefix the same way the
       bare branch below does; only when that resolves via
       [Lower_state.shared_ctor_collision_type] is the tag re-expanded to
       the 3-segment form. This is safe for the two cases that must stay
       untouched: an already-3-segment tag's qualifier is "Mod.Type." (not
       a real module prefix key), so the lookup misses and the tag passes
       through verbatim — already an exact [ctor_info] hit; and a genuine
       `Type.Ctor` reference (e.g. `List.Cons`, "List" a type, not a
       module) likewise has no [shared_ctor_collision_type] entry and is
       unchanged. *)
    let tag = Lower_state.absolute_ctor_name env tag ~span:pat_span
        ~type_name:(match scrut with
            | Tir.AVar { Tir.v_ty = Tir.TCon (n, _); _ } -> Some n
            | _ -> None) in
    let reserved_monitor_tag =
      let type_name = match scrut with
        | Tir.AVar { Tir.v_ty = Tir.TCon (name, _); _ } -> Some name
        | _ -> None
      in
      let short_tag = match String.rindex_opt tag '.' with
        | Some i -> String.sub tag (i + 1) (String.length tag - i - 1)
        | None -> tag
      in
      Lower_state.reserved_monitor_ctor_key
        ~module_prefix:env.Lower_state.mod_prefix ~source_tag:tag
        ~type_name ~ctor_name:short_tag
    in
    let tag = match reserved_monitor_tag with
      | Some key -> key
      | None ->
      match String.rindex_opt tag '.' with
      | None ->
        (match scrut with
         | Tir.AVar v ->
           (match v.Tir.v_ty with
            | Tir.TCon (type_name, _)
              when env.Lower_state.mod_prefix <> ""
                   && Lower_state.shared_ctor_collision_type
                        env.Lower_state.mod_prefix tag <> None ->
              env.Lower_state.mod_prefix ^ type_name ^ "." ^ tag
            | ty ->
              (* A module matching its OWN type that a bare-named twin
                 shadows (entry `type Tree` vs stdlib OrderedMap.Tree): the
                 codegen key "Tree.<Ctor>" would hit the twin exactly, so key
                 it by the declaring module, as construction does.  A nested
                 pattern's scrutinee var is erased ([compile_matrix]'s
                 [unknown_ty]); the type the typechecker recorded at the
                 pattern's own span names the type then.  See
                 [Lower_state.own_module_ctor_key].  That key is tried FIRST;
                 failing it, an erased nested scrutinee whose type was
                 recovered above ([erased_scrut_ty]) qualifies the bare tag
                 with that type, then the bare tag. *)
              let type_name = match ty with
                | Tir.TCon (n, _) -> Some n
                | _ ->
                  (match pat with
                   | Ast.PatCon ({ span; _ }, _) ->
                     (match Lower_state.ty_of_span env span with
                      | Tir.TCon (n, _) -> Some n
                      | _ -> None)
                   | _ -> None)
              in
              let own_key = match type_name with
                | Some n -> Lower_state.own_module_ctor_key env n tag
                | None ->
                  (* No type recorded for this pattern: inside a module that
                     declares the constructor on a type whose same-named twin
                     gives it other fields, it is that module's own. *)
                  (match Lower_state.ctor_shape_conflict_type
                           env.Lower_state.mod_prefix tag with
                   | Some n -> Lower_state.own_module_ctor_key env n tag
                   | None -> None)
              in
              (match own_key, ty with
               | Some key, _ -> key
               | None, Tir.TCon (type_name, _) when erased_scrut_ty <> None ->
                 type_name ^ "." ^ tag
               | None, _ -> tag))
         | _ -> tag)
      | Some i ->
        let qual = String.sub tag 0 (i + 1) in
        let short_tag = String.sub tag (i + 1) (String.length tag - i - 1) in
        (match Lower_state.shared_ctor_collision_type qual short_tag with
         | Some _ ->
           (match scrut with
            | Tir.AVar { Tir.v_ty = Tir.TCon (type_name, _); _ } ->
              qual ^ type_name ^ "." ^ short_tag
            | _ -> tag)
         | None ->
           (* MODULE-qualified pattern (`Json.Array(_)`) outside the narrow
              collision set above. Codegen keys [ctor_info] by TYPE
              ("JsonValue.Array") and [Llvm_case.qualified_br_key] resolves a
              written qualifier only against a key's TYPE segment — so a module
              qualifier whose module name differs from the type name it declares
              (Json/JsonValue, Msgpack/Value: the common case) matched nothing
              and DEGRADED to the bare ctor. [Llvm_data.ctor_entry] then resolved
              that bare name by an ambiguous ".<ctor>" suffix scan across all
              types, picking by hashtable order: a ctor name shared with another
              ADT (stdlib `Array`/`Null` are declared by both Json.JsonValue and
              Msgpack.Value) could land on the sibling type, whose tag this
              scrutinee's values never carry — so the arm FAILED OPEN to `_`
              with no error, no warning and no crash, while the interpreter
              matched correctly (P0: qualified-ctor-pattern silent fallthrough,
              2026-07-27). Translating the qualifier here, where module
              structure is still known, gives [qualified_br_key] an exact
              [ctor_info] hit on its FIRST check.

              Resolution cannot be deferred to codegen: the scrutinee is
              typically a destructured sub-pattern variable ([lower_match] mints
              those with [unknown_ty]), so by then its [Tir.ty] is [TVar "_"] and
              names no type at all.

              A qualifier that is really a TYPE ("List.Cons", or the 3-segment
              "Mod.Type.Ctor" form the collision path above emits, whose
              qualifier tail is the type) is left untouched — it already exact-
              matches a [ctor_info] key. An ambiguous module (two of its types
              declaring the same ctor) resolves to [None] and likewise passes
              through unchanged, preserving today's behavior rather than
              guessing. *)
           let qual_tail =
             let q = String.sub tag 0 i in
             match String.rindex_opt q '.' with
             | Some j -> String.sub q (j + 1) (String.length q - j - 1)
             | None   -> q
           in
           (* A qualifier can read BOTH ways at once: the user's nested
              `mod Tree do type T = Leaf(Int) | ... end` makes `Tree.Leaf` a
              module-qualified ctor, while stdlib's `OrderedMap.Tree` /
              `SortedSet.Tree` also make "Tree" a TYPE declaring `Leaf`.
              Taking the type reading unconditionally handed codegen the key
              of a stdlib type whose tags this scrutinee never carries, so
              every arm fell to the non-exhaustive panic (compiled only; the
              interpreter matched correctly). Break the tie with the
              scrutinee's inferred type when it names one, else with the
              enclosing module: code inside the module declaring the type
              `Tree` means that type; everywhere else the lexically visible
              module wins. *)
           let module_reading =
             Option.map (fun type_name ->
                 (* Shadowed by a bare-named twin (entry `type Tree` vs
                    `OrderedMap.Node(..)`): the module-qualified key. *)
                 match Lower_state.own_module_ctor_key ~prefix:qual env
                         type_name short_tag with
                 | Some key -> key
                 | None -> type_name ^ "." ^ short_tag)
               (Lower_state.module_ctor_type qual short_tag)
           in
           if not (Lower_state.type_declares_ctor qual_tail short_tag) then
             Option.value module_reading ~default:tag
           else
             (match Lower_state.module_ctor_type qual short_tag, scrut with
              | None, _ -> tag
              | Some module_ty, _ when String.equal module_ty qual_tail -> tag
              | Some module_ty,
                Tir.AVar { Tir.v_ty = Tir.TCon (scrut_ty, _); _ } ->
                let scrut_short = match String.rindex_opt scrut_ty '.' with
                  | Some j -> String.sub scrut_ty (j + 1) (String.length scrut_ty - j - 1)
                  | None -> scrut_ty
                in
                if String.equal scrut_short module_ty then
                  Option.value module_reading ~default:tag
                else tag
              | Some _, _ ->
                (match Lower_state.module_ctor_type env.Lower_state.mod_prefix short_tag with
                 | Some local_ty when String.equal local_ty qual_tail -> tag
                 | _ -> Option.value module_reading ~default:tag)))
    in
    Some (tag, subs)
  | Ast.PatTuple (subs, _) ->
    Some (Tir_names.tuple_tag (List.length subs), subs)
  | Ast.PatLit (Ast.LitInt n, _)    -> Some (string_of_int n, [])
  | Ast.PatLit (Ast.LitBool b, _)   -> Some (Tir_names.bool_lit_tag b, [])
  | Ast.PatLit (Ast.LitString s, _) -> Some ("\"" ^ s ^ "\"", [])
  | Ast.PatLit (Ast.LitAtom a, _)   -> Some (":" ^ a, [])
  | Ast.PatLit (Ast.LitFloat f, _)  ->
    (* Encode as "#" ^ OCaml hex-float ("%h"), e.g. "#0x1.8p+0" for 1.5.
       Unlike "%g"/[Float.to_string] (which round to ~12 significant decimal
       digits and can map two distinct doubles to the same string, or fail to
       parse back to the exact original bit pattern), "%h" is an exact,
       lossless base-2 encoding of the IEEE-754 bits — round-trips via
       [float_of_string] for every finite/subnormal/zero value, and the
       leading '#' does not collide with any other tag form (ctor names start
       uppercase, tuples '$', ints digits/'-', bools true/false, strings '"',
       atoms ':'). The decoder (llvm_emit.ml's [emit_case], float-chain
       branch) must parse this exact form back with [Int64.bits_of_float] /
       the equivalent LLVM hex-double literal. *)
    Some (Printf.sprintf "#%h" f, [])
  (* The parser emits PatAtom for bare atom patterns (:get) and atom
     constructor patterns (:Tag(x)).  PatLit(LitAtom) is never generated
     by the parser; it would only appear if constructed directly in tests. *)
  | Ast.PatAtom (a, [], _)   -> Some (":" ^ a, [])
  | Ast.PatAtom (a, subs, _) -> Some (Tir_names.atom_payload_tag a, subs)
  (* Records carry no tag — they are expanded into per-field columns by
     [expand_record_column] before tag dispatch is ever reached, so
     [pat_tag_and_subs] never sees one. Or-patterns are split into one row
     per alternative by [expand_or_rows] before tag dispatch, so it never
     sees one either. *)
  | Ast.PatWild _ | Ast.PatVar _ | Ast.PatAs _ | Ast.PatRecord _ | Ast.PatOr _ -> None

(* Compile a pattern matrix to a TIR expression (decision tree).

   [scruts]   — list of TIR atoms currently under scrutiny (one per column).
   [rows]     — list of (pattern list, body): each pattern list has exactly
                one element per scrutinee.  Rows are tried top-to-bottom; the
                first matching row wins.
   [fallback] — optional expression used when no row matches (non-exhaustive). *)
(** True if a fallback expression is "small enough" that inlining it
    multiple times in the decision tree is cheap.  Currently: only [EAtom]
    qualifies (a single variable or literal reference).  Everything else
    is hoisted into a local 0-arg function (join point) so that fall-through
    sites become tiny calls instead of duplicated sub-trees.

    Without this, decision-tree compilation of deeply-nested patterns with
    fallbacks (e.g. nested [Cons] / string-literal patterns in a multi-arm
    [match]) produces TIR that grows exponentially in the number of arms,
    because the same fallback expression gets inlined into every failing
    branch at every nesting level. *)
let is_atomic_fallback : Tir.expr -> bool = function
  | Tir.EAtom _ -> true
  | _ -> false

(** Strip a first-column as-pattern: bind the alias to the current scrutinee
    and continue matching on the inner pattern.

    [is_trivial_pat] already routes an as-pattern over a TRIVIAL inner
    (`x as y`) into the default rows, where [bind_trivial_pat] binds both
    names.  Only a NON-TRIVIAL inner (`Some(x) as s`) reaches the ctor-row
    path, where [pat_tag_and_subs] returns None for PatAs and the row would
    hit the fail-loudly "unhandled pattern kind" branch.  Rewriting the row
    here keeps the alias binding and lets the inner pattern dispatch
    normally. *)
let strip_as_column (env : Lower_state.env) (scrut : Tir.atom)
    (rows : (Ast.pattern list * Tir.expr) list)
  : (Ast.pattern list * Tir.expr) list =
  List.map (fun (pats, body) ->
    match pats with
    | Ast.PatAs (inner, n, _) :: rest when not (is_trivial_pat inner) ->
      let v : Tir.var = {
        v_name = n.Ast.txt;
        v_ty   = Lower_state.ty_of_span env n.Ast.span;
        v_lin  = Tir.Unr;
      } in
      (inner :: rest, Tir.ELet (v, Tir.EAtom scrut, body))
    | _ -> (pats, body)) rows

(** Split a row whose first column is an or-pattern into one row per
    alternative.  Alternatives bind no variables (enforced at typecheck), so
    the rows can share one body expression. *)
let expand_or_rows (rows : (Ast.pattern list * Tir.expr) list)
  : (Ast.pattern list * Tir.expr) list =
  List.concat_map (fun (pats, body) ->
    match pats with
    | Ast.PatOr (alts, _) :: rest ->
      List.map (fun a -> (a :: rest, body)) alts
    | _ -> [(pats, body)]) rows

(** The sorted union of field names mentioned by every [PatRecord] in the
    first column, or [None] if no row has a record pattern there.

    The union (not any single row's list) is what makes every row expand to
    the same arity, which the matrix invariant requires. *)
let record_fields_in_column (rows : (Ast.pattern list * Tir.expr) list)
  : string list option =
  let names =
    List.concat_map (function
      | (Ast.PatRecord (fs, _) :: _, _) ->
        List.map (fun ((n : Ast.name), _) -> n.Ast.txt) fs
      | _ -> []) rows
  in
  if names = [] then None
  else Some (List.sort_uniq String.compare names)

(** Hoist a (non-atomic) fallback expression [fb] into a fresh join point.
    Returns [(clo_var, lambda_expr)] where:
      - [lambda_expr] is the lambda-creation site
        [ELetRec([jp_fn], EAtom(AVar jp_fn))] whose body is [fb];
        [Defun.defunctionalize] lifts [jp_fn] to a top-level fn with a
        closure struct for [fb]'s free variables.
      - [clo_var] is the fresh variable the closure is bound to; every
        fall-through site becomes [EApp(clo_var, args)], which Defun rewrites
        to [ECallPtr].

    Callers bind the closure with [ELet(clo_var, lambda_expr, body)] and use
    [EApp(clo_var, args)] as the (shared) fall-through call inside [body], so
    the fallback body is emitted ONCE instead of duplicated at every
    fall-through site.

    [params] (default [[]]) makes the join point N-ary.  This matters for
    or-pattern arm bodies: the closure is created OUTSIDE the decision tree,
    so any variable the ARM binds inside the tree would be a free variable of
    [fb] that is not in scope at the creation site — Defun would resolve the
    dangling name against the global namespace and emit a call to an
    unrelated top-level function (or, more usually, `use of undefined value`
    from clang).  Passing those binders as explicit parameters keeps the body
    emitted once while making every call site supply the values that ARE in
    scope there.  The parameter and argument vars share the binder's source
    name and [ty_of_span] type, so the argument at each call site resolves to
    the decision tree's own binding. *)
let hoist_fallback_jp ?(params : Tir.var list = []) (fb : Tir.expr) : Tir.var * Tir.expr =
  let jp_fn_name =
    Lower_state.fresh_nested_name
      ~host:(Lower_state.current_host ~mod_prefix:"" ()) "jp" in
  let jp_fn_ty   =
    Tir.TFn (List.map (fun (v : Tir.var) -> v.Tir.v_ty) params,
             Lower_types.unknown_ty) in
  let jp_fn : Tir.fn_def = {
    fn_name   = jp_fn_name;
    fn_params = params;
    fn_ret_ty = Lower_types.unknown_ty;
    fn_body   = fb;
    fn_kind   = Tir.FnJoinPoint;
  } in
  let jp_fn_var : Tir.var = {
    v_name = jp_fn_name; v_ty = jp_fn_ty; v_lin = Tir.Unr;
  } in
  let lambda_expr = Tir.ELetRec ([jp_fn], Tir.EAtom (Tir.AVar jp_fn_var)) in
  let clo_name = Lower_state.fresh_name "jp_clo" in
  let clo_var : Tir.var = {
    v_name = clo_name; v_ty = jp_fn_ty; v_lin = Tir.Unr;
  } in
  (clo_var, lambda_expr)

(** Bind a hoisted join point ([hoist_fallback_jp]'s [clo_var] /
    [lambda_expr]) around the decision tree [body] that calls it — or, when
    the tree turns out to reach it at most ONCE, put the body back in place
    and emit no closure at all.

    The join point exists to share a fallback that the decision tree would
    otherwise duplicate, but the tree is built AFTER the join point is
    minted, so it is only known here how many fall-through sites there are.
    A join point with a single site costs a closure allocation per
    execution of the arm for nothing — and worse than nothing: the lifted
    apply fn turns a SELF tail call inside the arm body into a mutual one
    (`f -> $jp$apply -> f`), which [Llvm_tco] cannot loop, so

      Cons(a, Cons(b, rest)) -> if ok do f(Cons(b, rest)) else false end

    recursed once per element and overflowed the 1 MiB green-thread stack at
    ~8,000 elements (test/native/array_sort_by.march).  A join point with NO
    site (the inner matrix of a nested pattern hoists its fallback before it
    knows every row matches) was a dead closure whose captures leaked once
    Perceus dup'd them.

    The body is substituted at the call site (binding the join point's
    parameters to the call's arguments), which is only sound when no binder
    on the path from the closure's binding to the call rebinds a name the
    body uses: the tree's own binders are fresh (`$f…`), but a row's pattern
    variables and guard are in scope at a guard-fail fall-through.  Such a
    (rare) collision keeps the closure. *)
let bind_jp (clo_var : Tir.var) (lambda_expr : Tir.expr) (body : Tir.expr)
  : Tir.expr =
  let keep () = Tir.ELet (clo_var, lambda_expr, body) in
  match lambda_expr with
  | Tir.ELetRec ([jp_fn], Tir.EAtom (Tir.AVar _)) ->
    let cname = clo_var.Tir.v_name in
    let is_clo (a : Tir.atom) = match a with
      | Tir.AVar v -> String.equal v.Tir.v_name cname
      | _ -> false in
    (* Count the call sites, and whether the closure is used in any other
       way (captured by a nested join point that survived, passed as a
       value); a non-call use keeps the closure. *)
    let calls = ref 0 and other = ref false in
    let rec count (e : Tir.expr) =
      match e with
      | Tir.EApp (f, args) ->
        if String.equal f.Tir.v_name cname then incr calls;
        if List.exists is_clo args then other := true
      | Tir.EAtom a | Tir.EField (a, _) | Tir.EFree a
      | Tir.EIncRC a | Tir.EDecRC a | Tir.EAtomicIncRC a | Tir.EAtomicDecRC a ->
        if is_clo a then other := true
      | Tir.ECallPtr (a, args) ->
        if is_clo a || List.exists is_clo args then other := true
      | Tir.ELet (_, e1, e2) | Tir.ESeq (e1, e2) -> count e1; count e2
      | Tir.ELetRec (fns, e2) ->
        List.iter (fun fd -> count fd.Tir.fn_body) fns; count e2
      | Tir.ECase (a, brs, def) ->
        if is_clo a then other := true;
        List.iter (fun br -> count br.Tir.br_body) brs;
        Option.iter count def
      | Tir.ETuple atoms | Tir.EAlloc (_, atoms) | Tir.EStackAlloc (_, atoms) ->
        if List.exists is_clo atoms then other := true
      | Tir.ERecord fs | Tir.EUpdate (_, fs) ->
        if List.exists (fun (_, a) -> is_clo a) fs then other := true;
        (match e with Tir.EUpdate (a, _) when is_clo a -> other := true | _ -> ())
      | Tir.EReuse (a, _, atoms) | Tir.EAllocHole (Some a, _, atoms, _) ->
        if is_clo a || List.exists is_clo atoms then other := true
      | Tir.EAllocHole (None, _, atoms, _) ->
        if List.exists is_clo atoms then other := true
      | Tir.ESetField (o, _, v) ->
        if is_clo o || is_clo v then other := true
    in
    count body;
    if !other then keep ()
    else if !calls = 0 then body
    else if !calls > 1 then keep ()
    else begin
      (* One site: substitute the body there, provided nothing bound between
         here and the site captures a name the body reads. *)
      let fb = jp_fn.Tir.fn_body in
      let params = jp_fn.Tir.fn_params in
      let captured (bound : string list) =
        List.exists (fun n ->
            not (List.exists (fun (p : Tir.var) -> String.equal p.Tir.v_name n) params)
            && Perceus_liveness.name_free_in n fb) bound in
      let inlined = ref true in
      let rec subst (bound : string list) (e : Tir.expr) : Tir.expr =
        match e with
        | Tir.EApp (f, args) when String.equal f.Tir.v_name cname ->
          if captured bound then (inlined := false; e)
          else
            List.fold_right2 (fun (p : Tir.var) (a : Tir.atom) acc ->
                match a with
                | Tir.AVar v when String.equal v.Tir.v_name p.Tir.v_name -> acc
                | _ -> Tir.ELet (p, Tir.EAtom a, acc))
              params args fb
        | Tir.ELet (v, e1, e2) ->
          Tir.ELet (v, subst bound e1, subst (v.Tir.v_name :: bound) e2)
        | Tir.ESeq (e1, e2) -> Tir.ESeq (subst bound e1, subst bound e2)
        | Tir.ELetRec (fns, e2) ->
          let bound' = List.map (fun fd -> fd.Tir.fn_name) fns @ bound in
          Tir.ELetRec (List.map (fun fd ->
              let pb = List.map (fun (p : Tir.var) -> p.Tir.v_name) fd.Tir.fn_params in
              { fd with Tir.fn_body = subst (pb @ bound') fd.Tir.fn_body }) fns,
            subst bound' e2)
        | Tir.ECase (a, brs, def) ->
          Tir.ECase (a,
            List.map (fun br ->
                let bb = List.map (fun (v : Tir.var) -> v.Tir.v_name) br.Tir.br_vars in
                { br with Tir.br_body = subst (bb @ bound) br.Tir.br_body }) brs,
            Option.map (subst bound) def)
        | _ -> e
      in
      let body' = subst [] body in
      if !inlined then body' else keep ()
    end
  | _ -> keep ()

(** Public entry point: hoist a non-trivial [fallback] into a join point
    before invoking [compile_matrix_impl].

    The join point is materialized as a 0-arg lambda whose closure is
    bound to a fresh variable; every fall-through site in the generated
    decision tree becomes an indirect call to that closure rather than
    an inline copy of the fallback expression.  This makes the lifted
    fallback shared once by [Defun.defunctionalize] (via the standard
    "lambda creation" pattern [ELetRec([fn], EAtom(AVar fn))]) instead
    of being duplicated 4× per nesting level, which is what produces
    the exponential TIR blowup for nested [Cons] / string-literal
    patterns in multi-arm matches. *)
let rec compile_matrix
    (env      : Lower_state.env)
    (scruts   : Tir.atom list)
    (rows     : (Ast.pattern list * Tir.expr) list)
    (fallback : Tir.expr option)
  : Tir.expr =
  match fallback with
  | None -> compile_matrix_impl env scruts rows None
  | Some fb when is_atomic_fallback fb ->
    compile_matrix_impl env scruts rows fallback
  | Some fb ->
    let (clo_var, lambda_expr) = hoist_fallback_jp fb in
    (* Every fall-through site uses [EApp(clo_var, [])].  Defun rewrites
       this to [ECallPtr] because [clo_var] has a [TFn] type and is not
       a top-level name. *)
    let jp_call = Tir.EApp (clo_var, []) in
    let body    = compile_matrix_impl env scruts rows (Some jp_call) in
    bind_jp clo_var lambda_expr body

(** The scrutinee atom an [ECase] on a constructor column switches on, typed
    for codegen.  A NESTED column's scrutinee is a sub-pattern variable that
    [compile_matrix_impl] mints at [unknown_ty] whenever another row binds that
    field to a plain name (see [field_ty_at]), and [Llvm_case.emit_case] then
    has only the branch tags to choose a decode by: for Some/None it picks the
    NICHE decode (every Option-shaped owner is niche-shaped).  That is wrong for
    an Option over a niche-UNSAFE payload: [Some(Some(f)) -> f | Some(x) -> ..]
    on an Option(Option(Float)) read the boxed inner Option(Float) cell as the
    payload's float box and returned a denormal, compiled only.  The
    typechecker recorded the constructor pattern's own type at its span; give
    the [ECase]'s atom that type, the same variable re-annotated in place (no
    new binding, no RC change, as [expand_record_column] does for a nested
    record).  The sub-variable itself, and so every [let n = <sub_var>]
    rebinding of a name-bound row, stays erased, which keeps the uniform ->
    natural untag at those bindings. *)
and case_scrut_ty
    (env  : Lower_state.env)
    (scrut : Tir.atom)
    (ctor_rows : (Ast.pattern list * Tir.expr) list)
  : Tir.atom =
  match scrut with
  | Tir.AVar ({ Tir.v_ty = Tir.TVar _; _ } as v) ->
    let pattern_ty =
      List.find_map (fun (pats, _) ->
          match pats with
          | (Ast.PatCon _ as p) :: _ ->
            (match Lower_state.ty_of_span env (span_of_pat p) with
             | Tir.TCon _ as t -> Some t
             | _ -> None)
          | _ -> None) ctor_rows
    in
    (match pattern_ty with
     | Some t -> Tir.AVar { v with Tir.v_ty = t }
     | None -> scrut)
  | _ -> scrut

and compile_matrix_impl
    (env      : Lower_state.env)
    (scruts   : Tir.atom list)
    (rows     : (Ast.pattern list * Tir.expr) list)
    (fallback : Tir.expr option)
  : Tir.expr =
  match rows with
  | [] ->
    (match fallback with Some f -> f | None -> Lower_state.nonexhaustive_panic ())
  | ([], body) :: _ -> body   (* zero scrutinees remaining → first row wins *)
  | _ ->
    match scruts with
    | [] ->
      (match rows with (_, body) :: _ -> body | [] ->
        (match fallback with Some f -> f | None -> Lower_state.nonexhaustive_panic ()))
    | scrut :: rest_scruts ->
      (* Normalize the first column until neither rewrite has anything left to
         do.  A single pass in either order is not enough, because each
         rewrite can EXPOSE work for the other and each peels only ONE layer:
         [strip_as_column] turns `(p | q) as n` into a first-column [PatOr],
         and neither is recursive, so `(1 as a) as b` keeps an inner [PatAs].
         Whatever survives reaches [pat_tag_and_subs], which returns [None]
         for both kinds → the fail-loudly branch below raises an internal
         compiler error on syntax the interpreter runs correctly.
         Terminates: each iteration removes at least one [PatAs]/[PatOr] node
         from a first column, and neither rewrite ever introduces one. *)
      let rec normalize_first_column rows =
        let pending =
          List.exists (fun (pats, _) ->
              match pats with
              | Ast.PatOr _ :: _ -> true
              | Ast.PatAs (inner, _, _) :: _ -> not (is_trivial_pat inner)
              | _ -> false) rows
        in
        if not pending then rows
        else normalize_first_column (expand_or_rows (strip_as_column env scrut rows))
      in
      let rows = normalize_first_column rows in
      (match record_fields_in_column rows with
       | Some fields ->
         expand_record_column env scrut rest_scruts fields rows fallback
       | None ->
      (* Split rows into a front block of non-trivial first-column rows and
         a (possibly empty) suffix starting at the first trivial first-column
         row.  The suffix becomes the default for all ECase branches. *)
      let rec split_at_trivial acc = function
        | [] -> (List.rev acc, [])
        | ((fp :: _), _) as row :: rest ->
          if is_trivial_pat fp then (List.rev acc, row :: rest)
          else split_at_trivial (row :: acc) rest
        | rows -> (List.rev acc, rows)  (* empty pattern list — treat as trivial *)
      in
      let (ctor_rows, default_rows) = split_at_trivial [] rows in

      (* Build the fallback expression for rows at and after the first trivial row. *)
      let default =
        match default_rows with
        | [] -> fallback
        | (fp :: rest_pats, body) :: more ->
          (* Bind the trivial first-column pattern on [scrut], then continue
             matching remaining columns (rest_scruts) with remaining patterns
             (rest_pats).  Any further rows (more) become the inner fallback. *)
          let inner_fb = compile_matrix env (scrut :: rest_scruts) more fallback in
          let body_with_bindings = bind_trivial_pat env scrut fp body in
          (* If there are more columns, we still need to compile them.
             For the trivial row itself, the remaining columns are rest_pats
             matched against rest_scruts. *)
          let full_body =
            if rest_pats = [] || rest_scruts = [] then body_with_bindings
            else
              let inner_rows = [(rest_pats, body_with_bindings)] in
              compile_matrix env rest_scruts inner_rows (Some inner_fb)
          in
          (* The full default also handles any subsequent trivial rows via inner_fb *)
          let _ = inner_fb in   (* inner_fb used above only as compile_matrix fallback *)
          Some full_body
        | ([], body) :: _ -> Some body
      in

      (* Group non-trivial ctor_rows by their first-column tag, preserving order. *)
      (* tag_groups: assoc list of (tag, (arity, rows_rev ref)) *)
      let tag_groups : (string * (int * (Ast.pattern list * Tir.expr) list ref)) list ref
          = ref [] in
      List.iter (fun (pats, body) ->
          match pats with
          | fp :: rest_pats ->
            (match pat_tag_and_subs env scrut fp with
             | None ->
               (* [ctor_rows] only ever contains non-trivial first-column
                  patterns (split_at_trivial routed every PatWild/PatVar/PatAs
                  row into default_rows above), so pat_tag_and_subs returning
                  None here means a discriminating pattern kind it doesn't
                  know how to tag — e.g. before this fix, LitFloat and
                  PatRecord.  Silently discarding the row (as this branch
                  used to) makes the arm's body unreachable with no
                  diagnostic — the exact B4 bug (float-literal match arms
                  silently dropped in compiled mode).  Fail loudly instead. *)
               failwith (Printf.sprintf
                 "lower: unhandled pattern kind in match compilation at %s — \
                  pat_tag_and_subs does not know how to tag this pattern, so \
                  the arm would be silently dropped instead of compiled"
                 (string_of_pat_span (span_of_pat fp)))
             | Some (tag, subs) ->
               let arity = List.length subs in
               let row_entry = (subs @ rest_pats, body) in
               (match List.assoc_opt tag !tag_groups with
                | Some (_, rows_ref) -> rows_ref := !rows_ref @ [row_entry]
                | None ->
                  tag_groups := !tag_groups @ [(tag, (arity, ref [row_entry]))]))
          | [] -> ()
        ) ctor_rows;

      (* For each tag group, compile sub-pattern rows recursively. *)
      let tir_branches =
        List.filter_map (fun (tag, (arity, rows_ref)) ->
            (* Field types default to [unknown_ty] (TVar "_"), but that
               sentinel is deliberately excluded from mono.ml's substitution
               (Mono.has_tvar (TVar "_") = false — "lowering fallback
               placeholder, not a real polymorph"), so it can never resolve
               to a concrete type. For a NAMED field (`Cons(h, t) -> ...`),
               that's fixed downstream: bind_trivial_pat rebinds `h` via
               Lower_state.ty_of_span, which returns the typechecker's real
               (trackable) unification variable for that pattern occurrence,
               and mono.ml's substitution resolves it normally. A WILDCARD
               field (`Cons(_, t) -> ...`) has no such rebinding, so its
               br_var kept unknown_ty forever — Rc_types.needs_rc (TVar "_")
               conservatively = true, so Perceus emits a dec_rc on it, and
               since the field's actual runtime representation (for a
               concretely-scalar instantiation like List(Float)) is a raw
               unboxed double bit-reinterpreted as "ptr" (Llvm_ctx.coerce
               ("double","ptr") — no boxing), that dec_rc dereferences a
               raw float bit pattern as a heap pointer and crashes.
               Fix: look up EVERY field's type the same way named fields
               already do — via ty_of_span on the sub-pattern's own span
               (typecheck.ml's infer_pattern now records PatWild's fresh_var
               into type_map too) — so wildcard-discarded fields flow
               through mono.ml's substitution exactly like named ones.
               Scans ALL rows in the group (not just the first) for a
               resolvable span at each position: a shared tag can combine
               rows whose sub-pattern at position [i] differs in shape
               (e.g. one row wildcards a field another row names), but they
               all denote the SAME constructor field, so any row's
               resolvable span is authoritative. *)
            (* IMPORTANT: only give a field its concrete type when no row binds
               it to a raw NAME (PatVar/PatAs).  A wildcard-discarded field, or
               one destructured further by a nested pattern (PatCon/PatTuple/
               PatRecord/…), is never rebound to a bare name, so it exists only
               for RC/nested-match codegen — and needs the concrete type so
               Rc_types.needs_rc doesn't spuriously dec_rc an unboxed scalar (the
               List(Float) crash above) and so a nested constructor sub-pattern
               (e.g. `Cons(Row(fp), rest)`'s `Row(fp)`) resolves its scrutinee's
               real type instead of TVar "_" — which, for a ctor whose short
               name collides with another type's ctor (Collision_set), made
               codegen's ambiguous by-arity ctor_entry fallback pick the WRONG
               type's tag and panic "non-exhaustive pattern match" (nested Cons/
               Ctor pattern over a type sharing its short name with a stdlib
               type, e.g. user `Row` vs stdlib `DataFrame.Row`/`Csv.CsvRow.Row`).
               But a field BOUND BY NAME in any row is rebound downstream via
               bind_trivial_pat as `let n = <sub_var>` with n's real type; if the
               sub_var ALSO carries that concrete scalar type, the ELet's source
               and target types match, so codegen elides the uniform→natural
               untag — and the field's runtime value in the uniform ADT cell is
               TAGGED.  That regressed `Ok(n) -> int_to_string(n)` on
               Result(Int): int_to_string received the tagged pointer
               (15 = 7<<1|1) instead of 7.  Keeping the sub_var at the erased
               placeholder for any name-bound field preserves the untag at the
               binding's use sites, while the named rebinding still gives
               Perceus the real type. *)
            let field_ty_at (i : int) : Tir.ty =
              let no_name_binder =
                List.for_all (fun (pats, _) ->
                    match List.nth_opt pats i with
                    | Some (Ast.PatVar _) | Some (Ast.PatAs _) -> false
                    | Some _                                  -> true
                    | None                                    -> true)
                  !rows_ref
              in
              if not no_name_binder then Lower_types.unknown_ty
              else
                let rec scan = function
                  | [] -> Lower_types.unknown_ty
                  | (pats, _) :: rest ->
                    (match List.nth_opt pats i with
                     | Some p ->
                       let t = Lower_state.ty_of_span env (span_of_pat p) in
                       if t = Lower_types.unknown_ty then scan rest else t
                     | None -> scan rest)
                in
                scan !rows_ref
            in
            let sub_vars = List.init arity (fun i ->
                { Tir.v_name = Lower_state.fresh_name "f"; v_ty = field_ty_at i; v_lin = Tir.Unr }
              ) in
            let sub_atoms = List.map (fun v -> Tir.AVar v) sub_vars in
            let combined_scruts = sub_atoms @ rest_scruts in
            let branch_body =
              compile_matrix env combined_scruts !rows_ref default
            in
            Some { Tir.br_tag = tag; br_vars = sub_vars; br_body = branch_body }
          ) !tag_groups
      in

      (* If there are no ECase branches (all rows were trivial), the default
         already covers everything — just return it. *)
      if tir_branches = [] then
        (match default with Some d -> d | None -> Lower_state.nonexhaustive_panic ())
      else
        (* A [None] default here reaches llvm_emit's [emit_case] as
           [default_opt = None], which — for the literal-chain (int/atom/
           bool/string/float) and switch encodings alike — emits a bare LLVM
           `unreachable` terminator on the fallthrough edge.  `unreachable` is
           undefined behaviour if actually executed at runtime: on this
           target it was observed to silently fall through to whichever arm
           the optimizer happened to place last, printing a WRONG matched
           value with exit 0 — worse than a crash, and a second compiled/
           interpreter divergence beyond B4's dropped-arm bug (the
           interpreter panics via its own exhaustiveness check).  Ensure
           every non-exhaustive [ECase] gets a real panic on the fallback
           edge instead of relying on the typechecker's (incomplete, e.g. for
           Float/String, which have no finite exhaustiveness check) static
           guarantee. *)
        let default = match default with
          | Some _ -> default
          | None -> Some (Lower_state.nonexhaustive_panic ())
        in
        Tir.ECase (case_scrut_ty env scrut ctor_rows, tir_branches, default))

(** Replace a first-column record pattern with one column per field.

    Binds [ELet(f_<name>, EField(scrut, name), …)] around the recursive call
    so each field is projected exactly once and shared by every row.

    Field types matter: a field var left at [Lower_types.unknown_ty] makes
    Perceus treat an unboxed scalar as RC-managed (the same hazard documented
    on [infer_pattern]'s PatWild arm in typecheck.ml).  Prefer the scrutinee's
    own structural [TRecord] type; fall back to the typechecker's recorded
    type for the sub-pattern's span; only then give up and use [unknown_ty].

    The SCRUTINEE's type matters just as much, and for a different reason:
    [llvm_emit]'s [EField] arm computes a static GEP only when the object
    atom's [Tir.ty] is the record's.  Otherwise it emits the by-name dynamic
    accessor [march_record_field_dyn] and then decodes the returned word with
    the FIELD's type — and a statically-laid-out record stores a [Float] as a
    raw inline double, so [march_unbox_float] dereferences a double's bit
    pattern as a pointer and the program SIGSEGVs.  Only the TOP-LEVEL column
    carries a real record type: a record nested in a constructor payload is
    matched against a synthetic sub-var that [compile_matrix_impl] leaves at
    [unknown_ty] on purpose (see [field_ty_at]'s comment).  [retyped_scrut]
    below recovers the record type from the typechecker's entry for the
    record PATTERN's own span and re-annotates the atom in place — same
    variable, same binding, no extra [ELet] and so no change to reference
    counting; the annotation exists purely so codegen can lay out the GEP. *)
and expand_record_column
    (env         : Lower_state.env)
    (scrut       : Tir.atom)
    (rest_scruts : Tir.atom list)
    (fields      : string list)
    (rows        : (Ast.pattern list * Tir.expr) list)
    (fallback    : Tir.expr option)
  : Tir.expr =
  (* The record type the typechecker recorded for a first-column record
     pattern in this column, if any row has one. *)
  let pattern_record_ty () =
    let rec search = function
      | [] -> None
      | (Ast.PatRecord (_, sp) :: _, _) :: more ->
        (match Lower_state.ty_of_span env sp with
         | Tir.TRecord _ as t -> Some t
         | _ -> search more)
      | _ :: more -> search more
    in
    search rows
  in
  let scrut =
    match scrut with
    | Tir.AVar ({ Tir.v_ty = Tir.TRecord _; _ }) -> scrut
    | Tir.AVar v ->
      (match pattern_record_ty () with
       | Some rt -> Tir.AVar { v with Tir.v_ty = rt }
       | None    -> scrut)
    | _ -> scrut
  in
  let scrut_field_ty name =
    match scrut with
    | Tir.AVar { Tir.v_ty = Tir.TRecord fs; _ } -> List.assoc_opt name fs
    | _ -> None
  in
  (* First span the typechecker recorded for a sub-pattern of this field. *)
  let span_field_ty name =
    let rec search = function
      | [] -> None
      | (Ast.PatRecord (fs, _) :: _, _) :: more ->
        (match List.find_opt (fun ((n : Ast.name), _) -> n.Ast.txt = name) fs with
         | Some (_, Ast.PatVar vn)  -> Some (Lower_state.ty_of_span env vn.Ast.span)
         | Some (_, Ast.PatWild sp) -> Some (Lower_state.ty_of_span env sp)
         | _ -> search more)
      | _ :: more -> search more
    in
    search rows
  in
  let field_ty name =
    match scrut_field_ty name with
    | Some t -> t
    | None ->
      (match span_field_ty name with
       | Some t -> t
       | None -> Lower_types.unknown_ty)
  in
  let field_vars =
    List.map (fun name ->
      let v : Tir.var = {
        v_name = Lower_state.fresh_name ("f_" ^ name);
        v_ty   = field_ty name;
        v_lin  = Tir.Unr;
      } in
      (name, v)) fields
  in
  let new_scruts =
    List.map (fun (_, v) -> Tir.AVar v) field_vars @ rest_scruts in
  let expand_row (pats, body) =
    match pats with
    | Ast.PatRecord (fs, _) :: rest ->
      let sub name =
        match List.find_opt (fun ((n : Ast.name), _) -> n.Ast.txt = name) fs with
        | Some (_, p) -> p
        | None -> Ast.PatWild Ast.dummy_span   (* field not mentioned by this row *)
      in
      Some (List.map (fun name -> sub name) fields @ rest, body)
    | fp :: rest when is_trivial_pat fp ->
      (* A wildcard/var row in a record column matches every record; bind its
         name to the whole record and wildcard out every field column. *)
      let body' = bind_trivial_pat env scrut fp body in
      Some (List.map (fun _ -> Ast.PatWild Ast.dummy_span) fields @ rest, body')
    | [] -> None   (* no columns left to expand *)
    | fp :: _ ->
      (* The column's static type is a record, so no other discriminating
         pattern kind should be able to appear here — and [PatAs]/[PatOr] are
         normalized away by [compile_matrix_impl] before this is reached.
         Returning [None] here would DROP the row silently, making the arm's
         body unreachable with no diagnostic (the exact B4 failure mode).
         Fail loudly instead, like the sibling [pat_tag_and_subs] path. *)
      failwith (Printf.sprintf
        "lower: unhandled pattern kind in a record column at %s — \
         expand_record_column does not know how to expand this pattern, so \
         the arm would be silently dropped instead of compiled"
        (string_of_pat_span (span_of_pat fp)))
  in
  let rows' = List.filter_map expand_row rows in
  let inner = compile_matrix env new_scruts rows' fallback in
  List.fold_right (fun (name, v) acc ->
    Tir.ELet (v, Tir.EField (scrut, name), acc)) field_vars inner

(** Collect the (name, span) of every variable binding in a pattern,
    including [PatAs] outer names.  Used to register pattern-bound locals
    in [_fn_param_types] before lowering a branch body so that those
    names are not rewritten through [_use_aliases] (e.g. a pattern
    variable [status] must not become [HttpServer.status]). *)
let rec collect_pat_names : Ast.pattern -> (string * Ast.span) list = function
  | Ast.PatWild _ -> []
  | Ast.PatVar n -> [(n.txt, n.span)]
  | Ast.PatCon (_, subs) -> List.concat_map collect_pat_names subs
  | Ast.PatAtom (_, subs, _) -> List.concat_map collect_pat_names subs
  | Ast.PatTuple (subs, _) -> List.concat_map collect_pat_names subs
  | Ast.PatLit _ -> []
  | Ast.PatRecord (fields, _) ->
    List.concat_map (fun (_, p) -> collect_pat_names p) fields
  | Ast.PatAs (p, n, _) -> (n.txt, n.span) :: collect_pat_names p
  | Ast.PatOr (ps, _) -> List.concat_map collect_pat_names ps

(** The variables an arm's pattern binds, as [Tir.var]s carrying the same
    name and [ty_of_span] type the decision tree will bind them with
    ([bind_trivial_pat] / [strip_as_column] / [expand_record_column] all mint
    their binding from exactly this pair).  Duplicates are dropped, keeping
    the first occurrence, so the parameter list of an or-pattern join point is
    well-formed even for a pattern that mentions a name twice.

    Used to give an or-pattern arm's hoisted join point explicit parameters —
    see [hoist_fallback_jp]. *)
let pat_binder_vars (env : Lower_state.env) (pat : Ast.pattern) : Tir.var list =
  let seen = Hashtbl.create 8 in
  List.filter_map (fun (name, sp) ->
      if Hashtbl.mem seen name then None
      else begin
        Hashtbl.add seen name ();
        Some { Tir.v_name = name; v_ty = Lower_state.ty_of_span env sp;
               v_lin = Tir.Unr }
      end)
    (collect_pat_names pat)

(** Lower a branch body with the pattern's bound names registered in
    [_fn_param_types] for the duration of the lowering.  Restores any
    shadowed entries afterwards. *)
let lower_branch_body_with_pat (env : Lower_state.env) (pat : Ast.pattern) (body : Ast.expr) : Tir.expr =
  let names = collect_pat_names pat in
  let saved_shadowed = List.filter_map (fun (name, _) ->
      match Hashtbl.find_opt Lower_state._fn_param_types name with
      | Some ty -> Some (name, ty)
      | None -> None) names in
  List.iter (fun (name, sp) ->
    Hashtbl.replace Lower_state._fn_param_types name (Lower_state.ty_of_span env sp)) names;
  let result = lower_expr env body in
  List.iter (fun (name, _) -> Hashtbl.remove Lower_state._fn_param_types name) names;
  List.iter (fun (name, ty) ->
    Hashtbl.replace Lower_state._fn_param_types name ty) saved_shadowed;
  result

(** Lower a single-scrutinee match to a TIR decision tree.
    Branches with [when] guards are handled by embedding a boolean check
    in the branch body: if the guard is false, control falls through to the
    remaining branches. *)
let lower_match (env : Lower_state.env) (scrut : Tir.atom) (branches : Ast.branch list) : Tir.expr =
  let has_guards = List.exists (fun (br : Ast.branch) ->
      br.branch_guard <> None) branches in
  if not has_guards then begin
    (* Fast path: no guards — use efficient matrix compilation.

       An or-pattern's arm body is referenced once per alternative after
       [expand_or_rows] splits the row.  Hoist it into a shared join point
       first rather than emitting N copies.  The ALTERNATIVES bind no
       variables (enforced at typecheck), but the ARM around them may
       (`P(x, 1 | 2)`, `{ code: 1 | 2, msg: m }`, `(1 | 2) as n`), and those
       binders live INSIDE the decision tree while the closure is created
       outside it — so they are passed as explicit join-point parameters. *)
    let wraps = ref [] in
    let rows = List.map (fun (br : Ast.branch) ->
        let body = lower_branch_body_with_pat env br.branch_pat br.branch_body in
        if pat_has_or br.branch_pat then begin
          let params = pat_binder_vars env br.branch_pat in
          let (clo_var, lambda_expr) = hoist_fallback_jp ~params body in
          wraps := (clo_var, lambda_expr) :: !wraps;
          ([br.branch_pat],
           Tir.EApp (clo_var, List.map (fun v -> Tir.AVar v) params))
        end else ([br.branch_pat], body)) branches in
    let tree = compile_matrix env [scrut] rows None in
    List.fold_left (fun acc (clo_var, lambda_expr) ->
      bind_jp clo_var lambda_expr acc) tree !wraps
  end else begin
    (* Guards present: compile each branch individually with fallthrough
       to the remaining branches when the guard fails.

       The fallthrough expression ([rest_expr] = the lowering of the
       remaining arms) is referenced in TWO places per arm:
         1. the guard-fail default (the ECase's [Some ...] branch), and
         2. the pattern-fail fallback (passed to [compile_matrix]).
       Embedding [rest_expr] directly in both — and letting [compile_matrix]
       re-hoist a FRESH join point around it every level — duplicated the
       whole tail (panic bodies, "zero" bodies, and every deeper join point)
       once per arm, producing O(arms) join-point closures with byte-
       identical bodies.  Instead, hoist [rest_expr] into ONE 0-arg join
       point and reference the SAME [EApp(clo_var, [])] in both spots, so the
       tail body is emitted once.  We call [compile_matrix_impl] directly
       (not [compile_matrix]) with the already-hoisted call so the fallback
       is not re-hoisted into a second join point.

       The join point is only materialized when the tail is actually
       reachable — i.e. the arm has a guard (guard may fail) or a non-trivial
       pattern (pattern may not match).  An unguarded, trivial (wildcard/var)
       final arm always matches, so its tail is dead and no closure is
       emitted for it. *)
    let rec go = function
      | [] -> Lower_state.nonexhaustive_panic ()  (* every branch's guard failed *)
      | (br : Ast.branch) :: rest ->
        let rest_expr = go rest in
        (* Register pattern-bound names while lowering the body and guard
           so that [resolve_use_alias] treats them as locals. *)
        let pat_names = collect_pat_names br.branch_pat in
        let saved_shadowed = List.filter_map (fun (name, _) ->
            match Hashtbl.find_opt Lower_state._fn_param_types name with
            | Some ty -> Some (name, ty)
            | None -> None) pat_names in
        List.iter (fun (name, sp) ->
          Hashtbl.replace Lower_state._fn_param_types name (Lower_state.ty_of_span env sp)) pat_names;
        let body = lower_expr env br.branch_body in
        (* An or-pattern's arm body is referenced once per alternative after
           [expand_or_rows] (inside [compile_matrix_impl]) splits the row.
           Hoist it into a shared join point first, exactly as the no-guard
           fast path above does (including the arm's own binders as explicit
           parameters — the closure is bound outermost, outside the scope of
           every binding the decision tree introduces), rather than emitting
           N copies.  Note the GUARD is not hoisted: it stays inside the tree
           via [guarded_body], so it reads the binders directly. *)
        let (body, or_wrap) =
          if pat_has_or br.branch_pat then
            let params = pat_binder_vars env br.branch_pat in
            let (clo_var, lambda_expr) = hoist_fallback_jp ~params body in
            (Tir.EApp (clo_var, List.map (fun v -> Tir.AVar v) params),
             fun e -> bind_jp clo_var lambda_expr e)
          else (body, fun e -> e)
        in
        let guard_expr_opt = Option.map (lower_expr env) br.branch_guard in
        List.iter (fun (name, _) -> Hashtbl.remove Lower_state._fn_param_types name) pat_names;
        List.iter (fun (name, ty) ->
          Hashtbl.replace Lower_state._fn_param_types name ty) saved_shadowed;
        (* The tail is reachable iff the guard can fail OR the pattern can
           fail to match. *)
        let needs_fallback =
          br.branch_guard <> None || not (is_trivial_pat br.branch_pat) in
        let (fallback_opt, wrap) =
          if needs_fallback then
            let (clo_var, lambda_expr) = hoist_fallback_jp rest_expr in
            (Some (Tir.EApp (clo_var, [])),
             fun e -> bind_jp clo_var lambda_expr e)
          else
            (None, fun e -> e)
        in
        let guarded_body = match guard_expr_opt with
          | None -> body
          | Some guard_expr ->
            let gv : Tir.var = { v_name = Lower_state.fresh_name "guard";
                                 v_ty = Tir.TBool; v_lin = Tir.Unr } in
            let guard_fail = match fallback_opt with
              | Some call -> call
              | None -> Lower_state.nonexhaustive_panic () in
            Tir.ELet (gv, guard_expr,
              Tir.ECase (Tir.AVar gv,
                [{ br_tag = Tir_names.bool_lit_tag true; br_vars = []; br_body = body }],
                Some guard_fail))
        in
        or_wrap (wrap (compile_matrix_impl env [scrut]
                [([br.branch_pat], guarded_body)] fallback_opt))
    in
    go branches
  end
