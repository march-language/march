(** Refinement checking, §12–§13: name resolution and argument reflection.

    Moved VERBATIM out of [Refine_check] (R3 of
    [specs/plans/2026-08-28-refine-check-decomposition.md]):

      §12 Name resolution: module paths, aliases, call targets
      §13 Reflecting actual arguments: fields, records, scalars

    §12 is the FOURTH fact channel — callee resolution.  Resolving a call the
    way the typechecker does (bare names bind to the nearest enclosing module
    that defines them, with shadowing) is what decides WHICH contract a call
    site is checked against, so a bug here silently checks the wrong function's
    preconditions.

    Note for anyone re-verifying this band: [scripts/refine-oracle.sh] is
    NOT sufficient here.  Forcing [term_fits_sort] to [false] leaves all 298
    of its accepting fixtures byte-identical while breaking the reject corpus
    (`dune build @types-check --force`).  Measured, not assumed. *)

include Refine_scope

(* =================================================================
   §12 Name resolution: module paths, aliases, call targets
   ================================================================= *)

(* ── Use/alias-aware call resolution ───────────────────────────────────────
   Resolve a call name the way the typechecker does: a bare name binds to the
   nearest enclosing module that defines it (lexical scope, with shadowing); an
   alias-qualified name (`alias X.Y as P` → `P.foo`) expands to the original; a
   `use`-imported bare name binds to the exporting module.  This replaces the
   previous "qualified key OR globally-unique bare name" matching, which dropped
   sibling calls on any cross-module name collision and never resolved aliased or
   `use`-imported names. *)
let dotted (path : A.name list) : string = String.concat "." (List.map (fun n -> n.A.txt) path)

