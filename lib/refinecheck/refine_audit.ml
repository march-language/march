(** Refinement coverage audit -- Task 1: enumerate every declared refinement
    occurrence. See the .mli for the public contract and design rationale.

    This is a FORK of the existing whole-type traversal in [Refine_check]
    ([warn_predicate_ty], [warn_predicate_expr_tys], [warn_predicate_decls],
    around [lib/refinecheck/refine_check.ml:668-936]), not a wrapper around
    it: that traversal emits diagnostics and deliberately skips positions
    (a type definition's record fields and variant arguments, an actor
    handler's parameter types, an actor's state fields) on grounds the
    design doc's nested-refinement todo falsifies. This traversal must cover
    all of those, so it is its own copy rather than a caller of the warning
    walk. Where the shapes coincide (decl and expr recursion) the structure
    is kept line-for-line with the original so the two do not silently
    drift apart. *)

module A = March_ast.Ast

type position =
  | Param of string * int
  | Return of string
  | Let_annot of string
  | Field of string * string
  | Variant_arg of string * string * int
  | Impl_ty of string
  | Type_arg
  | Arrow_domain
  | Arrow_codomain
  | Lambda_param of int
  | Expr_annot
  | Sig_fn of string
  | Extern_fn of string
  | Iface_method of string
  | Actor_handler_param of string * int

type nesting = Outermost | Nested

(* Which of the checker's three call-site machineries, if any, a [Param] or
   [Return] site's enclosing function definition is actually visible to.
   [scope_add_param] / [sig_of_clause] (parameter obligations) and
   [check_fn_post_verdict] (return postconditions) are reached ONLY from
   [visit_fn], which [visit_decl] calls exactly twice: once for [A.DFn], once
   per [A.DImpl] method (`refine_check.ml`'s [visit_decl]). A block-level
   [A.ELetFn] is never handed to either. An [A.DImpl] method additionally
   needs a MODULE-LEVEL judgement ([contract_is_enforced], keyed on whether
   the method's bare name is adoptable) before its PARAMETER refinements are
   assumed at all -- a single [site] cannot answer that, so [classify] never
   claims [Enforced] for one; see [classify]'s [Param] rule and Task 2's
   review, finding 6. *)
type fn_origin = Top_level_fn | Impl_method_fn | Local_fn

type site = {
  span : A.span;
  predicate : string;
  position : position;
  origin : position;
  nesting : nesting;
  origin_ty : A.ty;
  origin_fn : A.fn_def option;
  fn_origin : fn_origin option;
      (** [Some _] only for a [Param] or [Return] site whose declared type
          came from an actual function definition's parameter list or return
          annotation (see [walk_fn] / the [ELetFn] arm of [walk_expr]); [None]
          for every other position. *)
}

type disposition =
  | Enforced
  | Inert_warned of string
  | Unenforced of string

(* -- Span and name helpers ------------------------------------------------ *)

(* The span of a predicate expression, used as every site's [span] (see the
   .mli). Exhaustive over [A.expr] so a new expression form is forced to say
   what its span is here rather than silently falling through to a dummy
   one. [EResultRef] is the one constructor with no source span of its own
   at all: it is REPL-only magic ("v" / "v(N)") that the grammar reachable
   from [March_parser.Parser.module_] never produces, so it cannot appear in
   a refinement predicate parsed from source. [Ast.dummy_span] is the
   existing precedent for this exact case (see
   [lib/typecheck/typecheck_types.ml] and [lib/refactor/refactor.ml]), used
   here only because no real span exists to use, not as a shortcut around
   finding one. *)
let expr_span (e : A.expr) : A.span =
  match e with
  | A.ELit (_, sp)
  | A.EApp (_, _, sp)
  | A.ECon (_, _, sp)
  | A.ELam (_, _, sp)
  | A.EBlock (_, sp)
  | A.ELet (_, sp)
  | A.EMatch (_, _, sp)
  | A.ETuple (_, sp)
  | A.ERecord (_, sp)
  | A.ERecordUpdate (_, _, sp)
  | A.EField (_, _, sp)
  | A.EIf (_, _, _, sp)
  | A.ERestrict (_, _, sp) | A.EMock (_, _, _, sp)
  | A.ECond (_, sp)
  | A.EPipe (_, _, sp)
  | A.EAnnot (_, _, sp)
  | A.EHole (_, sp)
  | A.EAtom (_, _, sp)
  | A.ESend (_, _, sp)
  | A.ESpawn (_, sp)
  | A.EDbg (_, sp)
  | A.ELetFn (_, _, _, _, sp)
  | A.ELetQ (_, _, _, sp)
  | A.ELetStar (_, _, _, sp)
  | A.EAssert (_, sp)
  | A.ESigil (_, _, sp)
  | A.EProof (_, sp) -> sp
  | A.ERefineMsg (_, _, sp) -> sp
  | A.EVar n -> n.A.span
  | A.EResultRef _ -> A.dummy_span

(* A human-readable label for a binder pattern, used only for [Let_annot]'s
   name. The overwhelmingly common case is a bare variable; other patterns
   fall back to a placeholder rather than fabricating a name. *)
let pat_name (p : A.pattern) : string =
  match p with
  | A.PatVar n -> n.A.txt
  | A.PatWild _ -> "_"
  | A.PatCon (n, _) -> n.A.txt
  | A.PatAtom (a, _, _) -> ":" ^ a
  | A.PatAs (_, n, _) -> n.A.txt
  | A.PatTuple _ | A.PatLit _ | A.PatRecord _ | A.PatOr _ -> "<pattern>"

(* -- The type walk --------------------------------------------------------- *)

(* Forks [warn_predicate_ty] (refine_check.ml). [origin] is the
   declaration-level label the walk STARTED from at this type (which
   function, which field, which sig entry, ...) and never changes for the
   whole recursion through one declared type -- it is set once at each entry
   point ([start] below) and threaded unchanged. [pos] is the STRUCTURAL
   position label in force at this point of the recursion: it starts equal
   to [origin] and is relabelled as the walk descends into a [TyCon]
   argument or either side of a [TyArrow]. [depth] is the traversal's own
   recursion depth WITHIN this declared type, 0 at the position's own top.
   [depth] is what [nesting] is derived from -- never re-inspecting the type
   afterwards.

   The two labels answer different questions and Task 2 needs both: [origin]
   answers "does an existing inert-signature warning already cover this
   declaration", which does not care how deep the refinement sits (a `sig`
   or `interface` entry's WHOLE type is one inert unit, and the warning that
   says so, [warn_sig_fn_refinement] / [warn_iface_method_refinement] /
   [warn_extern_fn_refinement], fires from [ty_has_refinement]
   (refine_check.ml:685), which is depth-blind by design). [pos] answers
   "what specific type-shape sits immediately around this refinement", which
   is what [Type_arg] / [Arrow_domain] / [Arrow_codomain] name and what a
   per-site output line needs to describe a nested hole precisely.

   [TyTuple], a nested record field, and [TyLinear] have no dedicated
   structural tag, so a refinement below one of those keeps whatever [pos]
   was already in force; only its [nesting] moves to [Nested] once
   [depth > 0]. [origin] is never affected by any of this. *)