type rctx = {
  modpath : string;                       (* enclosing module prefix, "" at top *)
  aliases : (string * string) list;       (* (alias short, original dotted prefix) *)
  (* (exporting module dotted, selector, scope) — [scope] is the modpath of
     the module that OWNS this `use` (recorded at [A.DUse]-gathering time,
     where [ctx.modpath] is exactly that module).  Needed because [ctx.uses]
     inherits into nested modules while declaration-list competition does
     not: without a scope tag, [resolve_call] cannot tell an inner module's
     own `use` from an enclosing one, and either always preferring defs over
     uses (the pre-fix bug: an enclosing def wrongly beats a nearer `use`) or
     always preferring uses over defs (the mirror-image bug: an outer `use`
     wrongly beats an inner module's own def) is wrong in one direction. *)
  uses : (string * A.use_selector * string) list;
  (* Names bound by an ENCLOSING BINDER (parameter, `let`, `let?`, lambda
     parameter, local `fn` name/parameter, `match` arm binder).  See
     [local_shadow]. *)
  locals : string list;
  (* The BINDING-SITE span of each enclosing binder that recorded one, most
     recent first — how a caller value's type is read from the typechecker's
     span table ([caller_sort_at]) without looking up an occurrence span
     (a synthesised `EVar` reuses its call's span).  Every [local_shadow]
     retires the names it is given from here too, so a rebinding that does
     not record a span leaves the name unknown (the `Int` default), never
     pointing at the outer binder's type. *)
  binds : (string * A.span) list;
  (* Checked statement facts collected while visiting an actor body, for
     the separate invariant and handler postcondition checks. *)
  actor_facts : (A.span, A.expr list) Hashtbl.t option;
}

let rctx0 = { modpath = ""; aliases = []; uses = []; locals = []; binds = []; actor_facts = None }

(* ── The FOURTH fact channel: callee resolution ────────────────────────────
   [scope], [path], [recenv] and [cbenv] each carry facts keyed by a variable
   NAME, and each one already retires a name a binding construct rebinds.  The
   GLOBAL DEFINITION TABLE consulted by [resolve_call] is a fact channel of
   exactly the same shape — "the name `f` denotes this contract" — and it needs
   exactly the same discipline:

     fn takepos(k : {Int | _ >= 0}) : Int do k end
     fn probe() : Int do
       let takepos = fn n -> n     -- a LOCAL, unrefined, that runs
       takepos(-3)                 -- must NOT be checked against the global
     end

   Resolving that call to the module-level `takepos` checks correct code
   against a contract it never touches — a false positive, the one failure
   this subsystem must never have.  So [rctx.locals] records every name an
   enclosing binder introduced, and [resolve_call] refuses to resolve one.

   Retiring a name here can only turn a check into a SKIP, never the reverse,
   so over-approximating [locals] is always safe. *)
let local_shadow ?(spans : (string * A.span) list = []) (ctx : rctx) (names : string list)
  : rctx =
  if names = [] then ctx
  else
    { ctx with
      locals = names @ ctx.locals
    ; binds =
        spans @ List.filter (fun (n, _) -> not (List.mem n names)) ctx.binds
    }

(* The binding spans of a pattern's variables (the name span the typechecker
   records each one's type under).  An or-pattern records none: its
   alternatives bind the name at different spans, and [local_shadow] still
   retires every name [pat_binders] lists, so the name is simply unknown. *)
let rec pat_binder_spans (p : A.pattern) : (string * A.span) list =
  match p with
  | A.PatVar n -> [ (n.A.txt, n.A.span) ]
  | A.PatAs (sub, n, _) -> (n.A.txt, n.A.span) :: pat_binder_spans sub
  | A.PatCon (_, ps) | A.PatAtom (_, ps, _) | A.PatTuple (ps, _) ->
    List.concat_map pat_binder_spans ps
  | A.PatRecord (fps, _) -> List.concat_map (fun (_, sub) -> pat_binder_spans sub) fps
  | A.PatOr _ | A.PatWild _ | A.PatLit _ -> []

(* The binding spans of a parameter list: a named parameter's name span (the
   key the typechecker records its type under); a pattern parameter, its
   pattern variables'. *)
let fnparam_spans : A.fn_param -> (string * A.span) list = function
  | A.FPNamed p | A.FPDefault (p, _) -> [ (p.A.param_name.A.txt, p.A.param_name.A.span) ]
  | A.FPPat pat -> pat_binder_spans pat

let param_spans (ps : A.param list) : (string * A.span) list =
  List.map (fun (p : A.param) -> (p.A.param_name.A.txt, p.A.param_name.A.span)) ps

let fnparam_binders : A.fn_param -> string list = function
  | A.FPNamed p | A.FPDefault (p, _) -> [ p.A.param_name.A.txt ]
  | A.FPPat pat -> pat_binders pat

(* Enclosing-module prefixes of [mp], innermost first: "A.B" -> ["A.B"; "A"; ""]. *)
let modpath_prefixes_memo : (string, string list) Hashtbl.t = Hashtbl.create 64

let modpath_prefixes (mp : string) : string list =
  (* A function of the path alone, asked for at every call the walk resolves. *)
  match Hashtbl.find_opt modpath_prefixes_memo mp with
  | Some ps -> ps
  | None ->
    let segs = if mp = "" then [] else String.split_on_char '.' mp in
    let n = List.length segs in
    let ps = List.init (n + 1) (fun i -> String.concat "." (List.filteri (fun j _ -> j < n - i) segs)) in
    Hashtbl.replace modpath_prefixes_memo mp ps;
    ps

(* Resolve a call name to a definition:
     Some (Some sig) -> a refined function (check it)
     Some None       -> a real but non-refined function (skip — no predicate)
     None            -> unresolved / external (skip)
   Only Some (Some sig) leads to a check, so a wrong resolution can at worst
   *skip* — it can never check against the wrong predicate. *)
(* [uses] by owning scope, each scope's in list order, for the list last
   asked about (by identity: a module's bodies all carry the same list).
   Every call the walk resolves asks at each enclosing prefix, and filtering
   the whole list each time was a string comparison per `use` per prefix. *)
let uses_index : ((string * A.use_selector * string) list * (string, (string * A.use_selector) list) Hashtbl.t) ref =
  ref ([], Hashtbl.create 1)

let uses_at (uses : (string * A.use_selector * string) list) (prefix : string) : (string * A.use_selector) list =
  if uses = [] then []
  else begin
    if fst !uses_index != uses then begin
      let tbl = Hashtbl.create 16 in
      (* Back to front, so each scope's list comes out in [uses] order. *)
      List.iter
        (fun (m, sel, scope) ->
          Hashtbl.replace tbl scope ((m, sel) :: Option.value ~default:[] (Hashtbl.find_opt tbl scope)))
        (List.rev uses);
      uses_index := (uses, tbl)
    end;
    Option.value ~default:[] (Hashtbl.find_opt (snd !uses_index) prefix)
  end

(* The KEY of [defs] a call resolves to.  It reads which keys [defs] has,
   never a value ([resolve_call]'s memo rests on that). *)
let resolve_def_key (ctx : rctx) (defs : (string, 'a) Hashtbl.t) (fname : string) : string option =
  let lookup k = if Hashtbl.mem defs k then Some k else None in
  let qualify p n = if p = "" then n else p ^ "." ^ n in
  let entry_member n = Option.bind (March_ast.Entry_module.member n) lookup in
  (* 0. A name an enclosing binder introduced is a LOCAL, not this module's
        function of that name — see [local_shadow].  Bail out before any
        lookup: the local shadows the global at every one of the three
        resolution steps below, alias- and `use`-imported names included. *)
  if List.mem fname ctx.locals then None
  else
  (* 1. Scope-aware walk: at each prefix `p` of [ctx.modpath], from innermost
        to outermost, that prefix's own DEFINITION wins first, then that
        SAME prefix's own `use`-imports, before falling outward to the next
        prefix.  This is what makes a nested `use` beat an enclosing
        definition (the fix — the `use` is recorded at the inner prefix, so
        it is consulted before the walk ever reaches the outer prefix that
        owns the shadowed definition) while an outer module's `use` still
        loses to an inner module's own definition (the inner prefix's own
        def is found before the walk ever reaches the outer prefix that owns
        the `use`). *)
  let use_at prefix =
    (* `use`-imported names are always bare (never dotted) — see the old
       step 3's guard, preserved here. *)
    if String.contains fname '.' then None
    else
      List.find_map
        (fun (m, sel) ->
          let imported =
            match sel with
            | A.UseAll -> true
            | A.UseNames ns -> List.exists (fun (n : A.name) -> n.A.txt = fname) ns
            | A.UseExcept ns -> not (List.exists (fun (n : A.name) -> n.A.txt = fname) ns)
            | A.UseSingle -> false
          in
          if imported then
            match lookup (qualify m fname) with
            | Some r -> Some r
            | None -> entry_member (qualify m fname)
          else None)
        (uses_at ctx.uses prefix)
  in
  match
    List.find_map
      (fun p -> match lookup (qualify p fname) with Some r -> Some r | None -> use_at p)
      (modpath_prefixes ctx.modpath)
  with
  | Some r -> Some r
  | None ->
    (* 2. Alias-qualified `P.rest` with `alias X.Y as P` -> `X.Y.rest`. *)
    let aliased =
      match String.index_opt fname '.' with
      | Some i ->
        let head = String.sub fname 0 i in
        let rest = String.sub fname (i + 1) (String.length fname - i - 1) in
        (match List.assoc_opt head ctx.aliases with
         | Some orig ->
           (match lookup (orig ^ "." ^ rest) with
            | Some r -> Some r
            | None -> entry_member (orig ^ "." ^ rest))
         | None -> None)
      | None -> None
    in
    (* 3. `Entry.f`, the entry module's own `f`, is keyed `f`. *)
    match aliased with Some r -> Some r | None -> entry_member fname

let resolve_call_gen (ctx : rctx) (defs : (string, 'a) Hashtbl.t) (fname : string) : 'a option =
  Option.bind (resolve_def_key ctx defs fname) (Hashtbl.find_opt defs)

(* The same resolution rule over any table keyed like [defs]:
   [Refine_param.resolve_key] asks it WHICH definition a call reaches. *)
(* [resolve_def_key] remembered per scope, for the table last asked about.
   The walk asks for the same few names again and again (an operator or a
   builtin misses at every enclosing prefix and every `use`), and each
   question built and hashed one string per prefix.

   Only the key is kept; the value is read on every call, because the gates
   replace values while they run (a postcondition dropped until it is
   proved).  The key depends on the scope and on which keys the table has.
   A table given to [resolve_call] is built by [collect_all_defs] or copied
   from one, and after that keys are replaced or added, never removed, so
   the same table (by identity) with the same length has the same keys.
   [Refine_param.key_tbl] does not qualify (it is reset and refilled in
   place), which is why [resolve_call_gen] itself remembers nothing.
   [ctx.locals] is not part of the scope: it is asked first, every time. *)
type key_scope = {
  ks_uses : (string * A.use_selector * string) list;
  ks_aliases : (string * string) list;
  ks_keys : (string, string option) Hashtbl.t;
}

type key_memo = {
  km_defs : (string, fn_sig option) Hashtbl.t;
  km_len : int;
  km_scopes : (string, key_scope) Hashtbl.t;  (* by [modpath] *)
}

let key_memo : key_memo ref =
  ref { km_defs = Hashtbl.create 1; km_len = 0; km_scopes = Hashtbl.create 1 }

(* A check of the memo, off unless this is set or [MARCH_REFINE_RESOLVE_CHECK]
   is in the environment: every remembered key is compared with a fresh
   resolution.  [resolve_checks] counts the comparisons that passed. *)
let resolve_check = ref (Sys.getenv_opt "MARCH_REFINE_RESOLVE_CHECK" <> None)
let resolve_checks = ref 0

let resolve_call (ctx : rctx) (defs : (string, fn_sig option) Hashtbl.t) (fname : string)
  : fn_sig option option =
  if List.mem fname ctx.locals then None
  else begin
    let len = Hashtbl.length defs in
    if !key_memo.km_defs != defs || !key_memo.km_len <> len then
      key_memo := { km_defs = defs; km_len = len; km_scopes = Hashtbl.create 64 };
    let scopes = !key_memo.km_scopes in
    let keys =
      match Hashtbl.find_opt scopes ctx.modpath with
      | Some ks when ks.ks_uses == ctx.uses && ks.ks_aliases == ctx.aliases -> ks.ks_keys
      | _ ->
        let ks = { ks_uses = ctx.uses; ks_aliases = ctx.aliases; ks_keys = Hashtbl.create 32 } in
        Hashtbl.replace scopes ctx.modpath ks;
        ks.ks_keys
    in
    let key =
      match Hashtbl.find_opt keys fname with
      | Some k ->
        if !resolve_check then begin
          if resolve_def_key ctx defs fname <> k then
            failwith ("Refine_resolve.resolve_call: the remembered key of `" ^ fname ^ "` is stale");
          incr resolve_checks
        end;
        k
      | None ->
        let k = resolve_def_key ctx defs fname in
        Hashtbl.replace keys fname k;
        k
    in
    Option.bind key (Hashtbl.find_opt defs)
  end

(* [resolve_call], then the DEFAULT-ARGUMENT arity variant.  A function with
   a defaulted parameter, `fn f(a : Int, b : {Int | b > 0} \\ 1)`, does not
   survive desugar under its own name: [Desugar.expand_defaults_decl]
   replaces it with `f$1` (a short wrapper supplying the default) and `f$2`
   (the full arity, keeping the refined parameter), and the runtime
   dispatches a call `f(1, 0)` to `f$2` by its ARGUMENT COUNT.  Until
   2026-09-13 the checker resolved only the spelling `f`, found nothing, and
   `f(1, 0)` obliged nobody (specs/todos/2026-09-03-desugar-dropped-…).
   Resolving `f$<arity>` after `f` is exactly the runtime's rule; the short
   wrapper `f$1` carries no refinement of its own and its internal call
   `f$2(a, 1)` is checked where it is written. *)
let resolve_call_arity (ctx : rctx) defs (fname : string) (arity : int) : fn_sig option option =
  match resolve_call ctx defs fname with
  | None -> resolve_call ctx defs (Printf.sprintf "%s$%d" fname arity)
  | r -> r

(* True iff a call written as the bare [name] from inside [ctx]'s module
   resolves to exactly [sg] — i.e. the contract every caller is obliged to
   establish IS this definition's.  Used to decide whether an `impl` method's
   parameter refinements may be assumed while walking its body; see
   [collect_all_defs]'s merge step for the cases where it is false. *)
let contract_is_enforced (ctx : rctx) defs (name : string) (sg : fn_sig) : bool =
  match resolve_call ctx defs name with
  | Some (Some found) -> found.refined = sg.refined
  | _ -> false

(* Populate [cbenv] from a LOCAL ALIAS of a named refined function (Task 2):
   only a bare-variable RHS that [resolve_call] resolves to a refined function
   counts — a call, a field access, or a lambda RHS is never chased, so the
   alias fact is only ever a straight rename of a known callee, never a guess
   about the shape of a computed value.  Shadowing happens FIRST, matching
   [scope_add_binding]/[recenv_add_binding]. *)
let cb_add_binding (ctx : rctx) (defs : (string, fn_sig option) Hashtbl.t) (cb : cbenv)
    (b : A.binding) : cbenv =
  let cb = cb_shadow cb (pat_binders b.A.bind_pat) in
  match b.A.bind_pat, b.A.bind_expr with
  | A.PatVar n, A.EVar { A.txt = fname; _ } ->
    (match resolve_call ctx defs fname with
     | Some (Some sg) -> (n.A.txt, sg) :: cb
     | _ -> cb)
  | _ -> cb

(* ── Annotated accumulators (fold-invariants design phase 4) ──────────────
   A fold-shaped call `g(…, fn (acc : {T | I}, x) -> …)` whose annotated
   accumulator [I] the walk PROVED to be an invariant (base and step,
   [Refine_check.annotated_invariant]) returns a value meeting [I]: the
   call's result is a [b] the callee held, and every one of those met [I]
   (the design's §2.2 induction, with [I] for the demand).  Filled by
   [Refine_check.visit] when it reaches the call, keyed by the lambda's span
   and checked against the lambda itself (physical equality), so a copy of
   the lambda substituted into another scope never matches; an unproved
   annotation is removed.  Cleared at the top of every function's walk
   ([Refine_check.visit_fn]), so an entry is only ever read by the walk that
   proved it, after the call was visited (a `let`-bound result; an inline
   use is checked before its arguments are visited and goes through the
   scalar demand entry instead).  A pure lookup: [postcond_of] stays
   solver-free. *)
let annotated_acc_facts : (A.span, A.expr * (string * A.expr * string option)) Hashtbl.t =
  Hashtbl.create 16

let annotated_acc_fact (args : A.expr list) : (string * A.expr * string option) option =
  if Hashtbl.length annotated_acc_facts = 0 then None
  else
    List.find_map
      (fun a ->
        match a with
        | A.ELam (_, _, sp) ->
          (match Hashtbl.find_opt annotated_acc_facts sp with
           | Some (lam, r) when lam == a -> Some r
           | _ -> None)
        | _ -> None)
      args

(* Resolve a call name and its actual arguments to the callee's return
   refinement, expressed entirely in the CALLER's namespace, or None.  This is
   the single place the usability filter is applied, so both use sites (a
   let-bound local and an inline argument) agree.

   [Closed]        the predicate mentions only the binder; it means the same
                   thing at every call site, so it is returned unchanged.
   [Relational ps] the predicate mentions parameters; the call's actuals are
                   substituted for them SIMULTANEOUSLY, so the result talks
                   about the caller's terms and the existing reflection
                   machinery needs no changes.
   [Unusable]      never propagated.

   Skip, don't guess: if any parameter the predicate mentions has no
   corresponding actual (arity mismatch, a pattern parameter, an omitted
   defaulted argument), propagation is abandoned for this call.  A partially
   substituted predicate would mix the callee's and caller's namespaces —
   exactly the conflation that has produced false positives here before.

   The other half of the filter is applied earlier: [gate_unverified_posts]
   has already cleared [ret] on every signature whose postcondition the
   definition side did not PROVE, so anything reaching here is a fact.

   The third component of the result is the returned value's SMT sort ([None]
   for Int); see [fn_sig.ret_sort] for why every consumer must branch on it. *)
(* A relational return's NAMED binder renamed to `_` before the actuals go
   in.  Every consumer reads both the binder and `_` as the returned value,
   so an actual that is a caller variable spelled like the binder (`inc(r)`
   against `{r : Int | r > x}`) would otherwise become the returned value
   too: `r > r`, a false assumption that proved anything (demand chains,
   2026-10-24).  `_` is no March variable, so no actual can mention it.  The
   element path ([Refine_check.instantiate_entry]) applies the same rule. *)
let binder_apart (b : string) (p : A.expr) : string * A.expr =
  if b = "_" then (b, p)
  else ("_", subst_params [ (b, A.EVar { A.txt = "_"; A.span = A.dummy_span }) ] p)

(* [sg]'s declared return instantiated at the call's actuals [args]: the
   [postcond_of_declared] rule for a resolved callee, shared with the
   induction hypothesis of termination phase 3 ([Refine_post.ih_at]), which
   names its callee by the call's span rather than by resolution. *)
let instantiate_ret (sg : fn_sig) (args : A.expr list) : (string * A.expr * string option) option =
    (match sg.ret with
     | Some (b, p) ->
       let srt = sg.ret_sort in
       let p = mark_multiset_ops p in
       (match classify_pred b sg.param_names p with
        | Closed -> Some (b, p, srt)
        | Unusable -> None
        | Relational ps ->
          (* Positional formal -> actual.  A formal recorded as "_" is a
             pattern parameter with no usable name; it can never be a member of
             [ps] (the classifier reads "_" as the binder), and mapping it would
             be meaningless, so it is excluded here too. *)
          let env =
            List.mapi (fun i n -> (n, List.nth_opt args i)) sg.param_names
            |> List.filter_map (function
                 | "_", _ | _, None -> None
                 | n, Some a -> Some (n, a))
          in
          (* A formal spelled twice (`fn two(a : Int, a : Int)`) has no one
             actual: the interpreter binds the first, compiled code the last
             (review C3), so the positional substitution means nothing. *)
          let twice p = List.length (List.filter (( = ) p) sg.param_names) > 1 in
          if List.exists twice ps then None
          else if List.for_all (fun p -> List.mem_assoc p env) ps then
            let b, p = binder_apart b p in
            Some (b, subst_params env p, srt)
          else None)
     | _ -> None)

let postcond_of_declared ?(cb : cbenv = []) (ctx : rctx) (defs : (string, fn_sig option) Hashtbl.t)
    (fname : string) (args : A.expr list) : (string * A.expr * string option) option =
  (* A callee the callee ENV knows — a refined callback parameter with a
     refined codomain, a local `fn` or `let`-bound lambda whose return was
     proved — carries a postcondition too (P3 design §1b).  Name resolution
     first, exactly as [visit]'s [EApp] arm orders them; the env only when
     the name resolves to nothing. *)
  let resolved =
    match resolve_call_arity ctx defs fname (List.length args) with
    | Some (Some sg) -> Some (Some sg)
    | Some None -> Some None
    | None ->
      (match List.assoc_opt fname cb with
       (* A callback CHAIN's signature ([chain_sig_of_ty], a definer of
          several arguments) gives a fact to a FULL call only: a partial
          call `keep(k)` is a function value, and gets none, whichever
          binders the definition names (review C2's minor). *)
       | Some sg when List.length sg.param_names >= 2 && List.length sg.param_names <> List.length args ->
         Some None
       | Some sg -> Some (Some sg)
       | None -> None)
  in
  match resolved with
  (* A BUILTIN resolves to nothing at all — it has no [fn_def] — so its
     contract, if it has one, comes from the table instead.  Checked after
     name resolution and the callee env, never before: a user function or a
     local binding that happens to share a builtin's spelling is the one the
     call actually reaches, and its contract must win.  The predicate is
     [Closed] by construction (the table admits only `_`-only predicates), so
     there are no actuals to substitute and no arity to agree on. *)
  | None when builtin_ret_refinement fname <> None ->
    (match builtin_ret_refinement fname with
     | Some (b, p) -> Some (b, p, None)
     | None -> None)
  | Some (Some sg) -> instantiate_ret sg args
  | _ -> None

(* A callee's proved declared return first; failing that, a proved annotated
   accumulator's invariant ([annotated_acc_facts]). *)
let postcond_of ?(cb : cbenv = []) (ctx : rctx) (defs : (string, fn_sig option) Hashtbl.t)
    (fname : string) (args : A.expr list) : (string * A.expr * string option) option =
  match postcond_of_declared ~cb ctx defs fname args with
  | Some r -> Some r
  | None -> annotated_acc_fact args

(* =================================================================
   §13 Reflecting actual arguments: fields, records, scalars
   ================================================================= *)

(* Fresh-name counter for SMT constants standing in for a call's return value.
   Monotonic per compilation; freshness is all that is required. *)
let ret_ctr = ref 0

(* [f] as one function's walk: its fresh result constants ([ret_ctr]) are
   numbered from 1 and its witness runs draw on a fresh budget
   ([Witness.wall_budget]), and the enclosing values come back after it.  So
   a function's VC text, its VC-cache keys and its witness verdicts depend on
   that function alone, not on which functions were walked before it
   (specs/progress/2026-11-29-refine-function-local-counters.md).  Two
   functions' constants never meet in one query: a query is built while
   walking one function, a callee's contract is instantiated at the call
   site with a constant minted in the CALLER's numbering, and every nested
   walk that answers a question about another function (the post / lemma
   scratch walks) runs in its own scope and returns only a verdict. *)
let with_fn_counters (f : unit -> 'a) : 'a =
  let saved_ctr = !ret_ctr and saved_budget = !Witness.wall_budget in
  ret_ctr := 0;
  Witness.wall_budget := Witness.initial_wall_budget;
  Fun.protect ~finally:(fun () -> ret_ctr := saved_ctr; Witness.wall_budget := saved_budget) f

(* ── Record reflection helpers ────────────────────────────────────────────
   Shared by the call-site (precondition) and return-site (postcondition)
   checks, so both sides map a record value and its field projections into SMT
   exactly the same way. *)

let record_ctor sort_name =
  match Hashtbl.find_opt adt_ctors sort_name with
  | Some [ctor] when Hashtbl.mem ctor_field_names ctor -> Some ctor
  | _ -> None

let record_selector ctor index = Printf.sprintf "%s_%d" ctor index

let select_record_field sort_name receiver field =
  let open Option in
  bind (record_ctor sort_name) (fun ctor ->
    bind (Hashtbl.find_opt ctor_field_names ctor) (fun names ->
      map (fun i -> Smt.App (record_selector ctor i, [receiver]))
        (List.find_index (String.equal field) names)))

(* v.fname becomes the selector applied to the term representing v. *)
let make_field_resolver (binder : string) (sort_name : string) (binder_term : Smt.term)
    : string -> string -> Smt.term option =
  fun varname fname ->
    if varname <> binder && varname <> "_" then None
    else select_record_field sort_name binder_term fname

(* Infer only the sorts needed to select a field from an already-encoded
   record. A selector is resolved relative to its receiver's constructor. *)
let rec record_term_sort sort_of_var = function
  | Smt.Const name -> sort_of_var name
  | Smt.Ctor (_, sort, _) -> Some sort
  | Smt.App (f, args) ->
    (match Reflect_state.sig_of f with
     | Some sg when sg.fs_nvars = 0 -> Some sg.fs_ret
     | _ ->
       match args with
       | [receiver] ->
         let open Option in
         (match record_term_sort sort_of_var receiver with
          | Some (Smt.SData (sort_name, [])) ->
            bind (record_ctor sort_name) (fun ctor ->
              bind (Hashtbl.find_opt ctor_field_sorts ctor) (fun sorts ->
                List.find_mapi (fun i sort ->
                  if f = record_selector ctor i then Some sort else None) sorts))
          | _ -> None)
       | _ -> None)
  | _ -> None

let project_record_field sort_of_var receiver field =
  match record_term_sort sort_of_var receiver with
  | Some (Smt.SData (sort_name, [])) -> select_record_field sort_name receiver field
  | _ -> None

(* Evaluate a field-selector application on a concrete constructor term.
   <ctor>_<idx>(App(ctor, args)) → args[idx] — enables concrete len evaluation
   through record field projections like State_1(State(1, Nil)) → Nil. *)
let rec selector_reduce (term : Smt.term) : Smt.term =
  match term with
  | Smt.App (selector, [ inner ]) when ctor_view inner <> None ->
    let ctor, args = Option.get (ctor_view inner) in
    let prefix = ctor ^ "_" in
    let plen = String.length prefix in
    if String.length selector > plen && String.sub selector 0 plen = prefix then
      match int_of_string_opt (String.sub selector plen (String.length selector - plen)) with
      | Some idx when idx >= 0 && idx < List.length args -> selector_reduce (List.nth args idx)
      | _ -> Smt.App (selector, [ inner ])
    else Smt.App (selector, [ inner ])
  | other -> other

(* Evaluate `len` on a concrete SMT list term (Nil / Cons / selector chain).
   Returns None for opaque (variable/unknown) terms — avoids quantifier-based
   axioms that would cause Z3 to return `unknown` instead of sat/unsat. *)
let rec concrete_len (term : Smt.term) : int option =
  match ctor_view (selector_reduce term) with
  | Some (c, []) when c = list_nil () -> Some 0
  | Some (c, [ _h; t ]) when c = list_cons () -> Option.map (( + ) 1) (concrete_len t)
  | _ -> None

(* Try to evaluate an axiom measure on a concrete SMT term.
   Uses selector_reduce to unfold record projections, then matches the
   constructor against known base cases (measure_base_cases).  For
   inductive cases we recurse up to a depth limit to avoid loops.
   Returns None if the term is opaque, not a base case, or too deep. *)
let concrete_measure_app (name : string) (arg_term : Smt.term) : int option =
  match Hashtbl.find_opt measure_base_cases name with
  | None -> None
  | Some bases ->
    let go term =
      match ctor_view (selector_reduce term) with
        | Some (ctor, []) ->
          (* Zero-arg constructor: look up in base cases *)
          List.assoc_opt ctor bases
        | Some (_ctor, _args) ->
          (* Multi-arg constructor: not a base case for simple measures;
             would need the step case — give up for now *)
          None
        | _ ->
          (* Non-App after selector_reduce: opaque (variable, literal, etc.).
             selector_reduce is a fixed point on non-App terms, so further
             recursion cannot reduce it — return None immediately. *)
          None
    in
    go arg_term

(* True when [t] is a WELL-SORTED term for a constructor field of [sort].

   This check is not cosmetic.  The scalar reflection declares every variable it
   meets as `SInt`, so a record field of a non-Int type bound to a variable
   (`{ port: 8080, name: n }` where `name : String` has SMT sort `Elem`) would
   build a constructor application whose argument sorts do not match the
   datatype declaration.  Z3 answers such a VC with an `(error …)` rather than
   sat/unsat, and that error desynchronises the long-lived `z3 -in` channel —
   silently disabling refinement checking for the REST of the compilation.  A
   malformed VC is therefore far worse than a skipped one, so any field we
   cannot place at its declared sort makes the whole record unreflectable.

   Int/Bool fields accept any scalar term except a constructor application;
   a datatype-sorted field accepts only a constructor OF THAT SORT (so
   `history: Nil` still reflects, while `history: xs` — an opaque variable —
   does not).

   The check RECURSES into a constructor's arguments, because a top-level fit
   is not enough: `history: Cons(1, Nil)` places a well-sorted `M_List`
   constructor at an `M_List` field, but `Cons`'s own head field is declared
   `Elem` (the built-in `List` is generic, so its element sort is opaque) and
   the scalar reflection hands it the integer `1`.  Z3 rejects `(Cons 1 Nil)`
   with a multi-line `(error …)`, which is the very desynchronisation this
   function exists to prevent — so a list literal with concrete elements makes
   the record unreflectable, and the call is skipped. *)
let rec term_fits_sort (sort : Smt.sort) (t : Smt.term) : bool =
  let is_ctor_app t = ctor_view t <> None in
  match sort with
  | Smt.SInt | Smt.SBool -> not (is_ctor_app t)
  (* A Float RECORD FIELD (its sort since 2026-11-09; `Elem` before): no
     term fits, so a literal is not reflected here and [opaque] decides what
     the field becomes.  Refusing the fit is the safe direction: the record is
     unreflectable rather than mis-sorted. *)
  | Smt.SFloat -> false
  (* These predicate-only sorts cannot occur in a runtime record field. *)
  | Smt.SSet _ | Smt.SMultiset _ -> false
  (* An uninstantiated type parameter never reaches a fit check. *)
  | Smt.SParam _ -> false
  | Smt.SData (s, _) ->
    (match ctor_view t with
     | Some (ctor, args) ->
       (match Hashtbl.find_opt adt_ctors s with
        | Some cs when List.mem ctor cs ->
          (* Every argument must sit at its own declared field sort.  An arity
             mismatch, or a constructor we have no field sorts for, is treated
             as a non-fit — again the skip direction. *)
          (match Hashtbl.find_opt ctor_field_sorts ctor with
           | Some fsorts when List.length fsorts = List.length args ->
             List.for_all2 term_fits_sort fsorts args
           | Some _ -> false
           | None -> args = [])
        | _ -> false)
     | _ -> false)

(* Reflect an ERecord literal as a constructor application in SMT.
   Fields are reordered to match the declaration order stored in ctor_field_names.
   Returns None if any field is MISSING. [reflect_field] checks the expression
   against its declared field sort before returning a term.

   [opaque] decides what happens to a field that is untranslatable, or that
   reflects to a term not WELL-SORTED at its declared sort (`history:
   Cons(1, Nil)`, `name: n` for a `String` `n`).  Without it — the default, and
   what the postcondition side keeps — the whole record reflects to None and
   the check is skipped, losing the perfectly checkable sibling fields with it.
   With it, the offending field is replaced by a FRESH constant that [opaque]
   mints and declares AT THAT FIELD'S DECLARED SORT.

   Why the substitution is sound *for the call-site check only*.  The stand-in
   carries no assumptions whatsoever, so it denotes an arbitrary value of the
   right sort and nothing can be concluded about it in either direction.  The
   call-site decision procedure reports only when `¬goal` is VERIFIED — valid
   for every assignment — so a goal that depends on the stand-in is never
   reported (nor ever discharged), while a goal that depends only on the
   reflected siblings is decided exactly as if the record had been fully known.

   It must NOT be used by [check_post]: with a concrete record in scope that
   check switches to "a SAT model is a definite violation", and a model free to
   assign the stand-in a bad value would then be reported as a counterexample
   even though the real field holds a fine value — a false positive.  Hence the
   argument is optional and the return side never passes it. *)
let reflect_record_literal ?(opaque : (Smt.sort -> Smt.term) option)
    (sort_name : string) (fields : (A.name * A.expr) list)
    (reflect_field : Smt.sort -> A.expr -> Smt.term option) : Smt.term option =
  match Hashtbl.find_opt adt_ctors sort_name with
  | Some [ ctor ] ->
    (match Hashtbl.find_opt ctor_field_names ctor, Hashtbl.find_opt ctor_field_sorts ctor with
     | Some fname_list, Some fsorts when List.length fname_list = List.length fsorts ->
       let field_map = List.map (fun (n, e) -> (n.A.txt, e)) fields in
       let in_order =
         List.filter_map (fun fname -> List.assoc_opt fname field_map) fname_list
       in
       if List.length in_order <> List.length fname_list then None
       else
         let reflected =
           List.map2
             (fun e s ->
               match reflect_field s e with
               | Some _ as t -> t
               | None -> Option.map (fun mk -> mk s) opaque)
             in_order fsorts
         in
         if List.exists Option.is_none reflected then None
         else Some (ctor_term sort_name ctor (List.filter_map Fun.id reflected))
     | _ -> None)
  | _ -> None

(* ── Reflect a scalar actual argument into (term, decls, assumptions) ─────── *)
(* [sort] is the SCALAR SMT sort the reflected value lives at — `Int` (the
   original and still the default), `Bool`, or `Float64`.  It is chosen from a
   DECLARED type by the caller, never inferred from the actual, and it governs
   both the declaration emitted for a variable and the one for a propagated
   postcondition's constant.  Getting it wrong puts one symbol at a sort its
   uses disagree with, which z3 rejects. *)
(* [foreign_var] / [foreign_measure]: how a name in a caller-scope refinement
   that is NOT that refinement's own subject resolves.

   `fn pick(n : Int, i : {Int | _ < n}) … at(n, i)` — the promise carried by `i`
   mentions `n`, a sibling PARAMETER. Until these existed, the resolver below
   mapped every non-subject name to [None], and [smt_of] fails on a sub-term, so
   ONE foreign name discarded the WHOLE predicate: the VC for `at(n, i)` was its
   negated goal and nothing else, satisfiable both ways, silently skipped. The
   identical fact arriving as a path guard (`if i < n do at(n, i)`) proved,
   because THAT channel has a full caller-namespace resolver — so the defect was
   never in the solver or the goal, only in which facts reached it.

   Defaulting both to [None] keeps every other caller byte-identical: only the
   call-site builder, which owns the caller namespace (sorts, string/record
   registries, the measure memo), passes them. *)
(* Set when a refined local's own fact did not translate and was left out of
   the query (phase 4 review): the constant is then unconstrained, so a model
   of it is not a counterexample the program can reach.  Read and reset by
   [Refine_call]'s definite-failure rule. *)
let scope_fact_dropped = ref false

let rec reflect_scalar
    ~(postcond : string -> A.expr list -> (string * A.expr * string option) option)
    ?(foreign_var : (string -> (Smt.term * (string * Smt.sort)) option) option)
    ?(foreign_measure : (string -> string -> Smt.term option) option)
    (* A measure over a NESTED call inside a callee's contract
       (`card(elts(Set.insert(…)))` in `Set.size`'s): the caller's own
       translation of that call, when it has one. *)
    ?(foreign_measure_call : (string -> string -> A.expr list -> Smt.term option) option)
    ?(foreign_field :
        (string -> string -> (Smt.term * (string * Smt.sort) list) option) option)
    (* The caller's list-length term for a list expression (`len$xs`, a
       literal's count, `len$t + 1` for `Cons(h, t)`), for `List.length(e)` in
       actual position — see that arm below.  Unset: no such reflection. *)
    ?(foreign_len : (A.expr -> Smt.term option) option)
    (* The caller's constant for a String literal (its `$strN`, declared and
       constrained by the caller), for a literal met at the String sort: a
       constructor field, `Ent("a", Done)`.  Unset: no such reflection. *)
    ?(foreign_str_lit : (string -> Smt.term option) option)
    ?(sort : Smt.sort = Smt.SInt) (sc : scope) (actual : A.expr)
  : (Smt.term * (string * Smt.sort) list * Smt.term list) option =
  let foreign_var = Option.value foreign_var ~default:(fun _ -> None) in
  let foreign_measure =
    Option.value foreign_measure ~default:(fun _ _ -> None)
  in
  let foreign_measure_call = Option.value foreign_measure_call ~default:(fun _ _ _ -> None) in
  (* A field read in ACTUAL position — `takepos(a.rem)`.  The caller supplies
     the same selector term its PATH conditions reflect `a.rem` to, so a guard
     (`if a.rem >= 0`) and this goal meet on one symbol; without it the field
     access reached [smt_of]'s default resolver, came back None, and took the
     whole obligation down with it as "unreflectable" — silently, since an
     undecidable obligation is accepted. Callers that cannot model the record
     leave it unset and get exactly the old behaviour. *)
  let foreign_field = Option.value foreign_field ~default:(fun _ _ -> None) in
  (* Reflect an expression with no scope help — also the fallback for a call
     whose callee has no usable postcondition. *)
  let plain e =
    let extra = ref [] in
    let resolve_field x fname =
      match foreign_field x fname with
      | Some (t, ds) ->
        List.iter (fun d -> if not (List.mem d !extra) then extra := d :: !extra) ds;
        Some t
      | None -> None
    in
    match smt_of ~vocab:false ~resolve_var:(fun _ -> None) ~resolve_measure:(fun _ _ -> None)
            ~resolve_field e with
    | Some t -> Some (t, !extra, [])
    | None -> None
  in
  match actual with
  | A.EVar { A.txt = x; _ } ->
    let xc = Smt.Const x in
    (match List.assoc_opt x sc with
     (* A refined local at the SAME scalar sort we are reflecting into (Int for
        the original `None` marker, Bool for `$Bool`): carry its own refinement
        as an assumption.  A scope entry at a DIFFERENT sort says nothing about
        the value at this one, and loading it would be ill-sorted, so it falls
        through to the unconstrained constant below. *)
     | Some (b, q, m) when scalar_sort_of_marker m = Some sort ->
       (* All three spellings of the refined value denote it: the anonymous `_`,
          the declared binder [b], and the variable's own name [x].  Matches
          [load_scope_measure_facts]'s [is_self_spelling] — the two sides of the
          same fact must accept the same spellings or they meet on different
          symbols. *)
       let extra = ref [] in
       let rv n =
         if n = b || n = "_" || n = x then Some xc
         else
           match foreign_var n with
           | Some (t, d) ->
             if not (List.mem d !extra) then extra := d :: !extra;
             Some t
           | None -> None
       in
       let assumptions =
         match smt_of ~resolve_var:rv ~resolve_measure:foreign_measure ~resolve_measure_call:foreign_measure_call q with
         | Some qa -> [ qa ]
         | None ->
           scope_fact_dropped := true;
           []
       in
       Some (xc, (x, sort) :: !extra, assumptions)
     | Some _ | None ->
       (* An ordinary variable: reflect it as a constant so a path-context
          guard about it can constrain it.  Without a guard it stays
          unconstrained and the definite-failure check keeps us silent. *)
       Some (xc, [ (x, sort) ], []))
  (* An infix operator is spelled as an application of its name.  Dispatching
     it as a named call sends it to [plain], whose variable resolver is
     hard-coded to None, so `n - 1` never reflected and the PREDICATE was
     blamed for a subject the caller never gave a chance to reflect.  Reflect
     the operands through this same function — same [sc]/[sort]/resolvers —
     so a guard on `n` reaches `n - 1`. Any operand that fails to reflect
     falls the WHOLE actual back to [plain], never a partial term.

     Scoped to [SInt]: `+`/`-`/`*` are numeric-polymorphic
     ([poly1_num]), so at [SFloat] this same shape would build
     [Smt.Add]/[Sub]/[MulLit] over Float64 — symbolic float arithmetic the
     design deliberately does not reflect (see the plan's Scope section).
     Falling through to [plain] here keeps a non-Int actual on EXACTLY the
     pre-existing path (whatever slug it reported before this arm existed),
     rather than moving it to a different wrong slug (`sort-conflict` /
     `float-sort-gate`). *)
  | A.EApp (A.EVar { A.txt = ("+" | "-") as op; _ }, [ a; b ], _) when sort = Smt.SInt ->
    (match
       reflect_scalar ~postcond ~foreign_var ~foreign_measure ~foreign_measure_call ~foreign_field ?foreign_len ?foreign_str_lit ~sort sc
         a,
       reflect_scalar ~postcond ~foreign_var ~foreign_measure ~foreign_measure_call ~foreign_field ?foreign_len ?foreign_str_lit ~sort sc
         b
     with
     | Some (ta, da, aa), Some (tb, db, ab) ->
       let t = if op = "+" then Smt.Add (ta, tb) else Smt.Sub (ta, tb) in
       Some (t, da @ db, aa @ ab)
     | _ -> plain actual)
  | A.EApp (A.EVar { A.txt = "*"; _ }, [ a; b ], _) when sort = Smt.SInt ->
    (match a, b with
     | A.ELit (A.LitInt k, _), e | e, A.ELit (A.LitInt k, _) ->
       (match
          reflect_scalar ~postcond ~foreign_var ~foreign_measure ~foreign_measure_call ~foreign_field ?foreign_len ?foreign_str_lit
            ~sort sc e
        with
        | Some (te, de, ae) -> Some (Smt.MulLit (k, te), de, ae)
        | None -> plain actual)
     (* A product of two non-literal operands reflects to a general
        [Smt.Mul], exactly as [Refine_scope.smt_of] has for a PREDICATE since
        2026-09-16: refusing it left the obligation with no subject at all
        (`need_pos(y * y + 1)` was `unreflectable-subject`) while the same
        expression proved as a postcondition.  z3 is incomplete, not unsound,
        on non-linear integer arithmetic: a goal it cannot settle comes back
        `unknown`, which [Undecided.diagnose] reports as `nonlinear-goal`, and
        a definite failure is still confirmed by [Witness] before it is
        reported. *)
     | _ ->
       (match
          reflect_scalar ~postcond ~foreign_var ~foreign_measure ~foreign_measure_call ~foreign_field ?foreign_len ?foreign_str_lit
            ~sort sc a,
          reflect_scalar ~postcond ~foreign_var ~foreign_measure ~foreign_measure_call ~foreign_field ?foreign_len ?foreign_str_lit
            ~sort sc b
        with
        | Some (ta, da, aa), Some (tb, db, ab) -> Some (Smt.Mul (ta, tb), da @ db, aa @ ab)
        | _ -> plain actual))
  (* Boolean connectives over reflectable operands, at [SBool]: `need_b(a, !b)`
     (`!b` is `not(b)`).  The named-call arm below sent them to [plain], whose
     variable resolver is None, so any operand naming a variable made the
     whole argument unreflectable (todo 2026-11-04-stdlib-call-subjects-
     unreflectable). *)
  | A.EApp (A.EVar { A.txt = "not"; _ }, [ a ], _) when sort = Smt.SBool ->
    (match reflect_scalar ~postcond ~foreign_var ~foreign_measure ~foreign_measure_call ~foreign_field ?foreign_len ?foreign_str_lit ~sort sc a with
     | Some (t, d, asm) -> Some (Smt.Not t, d, asm)
     | None -> plain actual)
  | A.EApp (A.EVar { A.txt = ("&&" | "||") as op; _ }, [ a; b ], _) when sort = Smt.SBool ->
    (match
       reflect_scalar ~postcond ~foreign_var ~foreign_measure ~foreign_measure_call ~foreign_field ?foreign_len ?foreign_str_lit ~sort sc a,
       reflect_scalar ~postcond ~foreign_var ~foreign_measure ~foreign_measure_call ~foreign_field ?foreign_len ?foreign_str_lit ~sort sc b
     with
     | Some (ta, da, aa), Some (tb, db, ab) ->
       Some ((if op = "&&" then Smt.And (ta, tb) else Smt.Or (ta, tb)), da @ db, aa @ ab)
     | _ -> plain actual)
  (* `List.length(e)` as an ACTUAL (gap L4): the `len` measure alias a guard
     already gets ([measure_alias]), applied at an argument, so
     `need_nn(List.length(xs))` reflects to `len$xs` — the symbol a guard on
     `List.length(xs)` and a `len(xs)` promise both use.  Same gate as the
     guard (the stdlib's own `List.length`, alias not withdrawn), Int sort
     only.  `List.length` has no postcondition, so a [None] from the caller
     costs nothing: [plain] is what the call arm below would reach too. *)
  | A.EApp (A.EVar { A.txt = "List.length"; _ }, [ a ], _)
    when sort = Smt.SInt && measure_alias "List.length" = Some "len" && foreign_len <> None ->
    (match (Option.get foreign_len) a with
     | Some t -> Some (t, [], [])
     | None -> plain actual)
  (* Reflection stage 2 (§3.7): a call of a REFLECTED function is its logic
     symbol applied to its reflected arguments, each at the sort of the
     parameter it fills (a type variable left open for [resolve_sorts]).
     Stage 1 never reaches this arm. *)
  | A.EApp (A.EVar _, (_ :: _ as cargs), csp)
    when Reflect_state.stage2_call_at ~args:cargs csp ->
    let sym = Option.get (Reflect_state.resolve_site csp) in
    let fs = Option.get (Reflect_state.sig_of sym) in
    let cargs = Reflect_state.args_at csp cargs in
    let rec elemize (s : Smt.sort) =
      match s with
      | Smt.SParam _ -> Smt.sdata "Elem"
      | Smt.SData (n, xs) -> Smt.SData (n, List.map elemize xs)
      | Smt.SSet e -> Smt.SSet (elemize e)
      | s -> s
    in
    if List.length cargs <> List.length fs.Reflect_state.fs_params then plain actual
    else
      let parts =
        List.map2
          (fun a p ->
            match a with
            | A.EVar { A.txt = x; _ } when not (List.mem_assoc x sc) -> Some (Smt.Const x, [ (x, elemize p) ], [])
            | _ ->
              reflect_scalar ~postcond ~foreign_var ~foreign_measure ~foreign_measure_call ~foreign_field ?foreign_len ?foreign_str_lit
                ~sort:(elemize p) sc a)
          cargs fs.Reflect_state.fs_params
      in
      if List.exists Option.is_none parts then plain actual
      else
        let parts = List.map Option.get parts in
        Some
          ( Smt.App (sym, List.map (fun (t, _, _) -> t) parts),
            List.concat_map (fun (_, d, _) -> d) parts,
            List.concat_map (fun (_, _, a) -> a) parts )
  (* A direct named call: stand its result up as a fresh constant carrying the
     callee's declared postcondition.  `.` is a legal SMT-LIB simple-symbol
     character, so a qualified name needs no mangling. *)
  | A.EApp (A.EVar { A.txt = fname; _ }, cargs, _) ->
    (* A postcondition at any OTHER sort than the one we are reflecting into is
       not a fact about this value: an ADT-sorted one (carried by [reflect_dt]
       instead), or a Bool one where an Int is expected.  Standing it up here
       would declare one symbol at two sorts, so it falls through to [plain]. *)
    (match postcond fname cargs with
     | Some (b, q, m) when scalar_sort_of_marker m = Some sort ->
       incr ret_ctr;
       let nm = Printf.sprintf "%s$ret%d" fname !ret_ctr in
       let c = Smt.Const nm in
       (* [q] is in the CALLER's namespace: a name other than the binder is
          a caller variable and reflects through the caller's own resolvers,
          exactly as the refined-local arm above does — so a Bool contract
          such as `_ == member(elem, elts(s))` keeps its `elts(s)` and its
          `elem` rather than dropping the whole fact. *)
       let extra = ref [] in
       let rv n =
         if n = b || n = "_" then Some c
         else
           match foreign_var n with
           | Some (t, d) ->
             if not (List.mem d !extra) then extra := d :: !extra;
             Some t
           | None -> None
       in
       (* The contract has already been instantiated with the caller's
          actuals. Read their tags using those expressions' own datatypes. *)
       let resolve_tester ctor arg =
         let adt = tc_adt_at (March_typecheck.Typecheck.span_of_expr arg) in
         let resolved = Option.bind adt (fun name -> resolve_tested_ctor (Some name) ctor) in
         match resolved, arg with
         | Some (adt, tested), A.ECon (constructor, _, _) ->
           Option.map (fun actual -> Smt.BoolLit (actual = tested))
             (ctor_of_adt adt constructor.A.txt)
         | Some (adt, tested), A.EVar x when x.A.txt <> b && x.A.txt <> "_" ->
           extra := (x.A.txt, adt_sort adt) :: !extra;
           Some (Smt.IsCtor (tested, Smt.Const x.A.txt))
         | _ -> None
       in
       let assumptions =
         match smt_of ~resolve_var:rv ~resolve_measure:foreign_measure
                 ~resolve_measure_call:foreign_measure_call ~resolve_tester q with
         | Some qa -> [ qa ]
         | None -> []
       in
       Some (c, (nm, sort) :: !extra, assumptions)
     (* A proved TUPLE contract, at the instance sort this position expects
        (`$Tup2(Int, Int)`); its marker names only the datatype. *)
     | Some (b, q, Some m) when (match sort with Smt.SData (a, _) -> a = m && is_tuple_adt m | _ -> false) ->
       incr ret_ctr;
       let nm = Printf.sprintf "%s$tup%d" fname !ret_ctr in
       let c = Smt.Const nm in
       let extra = ref [] in
       let rv n =
         if n = b || n = "_" then Some c
         else
           match foreign_var n with
           | Some (t, d) ->
             if not (List.mem d !extra) then extra := d :: !extra;
             Some t
           | None -> None
       in
       let assumptions =
         match smt_of ~resolve_var:rv ~resolve_measure:foreign_measure ~resolve_measure_call:foreign_measure_call q with
         | Some qa -> [ qa ]
         | None -> []
       in
       Some (c, (nm, sort) :: !extra, assumptions)
     | Some _ | None -> plain actual)
  (* A tuple literal at its tuple datatype sort: the datatype's one
     constructor over its components, each reflected through this function
     at its own component sort, so `(x, 0)` keeps the caller's `x`.  [plain]
     has no variable resolver, so before this arm any literal naming a
     variable was unreflectable (todo 2026-10-31-reflection-encoder-gaps,
     the tuple return). *)
  (* A constructor at its datatype sort (`Some(x)` for an `Option(Int)`
     parameter, or as the argument of a reflected call in stage 2): the
     constructor over its fields, each reflected at its field sort
     instantiated at [sort]'s arguments, so the caller's `x` is kept.  [plain]
     has no variable resolver, so a constructor naming a variable was
     unreflectable, while the same value bound by `let` proved. *)
  | A.ELit (A.LitString lit, _) when sort = Smt.sdata str_sort -> (
    match Option.bind foreign_str_lit (fun f -> f lit) with
    | Some t -> Some (t, [], [])
    | None -> plain actual)
  | A.ECon ({ A.txt = c; _ }, cargs, _) when (match sort with
        | Smt.SData (adt, _) -> ctor_of_adt adt c <> None | _ -> false) -> (
    match sort with
    | Smt.SData (adt, targs) ->
      let k = Option.get (ctor_of_adt adt c) in
      let poly = try Hashtbl.find ctor_field_sorts_poly k with Not_found -> [] in
      let sorts =
        if targs = [] then (try Hashtbl.find ctor_field_sorts k with Not_found -> [])
        else List.map (Smt.instantiate targs) poly
      in
      if List.length sorts <> List.length cargs then plain actual
      else
        let parts =
          List.map2
            (fun a s ->
              reflect_scalar ~postcond ~foreign_var ~foreign_measure ~foreign_measure_call ~foreign_field
                ?foreign_len ?foreign_str_lit ~sort:s sc a)
            cargs sorts
        in
        if List.exists Option.is_none parts then plain actual
        else
          let parts = List.map Option.get parts in
          Some
            ( Smt.Ctor (k, sort, List.map (fun (t, _, _) -> t) parts),
              List.concat_map (fun (_, d, _) -> d) parts,
              List.concat_map (fun (_, _, a) -> a) parts )
    | _ -> plain actual)
  | A.ETuple ((_ :: _ :: _ as xs), _) -> (
    let n = List.length xs in
    match sort with
    | Smt.SData (adt, comps) when adt = Printf.sprintf "$Tup%d" n && List.length comps = n ->
      (* A component with no translation (a call with no contract) is a
         fresh constant nothing constrains.  Sound both ways: a proof then
         holds for every value of it, and [check_call] reports a violation
         only when the negated goal is valid, so for every value too. *)
      let parts =
        List.map2
          (fun a s ->
            match
              reflect_scalar ~postcond ~foreign_var ~foreign_measure ~foreign_measure_call ~foreign_field
                ?foreign_len ?foreign_str_lit ~sort:s sc a
            with
            | Some p -> p
            | None ->
              incr ret_ctr;
              let nm = Printf.sprintf "$tupc%d" !ret_ctr in
              (Smt.Const nm, [ (nm, s) ], []))
          xs comps
      in
      begin
        Some
          ( ctor_term adt (tuple_ctor n) (List.map (fun (t, _, _) -> t) parts),
            List.concat_map (fun (_, d, _) -> d) parts,
            List.concat_map (fun (_, _, a) -> a) parts )
      end
    | _ -> plain actual)
  | _ -> plain actual

(* The registered ADT sort a constructor belongs to.  None when the name is
   unknown OR when it is ambiguous across two registered ADTs (March allows the
   same bare constructor name in two modules): an ambiguous tag identifies no
   particular datatype, so the tester says nothing definite and is skipped. *)
let sort_of_ctor (ctor : string) : string option =
  match
    Hashtbl.fold
      (fun sort ctors acc -> if List.mem ctor ctors then sort :: acc else acc)
      adt_ctors []
  with
  | [ s ] -> Some s
  | _ -> None