let rec walk_ty (sites : site list ref) ~(origin : position) ~(origin_ty : A.ty)
    ~(origin_fn : A.fn_def option) ~(fn_origin : fn_origin option) (pos : position)
    (depth : int) (t : A.ty) : unit =
  match t with
  | A.TyRefine (base, _binder, pred) ->
    let nesting = if depth = 0 then Outermost else Nested in
    sites :=
      { span = expr_span pred;
        predicate = Refine_scope.pred_str pred;
        position = pos;
        origin;
        nesting;
        origin_ty;
        origin_fn;
        fn_origin
      }
      :: !sites;
    walk_ty sites ~origin ~origin_ty ~origin_fn ~fn_origin pos (depth + 1) base
  | A.TyCon (_, args) ->
    List.iter (walk_ty sites ~origin ~origin_ty ~origin_fn ~fn_origin Type_arg (depth + 1)) args
  | A.TyArrow (a, b) ->
    walk_ty sites ~origin ~origin_ty ~origin_fn ~fn_origin Arrow_domain (depth + 1) a;
    walk_ty sites ~origin ~origin_ty ~origin_fn ~fn_origin Arrow_codomain (depth + 1) b
  | A.TyTuple ts ->
    List.iter (walk_ty sites ~origin ~origin_ty ~origin_fn ~fn_origin pos (depth + 1)) ts
  | A.TyRecord fs ->
    List.iter
      (fun (_, t) -> walk_ty sites ~origin ~origin_ty ~origin_fn ~fn_origin pos (depth + 1) t)
      fs
  (* A linearity wrapper is transparent to the value's refinement (every
     extractor strips it — [Refine_scope.unlinear], plan phase 4), so it does
     not deepen the nesting: `linear {Int | _ > 0}` is an outermost
     refinement, enforced exactly like `{Int | _ > 0}`. *)
  | A.TyLinear (_, t) | A.TyScoped t | A.TyNeeds (t, _) -> walk_ty sites ~origin ~origin_ty ~origin_fn ~fn_origin pos depth t
  | A.TyChan _ | A.TyVar _ | A.TyNat _ | A.TyNatOp _ -> ()

(* Entry point for a declared type: [pos] IS the origin here, by
   definition -- this is the top of the declared type at this declaration
   position, before any structural relabelling has had a chance to happen.
   [origin_ty] is [t] itself, captured once here and threaded unchanged
   through the whole recursive walk of this declared type -- Task 2's
   [classify] needs the UNMODIFIED declared type to hand to [refined_param_ty]
   / [refined_scope_ty], which each expect exactly the shape a parameter's or
   a let-binding's OWN annotation has, not a sub-form reached by descending
   into it. [origin_fn] is [None] unless the caller is walking a real
   [A.fn_def] whose return type this is (see [walk_fn]'s [Return] call); it
   answers whether an extractor can even be consulted, not just what it says,
   for the block-level [A.ELetFn] case where none of the checker's
   postcondition machinery is ever invoked (see [walk_expr]'s [ELetFn] arm and
   [classify]'s [Return] rule). [fn_origin] is the analogous marker for a
   [Param] site: [Some Top_level_fn] / [Some Impl_method_fn] / [Some Local_fn]
   from [walk_fn] / the [ELetFn] arm, [None] for every non-function
   position. *)
let start ?(origin_fn : A.fn_def option = None) ?(fn_origin : fn_origin option = None)
    (sites : site list ref) (pos : position) (t : A.ty) : unit =
  walk_ty sites ~origin:pos ~origin_ty:t ~origin_fn ~fn_origin pos 0 t

(* -- The expression walk ---------------------------------------------------- *)

(* Forks [warn_predicate_expr_tys] (refine_check.ml) line-for-line: same
   traversal, but every leaf that walk feeds to [warn_predicate_ty] this one
   feeds to [start] with an appropriate top-level [position] instead. *)
let rec walk_expr (sites : site list ref) (e : A.expr) : unit =
  let ge = walk_expr sites in
  match e with
  | A.ELit _ | A.EVar _ | A.EHole _ | A.EResultRef _ -> ()
  | A.EApp (f, args, _) -> ge f; List.iter ge args
  | A.ECon (_, es, _) | A.EAtom (_, es, _) | A.ETuple (es, _) -> List.iter ge es
  | A.ELam (ps, body, _) ->
    List.iteri (fun idx (p : A.param) -> Option.iter (start sites (Lambda_param idx)) p.A.param_ty) ps;
    ge body
  | A.EBlock (es, _) -> List.iter ge es
  | A.ELet (b, _) ->
    Option.iter (start sites (Let_annot (pat_name b.A.bind_pat))) b.A.bind_ty;
    ge b.A.bind_expr
  | A.EMatch (e, brs, _) ->
    ge e;
    List.iter
      (fun (br : A.branch) ->
        Option.iter ge br.A.branch_guard;
        ge br.A.branch_body)
      brs
  | A.ERecord (fs, _) -> List.iter (fun (_, e) -> ge e) fs
  | A.ERecordUpdate (e, fs, _) -> ge e; List.iter (fun (_, e) -> ge e) fs
  | A.EField (e, _, _) -> ge e
  | A.EIf (c, t, e, _) -> ge c; ge t; ge e
  | A.ERestrict (es, b, _) -> List.iter ge es; ge b
  | A.EMock (es, h, b, _) -> List.iter ge (es @ [ h ]); ge b
  | A.ECond (arms, _) -> List.iter (fun (c, b) -> ge c; ge b) arms
  | A.EPipe (a, b, _) -> ge a; ge b
  | A.EAnnot (e, t, _) -> ge e; start sites Expr_annot t
  | A.ESend (a, b, _) -> ge a; ge b
  | A.ESpawn (e, _) -> ge e
  | A.EDbg (eo, _) -> Option.iter ge eo
  | A.ELetFn (n, ps, ret_ty, body, sp) ->
    (* A block-level named function. There is no dedicated position for
       this in the design's [position] type, so it reuses [Param]/[Return]
       under the local function's own name, exactly as a top-level [DFn]
       would: qualitatively the same position, just reached through an
       expression rather than a decl.

       Since 2026-09-13 (plan phase 1) the checker hands a local function to
       the SAME machinery a top-level one gets: [Refine_check.visit_local_fn]
       synthesises the [A.fn_def] below ([Refine_post.local_fn_def]), runs
       [check_fn_post_verdict] on it for the return refinement, and
       registers [sig_of_fn] of it in [cbenv] so every direct `helper(...)`
       after it is obliged. So the [Return] site carries that synthesised
       definition as its [~origin_fn], and [classify] consults
       [return_refine_ext] on it exactly as for a [DFn]; the [Param] sites
       keep [~fn_origin:Local_fn] as provenance, which [classify] now treats
       like [Top_level_fn]. *)
    let fd = Refine_post.local_fn_def n ps ret_ty body sp in
    List.iteri
      (fun idx (p : A.param) ->
        Option.iter (start sites ~origin_fn:(Some fd) ~fn_origin:(Some Local_fn) (Param (n.A.txt, idx))) p.A.param_ty)
      ps;
    Option.iter (start sites ~origin_fn:(Some fd) ~fn_origin:(Some Local_fn) (Return n.A.txt)) ret_ty;
    ge body
  | A.ELetQ (_, e1, e2, _) | A.ELetStar (_, e1, e2, _) -> ge e1; ge e2
  | A.EAssert (e, _) -> ge e
  | A.EProof (p, _) -> List.iter ge (A.proof_children p)
  | A.ESigil (_, e, _) -> ge e
  | A.ERefineMsg (e, _, _) -> ge e

(* -- The type-definition walk ----------------------------------------------- *)

(* [warn_predicate_decls] skips [DType]/[DAlwaysLinearType] entirely, on the
   ground that a refinement in a type definition is checked where it is
   used: the ground the design's nested-refinement todo falsifies. This
   walks a [type_def]'s record fields and variant arguments.

   [TDAlias] is not walked, and this is not a scoping choice: the parser
   never constructs [A.TDAlias] for anything a `type` declaration's grammar
   accepts. [lib/parser/parser.mly] builds every parsed `type` decl's
   [type_def] as either [TDVariant] (the general case, `parser.mly:960` and
   its production rules) or [TDRecord]; grepping the whole tree for
   [TDAlias] shows it constructed only outside the parser (desugar's
   identity mapping, dump, format, typecheck, lower). Concretely,
   `type Positive = {Int | _ > 0}` does not parse ("I got stuck here" at the
   `{`); the parenthesised, `linear`, tuple and arrow spellings are rejected
   the same way. A type constructor written as a variant argument, e.g.
   `type Positives = List({Int | _ > 0})`, DOES parse, but as a
   single-constructor [TDVariant], and IS enumerated, as
   [Variant_arg(Positives,List,0)]. So this arm is dead code today, kept
   here (rather than removed) only so the match stays exhaustive over
   [A.type_def] and a future grammar change that adds real alias support is
   forced to reconsider it instead of silently inheriting a no-op. *)
let walk_type_def (sites : site list ref) (type_name : string) (td : A.type_def) : unit =
  match td with
  | A.TDAlias _ -> ()
  | A.TDRecord fields ->
    List.iter (fun (f : A.field) -> start sites (Field (type_name, f.A.fld_name.A.txt)) f.A.fld_ty) fields
  | A.TDVariant variants ->
    List.iter
      (fun (v : A.variant) ->
        List.iteri
          (fun idx arg_ty -> start sites (Variant_arg (type_name, v.A.var_name.A.txt, idx)) arg_ty)
          v.A.var_args)
      variants

(* -- A function definition (shared by [DFn] and [DImpl]) -------------------- *)

let walk_fn (sites : site list ref) ~(fn_origin : fn_origin) (fd : A.fn_def) : unit =
  let fn_name = fd.A.fn_name.A.txt in
  (* [~origin_fn:(Some fd)] here (and only here): this is the one call to
     [start] whose [fd] is a REAL top-level or `impl` method definition, the
     exact shape [check_fn_post_verdict] consumes (called from [visit_fn],
     reached only through [A.DFn] / [A.DImpl] -- see [walk_decls]). The
     [ELetFn] arm of [walk_expr] below deliberately does NOT pass
     [~origin_fn], because a block-level function's return type is never
     handed to [check_fn_post_verdict] at all.

     [~fn_origin] distinguishes [Top_level_fn] from [Impl_method_fn]: the
     CALLER ([walk_decls]'s [A.DFn] / [A.DImpl] arms) knows which one this is,
     [walk_fn] itself does not need to, and only [classify]'s [Param] rule
     cares about the distinction (Task 2's review, finding 6 -- an `impl`
     method's parameter refinement is enforced only when the method's bare
     name is adoptable, a module-level fact no single [site] can determine,
     so [classify] must not claim [Enforced] for one). *)
  Option.iter (start sites ~origin_fn:(Some fd) ~fn_origin:(Some fn_origin) (Return fn_name)) fd.A.fn_ret_ty;
  List.iter
    (fun (c : A.fn_clause) ->
      List.iteri
        (fun idx (p : A.fn_param) ->
          match p with
          (* [~origin_fn] at a parameter too, for one reason only: the
             [Type_arg] rule reads an abstract-refinement slot
             (`acc : List(a[p])`, an accumulator helper's) under the
             function's own abstract refinements, as the checker does at a
             self-call; no other rule consults it for a [Param] site. *)
          | A.FPNamed p ->
            Option.iter (start sites ~origin_fn:(Some fd) ~fn_origin:(Some fn_origin) (Param (fn_name, idx))) p.A.param_ty
          | A.FPDefault (p, default_expr) ->
            Option.iter (start sites ~origin_fn:(Some fd) ~fn_origin:(Some fn_origin) (Param (fn_name, idx))) p.A.param_ty;
            walk_expr sites default_expr
          | A.FPPat _ -> ())
        c.A.fc_params;
      Option.iter (walk_expr sites) c.A.fc_guard;
      walk_expr sites c.A.fc_body)
    fd.A.fn_clauses

(* -- The declaration walk ----------------------------------------------------
   Exhaustive over [A.decl] with no wildcard, mirroring [warn_predicate_decls]'s
   own discipline: a new decl form must break this build, not silently drop
   out of the audit. The "not walked" block below is genuinely inert: none
   of those forms carries a type annotation or expression that could hold a
   refinement predicate, the same list [warn_predicate_decls] arrived at
   after probing [DSig]/[DExtern] out of it. *)
let rec walk_decls (sites : site list ref) (decls : A.decl list) : unit =
  List.iter
    (function
      | A.DFn (fd, _) -> walk_fn sites ~fn_origin:Top_level_fn fd
      | A.DMod (_, _, ds, _) -> walk_decls sites ds
      | A.DDescribe (_, ds, _) -> walk_decls sites ds
      | A.DImpl (idf, _) ->
        start sites (Impl_ty idf.A.impl_iface.A.txt) idf.A.impl_ty;
        List.iter (fun (_, fd) -> walk_fn sites ~fn_origin:Impl_method_fn fd) idf.A.impl_methods
      | A.DInterface (idf, _) ->
        List.iter
          (fun (m : A.method_decl) ->
            start sites (Iface_method m.A.md_name.A.txt) m.A.md_ty;
            Option.iter (walk_expr sites) m.A.md_default)
          idf.A.iface_methods
      | A.DLet (_, b, _) ->
        Option.iter (start sites (Let_annot (pat_name b.A.bind_pat))) b.A.bind_ty;
        walk_expr sites b.A.bind_expr
      (* [DType]/[DAlwaysLinearType]'s record fields and variant arguments
         were entirely absent from [warn_predicate_decls]'s walk. *)
      | A.DType (_, n, _, td, _) -> walk_type_def sites n.A.txt td
      | A.DAlwaysLinearType (_, _, n, _, td, _) -> walk_type_def sites n.A.txt td
      | A.DActor (_, actor_name, ad, _) ->
        walk_expr sites ad.A.actor_init;
        (* Actor state fields (`state { ... }`) are a [field list], the same
           shape a [TDRecord] uses, and were never walked at all: neither
           this module's own earlier revision nor [warn_predicate_decls]
           reached them. Reuse [Field] under the actor's own name, exactly
           as [walk_type_def] does for a record type. *)
        List.iter
          (fun (f : A.field) -> start sites (Field (actor_name.A.txt, f.A.fld_name.A.txt)) f.A.fld_ty)
          ad.A.actor_state;
        List.iter
          (fun (h : A.actor_handler) ->
            List.iteri
              (fun idx (p : A.param) ->
                Option.iter (start sites (Actor_handler_param (h.A.ah_msg.A.txt, idx))) p.A.param_ty)
              h.A.ah_params;
            walk_expr sites h.A.ah_body)
          ad.A.actor_handlers;
        (* A supervisor actor's declared child specs (`supervise { ... }`)
           carry their own field list, [sc_fields], same shape again. *)
        Option.iter
          (fun (sc : A.supervise_config) ->
            List.iter
              (fun (sf : A.supervise_field) ->
                start sites (Field (actor_name.A.txt, sf.A.sf_name.A.txt)) sf.A.sf_ty)
              sc.A.sc_fields)
          ad.A.actor_supervise;
        Option.iter (walk_expr sites) ad.A.actor_invariant
      | A.DApp (app, _) ->
        walk_expr sites app.A.app_body;
        Option.iter (walk_expr sites) app.A.app_on_start;
        Option.iter (walk_expr sites) app.A.app_on_stop
      | A.DTest (t, _) -> walk_expr sites t.A.test_body
      | A.DSetup (e, _) | A.DSetupAll (e, _) -> walk_expr sites e
      | A.DSig (_, sd, _) ->
        List.iter (fun ((fn_name : A.name), (t : A.ty)) -> start sites (Sig_fn fn_name.A.txt) t) sd.A.sig_fns
      | A.DExtern (ed, _) ->
        List.iter
          (fun (ef : A.extern_fn) ->
            let name = ef.A.ef_name.A.txt in
            (* Both params and return share ONE position tag: the
               [position] type gives [Extern_fn] a single string, no
               per-parameter index, matching [warn_extern_fn_refinement]'s
               own treatment of the whole extern signature as one inert
               unit. *)
            List.iter (fun (_, t) -> start sites (Extern_fn name) t) ef.A.ef_params;
            start sites (Extern_fn name) ef.A.ef_ret_ty)
          ed.A.ext_fns
      (* -- Not walked. Named so a new decl form breaks the build. --
         Genuinely inert: none of these carries a type annotation or
         expression that can hold a refinement predicate. [DDeriving] and
         [DSatisfy] are desugared into [DImpl] before this ever runs. -- *)
      | A.DProtocol _ | A.DTransitions _
      | A.DNeeds _ | A.DProofCap _ | A.DOpts _
      | A.DDeriving _ | A.DSatisfy _
      | A.DUse _ | A.DAlias _ -> ())
    decls

let sites (decls : A.decl list) : site list =
  let acc = ref [] in
  walk_decls acc decls;
  List.rev !acc

(* -- Task 2: classification -------------------------------------------------

   [classify] never emits a diagnostic, touches no obligation ledger, and
   never invokes the solver: it calls the checker's own EXTRACTORS (which
   return an [option], no solving involved) and reports what they say, rather
   than restating their acceptance rules. Every module referenced below
   ([Refine_post], reached through [Refine_check]'s own include chain
   documented at the top of this file / the plan's Shared facts) is already a
   dependency of this library. *)

(* The reason a [Nested] site is unenforced, specialised by [position] when
   the structural container names something specific ([Type_arg],
   [Arrow_domain], [Arrow_codomain]), and falling back to rule 1's own literal
   wording otherwise (reached when [position] still equals [origin] despite
   being [Nested] -- below a [TyTuple] element, a nested [TyRecord] field, a
   [TyLinear] wrapper, or a further layer of a stacked refinement; see the
   .mli's [nesting] doc). *)
let nested_reason (pos : position) : string =
  match pos with
  | Type_arg ->
    "the refinement sits inside a type constructor's argument of a type with \
     no registered constructor model (every registered ADT — List, Option, \
     Result, a user variant, a stdlib type defined as one — carries element \
     contracts at a parameter, return, `let` annotation or field; see \
     Refine_scope.elem_refinement)"
  | Arrow_domain ->
    "the refinement sits in the domain of a function-typed value the checker \
     does not model: only a SINGLE-argument arrow at a function or lambda \
     parameter carries a domain contract (callback_sig_of_ty); a tupled or \
     curried domain, or an arrow at a `let` annotation, field, or return, \
     does not"
  | Arrow_codomain ->
    "the refinement sits in the codomain of a function-typed value the \
     checker does not model: only a SINGLE-argument arrow at a function or \
     lambda parameter carries a codomain contract (callback_sig_of_ty); an \
     arrow at a `let` annotation, field, or return, or with a tupled or \
     curried domain, does not"
  | Param _ | Return _ | Let_annot _ | Field _ | Variant_arg _ | Impl_ty _
  | Lambda_param _ | Expr_annot | Sig_fn _ | Extern_fn _ | Iface_method _
  | Actor_handler_param _ ->
    "below the outermost position of the declared type"

(* Rule 2's disposition for a `sig` / `extern` / `interface` entry: derived
   from [Refine_post.ty_has_refinement], the WARNING's own condition, rather
   than asserted -- Task 2's review, finding 2. Narrowing [ty_has_refinement]
   (e.g. no longer descending into a [TyCon] argument) silently stops the
   warning from firing for a nested refinement in one of these three
   positions; deriving from the same predicate means that exact regression
   reddens [audit-classify] instead of leaving it green while the warning
   goes silent underneath it. Falls back to [Unenforced] -- not a guess -- if
   the audit found a refinement here that the warning's own condition somehow
   does not see, which would itself be worth investigating rather than
   papering over as [Inert_warned].

   Called as [Refine_post.ty_has_refinement], not [Refine_check.ty_has_refinement]:
   this module cannot depend on [Refine_check] at all -- [Refine_check] is the
   LAST link in [refine_check.ml]'s own [include] chain (it includes
   [Refine_post], which includes [Refine_call], ... down to [Refine_encode],
   where this function actually lives), so depending on [Refine_check] here
   would be a module dependency cycle within [march_refinecheck] (Task 2's
   re-review, finding 9, proved this with a real build). [Refine_post] is a
   link EARLIER in that same chain and exposes the identical function, since
   [include] re-exports it upward; [refine_check.mli]'s own
   [val ty_has_refinement] is unaffected and keeps re-exporting it too, so a
   caller going through either name sees the same function. *)
let inert_signature_verdict (warning_name : string) (subject : string) (site : site) : disposition =
  if Refine_post.ty_has_refinement site.origin_ty then
    Inert_warned
      (Printf.sprintf "%s: %s carries a refinement, and ty_has_refinement confirms the warning fires"
         warning_name subject)
  else
    Unenforced
      (Printf.sprintf
         "the audit found a refinement here that ty_has_refinement does not see, so %s will not fire \
          for %s -- this is itself a finding, not a guess"
         warning_name subject)

(* Does [t] hold the refinement whose predicate sits at [sp]? *)
let rec ty_holds_pred_at (sp : A.span) (t : A.ty) : bool =
  match t with
  | A.TyRefine (b, _, pred) -> expr_span pred = sp || ty_holds_pred_at sp b
  | A.TyCon (_, ts) | A.TyTuple ts -> List.exists (ty_holds_pred_at sp) ts
  | A.TyArrow (a, b) -> ty_holds_pred_at sp a || ty_holds_pred_at sp b
  | A.TyRecord fs -> List.exists (fun (_, t) -> ty_holds_pred_at sp t) fs
  | A.TyLinear (_, t) | A.TyScoped t | A.TyNeeds (t, _) -> ty_holds_pred_at sp t
  | A.TyChan _ | A.TyVar _ | A.TyNat _ | A.TyNatOp _ -> false

(* The declared type the [Type_arg] rule asks [elem_refinement] about: the
   site's origin type, except that a TUPLE return is modelled per component
   ([Refine_scope.ret_elems_of_ty], leftovers design 2026-10-18 §5.1), so a
   site there is asked about its OWN component.  A refinement in a component
   that is not an element return (`(Task({Int | p}), …)`) stays unenforced. *)
let type_arg_subject (site : site) : A.ty =
  let rec strip (t : A.ty) =
    match t with A.TyRefine (b, _, _) | A.TyLinear (_, b) -> strip b | t -> t
  in
  match site.origin, strip site.origin_ty with
  | Return _, A.TyTuple ts ->
    (match List.find_opt (ty_holds_pred_at site.span) ts with Some c -> c | None -> site.origin_ty)
  | _ -> site.origin_ty

(* [Refine_post.callback_sig_of_ty] of the site's arrow, read under the
   site's function's abstract refinements, as the checker reads it
   ([cb_add_param] inside that function's walk): a callback CHAIN is a
   signature only as a definer of one of them (review C2, 2026-10-21).  A
   block-level `fn`'s site is read under none, the conservative answer the
   [Type_arg] rule below gives it too. *)
let site_callback_sig (site : site) : Refine_post.fn_sig option =
  let saved = !Refine_post.current_abstracts in
  Refine_post.current_abstracts :=
    (match site.origin_fn, site.fn_origin with
     | _, Some Local_fn -> []
     | Some fd, _ -> Refine_abstract.names ~is_known:Refine_post.known_predicate_fn fd
     | None, _ -> []);
  Fun.protect ~finally:(fun () -> Refine_post.current_abstracts := saved)
    (fun () -> Refine_post.callback_sig_of_ty site.origin_ty)

let classify (site : site) : disposition =
  match site.origin with
  (* Rule 2, tried FIRST: a `sig` / `extern` / `interface` entry's WHOLE
     declared type is one inert unit as far as the existing warning is
     concerned, regardless of nesting -- see the .mli's [origin] doc and
     Task 1's review, finding 1. *)
  | Sig_fn name ->
    inert_signature_verdict "warn_sig_fn_refinement" (Printf.sprintf "the `sig` signature of `%s`" name) site
  | Extern_fn name ->
    inert_signature_verdict "warn_extern_fn_refinement"
      (Printf.sprintf "the `extern` signature of `%s`" name) site
  | Iface_method name ->
    inert_signature_verdict "warn_iface_method_refinement"
      (Printf.sprintf "the interface signature of `%s`" name) site
  (* A RELATION between element slots that is not well-formed (multi-arg
     design §1.4, W2/W4) is dropped by [Refine_scope.elem_app], so it is
     neither assumed nor obliged anywhere; [Refine_check.warn_predicate_ty]
     warns `refinement_unchecked` at exactly this predicate.  A well-formed
     relation is one contract site like a slot, enforced by the rule below. *)
  | (Param _ | Return _ | Let_annot _ | Field _ | Variant_arg _ | Actor_handler_param _)
    when site.position = Type_arg
         && List.exists (fun (sp, _) -> sp = site.span) (Refine_post.relation_issues_deep site.origin_ty) ->
    Inert_warned "refinement_unchecked: this relation between element slots is not checked, and the warning fires at it"
  (* Container subtyping (2026-09-13): a refinement one layer down inside a
     `List(…)` / `Option(…)` type argument, at a parameter, return, `let`
     annotation or field, IS enforced — every value flowing into the
     position owes an element obligation and every element taken out
     carries the fact ([Refine_scope.elem_refinement] is the single test of
     "does the checker model this container").  Tested before rule 1, which
     would otherwise call every [Nested] site unenforced. *)
  (* An element refinement over a type variable that applies one of the
     enclosing function's ABSTRACT refinements (`List({a | p(_)})`) is a slot
     only inside that function's own walk ([Refine_scope.abstract_tyvar_slot]):
     it is proved there, and instantiated at every call by
     [Refine_check.abstract_flow].  So ask [elem_refinement] under that
     function's abstract refinements, exactly as the checker does.
     A variant constructor's argument joined the list on 2026-10-29: its
     element slots are obliged at every `W(xs)` since then ([visit]'s [ECon]
     arm, [Refine_check.check_field_elements]), as a record field's are; an
     actor handler's parameter likewise, at every construction of its
     message ([Refine_check.check_arg_elements]). *)
  | (Param _ | Return _ | Let_annot _ | Field _ | Variant_arg _ | Actor_handler_param _)
    when site.position = Type_arg
         && (let saved = !Refine_post.current_abstracts in
             Refine_post.current_abstracts :=
               (match site.origin_fn, site.fn_origin with
                (* A block-level `fn`'s element slots are read by the checker
                   under the ENCLOSING function's abstract refinements
                   ([Refine_check.visit_local_fn]), which this site does not
                   carry; asking under none is the conservative answer: a
                   concrete slot (`List({Int | _ > 0})`, whose every tail is
                   an element obligation since 2026-10-18, element-flow
                   phase 3) is Enforced, an abstract one reports
                   unenforced. *)
                | _, Some Local_fn -> []
                | Some fd, _ -> Refine_abstract.names ~is_known:Refine_post.known_predicate_fn fd
                | None, _ -> []);
             Fun.protect ~finally:(fun () -> Refine_post.current_abstracts := saved)
               (fun () -> Refine_post.elem_refinement (Some (type_arg_subject site)) <> None)) ->
    Enforced
  (* Arrow DOMAIN at a function or lambda parameter (P3 design §1a): a call
     through the parameter is checked against the domain refinement via the
     callback env ([cb_add_param] / [callback_sig_of_ty]), and passing a
     callable there is checked at the pass site (contravariance, plan phase
     2).  Enforced whenever [callback_sig_of_ty] accepts the declared arrow —
     a single-argument arrow with a refined domain; a tupled or curried
     domain is not modelled, and rule 1 keeps saying so.  A `let` annotation
     is deliberately excluded: [cb_add_binding] reads only an ALIAS's target,
     never a declared arrow type. *)
  | (Param _ | Lambda_param _)
    when site.position = Arrow_domain
         && site_callback_sig site <> None ->
    Enforced
  (* Arrow CODOMAIN at a function or lambda parameter (P3 design §1b/§1c):
     the codomain refinement is the callback's postcondition inside the
     function ([callback_sig_of_ty] fills [ret]) and is obliged of every
     callable passed at the pass site ([check_pass_sites]'s covariant half). *)
  | (Param _ | Lambda_param _)
    when site.position = Arrow_codomain
         && (match site_callback_sig site with
             | Some { ret = Some _; _ } -> true
             | _ -> false) ->
    Enforced
  (* Rule 1: nesting, tested for everything rule 2 did not already dispose
     of. *)
  | (Param _ | Lambda_param _ | Return _ | Let_annot _ | Field _
    | Variant_arg _ | Impl_ty _ | Type_arg | Arrow_domain | Arrow_codomain
    | Expr_annot | Actor_handler_param _)
    when site.nesting = Nested -> Unenforced (nested_reason site.position)
  (* Rules 3-6: [nesting = Outermost] here, so [origin = position] (see the
     .mli), and every remaining case dispatches on the declaration-level
     kind. *)
  (* [Lambda_param] is ALWAYS [Unenforced], regardless of what
     [refined_param_ty] would say about its declared type: an [A.ELam]'s own
     parameter is never routed through [scope_add_param] / [sig_of_clause] at
     all (those consume an [A.fn_clause]'s params; a lambda has none), so no
     call site is ever obliged by it. Task 2's review, finding 4. *)
  | Lambda_param _ -> (
    (* Since 2026-09-13 (plan phase 2) a lambda's own parameter refinement
       obliges its callers: a `let`-bound lambda is registered in [cbenv]
       exactly like a block-level `fn` (direct calls), and passing ANY
       refined callable where a function type is expected is checked at the
       pass site (the expected domain must imply the refinement).  A lambda
       returned or stored, and called later through a field, is the same gap
       a top-level function has, and not a property of this site. *)
    match Refine_post.refined_param_ty (Some site.origin_ty) with
    | Some _ -> Enforced
    | None ->
      Unenforced
        "refined_param_ty does not accept this declared base type: only \
         an Int, a String, a Bool, a Float, or a registered record/ADT \
         base is scope-checked at a parameter")
  | Param _ -> (
    match site.fn_origin with
    (* A block-level function's parameter is obliged at every direct call
       `inner(...)` since 2026-09-13: [visit]'s [EBlock] walk registers the
       local's signature in [cbenv] (plan phase 1), the same route a refined
       callback parameter takes.  What [refined_param_ty] accepts is
       therefore enforced, exactly as for a top-level `fn`; a call through an
       ESCAPED copy of the local (`apply(inner, 0)`) is the same gap a
       top-level function has (phase 2), and is not a property of this site. *)
    | Some Local_fn | Some Top_level_fn -> (
      match Refine_post.refined_param_ty (Some site.origin_ty) with
      | Some _ -> Enforced
      | None ->
        Unenforced
          "refined_param_ty does not accept this declared base type: only \
           an Int, a String, a Bool, a Float, or a registered record/ADT \
           base is scope-checked at a parameter")
    (* Since 2026-09-13 (plan phase 5) an `impl` method's parameter
       refinement obliges its callers whether or not the method's bare name
       is adoptable: an unambiguous name resolves as before, and an
       ambiguous one is resolved by the FIRST argument's type from the
       typechecker's [type_map] (the rule compilation uses).  A call whose
       receiver type is unknown to the typechecker is a RECORDED skip, never
       silence.  The body still assumes the refinement only when the name
       is adoptable; the audit classifies the contract, and the contract is
       now enforced at every call the checker can attribute. *)
    | Some Impl_method_fn -> (
      match Refine_post.refined_param_ty (Some site.origin_ty) with
      | Some _ -> Enforced
      | None ->
        Unenforced
          "refined_param_ty does not accept this declared base type: only \
           an Int, a String, a Bool, a Float, or a registered record/ADT \
           base is scope-checked at a parameter")
    | None ->
      failwith
        "Refine_audit.classify: unreachable -- every Param site's fn_origin \
         is set by walk_fn or the ELetFn arm of walk_expr")
  | Return _ -> (
    match site.origin_fn with
    | None ->
      Unenforced
        "this is a block-level function's return type: check_fn_post_verdict \
         is reached only through visit_fn, which is called for A.DFn and \
         A.DImpl, never for a local A.ELetFn, so no extractor is ever \
         consulted for this position"
    | Some fd -> (
      (* An `@[assume]`d return refinement is ASSUMED at every call site
         ([Refine_post.check_fn_post_verdict]); it is a fact the program
         takes on faith, counted under `trusted`, and never a hole. *)
      (* [Refine_post.return_refinement_checked] is [check_fn_post_verdict]'s
         own routing: a `{List(_) | …}` return whose predicate has no
         `elts`/`keys` goes to Tier 2 (not the direct path), and Tier 2 checks
         every body of a signature [post_induction_shape] accepts (since
         2026-10-24; before, only a constructor literal or a parameter
         match).  A signature it declines files a recorded skip. *)
      if Refine_post.return_refinement_checked fd then Enforced
      else
        Unenforced
          "the return refinement is routed to no path that checks it: it matches \
           neither return_refine_ext's direct bases (Int, Bool, Float, String, a \
           registered record, or a List predicate using elts/keys) nor a Tier 2 \
           signature check_post_induction accepts (a single guardless clause \
           returning a non-record ADT with a usable predicate and a measure \
           declared over it); it files a recorded skip -- sensitive to \
           --no-measure-axioms, which empties measure_preamble_sorts"))
  | Let_annot _ -> (
    match Refine_post.refined_scope_ty (Some site.origin_ty) with
    | Some _ -> Enforced
    | None -> Unenforced "refined_scope_ty does not accept this declared type at a local binding")
  (* Since 2026-09-13 (plan phase 4) a stored field is a contract on every
     CONSTRUCTION — a record literal, a `{ r with ... }` update, an actor's
     `init` and handler results, a variant constructor application — checked
     against a synthesised constructor signature
     ([Refine_scope.collect_ctor_sigs]), and a fact for every reader of the
     field ([Refine_scope.field_facts]).  What [refined_param_ty] accepts at
     the field's own type is enforced.  A program-wide bare-name clash
     (two constructors, or a constructor and an actor message, sharing a
     name) withdraws the contract, fail closed — a module-level fact this
     site cannot see, the same conservatism the handler rule documents. *)
  | Field _ | Variant_arg _ -> (
    match Refine_post.refined_param_ty (Some site.origin_ty) with
    | Some _ -> Enforced
    | None ->
      Unenforced
        "refined_param_ty does not accept this declared base type: only \
         an Int, a String, a Bool, a Float, or a registered record/ADT \
         base is checked at a stored field or constructor argument")
  | Impl_ty _ ->
    Unenforced
      "the type an `impl Iface(T)` block names is a type ascription, not a \
       value position the checker ever inspects for a refinement"
  | Expr_annot ->
    Unenforced
      "an EAnnot expression annotation is not read by any refinement \
       extractor: EAnnot is produced only by desugar's DApp handling and is \
       never scope-checked"
  | Actor_handler_param _ -> (
    (* Since 2026-09-13 (plan phase 3) a handler's parameter refinement
       obliges every construction of its message ([visit]'s [ECon] arm,
       against [Refine_scope.collect_handler_sigs]), and the handler body
       assumes it exactly then.  What [refined_param_ty] accepts is enforced;
       a program-wide bare-name clash (another handler or a variant
       constructor of the same name) withdraws the contract, fail closed —
       a module-level fact this site cannot see, the same conservatism the
       `impl`-method rule documents, accepted here because two handlers
       sharing a message name is a shadowing the typechecker itself does not
       flag. *)
    match Refine_post.refined_param_ty (Some site.origin_ty) with
    | Some _ -> Enforced
    | None ->
      Unenforced
        "refined_param_ty does not accept this declared base type: only \
         an Int, a String, a Bool, a Float, or a registered record/ADT \
         base is scope-checked at a parameter")
  (* [origin] is set only by [start], which is called exclusively with a
     declaration-level position -- never with [Type_arg], [Arrow_domain] or
     [Arrow_codomain] (see [walk_ty]: those three are only ever passed as the
     STRUCTURAL [pos] argument of a recursive call, never as [origin]). A
     [site] reaching this arm would violate that invariant; surfacing it as a
     hard failure is more useful than silently inventing a disposition for
     data this module never produces. *)
  | Type_arg | Arrow_domain | Arrow_codomain ->
    failwith
      "Refine_audit.classify: unreachable -- origin is never Type_arg / \
       Arrow_domain / Arrow_codomain"

(* -- Task 4 fix (whole-plan review, findings 1/2): desugar-dropped sites -- *)

(* Matching identity, justified:

   [origin] alone (the declaration-level position: for [Param]/[Return], the
   enclosing function's NAME plus, for [Param], its index) is necessary but
   not sufficient by itself, and neither is span alone. Concretely:

   - Span alone is not sufficient: [expand_defaults_decl] strips a
     [FPDefault] down to [FPNamed p] and keeps [p] -- the exact same record,
     same [param_ty], same span -- on the surviving mangled decl ([f$2]).
     Matching by span only would call that site "found" (same span exists
     post-desugar) and classify it exactly as it does today: [Enforced].
     That reproduces finding 1 verbatim. The part of [origin] that actually
     changes under this transform is the NAME ([f] becomes [f$2]), so the
     identity must be sensitive to it.
   - Name (via [origin]) alone is not sufficient in general -- a multi-clause
     function's [walk_fn] emits one [Param(name, idx)] per CLAUSE, so two
     distinct refinements (different predicate text) at the same [(name,
     idx)] are possible (a multi-head function whose several clauses refine
     the same parameter position differently). Predicate text disambiguates
     them without needing full span comparison, and also disambiguates a
     stacked refinement's two layers, which deliberately share one [origin]
     (see the [nesting] doc) but never share predicate text.

   So the key is [(origin, predicate)]: both must match exactly for a
   PRE-desugar site to count as still present POST-desugar.

   False-negative risk (a real hole reported [Enforced] because this rule
   wrongly calls it "found"): would require a desugar transform that
   preserves BOTH the exact enclosing name and the exact predicate text
   while still breaking enforcement. No such transform exists in this
   compiler: the fast path in [Desugar.desugar_fn_def] (a single trivial
   clause, no defaults) preserves the decl's name, every parameter's
   [param_ty], and every span verbatim, so a site matched under this rule
   through the fast path really is the same occurrence, still reachable
   under the name a caller would write.

   False-positive risk (a real, still-enforced occurrence reported
   Unenforced because this rule wrongly calls it "dropped"): would require a
   desugar transform that renames a user-callable declaration, or changes
   its parameter's declared type identity, WITHOUT any loss of enforcement
   -- e.g. a rewrite that also threads the new name through every call site
   so [origin]'s embedded name is the only thing that changed. No such
   transform exists in this repository for a declaration carrying a
   [Param]/[Return]/[Let_annot] refinement today: [expand_defaults_decl] is
   the only name-mangling transform touching a refinable function
   declaration, and it does NOT rewrite call sites at all (that absence is
   finding 1 itself, not a counterexample to it). The ordinary case --
   single trivial clause, no defaults, which is every real corpus site
   today -- goes through the fast path and is left completely unchanged, so
   it is always "found" here exactly as before. If a future desugar
   transform legitimately renames-and-keeps-enforced, this rule needs a
   matching exception the same way [classify] special-cases `impl` method
   adoptability; until one exists, treating "same origin, same predicate,
   different or absent post-desugar occurrence" as dropped is the correct
   default, not a false positive. *)
(* [Return] is a documented EXCEPTION to the "exact origin" rule above, for
   a reason grounded in how the checker actually enforces a postcondition:
   [check_fn_post_verdict] checks a function's return type against its OWN
   body, once, with no notion of a caller or a name a call site resolved
   through. A parameter's precondition is checked at every CALL SITE, which
   is why renaming the declaration (with no matching rename at call sites)
   breaks it -- [expand_defaults_decl] is exactly that. But
   [expand_defaults_decl]'s full-arity decl ([f$2]) keeps the ORIGINAL
   [fn_def]'s [fn_ret_ty] untouched apart from the enclosing rename, and its
   body still gets checked by [check_fn_post_verdict] regardless of what the
   decl is named -- [t9.march] in the whole-plan review confirms this
   directly (`f$2` does not satisfy its return type constraint`, exit 1: the
   postcondition IS enforced). Matching a [Return] site by NAME would
   therefore misreport this real, still-enforced case as dropped, which is
   exactly the "legitimate desugar rewrite that is genuinely still enforced"
   the review asks this rule to get right. So a [Return] site matches by
   PREDICATE TEXT ALONE, ignoring which function's name it is attached to
   post-desugar.

   Risk of dropping the name from a [Return] match: two unrelated
   functions' return refinements could coincide on predicate text (e.g.
   `_ > 0` on two different functions), which would let a genuinely dropped
   return refinement hide behind an unrelated survivor with the same text.
   No desugar transform in this compiler drops a [Return] site's predicate
   today (neither transform this fix targets touches [fn_ret_ty]: the
   multi-head merge rewrites only [fn_clauses], and [expand_defaults_decl]
   copies [fn_ret_ty] into every arity variant unchanged), so this is a
   theoretical false negative, not an observed one -- flagged here so a
   future desugar transform that DOES drop a return type is not assumed
   safe by this comment. -- [Param] (and every other position kind) keeps
   the exact-origin rule: its enforcement genuinely depends on call-site
   name resolution, which is precisely what a rename breaks. *)
type desugar_match_key =
  | By_predicate_only of string
  | By_origin of position * string

(* A default-argument function's arity variants are `f$N`; the checker
   resolves a call `f(...)` to `f$<arity>` since 2026-09-13
   ([Refine_resolve.resolve_call_arity]), so a [Param] site that survives
   under the mangled name IS still enforced and must match its pre-desugar
   original.  Only the mangle suffix is stripped — a user identifier cannot
   contain `$`. *)
let unmangle (name : string) : string =
  match String.index_opt name '$' with Some i -> String.sub name 0 i | None -> name

let desugar_match_key (s : site) : desugar_match_key =
  match s.origin with
  | Return _ -> By_predicate_only s.predicate
  | Param (n, i) -> By_origin (Param (unmangle n, i), s.predicate)
  | _ -> By_origin (s.origin, s.predicate)

let desugar_dropped ~(pre : site list) ~(post : site list) : site list =
  let post_keys = List.map desugar_match_key post in
  List.filter (fun s -> not (List.mem (desugar_match_key s) post_keys)) pre
