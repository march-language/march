(** March type checker — bidirectional Hindley-Milner with provenance.

    Architecture — what is still in this file:
      §3  Linearity tracking
      §4  Pattern inference
      §5  Expression checking (bidirectional: infer / check)
      §6  Declaration checking
      §7  Top-level declaration dispatch and import warnings
      §8  Module entry point

    §1 (unification) and §2 (surface-type → internal-type conversion) left
    this file for [Typecheck_unify] on 2026-08-27.  The surviving sections
    keep their original numbers rather than closing the gap, so that the §
    references in commit messages, specs and code comments keep resolving.

    …and what now lives beside it, each re-entering this module through an
    [include] at the position its band used to occupy (see Phase 6 of
    specs/plans/2026-08-19-compiler-file-decomposition.md):
      [Typecheck_types]       the type language ([reason], [ty], [session_ty],
                              [scheme]), [repr] / [occurs], the printers, the
                              Elm-style message renderer, and the two pure AST
                              walkers [span_of_expr] and [free_vars_expr]
      [Typecheck_env]         [env] and everything that enters or leaves it:
                              [make_env], the [lookup_*] / [resolve_*] /
                              [suggest_*] family, the [bind_*] binders,
                              [generalize] and [instantiate]
      [Typecheck_builtins]    the type constants, [builtin_cap_table], the
                              standard interfaces, [builtin_bindings] and
                              [base_env]
      [Typecheck_exhaustive]  pattern exhaustiveness and redundancy
      [Typecheck_caps]        the capability / [needs] checker
      [Typecheck_tailcall]    tail-call enforcement
      [Typecheck_unify]       §1 unification and §2 surface-type conversion:
                              [unify], [report_mismatch], [surface_ty],
                              [expand_record], [instantiate_ctor], and both
                              of this library's top-level hook installations
      [Typecheck_session]     session-type projection and duality
      [Typecheck_reorder]     declaration dependency ordering
      [Typecheck_modcaps]     the module-level [cap] checkers (no_panic, pure,
                              no_extern, deterministic) and the panic-surface
                              tables

    The inference chain ([infer_expr] … [bind_lam_param]) and its consumers
    ([check_decl], [check_module_core]) deliberately stay: they are 18 and 2
    mutually recursive definitions that thread and mutate [env], and splitting
    them would trade locality for a callback record.

    Key design choices:
    - Bidirectional: [infer_expr] synthesises a type; [check_expr] verifies
      against a known expected type.  Annotations and fn return types drive
      the "checking" direction; everything else is inferred.
    - Provenance: every [unify] call carries a [reason] that explains *why*
      the expected type was expected.  Errors say "I expected X because Y".
    - Error recovery: unification failures record a diagnostic and return;
      the [TError] sentinel unifies with anything so checking continues.
    - Linearity: linear/affine vars are tracked via mutable [bool ref]
      "used" flags in the environment. *)

(* =================================================================
   The type language, its printer and the message renderer — now
   lib/typecheck/typecheck_types.ml.  The environment follows it in
   lib/typecheck/typecheck_env.ml.

   [include], not [open]: only [include] re-exports these names as part of
   [Typecheck]'s own surface, and consumers reach them through [let open] and
   through aliases (Tc., TC., T.) that no grep can see.  The include also
   carries the [Ast] / [Err] / [StringSet] module aliases this file used to
   declare here, and — load-bearing — it ALIASES the mutable cells rather than
   copying them, which is what keeps [bin/main.ml]'s marshalling of
   [_counter] / [_record_names] pointing at the cells the checker mutates.
   ================================================================= *)
open Typecheck_journal
include Typecheck_types

(* =================================================================
   Type environment, generalization and instantiation — now
   lib/typecheck/typecheck_env.ml.  [include] for the same reason as
   [Typecheck_types] above.
   ================================================================= *)
include Typecheck_env
(* =================================================================
   Built-in types, capability tables, standard interfaces and the base
   environment — now lib/typecheck/typecheck_builtins.ml.  [include] for the
   same reason as the two modules above; [base_env] in particular is declared
   in typecheck.mli and has 33 external call sites, so the build says so
   immediately if the include fails to supply it.
   ================================================================= *)
include Typecheck_builtins
(* =================================================================
   §1  Unification and §2 surface-type → internal-type conversion — now
   lib/typecheck/typecheck_unify.ml.  [include], not [open], for the same
   reason as the modules above.  The band carries this library's one
   top-level effect (the [expand_record_ref] hook installation);
   typecheck_unify.ml's header records why moving it cannot reorder anything
   observable.
   ================================================================= *)
include Typecheck_unify

(* =================================================================
   Early uses: a use of a function checked before the function's type is
   final — lib/typecheck/typecheck_early.ml.
   ================================================================= *)
include Typecheck_early

(* =================================================================
   §3  Linearity tracking
   ================================================================= *)

(** Record a use of variable [name].  Errors if a linear var is used
    more than once. *)
(* Linear-field sentinels are tracked under the internal name
   "varname#fieldname" (see bind_linear_field_sentinels).  Diagnostics must
   not leak that internal spelling (slice-7 finding L5) — render it as the
   user-facing field-access form instead. *)
let lin_display_name n =
  match String.index_opt n '#' with
  | Some i ->
    Printf.sprintf "%s.%s"
      (String.sub n 0 i) (String.sub n (i + 1) (String.length n - i - 1))
  | None -> n

(** "used more than once", for a linear or affine entry, at [span], with a
    label on the use that consumed it first.  A double-use is a relationship
    between two sites: without the label the reader knows only that the value
    was already gone, not what took it. *)
let report_double_use ?(notes = []) env ~lin le ~span =
  if not !(le.le_poisoned) then
  let name = lin_display_name le.le_name in
  let labels =
    match !(le.le_first_use) with
    | None -> []
    | Some first ->
      (* F5: say WHERE the first consumption sits when that is not plain
         straight-line code: one arm of a `match`, one branch of an `if`, or
         a closure body that runs once per iteration. *)
      let where =
        match List.assoc_opt first !(le.le_where) with
        | Some w -> ", " ^ w
        | None -> ""
      in
      [{ Err.lbl_span = first;
         Err.lbl_message = Printf.sprintf "`%s` was already consumed here%s" name where }]
  in
  let message =
    match lin with
    | Ast.Affine ->
      Printf.sprintf
        "The affine value `%s` is used more than once here.\n\
         Affine values may be used at most once." name
    | _ ->
      Printf.sprintf
        "The linear value `%s` is used more than once here.\n\
         Linear values must be consumed exactly once — they cannot \
         be copied or ignored." name
  in
  Err.report env.errors
    { Err.severity = Err.Error; span; message; labels; notes; code = Err.Code.linear_used_twice; fix = None }

let record_use_noted ?(notes = []) name span env =
  (* Mark any import entry that matches this name as used.
     [import_tracker] can hold one entry per use/import/alias declaration
     across the WHOLE combined program (stdlib + every file pulled in via
     MARCH_LIB_PATH auto-discovery) and [record_use] runs once per EVar in
     that same combined program, so a linear scan here is O(var-refs *
     imports) -- quadratic in project size and the dominant cost on any
     multi-hundred-file project (confirmed via `sample` showing
     List.mem/compare_val as the hot path during `march check`).  Use the
     Hashtbl-backed [import_idx] instead: an exact-name lookup for the
     common (unqualified) case, plus a prefix-root lookup only when [name]
     is qualified (contains a '.').  Both indices were populated from the
     exact same names/prefixes each entry's [ie_matches] closure compares
     against, so this is behavior-preserving, just no longer O(n) per call. *)
  (* [ie_used_names] is recorded alongside [ie_used] at both index hits: the
     index that matched already tells us exactly WHICH imported name this
     reference resolved to, which is the demand side of demand-driven
     capability propagation (see [ie_used_names]).  The exact index records the
     bare name; the prefix index records the FULL dotted name, since that is
     what identifies the member under a qualified `M.foo` reference. *)
  (match Hashtbl.find_opt env.import_idx.ie_exact_index name with
   | None -> ()
   | Some entries ->
     List.iter (fun ie ->
         ie.ie_used := true;
         Hashtbl.replace ie.ie_used_names name ()) entries);
  (match String.index_opt name '.' with
   | None -> ()
   | Some dot ->
     let prefix_root = String.sub name 0 dot in
     match Hashtbl.find_opt env.import_idx.ie_prefix_index prefix_root with
     | None -> ()
     | Some entries ->
       List.iter (fun ie ->
           if ie.ie_matches name then begin
             ie.ie_used := true;
             Hashtbl.replace ie.ie_used_names name ()
           end) entries);
  match List.find_opt (fun e -> e.le_name = name) env.lin with
  | None -> ()   (* unrestricted — no tracking needed *)
  | Some le when le.le_pending <> None ->
    (* Linearity not decided yet: record, never report.  The scope's close
       judges [le_dup] once the type is known ([judge_pending]). *)
    if !(le.le_used) then begin
      if !(le.le_dup) = None then le.le_dup := Some span
    end else begin
      le.le_used := true;
      if !(le.le_first_use) = None then le.le_first_use := Some span
    end
  | Some le ->
    (match le.le_lin with
     | (Ast.Linear | Ast.Affine) as lin when !(le.le_used) ->
       report_double_use ~notes env ~lin le ~span
     | (Ast.Linear | Ast.Affine) ->
       le.le_used := true;
       if !(le.le_first_use) = None then le.le_first_use := Some span
     | Ast.Unrestricted | Ast.Ghost -> ())

let record_use name span env = record_use_noted name span env

(* ── Move-out semantics for a record's linear fields ─────────────────
   A record variable [r] whose type has linear fields owns them through the
   sentinels "r#f" ([bind_linear_field_sentinels]).  [r.f] uses one sentinel
   (R1); any other use of [r] uses them all (R2), since it hands the whole
   record, fields included, to someone else; [{ r with ... }] uses those it
   does not replace (R3); and every sentinel must be used by the scope's close
   (R4).  See specs/progress/2026-09-10-linear-actor-state-field-retained-after-consume.md. *)

(** Set while inferring the [EVar] base of a field access or of a record
    update, whose own arms account for the fields; the [EVar] arm then records
    a plain use of the name only. *)
let suppress_whole_record_use = ref false

let with_record_base (base : Ast.expr) f =
  match base with
  | Ast.EVar _ ->
    let saved = !suppress_whole_record_use in
    suppress_whole_record_use := true;
    Fun.protect ~finally:(fun () -> suppress_whole_record_use := saved) f
  | _ -> f ()

(** The linear fields of variable [name]'s current record type that have a
    sentinel in scope. *)
let linear_field_sentinels name env =
  match lookup_var name env with
  | Some (Mono t | Poly (_, _, t)) ->
    (match expand_record env (repr t) with
     | Some (TRecord flds) ->
       List.filter_map (fun (fname, fty) ->
           match field_linearity env fty with
           | Some _ ->
             let key = name ^ "#" ^ fname in
             if List.exists (fun le -> le.le_name = key) env.lin
             then Some (fname, key) else None
           | None -> None) flds
     | _ -> [])
  | None -> []

let whole_use_note name =
  Printf.sprintf
    "`%s` is used as a whole here, which hands on every field it still holds, \
     including this one." name

(** R2: a use of the whole record uses each of its linear fields. *)
let record_whole_use name span env =
  List.iter (fun (_, key) ->
      record_use_noted ~notes:[ whole_use_note name ] key span env)
    (linear_field_sentinels name env)

(** R3: [{ name with <updated> }] keeps, and so uses, every linear field it
    does not replace. *)
let record_update_base_use name ~updated span env =
  List.iter (fun (fname, key) ->
      if not (List.mem fname updated) then
        record_use_noted
          ~notes:[ Printf.sprintf
                     "`{ %s with … }` keeps every field it doesn't replace, so the \
                      old `%s.%s` would survive into the new record. Replace it \
                      too: `{ %s with %s: … }`." name name fname name fname ]
          key span env)
    (linear_field_sentinels name env)

(** [bind_vars_with_linearity bindings env] is like [bind_vars] except it
    checks the repr'd type of each binding after unification: if the type
    has resolved to a [TLin] wrapper, the variable is registered as a
    linear/affine binding (tracked in [env.lin]) rather than an ordinary one.
    Use this wherever pattern-bound variables inherit linearity from the
    scrutinee, e.g. in match arms. *)
let bind_vars_with_linearity (bindings : (string * scheme) list) env =
  List.fold_left (fun acc_env (name, sch) ->
      match sch with
      | Mono t ->
        (match repr t with
         | TLin (lin, inner) when lin <> Ast.Unrestricted ->
           bind_linear name lin inner acc_env
         | t' ->
           let env1 = bind_var name (Mono t') acc_env in
           bind_linear_field_sentinels name t' env1)
      | _ -> bind_var name sch acc_env
    ) env bindings

(** True iff [t] mentions an unbound type variable. *)
let rec mentions_tvar t =
  match repr t with
  | TVar { contents = Unbound _ } -> true
  | TArrow (a, b) -> mentions_tvar a || mentions_tvar b
  | TCon (_, ts) | TTuple ts -> List.exists mentions_tvar ts
  | TRecord flds -> List.exists (fun (_, t) -> mentions_tvar t) flds
  | TLin (_, t) -> mentions_tvar t
  | _ -> false

(** Whether a component bound by destructuring a linear value of type
    [scrut_ty] inherits the whole value's linearity.  When the whole is linear
    because of what its TYPE holds (an [always_linear] type, or a tuple/list/
    variant holding one), destructuring consumes it once and each component is
    its own value: a component whose type is ground and holds nothing linear
    ([Int], [List(k)], a comparator) can be copied freely, so `let (n, m2) =
    LinearMap.size(m)` leaves [n] an ordinary [Int].  A component that mentions
    a type variable keeps the inherited linearity, since the variable may be
    one an opted-in function received as linear.  When the whole was made
    linear by an explicit qualifier ([linear x : Int]), every component
    inherits, as before: the qualifier is about the value, not its type. *)
let inherits_linearity env ~scrut_ty t =
  match scrut_ty with
  | Some st when held_lin env st <> Ast.Unrestricted ->
    (match repr t with
     | TLin (lin, _) when lin <> Ast.Unrestricted -> true
     | t -> contains_linear env t || contains_affine env t || mentions_tvar t)
  | _ -> true

(** [bind_pattern_bindings scrut_expr bindings env] adds [bindings] to [env].
    Linearity is propagated in two ways:
    1. If a binding's type (after unification) is [TLin], it is registered as
       linear (catches cases where the type annotation carries linearity).
    2. If [scrut_expr] is a linear/affine variable, ALL top-level bindings
       inherit that linearity — this covers the common pattern of matching
       a linearly-typed variable bound with the [linear x: T] syntax, where
       the internal type is plain [T] without a [TLin] wrapper. *)
let bind_pattern_bindings scrut_expr (bindings : (string * scheme) list) env =
  (* Check whether the scrutinee is itself a tracked linear variable. *)
  let inherited_lin =
    match scrut_expr with
    | Ast.EVar sname ->
      (match List.find_opt (fun le -> le.le_name = sname.txt) env.lin with
       | Some le when le.le_lin <> Ast.Unrestricted -> Some le.le_lin
       | _ -> None)
    | _ -> None
  in
  (* Inside a [@[trusted_linear]] kernel, a binding takes its linearity from
     its own type only (see [trusted_linear_body]). *)
  let inherited_lin = if env.trusted_linear_body then None else inherited_lin in
  let scrut_ty =
    match scrut_expr with
    | Ast.EVar sname ->
      (match StrMap.find_opt sname.txt env.vars with
       | Some (Mono t) -> Some t
       | _ -> None)
    | _ -> None
  in
  (* A binding whose resolved type names an `always_linear type` must be
     tracked as Linear even when it carries no [TLin] wrapper and the
     scrutinee isn't itself a pre-tracked linear variable to inherit from —
     e.g. `let? sock = connect(addr)` or `with Ok(sock) <- connect(addr)`
     bind `sock` straight from a fresh call's result type, with no prior
     linear tracking to propagate. Mirrors the auto-promotion that [ELet]'s
     `auto_lin` and [bind_lam_param]'s `effective_lin` already perform for
     plain lets and function params — without it, `sock` is bound as an
     ordinary variable and its uses are never checked for double-consumption. *)
  let always_linear_of t =
    match repr t with
    (* [resolves_always_linear], not the raw registry: the registry holds BARE
       names, so a nested or imported `always_linear` type would otherwise
       infect an unrelated type of the same name declared here — a false
       positive on ordinary code, which the ordering hole above used to mask. *)
    | t ->
      (match held_lin env t with
       | Ast.Unrestricted -> None
       | lin -> Some lin)
  in
  List.fold_left (fun acc_env (name, sch) ->
      (* D5: the span [infer_pattern] recorded for this binder, consumed so
         a later non-pattern binding of the same name cannot pick it up. *)
      let span = Hashtbl.find_opt env.pat_spans name in
      Hashtbl.remove env.pat_spans name;
      match sch with
      | Mono t ->
        (match repr t with
         | TLin (lin, inner) when lin <> Ast.Unrestricted ->
           (* Binding type carries TLin — use that linearity. *)
           bind_linear ?span name lin inner acc_env
         | t' ->
           (match inherited_lin with
            | Some lin when inherits_linearity env ~scrut_ty t' ->
              (* Scrutinee was linear: the bound variable inherits its linearity. *)
              bind_linear ?span name lin t' acc_env
            | _ ->
              (match always_linear_of t' with
               | Some lin -> bind_linear ?span name lin t' acc_env
               (* What an early use gives is judged once it is known. *)
               | None when mentions_early_use t' -> bind_pending ?span name t' acc_env
               | None ->
                 let env1 = bind_var ?span name (Mono t') acc_env in
                 bind_linear_field_sentinels name t' env1)))
      | Poly (_, _, t) ->
        (match always_linear_of t with
         | Some lin -> bind_linear ?span name lin t acc_env
         | None ->
           (* Generalised binding: bind normally but also add field sentinels for
              any linear fields in the underlying type. *)
           let env1 = bind_var ?span name sch acc_env in
           bind_linear_field_sentinels name (repr t) env1)
    ) env bindings

let report_linear_never_used env ~scope_span le =
  if not !(le.le_poisoned) then
  match !(le.le_exit) with
  | [] ->
    (* A protocol state left unused: say what the role must do with it. *)
    let notes =
      let ty = match lookup_var le.le_name env with
        | Some (Mono t) | Some (Poly (_, _, t)) -> Some (repr t)
        | None -> None in
      match ty with
      | Some (TCon (n, _)) ->
        (match March_ast.Protocol_states.find_all n with
         | [ i ] ->
           let again =
             match i.March_ast.Protocol_states.ps_pos with
             | Some p when March_ast.Protocol_states.at_loop_start
                             ~proto:i.March_ast.Protocol_states.ps_proto p ->
               " This is the top of the protocol's `loop`: to go round again, pass it \
                to a function that takes this state as a parameter."
             | _ -> "" in
           [ Printf.sprintf
               "`%s` is role `%s`'s place in protocol `%s`: next it must %s. \
                Take that step with `%s`.%s"
               (lin_display_name le.le_name) i.March_ast.Protocol_states.ps_role
               i.March_ast.Protocol_states.ps_proto i.March_ast.Protocol_states.ps_doing
               i.March_ast.Protocol_states.ps_call again ]
         | _ -> [])
      | _ -> [] in
    Err.report env.errors
      { Err.severity = Err.Error; span = scope_span;
        message =
          Printf.sprintf
            "The linear value `%s` was never used.\n\
             Linear values must be consumed exactly once — did you \
             mean to pass it somewhere?" (lin_display_name le.le_name);
        labels = []; notes; code = Err.Code.linear_never_used; fix = None }
  | labels ->
    (* F5: it IS consumed, but only on paths that never return; name the
       path that returns without consuming it ([join_linear_paths]). *)
    Err.report env.errors
      { Err.severity = Err.Error; span = scope_span;
        message =
          Printf.sprintf
            "The linear value `%s` was never used on a path that returns.\n\
             It is consumed only on paths that never return (they end in \
             `panic`), so wherever the function does return the value is \
             dropped. Consume it on that path too." (lin_display_name le.le_name);
        labels; notes = []; code = Err.Code.linear_never_used; fix = None }

(** After a scope closes, check that every in-scope linear var was used. *)
let check_linear_all_consumed env ~scope_span in_scope_names =
  List.iter (fun le ->
      if List.mem le.le_name in_scope_names
      && le.le_lin = Ast.Linear
      && not !(le.le_used) then
        report_linear_never_used env ~scope_span le
    ) env.lin

(** The linear entries a scope introduced: those in [after.lin] that were not
    already in [before.lin].  Compared by the physical identity of each
    entry's [le_used] cell, never by name, because a lambda's [env.lin] also
    holds the enclosing scope's entries and a parameter may shadow one: a
    name filter would judge the outer same-named value at the lambda's close,
    while it is still in scope and may be consumed later.  [env.lin] is only
    ever extended by consing, so the new entries are normally a prefix ending
    at [before.lin] itself; the identity filter is the fallback if some
    rebuild ever breaks that sharing. *)
let is_unbound_var t =
  match repr t with TVar { contents = Unbound _ } -> true | _ -> false

let lin_entries_added ~before ~after =
  let rec prefix l =
    if l == before.lin then Some []
    else match l with
      | [] -> None
      | le :: rest -> Option.map (fun r -> le :: r) (prefix rest)
  in
  match prefix after.lin with
  | Some added -> added
  | None ->
    List.filter (fun le ->
        not (List.exists (fun o -> o.le_used == le.le_used) before.lin))
      after.lin

(** The linearity a pending entry turns out to have, now that its type may be
    known; a decided entry's own.  Mirrors [bind_lam_param]'s promotion: an
    [always_linear] type is [Linear], a [TLin] wrapper on a parameter is
    tracked [Affine]. *)
let effective_lin env le =
  match le.le_pending with
  | None -> le.le_lin
  | Some t ->
    (match repr t with
     | t when held_lin env t <> Ast.Unrestricted -> held_lin env t
     | TLin (lin, _) when lin <> Ast.Unrestricted -> Ast.Affine
     | _ -> Ast.Unrestricted)

let mixed_message name =
  Printf.sprintf
    "The linear value `%s` is consumed on some branches but not others.\n\
     On a branch that doesn't consume it, the value is dropped. Consume it on \
     every branch, or end that branch with `panic(…)` if it never returns." name

let report_wildcard_discard env ~span t =
  Err.error ~code:Err.Code.linear_discarded env.errors ~span
    (Printf.sprintf
       "This `_` discards a linear value of type `%s`.\n\
        Linear values must be consumed exactly once. Bind it to a name \
        and pass it to something that consumes it." (pp_ty (repr t)))

(* ── `let _ = <linear value>` ────────────────────────────────────────
   [check_wildcard_discards] judges a wildcard by its TYPE, which catches a
   value whose type says it is linear ([TLin], or an `always_linear type`).
   It cannot catch a value that is linear because of how it was BOUND: a
   `linear p : a` parameter, or a `linear let x = …` local, is tracked by name
   in [env.lin] while its type stays a plain `a` / `Int`.  For those, `let _ =
   p` used to typecheck, and the `_` registered as p's one use — so a single
   generic function could launder any linear value in the program out of
   existence (specs/progress/2026-09-21-linear-wildcard-discard.md).  A
   wildcard is not a use: it drops the value, and March has no destructor to
   run.  Judged on the expression, since the type cannot say it. *)

(** The tracked linear binding a `let _ = e` would drop, when [e]'s value IS
    that binding: the variable itself, a linear field read off a record
    variable (its "r#f" sentinel), or either of those under an annotation or
    parenthesised passthrough.  [None] for anything else — notably a call,
    whose own result type is what [check_wildcard_discards] judges. *)
let discarded_linear_binding env (e : Ast.expr) =
  let tracked key =
    match List.find_opt (fun le -> le.le_name = key) env.lin with
    | Some le when effective_lin env le = Ast.Linear ->
      Some (lin_display_name key)
    | _ -> None
  in
  let rec go (e : Ast.expr) =
    match e with
    | Ast.EVar n -> tracked n.Ast.txt
    | Ast.EField (Ast.EVar r, f, _) -> tracked (r.Ast.txt ^ "#" ^ f.Ast.txt)
    | Ast.EAnnot (inner, _, _) -> go inner
    | _ -> None
  in
  go e

(* ── `let x = <linear binding>` ───────────────────────────────────────
   The same binding-not-type gap as `let _ = p` above, on the NAMED path.
   [ELet]'s linearity auto-promotion reads the RHS's TYPE, so `let h2 = h`
   with `h` a `linear h : Res` parameter bound an Unrestricted [h2]: the read
   of [h] was its one use, and [h2] could then be dropped (or duplicated)
   without a diagnostic.  The new binder inherits the tracked binding's
   linearity instead: the value moved, its obligation moves with it. *)

(** The linearity a `let x = e` binder inherits from [e] when [e]'s value IS
    a tracked linear/affine binding (the variable, a linear field's sentinel,
    or either under an annotation); [Ast.Unrestricted] otherwise. *)
let rebound_binding_lin env (e : Ast.expr) =
  let tracked key =
    match List.find_opt (fun le -> le.le_name = key) env.lin with
    | Some le -> effective_lin env le
    | None -> Ast.Unrestricted
  in
  let rec go (e : Ast.expr) =
    match e with
    | Ast.EVar n -> tracked n.Ast.txt
    | Ast.EField (Ast.EVar r, f, _) -> tracked (r.Ast.txt ^ "#" ^ f.Ast.txt)
    | Ast.EAnnot (inner, _, _) -> go inner
    | _ -> Ast.Unrestricted
  in
  go e

(** The type [e]'s value has where it is MOVED: into a tuple component, a
    constructor or function argument, or the result of a block, lambda or
    function.  A binding made linear or affine by a qualifier at its binding
    site (`c : affine Conn`, `linear h : Res`, or a component inherited from
    such a value) is stored at its plain type, so once it was moved into a
    tuple or returned through a type variable nothing recorded that the value
    must not be copied: `let p = (c, 1)` could be destructured twice, and
    `with_conn(fn c -> c)` handed [c] back untracked.  Here the qualifier
    goes back onto the type, and the rules for a type that IS or HOLDS a
    linear value take over ([held_lin], [check_linear_instantiations]).

    Left alone: a type that is already linear by itself (a [TLin] wrapper, an
    [always_linear] type or a holder of one); a session channel, which has
    its own accounting; a type that is still a variable (a `linear x : a`
    parameter of a generic function: its callers decide); and the scalar
    builtins, where the result of `n + 1` would otherwise count as the same
    resource as [n]. *)
let moved_ty env (e : Ast.expr) t =
  if env.trusted_linear_body then t
  else match repr t with
    | TLin _ | TChan _ | TVar _ | TError | TArrow _ -> t
    | TTuple [] -> t
    | TCon (("Int" | "Float" | "Bool" | "String" | "Atom" | "Char" | "Byte"), []) -> t
    | rt when held_lin env rt <> Ast.Unrestricted -> t
    | _ ->
      (match rebound_binding_lin env e with
       | Ast.Linear -> TLin (Ast.Linear, t)
       | Ast.Affine -> TLin (Ast.Affine, t)
       | Ast.Unrestricted | Ast.Ghost -> t)

let report_linear_wildcard_discard env ~span ~name t =
  Err.error ~code:Err.Code.linear_discarded env.errors ~span
    (Printf.sprintf
       "This `_` discards the linear value `%s` of type `%s`.\n\
        Linear values must be consumed exactly once, and binding to `_` is \
        not a use — it drops the value. Pass it to something that consumes \
        it, or match on it. For a session endpoint, the generated \
        `take_closed` / `take_idle` are its consumers." name (pp_ty (repr t)))

(** Does [t] still contain an unresolved type variable? *)
let rec has_unbound t =
  match t with
  | TVar r -> (match !r with Unbound _ -> true | Link t -> has_unbound t)
  | TCon (_, ts) | TTuple ts -> List.exists has_unbound ts
  | TArrow (a, b) | TNatOp (_, a, b) -> has_unbound a || has_unbound b
  | TRecord flds -> List.exists (fun (_, t) -> has_unbound t) flds
  | TLin (_, t) | TRefine (t, _, _) -> has_unbound t
  | TChan _ | TNat _ | TError -> false

(** Pending entries a lambda closed on while their type was still open,
    collected for the enclosing named function (or actor handler) to judge
    again at its own close.  A lambda passed as an argument is checked before
    the arguments after it, so in `ap2(fn s -> 0, S1(1))` the lambda's `s` is
    still an unbound variable when its scope closes, and only the later
    argument fixes it to the linear `S1`.  Judged at the lambda's close alone,
    it read as polymorphic and the dropped value went unreported
    (specs/progress/2026-09-19-linear-lambda-arg-judged-at-enclosing-fn.md).
    [None] where no named function encloses the lambda: judged once, as before. *)
let deferred_pending : (Ast.span * lin_entry) list ref option ref = ref None

(** Judge the pending entries among [entries] at their scope's close: a
    parameter bound before its type was known, whose type the body has since
    fixed to a linear one, gets exactly the checks it would have had if it had
    been annotated.  One still unresolved is polymorphic, and is left alone,
    unless [defer] and a named function encloses this scope: then it is judged
    again at that function's close ([deferred_pending]). *)
let rec judge_pending ?(defer = true) env ~scope_span entries =
  List.iter (fun le ->
      match le.le_pending with
      | None -> ()
      | Some t ->
        (match effective_lin env le with
         | Ast.Unrestricted ->
           (match !deferred_pending with
            | Some q when defer && has_unbound t -> q := (scope_span, le) :: !q
            | _ when mentions_early_use t ->
              after_early_use t (fun () -> judge_pending ~defer:false env ~scope_span [le])
            | _ -> ())
         | lin ->
           (match !(le.le_dup) with
            | Some span -> report_double_use env ~lin le ~span
            | None -> ());
           (match !(le.le_mixed) with
            | Some span when lin = Ast.Linear && not !(le.le_poisoned) ->
              Err.error ~code:Err.Code.linear_mixed_consumption env.errors ~span (mixed_message (lin_display_name le.le_name))
            | _ -> ());
           if lin = Ast.Linear && not !(le.le_used) then
             if le.le_name = "_" then report_wildcard_discard env ~span:scope_span t
             else report_linear_never_used env ~scope_span le))
    entries

(** Run [f] (a named function's or handler's body check) with a fresh
    [deferred_pending] collector, then judge what its lambdas deferred, now
    that the whole body has been solved.  Judged with [~defer:false]: a type
    still open here is genuinely polymorphic. *)
and with_deferred_pending env f =
  let saved = !deferred_pending in
  let q = ref [] in
  deferred_pending := Some q;
  let r = Fun.protect ~finally:(fun () -> deferred_pending := saved) f in
  List.iter (fun (scope_span, le) ->
      judge_pending ~defer:false env ~scope_span [le])
    (List.rev !q);
  r

(** Must-use at the close of a scope that has enclosing linear binders (a
    lambda, a local [fn ... end], a block [let]): every [Linear] entry it
    introduced must have been used, including a record binder's field
    sentinels ("r#f", R4 of the move-out rules).  A [_] parameter is left to
    [judge_pending] / the wildcard check. *)
let check_scope_consumed ~before ~after ~scope_span =
  let added = lin_entries_added ~before ~after in
  List.iter (fun le ->
      if le.le_lin = Ast.Linear
      && not !(le.le_used)
      && le.le_name <> "_" then
        report_linear_never_used after ~scope_span le
    ) added;
  judge_pending after ~scope_span added

(* =================================================================
   §4  Pattern inference
   ================================================================= *)

(** Where [infer_pattern] reports each wildcard it types, while a caller that
    wants to judge them has one installed (see [with_wildcards]).  The span
    and the wildcard's own type variable, which is only resolved once the
    caller unifies the whole pattern.  [type_map] is not usable for this:
    desugar-generated wildcards share spans, so a lookup by span can return
    another wildcard's type. *)
let wildcard_sink : (Ast.span * ty) list ref option ref = ref None

(** [with_wildcards f] runs [f] (an [infer_pattern] call) and also returns the
    wildcards it typed. *)
let with_wildcards f =
  let saved = !wildcard_sink in
  let log = ref [] in
  wildcard_sink := Some log;
  let r = Fun.protect ~finally:(fun () -> wildcard_sink := saved) f in
  (r, !log)

(* ── duplicate_binder: one binding position binds each name once ──────
   A parameter list or a pattern that binds one name twice has no single
   meaning: the interpreter's environment kept the FIRST binding and compiled
   code the LAST (`fn (a, a) -> a` at (1, 2) gave 1 and 2), and multi-clause
   heads and constructor patterns diverged the other way round.  ML-family
   languages reject such non-linear patterns; so does March.  Curried lambdas
   and nested patterns in another arm or lambda are separate scopes and keep
   ordinary shadowing.  `_` binds nothing.  See
   specs/progress/2026-10-21-duplicate-binder-rejected.md. *)

(** The names a pattern binds, in source order, `_` excluded.  An or-pattern's
    alternatives bind the same names (checked in [infer_pattern]), so its
    first alternative stands for the whole. *)
let rec pattern_binders (p : Ast.pattern) : Ast.name list =
  match p with
  | Ast.PatWild _ | Ast.PatLit _ -> []
  | Ast.PatVar n -> if n.txt = "_" then [] else [n]
  | Ast.PatCon (_, ps) | Ast.PatAtom (_, ps, _) | Ast.PatTuple (ps, _) ->
    List.concat_map pattern_binders ps
  | Ast.PatRecord (flds, _) -> List.concat_map (fun (_, p) -> pattern_binders p) flds
  | Ast.PatAs (inner, n, _) ->
    pattern_binders inner @ (if n.txt = "_" then [] else [n])
  | Ast.PatOr (alts, _) ->
    (match alts with a :: _ -> pattern_binders a | [] -> [])

(** Report each name that a LATER group binds again after an earlier group
    bound it.  The groups are the parts of ONE binding position: the elements
    of a tuple or constructor pattern, or the parameters of one list.  A
    repeat inside a single group is that group's own report (the recursive
    [infer_pattern] call on it), so every repeat is reported exactly once, at
    the binding that repeats it, with a label at the first. *)
let report_duplicate_binders env (groups : Ast.name list list) =
  let seen : (string, Ast.name) Hashtbl.t = Hashtbl.create 8 in
  List.iter (fun group ->
      let here : (string, unit) Hashtbl.t = Hashtbl.create 4 in
      List.iter (fun (n : Ast.name) ->
          if not (Hashtbl.mem here n.txt) then begin
            Hashtbl.replace here n.txt ();
            match Hashtbl.find_opt seen n.txt with
            | Some first ->
              Err.report env.errors
                { Err.severity = Err.Error; span = n.span;
                  message =
                    Printf.sprintf
                      "`%s` is bound twice in the same parameter list or pattern."
                      n.txt;
                  labels = [ { Err.lbl_span = first.span;
                               lbl_message = "first bound here" } ];
                  notes =
                    [ "A parameter list or a pattern binds each name once, so \
                       there is no single value this name could refer to.";
                      Printf.sprintf
                        "Rename one of them, or write `_` for an argument \
                         you don't use. To require two values to be equal, \
                         bind two names and compare them in a `when` guard: \
                         `(%s, %s2) when %s == %s2 -> …`."
                        n.txt n.txt n.txt n.txt ];
                  code = Err.Code.duplicate_binder;
                  fix = None }
            | None -> ()
          end) group;
      List.iter (fun (n : Ast.name) ->
          if not (Hashtbl.mem seen n.txt) then Hashtbl.replace seen n.txt n)
        group)
    groups

(** One parameter list, as [report_duplicate_binders] groups. *)
let report_duplicate_params env (params : Ast.param list) =
  report_duplicate_binders env
    (List.map (fun (p : Ast.param) ->
         if p.param_name.txt = "_" then [] else [p.param_name]) params)

let report_duplicate_fn_params env (params : Ast.fn_param list) =
  report_duplicate_binders env
    (List.map (function
         | Ast.FPNamed p | Ast.FPDefault (p, _) ->
           if p.param_name.txt = "_" then [] else [p.param_name]
         | Ast.FPPat pat -> pattern_binders pat) params)

(** The local check at one pattern node: its immediate sub-patterns are the
    groups.  An or-pattern's alternatives are not groups (they bind the same
    names on purpose); each is checked on its own by the recursion. *)
let report_duplicate_pattern_binders env (pat : Ast.pattern) =
  match pat with
  | Ast.PatCon (_, ps) | Ast.PatAtom (_, ps, _) | Ast.PatTuple (ps, _) ->
    report_duplicate_binders env (List.map pattern_binders ps)
  | Ast.PatRecord (flds, _) ->
    report_duplicate_binders env (List.map (fun (_, p) -> pattern_binders p) flds)
  | Ast.PatAs (inner, n, _) ->
    if n.txt <> "_" then report_duplicate_binders env [pattern_binders inner; [n]]
  | Ast.PatWild _ | Ast.PatVar _ | Ast.PatLit _ | Ast.PatOr _ -> ()

(** Why a constructor argument has the type it is checked against.  For an
    actor's message the reader needs the actor and the handler: "`Bump` is a
    message of actor `Counter`, and its handler declares this argument's
    type.", with the handler's parameter as the expected type's origin. *)
let ctor_arg_reason env (ci : ctor_info) ctor i =
  let plain = RBuiltin (Printf.sprintf "Argument to constructor `%s`." ctor) in
  let k = String.length ci.ci_type in
  if not (ci.ci_is_actor_msg && k > 4 && String.sub ci.ci_type (k - 4) 4 = "_Msg") then plain
  else
    let actor = String.sub ci.ci_type 0 (k - 4) in
    match Hashtbl.find_opt env.decl_sites (Printf.sprintf "msgparam:%s.%s|%d" actor ctor i) with
    | Some psp ->
      RBecause (RAnnotation psp,
                Printf.sprintf "`%s` is a message of actor `%s`, and its handler declares \
                                this argument's type." ctor actor)
    | None -> RBuiltin (Printf.sprintf "`%s` is a message of actor `%s`." ctor actor)

(** "an `Int`", "a `String`": a type with its article, for prose. *)
let article_ty t =
  let p = pp_ty t in
  let an = p <> "" && (match p.[0] with 'A' | 'E' | 'I' | 'O' | 'U' -> true | _ -> false) in
  Printf.sprintf "%s `%s`" (if an then "an" else "a") p

(** The actor whose declaration encloses [sp] (a `{ state with … }` in one of
    its handlers), from the ["actorbody:A"] sites [DActor] records. *)
let actor_enclosing env (sp : Ast.span) =
  let pfx = "actorbody:" in
  let n = String.length pfx in
  Hashtbl.fold (fun k (asp : Ast.span) acc ->
      if acc = None && String.length k > n && String.sub k 0 n = pfx
         && asp.Ast.file = sp.Ast.file
         && (asp.Ast.start_line, asp.Ast.start_col) <= (sp.Ast.start_line, sp.Ast.start_col)
         && (sp.Ast.end_line, sp.Ast.end_col) <= (asp.Ast.end_line, asp.Ast.end_col)
      then Some (String.sub k n (String.length k - n)) else acc) env.decl_sites None

(** The [ambiguous_constructor] hint for a constructor several types define.
    An actor's message is described as the actor's message and qualified by
    the actor (`Counter.Tally`, which [register_actor_ctors] registers), not
    by its generated `<Actor>_Msg` type name. *)
let ambiguous_ctor_hint env ctor all_types =
  let actor_of t =
    let is_msg = match StrMap.find_opt ctor env.ctors with
      | Some cis -> List.exists (fun (ci : ctor_info) -> ci.ci_type = t && ci.ci_is_actor_msg) cis
      | None -> false
    in
    let k = String.length t in
    if is_msg && k > 4 && String.sub t (k - 4) 4 = "_Msg" then Some (String.sub t 0 (k - 4))
    else None
  in
  let describe t = match actor_of t with
    | Some a -> Printf.sprintf "a message of actor `%s`" a
    | None -> "`" ^ Typecheck_nominal.display t ^ "`"
  in
  let qualified t =
    Printf.sprintf "`%s.%s`"
      (Option.value ~default:(Typecheck_nominal.display t) (actor_of t)) ctor in
  let spellings = String.concat " or " (List.map qualified all_types) in
  if List.for_all (fun t -> actor_of t <> None) all_types then
    Printf.sprintf
      "`%s` is a message of more than one actor (%s); qualify it by its actor: %s." ctor
      (String.concat ", " (List.filter_map (fun t ->
           Option.map (fun a -> "`" ^ a ^ "`") (actor_of t)) all_types))
      spellings
  else
    Printf.sprintf
      "Constructor `%s` is defined by multiple types (%s). \
       Use a qualified form to disambiguate: %s." ctor
      (String.concat ", " (List.map describe all_types)) spellings

(** Infer the type that a pattern *expects*, and return the list of
    (name, scheme) bindings it introduces.

    We don't yet resolve constructor types through a type registry —
    ADT patterns produce fresh type variables.  That will be fixed
    when [DType] declarations populate the type registry. *)
(* The span of a name as written, when the node's span covers more (a
   constructor's span runs over its arguments): its first line, from its
   start for the name's length. *)
let name_only (name : Ast.name) : Ast.span =
  { name.span with Ast.end_line = name.span.Ast.start_line;
                   end_col = name.span.Ast.start_col + String.length name.txt }

let rec infer_pattern ?expected env (pat : Ast.pattern)
    : (string * scheme) list * ty =
  report_duplicate_pattern_binders env pat;
  match pat with
  | Ast.PatWild sp ->
    let t = fresh_var env.level in
    (match !wildcard_sink with Some log -> log := (sp, t) :: !log | None -> ());
    (* Record in type_map so lower_match.ml's pattern-matrix compiler can look
       up the resolved (possibly-still-polymorphic) type via ty_of_span for
       constructor-field sub-patterns it discards — e.g. `Cons(_, t) -> ...`.
       Without this, a discarded field's synthetic TIR var never resolves to
       a concrete type through monomorphization (unlike a NAMED field, which
       gets fixed up the same way) and Perceus conservatively treats it as
       RC-managed, corrupting compiled programs when the concrete type is
       actually an unboxed scalar (e.g. Float) — see lower_match.ml. *)
    Hashtbl.replace env.type_map sp t;
    [], t

  | Ast.PatVar name ->
    let t = fresh_var env.level in
    (* Record in type_map so lower.ml can look up the resolved type via ty_of_span.
       Unification happens after infer_pattern returns; repr t follows the link. *)
    Hashtbl.replace env.type_map name.span t;
    (* D5: the binder's span, picked up by [bind_pattern_bindings]. *)
    Hashtbl.replace env.pat_spans name.txt name.span;
    [(name.txt, Mono t)], t

  | Ast.PatLit (lit, _) ->
    [], ty_of_lit lit

  | Ast.PatTuple (ps, _) ->
    (* Thread per-element expected types so a nested record pattern inside a
       tuple pattern — which is what desugar builds for multi-param fns —
       still gets an expected type to open its field list against. *)
    let elem_expected =
      match expected with
      | Some t -> (match repr t with TTuple ts -> ts | _ -> [])
      | None -> []
    in
    let bs_tys =
      List.mapi (fun i p ->
        match List.nth_opt elem_expected i with
        | Some et -> infer_pattern ~expected:et env p
        | None    -> infer_pattern env p) ps
    in
    let bindings = List.concat_map fst bs_tys in
    let tys      = List.map snd bs_tys in
    bindings, TTuple tys

  | Ast.PatCon (name, ps) ->
    (* When the bare constructor name is ambiguous and the scrutinee type is
       known (threaded in from [infer_match] / nested constructor arguments),
       prefer the candidate whose parent type matches, instead of relying on
       [lookup_ctor]'s order-dependent "most recently registered wins". *)
    (let ci_opt =
       (* Resolution precedence for a bare (unqualified) pattern constructor:
          1. A KNOWN scrutinee type that UNIQUELY identifies the constructor
             wins first — matching a value of an imported type
             `N.Remote = Reg(String)` via bare `Reg(s)` must resolve to
             `N.Remote`'s ctor even when the current module locally defines a
             same-named `Reg` on a different type (Finding-1).
          2. Otherwise same-module precedence: a module's own constructor
             outranks a same-named sibling's.  This is what wins when the
             expected type name is itself shared by several candidates (two
             sibling `Registry` types) so step 1 is ambiguous.
          3. Then the order-dependent expected-type head (legacy behaviour for
             a genuinely ambiguous cross-module name with no same-module match).
          4. Then the raw head / qualified resolution. *)
       let expected_tn =
         if String.contains name.txt '.' then None
         else match expected with
           | Some t -> (match repr t with TCon (tn, _) -> Some tn | _ -> None)
           | None -> None
       in
       let by_expected_unique = match expected_tn with
         | Some tn -> lookup_ctor_in_type_unique name.txt tn env
         | None -> None
       in
       match by_expected_unique with
       | Some _ as r -> r
       | None ->
       match lookup_ctor_same_module name.txt env with
       | Some _ as r -> r
       | None ->
       let by_expected = match expected_tn with
         | Some tn -> lookup_ctor_in_type name.txt tn env
         | None -> None
       in
       match by_expected with
       | Some _ as r -> r
       | None ->
         match lookup_ctor name.txt env with
         | Some _ as r -> r
         | None ->
           let _, resolved = resolve_qualified_ctor name.txt env in
           resolved
     in
     match ci_opt, (if ci_opt = None then private_ctor_msg ~use:`Match name.txt env else None) with
     | None, Some msg ->
       Err.error ~code:Err.Code.private_constructor env.errors ~span:name.span msg;
       List.concat_map fst (List.map (infer_pattern env) ps), TError
     | None, None ->
       let need = Option.map (fun t -> NeedType t) expected in
       let hint = unknown_ctor_hint ?need name.txt env in
       let msg = Printf.sprintf "I don't know a constructor called `%s`.%s" name.txt hint in
       (match unknown_ctor_fix ?need name.txt env with
        | Some k ->
          Err.error_with_fix ~code:Err.Code.unknown_constructor env.errors ~span:name.span
            ~fix:(Err.FReplace { span = name_only name; text = k }) msg
        | None -> Err.error ~code:Err.Code.unknown_constructor env.errors ~span:name.span msg);
       let bindings = List.concat_map fst (List.map (infer_pattern env) ps) in
       bindings, TError
     | Some ci, _ ->
       (* A bare, unqualified reference whose candidates span more than one
          DECLARING MODULE (not just more than one bare type name — two
          candidates from the SAME module sharing a ctor name across
          unrelated types is the pre-existing, harmless case below) is
          genuinely ambiguous when the current module owns none of them.

          BUT a KNOWN scrutinee/expected type that UNIQUELY identifies the
          constructor is not ambiguous at all — step 1 of the resolution
          precedence above already picked the right candidate by type. The
          diagnostic must mirror that: matching a value of type `Defs.Thing`
          via bare `Bar(_)` is unambiguous even when stdlib's `Plot.SeriesKind`
          also declares a `Bar`, so gate the whole ambiguity report on the
          expected type NOT having resolved it (same `lookup_ctor_in_type_unique`
          predicate `by_expected_unique` uses). *)
       let resolved_by_expected_unique =
         (not (String.contains name.txt '.'))
         && (match expected with
             | Some t ->
               (match repr t with
                | TCon (tn, _) -> lookup_ctor_in_type_unique name.txt tn env <> None
                | _ -> false)
             | None -> false)
       in
       (if not (String.contains name.txt '.')
           && not resolved_by_expected_unique then begin
         let candidates = all_ctor_candidates_named name.txt env in
         let distinct_modules = List.sort_uniq compare (List.map snd candidates) in
         let local_owns_one =
           List.exists
             (fun (_, m) ->
                m = env.current_module
                || List.exists (same_package_namespace m)
                     (local_module_paths env))
             candidates in
         if List.length distinct_modules > 1 && not local_owns_one then begin
           let lines = List.map (fun (t, m) ->
               Printf.sprintf "  • `%s.%s` — from type `%s` in module `%s`"
                 m name.txt t m) candidates in
           Err.error ~code:Err.Code.ambiguous_constructor env.errors ~span:name.span
             (Printf.sprintf
                "Constructor `%s` is ambiguous between multiple modules:\n%s\n\
                 Use a qualified form to disambiguate."
                name.txt (String.concat "\n" lines))
         end else begin
           let all_types = all_ctors_named name.txt env in
           if List.length all_types > 1 then
             Err.hint ~code:Err.Code.ambiguous_constructor env.errors ~span:name.span
               (ambiguous_ctor_hint env name.txt all_types)
         end
       end);
       let arg_tys, result_ty = instantiate_ctor env ci in
       (* Record in type_map so lower_match.ml's pattern-matrix compiler can look
          up the resolved type via ty_of_span for a NESTED constructor
          sub-pattern (e.g. `Cons(Row(fp), rest)`'s `Row(fp)`) — without this the
          destructured field var stays TVar "_" forever, and if the ctor's short
          name collides with another type's ctor (Collision_set), codegen's
          ambiguous by-arity ctor_entry fallback can pick the WRONG type's tag. *)
       Hashtbl.replace env.type_map name.span result_ty;
       (* Resolve the constructor's own type against the expected type BEFORE
          walking its arguments.  [instantiate_ctor] hands back fresh vars for
          the parent type's parameters, so `Some`'s argument is still an
          unbound var here and is only linked to the scrutinee's payload by the
          caller's unify, AFTER the arguments have been inferred.  A sub-pattern
          that needs a CONCRETE expected type — a record pattern, which uses it
          to open its field list — would see that bare var and fall back to
          closed synthesis, so `Some({ status: s })` against
          `Option({status, body})` failed while the full
          `Some({ status: s, body: b })` happened to unify anyway.  Binding the
          parameter first makes [arg_tys] repr to real types. *)
       (match expected with
        | Some exp_ty ->
          unify env ~span:name.span
            ~reason:(Some (RBuiltin
              (Printf.sprintf "I'm checking the pattern for constructor `%s`."
                 name.txt)))
            result_ty exp_ty
        | None -> ());
       let n_expected = List.length arg_tys in
       let n_got      = List.length ps in
       if n_expected <> n_got then begin
         Err.error ~code:Err.Code.constructor_arity env.errors ~span:name.span
           (Printf.sprintf
              "Constructor `%s` expects %d argument(s) in a pattern but I got %d."
              name.txt n_expected n_got);
         let bindings = List.concat_map fst (List.map (infer_pattern env) ps) in
         bindings, TError
       end else begin
         let all_bindings = ref [] in
         List.iter2 (fun pat arg_ty ->
             let bindings, pat_ty = infer_pattern ~expected:arg_ty env pat in
             all_bindings := bindings @ !all_bindings;
             unify env ~span:name.span
               ~reason:(Some (RBuiltin
                 (Printf.sprintf "I'm checking the pattern for constructor `%s`."
                    name.txt)))
               pat_ty arg_ty
           ) ps arg_tys;
         !all_bindings, result_ty
       end)

  | Ast.PatAtom (_, ps, _) ->
    let bs_tys   = List.map (infer_pattern env) ps in
    let bindings  = List.concat_map fst bs_tys in
    bindings, t_atom

  | Ast.PatRecord (flds, sp) ->
    (* Record patterns have OPEN field lists: `{ x }` matches any record with
       at least an `x`.  Since [unify] requires exact field-set equality
       (no width subtyping, no row variables), we cannot synthesize the
       pattern's type from the mentioned fields and unify — that rejects every
       partial pattern.  Drive the sub-patterns from the EXPECTED type
       instead, and return the expected type unchanged so the caller's unify
       is a no-op.

       When the expected type is still a variable, ask it for the mentioned
       fields ([need_field]) and leave it open, as an update does.  With no
       expected type at all, fall back to the old closed-record synthesis: it
       is the only thing that can constrain the scrutinee. *)
    let expected_rec =
      match expected with
      | Some t -> expand_record env (repr t)
      | None -> None
    in
    (match expected_rec with
     | Some (TRecord expected_flds) ->
       let bindings = ref [] in
       List.iter (fun ((name : Ast.name), pat) ->
         match List.assoc_opt name.Ast.txt expected_flds with
         | Some fty ->
           let bs, pty = infer_pattern ~expected:fty env pat in
           unify env ~span:name.Ast.span ~reason:(Some (RMatchArm sp)) fty pty;
           bindings := bs @ !bindings
         | None ->
           Err.report env.errors
             { Err.severity = Error; span = name.Ast.span;
               message =
                 Printf.sprintf "This record has no field `%s`." name.Ast.txt;
               labels = [];
               notes  =
                 [Printf.sprintf "Available fields: %s"
                    (String.concat ", " (List.map fst expected_flds))];
               code = Err.Code.unknown_record_field;
               fix  = None }
       ) flds;
       (* Record the PATTERN's own type under its span.  lower_match's
          [expand_record_column] emits [EField] on the column's scrutinee, and
          llvm_emit can only compute a static GEP when that scrutinee's TIR
          type is the record's — otherwise it falls back to the by-name
          dynamic accessor and decodes the result with the FIELD's type, which
          dereferences an inline unboxed Float as a pointer (SIGSEGV).  A
          NESTED record column (a record inside a constructor payload) has a
          synthetic sub-var deliberately left at the lowering placeholder, so
          this span is the only place the record type can be recovered from. *)
       Hashtbl.replace env.type_map sp (TRecord expected_flds);
       !bindings, TRecord expected_flds
     | _ when Option.bind expected unknown_record_var <> None ->
       let rec_ty = Option.get expected in
       let bindings = List.fold_left (fun acc ((name : Ast.name), pat) ->
           let fty = match needed_field_ty env rec_ty name.Ast.txt with
             | Some t -> t
             | None ->
               let t = fresh_var env.level in
               need_field env ~span:name.Ast.span rec_ty name.Ast.txt t;
               t in
           let bs, pty = infer_pattern ~expected:fty env pat in
           unify env ~span:name.Ast.span ~reason:(Some (RMatchArm sp)) fty pty;
           bs @ acc) [] flds in
       (* The variable itself: lowering reads the record type it ends up as,
          and reads the fields by name if it never becomes one. *)
       Hashtbl.replace env.type_map sp rec_ty;
       bindings, rec_ty
     | _ ->
       let bindings = ref [] in
       let fld_tys = List.map (fun ((name : Ast.name), pat) ->
           let bs, t = infer_pattern env pat in
           bindings := bs @ !bindings;
           (name.Ast.txt, t)
         ) flds
       in
       let sorted =
         List.sort (fun (a, _) (b, _) -> String.compare a b) fld_tys in
       (* Same reason as the expected-driven branch above. *)
       Hashtbl.replace env.type_map sp (TRecord sorted);
       !bindings, TRecord sorted)

  | Ast.PatOr (alts, sp) ->
    (* Every alternative must have the same type, AND must bind the same names
       at the same types.  Lowering splits the row into one per alternative but
       shares a single lowered body, reached through a join point whose
       parameters are the arm's binders ([pat_binder_vars] in lower_match.ml) —
       so a name only some alternatives supply would be unbound on the paths
       that don't, and a name supplied at two different types has no single
       parameter type.  Both are rejected here rather than miscompiled.

       [span_of_pat] isn't defined until later in this file (it's used by
       exhaustiveness checking, which runs after inference), so diagnostics
       point at the whole or-pattern's span [sp] rather than at the specific
       offending alternative. *)
    let results = List.map (fun p -> infer_pattern ?expected env p) alts in
    (match results with
     | [] -> [], fresh_var env.level
     | (_, t0) :: rest ->
       List.iter (fun (_, t) ->
         unify env ~span:sp ~reason:(Some (RMatchArm sp)) t0 t) rest;
       let bs0 = match results with (bs, _) :: _ -> bs | [] -> [] in
       let ty_of_scheme = function Mono t -> t | Poly (_, _, t) -> t in
       let names bs = List.sort_uniq String.compare (List.map fst bs) in
       let n0 = names bs0 in
       let report_names_differ missing extra =
         let describe label ns =
           Printf.sprintf "%s: %s" label
             (String.concat ", " (List.map (fun n -> "`" ^ n ^ "`") ns))
         in
         let detail =
           String.concat "; "
             ((if missing = [] then []
               else [describe "bound by an earlier alternative only" missing])
              @ (if extra = [] then []
                 else [describe "bound by a later alternative only" extra]))
         in
         Err.report env.errors
           { Err.severity = Error; span = sp;
             message = "Or-pattern alternatives must bind the same variables.";
             labels = [];
             notes  =
               [detail;
                "Every alternative of `p1 | p2` shares one arm body, so a name \
                 bound by only some alternatives would be undefined when the \
                 others match.";
                "Bind the same names in every alternative, split this into \
                 separate arms, or match the common shape and test the \
                 difference in a `when` guard."];
             code = Err.Code.or_pattern_binding;
             fix  = None }
       in
       List.iter (fun (bs, _) ->
         let ni = names bs in
         if ni <> n0 then
           report_names_differ
             (List.filter (fun n -> not (List.mem n ni)) n0)
             (List.filter (fun n -> not (List.mem n n0)) ni)
         else
           (* Same names: each must carry the same type in every alternative,
              since the join point gives it exactly one parameter. *)
           List.iter (fun (n, sch) ->
             match List.assoc_opt n bs0 with
             | Some sch0 ->
               unify env ~span:sp
                 ~reason:(Some (RBuiltin
                   (Printf.sprintf
                      "`%s` is bound by more than one alternative of this \
                       or-pattern, so every alternative must bind it at the \
                       same type." n)))
                 (ty_of_scheme sch0) (ty_of_scheme sch)
             | None -> ()) bs
       ) rest;
       bs0, t0)

  | Ast.PatAs (inner, name, _) ->
    (* Thread [expected] into the aliased pattern, exactly as [PatTuple] and
       constructor arguments do.  Dropping it sent a record pattern under an
       alias (`{ code: 404 } as w`) down the CLOSED-synthesis branch, so `w`
       got the narrow `{ code : Int }` instead of the scrutinee's own type —
       two misleading errors (`expected { code : Int } but got
       { code : Int, msg : String }` and `this record does not have a field
       called msg`), neither pointing at the real cause. *)
    let bindings, t = infer_pattern ?expected env inner in
    Hashtbl.replace env.type_map name.span t;
    (name.txt, Mono t) :: bindings, t

and ty_of_lit = function
  | Ast.LitInt    _ -> t_int
  | Ast.LitFloat  _ -> t_float
  | Ast.LitBool   _ -> t_bool
  | Ast.LitString _ -> t_string
  | Ast.LitAtom   _ -> t_atom

(* =================================================================
   §5  Expression checking — bidirectional
   ================================================================= *)

(* =================================================================
   Pattern exhaustiveness checking — now
   lib/typecheck/typecheck_exhaustive.ml.  [include] for the same reason as
   the modules above.
   ================================================================= *)
include Typecheck_exhaustive

(* ── Linear captures by a closure ──────────────────────────────────── *)

(** The used-flag of every linear entry in scope before a closure's body is
    checked.  Keyed by the entry itself, not its name, so the closure's own
    parameters (bound after the snapshot) never appear in it, even when one
    shadows an outer name. *)
let capture_snapshot env = List.map (fun le -> (le, !(le.le_used))) env.lin

(** After a closure's body: an outer linear or affine value that was unused
    before and is used now was captured, and a closure may be called any
    number of times.  Shared by every closure-forming site (the [ELam] infer
    arm, the [ELam] check-mode peel, [ELetFn]); it used to live only in the
    infer arm, so a lambda passed straight to an annotated function, and a
    local [fn ... end], could capture a linear value and duplicate it. *)
let check_captures env ~span snapshot =
  List.iter (fun (le, was_used) ->
      if not was_used && !(le.le_used) && effective_lin env le <> Ast.Unrestricted then begin
        (* F5: a later use of [le] is a double use whose first consumption
           sits in this closure body, which runs once per call. *)
        (match !(le.le_first_use) with
         | Some sp when not (List.mem_assoc sp !(le.le_where)) ->
           le.le_where :=
             (sp, "inside a closure that can run more than once (each \
                   iteration consumes it)") :: !(le.le_where)
         | _ -> ());
        let name = lin_display_name le.le_name in
        Err.error ~code:Err.Code.linear_captured env.errors ~span
          (Printf.sprintf
             "The linear value `%s` cannot be captured by a closure.\n\
              A closure may be called multiple times, which would violate \
              the exactly-once guarantee.\n\
              Pass `%s` as a parameter to the closure instead." name name)
      end)
    snapshot

(* ── Linear discards by a wildcard ─────────────────────────────────── *)

(** Builtins that never return.  March has no [Never] type ([panic : String ->
    a]), so "this path does not fall through" is recognised syntactically; this
    is the one list of names that counts. *)
let diverging_builtins = [ "panic"; "panic_"; "todo_"; "unreachable_" ]

(** Whether every way through [e] ends in a diverging builtin call, so nothing
    after it runs.  Conservative: a user function that always panics is not
    recognised. *)
let rec path_diverges (e : Ast.expr) =
  match e with
  | Ast.EApp (Ast.EVar n, _, _) -> List.mem n.txt diverging_builtins
  | Ast.EBlock (es, _) ->
    (match List.rev es with last :: _ -> path_diverges last | [] -> false)
  | Ast.EIf (_, t, f, _) -> path_diverges t && path_diverges f
  | Ast.ERestrict (_, b, _) -> path_diverges b
  | Ast.EMock (_, _, b, _) -> path_diverges b
  | Ast.EMatch (_, brs, _) ->
    brs <> [] && List.for_all (fun (br : Ast.branch) -> path_diverges br.branch_body) brs
  | Ast.ECond (arms, _) ->
    arms <> [] && List.for_all (fun (_, b) -> path_diverges b) arms
  | _ -> false

(* ── Linear values across branches ───────────────────────────────── *)

(** A match arm's pattern as the user wrote it, for naming the arm in a
    linearity label ("the `Some(v)` arm").  [None] when it would be too long
    to read inline; the caller then names the arm by its line. *)
let show_arm_pattern (p : Ast.pattern) : string option =
  let lit = function
    | Ast.LitInt n -> string_of_int n
    | Ast.LitFloat f -> Printf.sprintf "%g" f
    | Ast.LitString s -> Printf.sprintf "%S" s
    | Ast.LitBool b -> string_of_bool b
    | Ast.LitAtom a -> ":" ^ a
  in
  let rec go (p : Ast.pattern) =
    match p with
    | Ast.PatWild _ -> "_"
    | Ast.PatVar n -> n.txt
    | Ast.PatCon (n, []) -> n.txt
    | Ast.PatCon (n, ps) -> n.txt ^ "(" ^ String.concat ", " (List.map go ps) ^ ")"
    | Ast.PatAtom (a, [], _) -> ":" ^ a
    | Ast.PatAtom (a, ps, _) -> ":" ^ a ^ "(" ^ String.concat ", " (List.map go ps) ^ ")"
    | Ast.PatTuple (ps, _) -> "(" ^ String.concat ", " (List.map go ps) ^ ")"
    | Ast.PatLit (l, _) -> lit l
    | Ast.PatRecord (fs, _) ->
      "{ " ^ String.concat ", " (List.map (fun ((n : Ast.name), fp) ->
          match fp with
          | Ast.PatVar v when v.txt = n.txt -> n.txt
          | _ -> n.txt ^ ": " ^ go fp) fs) ^ " }"
    | Ast.PatAs (p, n, _) -> go p ^ " as " ^ n.txt
    | Ast.PatOr (ps, _) -> String.concat " | " (List.map go ps)
  in
  let s = go p in
  if String.length s <= 40 && not (String.contains s '$') then Some s else None

(** The noun phrase naming one arm of a [match]: "the `Some(v)` arm", or "the
    arm on line N" for a pattern too long to quote. *)
let describe_arm (br : Ast.branch) =
  match show_arm_pattern br.branch_pat with
  | Some p -> Printf.sprintf "the `%s` arm" p
  | None ->
    Printf.sprintf "the arm on line %d" (span_of_expr br.branch_body).Ast.start_line


let report_mixed_consumption env ~span le ~consumed_at ~skipped =
  if not !(le.le_poisoned) then
  let name = lin_display_name le.le_name in
  let labels =
    (match consumed_at with
     | Some sp ->
       [ { Err.lbl_span = sp;
           Err.lbl_message = Printf.sprintf "`%s` is consumed on this branch" name } ]
     | None -> [])
    @ (match skipped with
       | Some e ->
         [ { Err.lbl_span = span_of_expr e;
             Err.lbl_message = "but not on this one, where it is dropped" } ]
       | None -> [])
  in
  Err.report env.errors
    { Err.severity = Err.Error; span; message = mixed_message name; labels;
      notes = []; code = Err.Code.linear_mixed_consumption; fix = None }

(** Join the linear-use state of a branch construct's mutually exclusive
    paths.  [snapshot] is each entry's (used, first use) on entry; [results]
    pairs each path's body (for divergence and a label; [None] = unknown) with
    each entry's (used, first use) after that path, in [snapshot]'s order.

    An entry already used on entry stays used.  An affine or unrestricted one
    is consumed iff some path consumed it: dropping it on a path is what affine
    permits.  A [Linear] one (and a pending one, which may turn out linear)
    must be consumed on EVERY path that can fall through, or on none of them;
    a path that diverges runs nothing after it, so it does not count.  Mixed is
    reported here for a decided entry and recorded in [le_mixed] for a pending
    one, and the entry is then marked consumed so the scope's close does not
    add a second report. *)
let join_linear_paths ?all_note env ~span snapshot results =
  let results =
    List.map (fun (body, desc, flags) -> (body, desc, Array.of_list flags)) results in
  List.iteri (fun i (le, was, was_first) ->
      let per_path = List.map (fun (body, desc, flags) -> (body, desc, flags.(i))) results in
      let any_used = List.exists (fun (_, _, (u, _)) -> u) per_path in
      let first_span = List.find_map (fun (_, _, (u, sp)) -> if u then sp else None) per_path in
      let union () =
        le.le_used := any_used;
        le.le_first_use := (if any_used then first_span else was_first)
      in
      (* F5: remember which path each consuming use sits on, for a later
         "used more than once" label.  An inner construct has already said
         where its own uses sit, and the innermost description is the one
         that locates the use, so an existing entry is kept. *)
      let note_where ~every =
        List.iter (fun (_, desc, (u, sp)) ->
            match desc, sp with
            | Some d, Some sp when u && not (List.mem_assoc sp !(le.le_where)) ->
              let w =
                match all_note with
                | Some n when every -> Printf.sprintf "in %s (%s)" d n
                | _ -> "in " ^ d
              in
              le.le_where := (sp, w) :: !(le.le_where)
            | _ -> ())
          per_path
      in
      if was then begin
        le.le_used := true; le.le_first_use := was_first
      end else begin
        (* Session-channel endpoints keep their own discipline (drop leniency
           for an undriven endpoint, the End-drop rule), even where a let-bound
           one is tracked Linear; the strict rule is for everything else. *)
        let is_channel =
          match lookup_var le.le_name env with
          | Some (Mono t) ->
            (match repr t with
             | TChan _ -> true
             | TLin (_, inner) -> (match repr inner with TChan _ -> true | _ -> false)
             | _ -> false)
          | _ -> false
        in
        let strict = (le.le_pending <> None || le.le_lin = Ast.Linear) && not is_channel in
        let fall =
          List.filter (fun (body, _, _) ->
              match body with Some e -> not (path_diverges e) | None -> true)
            per_path
        in
        let used_fall = List.filter (fun (_, _, (u, _)) -> u) fall in
        let every_path =
          List.length per_path > 1
          && List.for_all (fun (_, _, (u, _)) -> u) per_path in
        if any_used then note_where ~every:every_path;
        if not strict || fall = [] || not any_used
           || List.length used_fall = List.length fall then union ()
        else if used_fall = [] then begin
          (* Consumed only on paths that never return: nothing after them runs,
             so on every path that does return it is still unconsumed.  F5:
             keep the paths for [report_linear_never_used] to name. *)
          let name = lin_display_name le.le_name in
          let consumed =
            List.find_map (fun (_, _, (u, sp)) -> if u then sp else None) per_path in
          let skipped =
            List.find_map (fun (body, desc, _) ->
                match body with Some e -> Some (e, desc) | None -> None) fall in
          le.le_exit :=
            (match consumed with
             | Some sp ->
               [ { Err.lbl_span = sp;
                   Err.lbl_message =
                     Printf.sprintf "`%s` is consumed here, but this path never returns" name } ]
             | None -> [])
            @ (match skipped with
               | Some (e, desc) ->
                 [ { Err.lbl_span = span_of_expr e;
                     Err.lbl_message =
                       Printf.sprintf "%s returns without consuming `%s`"
                         (match desc with
                          | Some d -> String.capitalize_ascii d
                          | None -> "This path") name } ]
               | None -> []);
          le.le_used := false; le.le_first_use := was_first
        end else begin
          let consumed_at = match used_fall with (_, _, (_, sp)) :: _ -> sp | [] -> None in
          let skipped = List.find_map (fun (body, _, (u, _)) -> if u then None else body) fall in
          (match le.le_pending with
           | Some _ -> if !(le.le_mixed) = None then le.le_mixed := Some span
           | None -> report_mixed_consumption env ~span le ~consumed_at ~skipped);
          union ()
        end
      end)
    snapshot

(* ── Linear values and generic code ────────────────────────────────── *)

(** Every type variable in [t], by id: marked linear-ok when [t] is the type of
    a parameter declared [linear]/[affine]. *)
let mark_linear_ok env t =
  let rec go t = match repr t with
    | TVar { contents = Unbound (id, _) } -> Hashtbl.replace env.linear_ok_ids id ()
    | TArrow (a, b) -> go a; go b
    | TCon (_, args) | TTuple args -> List.iter go args
    | TRecord flds -> List.iter (fun (_, t) -> go t) flds
    | TLin (_, t) -> go t
    | _ -> ()
  in
  go t

(** Does a value of type [t] hold a value of an opted-in type variable, as
    data rather than behind a function arrow?  [a], [List(a)], [(a, Int)]
    do; [a -> Int] and the phantom [Pid(a)] do not.  A [TLin] parameter is
    already tracked by its own wrapper. *)
let holds_linear_ok_var env t =
  let rec go t = match repr t with
    | TVar { contents = Unbound (id, _) } -> Hashtbl.mem env.linear_ok_ids id
    | TArrow _ | TLin _ -> false
    | TCon ("Pid", _) -> false
    | TCon (_, args) | TTuple args -> List.exists go args
    | TRecord flds -> List.exists (fun (_, t) -> go t) flds
    | _ -> false
  in
  go t

(** `linear x : a` opts [a] in, so callers may pass a linear value for EVERY
    parameter of type [a]; but only [x] is tracked in the body.  A second
    parameter holding an [a] (`y : a`, `ys : List(a)`) could be dropped or
    duplicated, so it must be marked too.  Called once the body (and any
    return annotation) is solved, so an [a] the body unified another variable
    with is seen as well.  [params] pairs each named parameter with its type.
    (specs/progress/2026-09-19-linear-opt-in-covers-every-parameter.md) *)
let check_opt_in_params env ~fn_name (params : (Ast.param * ty) list) =
  List.iter (fun ((p : Ast.param), t) ->
      if p.param_lin = Ast.Unrestricted && holds_linear_ok_var env t then
        Err.error ~code:Err.Code.linear_generic_param env.errors ~span:p.param_name.span
          (Printf.sprintf
             "`%s` has type `%s`, which holds a type variable that a \
              `linear` parameter of `%s` opts in to linear values, so a \
              caller may pass a linear value here too.  Mark it `linear %s` \
              (or `affine %s`) so the body is checked to use it once."
             p.param_name.txt
             (* The type as written: a local [fn]'s annotation variables are
                fresh per parameter, so the solved type prints an internal
                name (`s2`) where the source says `a`. *)
             (match p.param_ty with
              | Some ann -> Ast.show_ty ann
              | None -> pp_ty (repr t))
             fn_name p.param_name.txt p.param_name.txt))
    params

(** Ids of the type variables in a NEGATIVE position of [ty]: the ones the
    function receives rather than produces.  [id : a -> a] consumes [a];
    [panic : String -> a] and [task_spawn : (Int -> a) -> Task(a)] only
    produce theirs, which is always safe. *)
let consumed_var_ids ty =
  let acc = ref [] in
  let rec go positive t = match repr t with
    | TVar { contents = Unbound (id, _) } -> if not positive then acc := id :: !acc
    | TArrow (a, b) -> go (not positive) a; go positive b
    (* `Pid(a)` is a handle: its parameter is phantom, the actor's state
       never travels with it, so receiving a pid can neither drop nor
       duplicate that state.  Without this, `pid_to_int(p)` -- or any
       function taking `Pid(a)` -- is refused for an actor whose state holds
       a linear value, such as a host of an `@[endpoints]` role. *)
    | TCon ("Pid", _) -> ()
    | TCon (_, args) | TTuple args -> List.iter (go positive) args
    | TRecord flds -> List.iter (fun (_, t) -> go positive t) flds
    | TLin (_, t) -> go positive t
    | _ -> ()
  in
  go true ty;
  !acc

(** The untyped call handlers [check_untyped_reply_param] reported, each
    as its body's span and its [reply_untyped_rename] diagnostic.  A Reply-typed
    [linear_generic_param] inside one of them (`actor_reply_retain(reply_to)`)
    is that diagnostic's to explain: [check_linear_instantiations], which runs
    once the module is solved, drops it and makes the rename an error. *)
let untyped_reply_handlers : (Ast.span * Err.diagnostic) list ref = ref []

(* The deprecated untyped call form (specs/progress/2026-12-18-actor-call-untyped-deprecation.md):
   what [check_untyped_call_form] needs once the module is solved.  Each
   [check_module_core] saves the lists it finds, starts empty and restores
   them on the way out, so a nested check does not see or clear its
   caller's. *)

(** An actor: its name, the module declaring it, its state type and its
    handlers in declaration order (an untyped call routes by that order). *)
type untyped_form_actor = {
  ufa_name : string;
  ufa_module : string;
  ufa_state : ty;
  ufa_handlers : Ast.actor_handler list;
}

let untyped_form_actors : untyped_form_actor list ref = ref []

(** Each call of the untyped form: the callee as written, its pid and
    sentinel arguments, and the module it is in. *)
let untyped_form_calls : (Ast.name * Ast.expr * Ast.expr * string) list ref = ref []

(** The constructors of each variant type in declaration order, by the type's
    identity: an untyped call's sentinel picks the handler at its own index. *)
let variant_ctor_order : (string, string list) Hashtbl.t = Hashtbl.create 64

let untyped_call_callees = [ "Actor.call_untyped"; "actor_call_untyped" ]
let untyped_reply_callees = [ "Actor.reply_untyped"; "actor_reply_untyped" ]

let record_untyped_form_call env (name : Ast.name) (args : Ast.expr list) =
  if List.mem name.Ast.txt untyped_call_callees
  && not (Typecheck_builtins.span_may_name_internal name.Ast.span) then
    match args with
    | [ pid; sentinel; _ ] ->
      untyped_form_calls := (name, pid, sentinel, env.current_module) :: !untyped_form_calls
    | _ -> ()

(** The bare builtins of the untyped form are as deprecated as their
    [Actor] wrappers (which carry `@[deprecated]` in stdlib/actor.march). *)
let warn_untyped_builtin env (name : Ast.name) =
  let msg = match name.Ast.txt with
    | "actor_call_untyped" ->
      Some "annotate the handler's channel `reply_to : Reply(T)` and call it with \
            `actor_call(pid, Handler, timeout_ms)`; `forge fix` does both where it can."
    | "actor_reply_untyped" ->
      Some "annotate the handler's channel `reply_to : Reply(T)` and answer with \
            `actor_reply`; `forge fix` does both where it can."
    | _ -> None in
  match msg with
  | Some msg when not (Typecheck_builtins.span_may_name_internal name.Ast.span)
               && not (List.exists (fun (d : Err.diagnostic) ->
                   d.Err.code = Err.Code.deprecated && d.Err.span = name.Ast.span)
                   env.errors.Err.diagnostics) ->
    Err.warning ~code:Err.Code.deprecated env.errors ~span:name.Ast.span
      (Printf.sprintf "`%s` is deprecated: %s" name.Ast.txt msg)
  | _ -> ()

let span_within (inner : Ast.span) (outer : Ast.span) : bool =
  inner.Ast.file = outer.Ast.file
  && (inner.start_line, inner.start_col) >= (outer.start_line, outer.start_col)
  && (inner.end_line, inner.end_col) <= (outer.end_line, outer.end_col)

(** Option B of specs/progress/2026-09-13-linear-generic-code-and-containers.md:
    a type variable is unrestricted unless its function opted in, so a generic
    function may drop or duplicate a value of that type, and instantiating it
    with a linear type where the function consumes it is an error.  Swept once
    the module is solved, over every named polymorphic use.  Constructors are
    exempt by construction: they never go through [instantiate]. *)
let check_linear_instantiations env =
  (* An operator (`+`, `==`, …) reads each operand exactly once and keeps
     none of them; a single use of a `linear Int` in `p.data + 1` is exactly
     that (accept/t67). *)
  let is_operator name =
    name <> "" && not (Char.equal name.[0] '_' ||
                       (Char.lowercase_ascii name.[0] <> Char.uppercase_ascii name.[0]))
  in
  (* A type variable an enclosing function opted in ([linear x : a]) stands
     for a value that may be linear at that function's call sites, so inside
     its body it is treated as linear here: `fn w(linear v : a) do dup(v) end`
     would otherwise launder a linear value through a [dup] that never opted
     in.  Not inside a [@[trusted_linear]] kernel, whose calls are reviewed. *)
  let rec mentions_linear_ok t =
    match repr t with
    | TVar { contents = Unbound (id, _) } -> Hashtbl.mem env.linear_ok_ids id
    | TArrow (a, b) -> mentions_linear_ok a || mentions_linear_ok b
    | TCon ("Pid", _) -> false
    | TCon (_, ts) | TTuple ts -> List.exists mentions_linear_ok ts
    | TRecord flds -> List.exists (fun (_, t) -> mentions_linear_ok t) flds
    | TLin (_, t) -> mentions_linear_ok t
    | _ -> false
  in
  Hashtbl.iter (fun sp (name, ids, tys, scheme_ty, trusted) ->
    if not (is_operator name) then
      let consumed = consumed_var_ids scheme_ty in
      let reported = ref false in
      List.iter2 (fun id t ->
          if not !reported && List.mem id consumed
             && not (Hashtbl.mem env.linear_ok_ids id) then begin
            let untyped_handler =
              match repr t with
              | TCon ("Actor.Reply", _) ->
                List.find_opt (fun (hs, _) -> span_within sp hs) !untyped_reply_handlers
              | _ -> None in
            (match untyped_handler with
             | Some (_, d) when d.Err.severity <> Err.Error ->
               let d' = { d with Err.severity = Err.Error } in
               env.errors.Err.diagnostics <-
                 List.map (fun x -> if x == d then d' else x) env.errors.Err.diagnostics;
               untyped_reply_handlers :=
                 List.map (fun (hs, x) -> if x == d then (hs, d') else (hs, x))
                   !untyped_reply_handlers
             | _ -> ());
            if untyped_handler <> None then reported := true
            else if contains_linear env t || contains_affine env t then begin
              reported := true;
              Err.error ~code:Err.Code.linear_generic_param env.errors ~span:sp
                (Printf.sprintf
                   "`%s` is %s, but `%s` is generic in a parameter of that type, \
                    so it may drop or duplicate the value.\n\
                    Consume the value here instead, or, if `%s` uses that parameter \
                    exactly once, mark it `linear` where `%s` is defined \
                    (`linear x : a`)."
                   (* An affine value's own wrapper would print as
                      "`affine T` is affine". *)
                   (if contains_linear env t then pp_ty (repr t)
                    else match repr t with
                      | TLin (Ast.Affine, inner) -> pp_ty (repr inner)
                      | t -> pp_ty t)
                   (if contains_linear env t then "linear" else "affine")
                   name name name)
            end else if not trusted && mentions_linear_ok t then begin
              reported := true;
              Err.error ~code:Err.Code.linear_generic_param env.errors ~span:sp
                (Printf.sprintf
                   "This passes `%s` a value that may be linear: the enclosing \
                    function opted in to linear values of its type \
                    (`linear x : ...`), but `%s` is generic in a parameter of that \
                    type, so it may drop or duplicate the value.\n\
                    Consume the value here instead, or, if `%s` uses that parameter \
                    exactly once, mark it `linear` where `%s` is defined."
                   name name name name)
            end
          end)
        ids tys)
    env.linear_generic_uses

(** Report every wildcard in [wilds] (from [with_wildcards], after the pattern
    has been unified) whose own type is linear or holds a linear value: [_]
    drops the value, and March has no destructor to run.  Judged on the
    wildcard's type, never the scrutinee's, so [S1(_)] discarding an [Int]
    payload is fine, while [(_, n)] over [(Option(S1), Int)] drops the [S1]
    inside the [Option] ([contains_linear], not [is_linear_ty]: the wildcard
    check predates the containment rule). *)
let check_wildcard_discards env (wilds : (Ast.span * ty) list) =
  List.iter (fun (sp, t) ->
      let judge () = if contains_linear env t then report_wildcard_discard env ~span:sp t in
      if mentions_early_use t then after_early_use t judge else judge ())
    (List.rev wilds)

(** `let _ = e` where [e]'s value is a tracked linear binding whose type does
    not itself say so ([discarded_linear_binding]).  Guarded on
    [contains_linear] so it fires only where [check_wildcard_discards] is
    silent — a type-carrying linear value stays that one's report, not two.

    Session endpoints are excluded, the same exclusion [ELet]'s [auto_lin]
    already makes: a [TChan] has its own, deliberately narrower must-close
    accounting (only a channel that reached [End] must be closed; a
    mid-protocol drop is out of scope, and the accept corpus creates-and-drops
    such endpoints on purpose — t42/t44). *)
let is_session_chan t =
  match repr t with TChan _ | TLin (_, TChan _) -> true | _ -> false

let check_wildcard_let_discard env (pat : Ast.pattern) rhs_expr rhs_ty =
  match pat with
  | Ast.PatWild sp
    when not (contains_linear env rhs_ty) && not (is_session_chan rhs_ty) ->
    (match discarded_linear_binding env rhs_expr with
     | Some name -> report_linear_wildcard_discard env ~span:sp ~name rhs_ty
     | None -> ())
  | _ -> ()

(** [Some f] when [name] is ["<cap_qual_prefix>.f"] for a fn [f] declared in
    the module being checked: the spelling desugar's [qualify_level] gives a
    bare intra-module call inside a nested module. *)
let own_module_fn env (name : string) : string option =
  let prefix = env.cap_qual_prefix ^ "." in
  if env.cap_qual_prefix <> "" && String.starts_with ~prefix name then
    let bare = String.sub name (String.length prefix)
        (String.length name - String.length prefix) in
    if bare <> "" && not (String.contains bare '.') && StrMap.mem bare env.local_fns
    then Some bare else None
  else None

(** The callback call-arity check (see [Typecheck_callarity]): in a call of a
    known function [f], an argument that is a function of KNOWN arity — a
    module fn named by value, a let-bound lambda, or a lambda literal — must
    take exactly as many arguments as [f]'s body applies that parameter to.
    Curried arrow types cannot tell `fn add(a, b)` from `fn a -> fn b -> …`,
    and March has no partial application, so a mismatch typechecked and then
    failed at runtime (an arity panic interpreted, a SIGSEGV compiled). *)
let rec callee_call_arities env (name : string)
    : (string * int option) list option =
  let entry_at sp =
    match StrMap.find_opt name env.param_call_arities with
    | Some (sp', ps) when sp = sp' -> Some ps
    | _ -> None in
  if String.contains name '.' then
    match StrMap.find_opt name env.qual_fn_arities with
    | Some (_, sp) -> entry_at sp
    | None -> None
  else
    match StrMap.find_opt name env.fn_arities with
    | Some (_, sp) -> entry_at sp
    | None ->
      (* A let-bound lambda literal: its entry is keyed by the let name at
         the lambda's span (see the [Ast.ELet] case of [infer_block]). *)
      (match StrMap.find_opt name env.lambda_arities with
       | Some (_, lam_sp, _) -> entry_at lam_sp
       | None ->
         (* `let h = f`: [h] is [f]. *)
         (match StrMap.find_opt name env.fn_aliases with
          | Some (_, orig) when orig <> name -> callee_call_arities env orig
          | _ -> None))

let check_callback_arities env (f : Ast.expr) (args : Ast.expr list) =
  let callee =
    match f with
    | Ast.EVar name ->
      Option.map (fun ps -> (name.txt, ps)) (callee_call_arities env name.txt)
    | _ -> None
  in
  match callee with
  | None -> ()
  | Some (fname, ps) when List.length ps = List.length args ->
    List.iter2 (fun (pname, m) (arg : Ast.expr) ->
        let rec strip = function Ast.EAnnot (e, _, _) -> strip e | e -> e in
        let arg = strip arg in
        let known =
          match m, arg with
          | None, _ -> None
          | Some _, Ast.ELam (params, _, lsp) ->
            Some ("This lambda", List.length params, lsp)
          | Some _, Ast.EVar v when String.contains v.txt '.' ->
            (match StrMap.find_opt v.txt env.qual_fn_arities with
             | Some (n, _) -> Some (Printf.sprintf "`%s`" v.txt, n, v.span)
             | None -> None)
          | Some _, Ast.EVar v ->
            (match StrMap.find_opt v.txt env.fn_arities,
                   StrMap.find_opt v.txt env.lambda_arities,
                   StrMap.find_opt v.txt env.fn_aliases with
             | Some (n, _), _, _ -> Some (Printf.sprintf "`%s`" v.txt, n, v.span)
             | None, Some (n, _, _), _ ->
               Some (Printf.sprintf "`%s` (a lambda)" v.txt, n, v.span)
             | None, None, Some (n, orig) ->
               Some (Printf.sprintf "`%s` (bound to `%s`)" v.txt orig, n, v.span)
             | None, None, None -> None)
          | Some _, _ -> None
        in
        match m, known with
        | Some m, Some (what, n, span) when n >= 1 && n <> m ->
          let plural k = if k = 1 then "" else "s" in
          let vars = List.init n (fun i -> String.make 1 (Char.chr (97 + i mod 26))) in
          (* The parameter's declared arrow depth: `f : b -> a -> b` (a fold)
             is 2, `pred : a -> Bool` (a filter) is 1.  Only a parameter
             whose type is itself curried at least [n] deep can take the
             curried rewrite; for `pred` the fix is a function of [m]
             parameters, and suggesting `fn a -> fn b -> …` was wrong. *)
          let param_depth =
            let sch_ty = match lookup_var fname env with
              | Some (Mono t) | Some (Poly (_, _, t)) -> Some t
              | None -> None in
            let rec nth_param t k =
              match repr t with
              | TArrow (a, b) -> if k = 0 then Some a else nth_param b (k - 1)
              | _ -> None in
            let rec depth t =
              match repr t with TArrow (_, b) -> 1 + depth b | _ -> 0 in
            let idx =
              let rec find i = function
                | [] -> None
                | (p, _) :: rest -> if p = pname then Some i else find (i + 1) rest in
              find 0 ps in
            match sch_ty, idx with
            | Some t, Some i -> Option.map depth (nth_param t i)
            | _ -> None
          in
          let curried_param =
            match param_depth with Some d -> d >= n | None -> true in
          let hint =
            if m = 1 && n >= 2 && curried_param then
              Printf.sprintf
                "`%s` applies `%s` one argument at a time (a curried \
                 function, `a -> b -> …`), and March has no partial \
                 application.\nPass a curried function instead:\n    %s"
                fname pname
                (match arg with
                 | Ast.EVar v ->
                   Printf.sprintf "fn %s -> %s(%s)"
                     (String.concat " -> fn " vars) v.txt (String.concat ", " vars)
                 | _ ->
                   Printf.sprintf "fn %s -> …" (String.concat " -> fn " vars))
            else if m = 1 && n >= 2 then
              Printf.sprintf
                "`%s` calls `%s` with one argument, so pass a function of \
                 one parameter:\n    fn x -> …" fname pname
            else
              Printf.sprintf
                "March functions are not curried: a function is always \
                 called with exactly its own number of arguments.\nPass a \
                 function of %d parameter%s." m (plural m)
          in
          Err.report env.errors
            { Err.severity = Err.Error; span;
              message = Printf.sprintf
                  "%s takes %d argument%s, but `%s` calls its parameter `%s` \
                   with %d argument%s.\n%s"
                  what n (plural n) fname pname m (plural m) hint;
              labels = []; notes = [];
              code = Err.Code.callback_arity_mismatch; fix = None }
        | _ -> ()) ps args
  | Some _ -> ()

(** The reason an argument of a call to [fname] is checked against its
    parameter type, said the way the call was written: "argument #2 of `f`,
    its parameter `pred`", or "the value piped into `f`".  A pipe
    `xs |> f(p)` is desugared to `f(xs, p)` with the pipe's span, which
    starts at [xs]: that is how a piped call is told apart, and why its
    written arguments are numbered from the second.  [None] (the plain
    "argument #i of a function call") when nothing is known of [fname]. *)
let call_arg_payload env (fname : string) (args : Ast.expr list) (sp : Ast.span) =
  let piped = match args with
    | a0 :: _ ->
      let s0 = span_of_expr a0 in
      s0.Ast.start_line = sp.Ast.start_line && s0.Ast.start_col = sp.Ast.start_col
    | [] -> false in
  let pnames = match callee_call_arities env fname with
    | Some ps when List.length ps = List.length args -> Some (List.map fst ps)
    | _ -> None in
  (* The callee as written (an interpolation's `$to_string` is `to_string`). *)
  let fname = Ast.source_name fname in
  fun idx ->
    let param = match pnames with
      | Some ps when idx < List.length ps ->
        let p = List.nth ps idx in
        if p = "" || p.[0] = '$' then None else Some p
      | _ -> None in
    let text =
      if piped && idx = 0 then
        (match param with
         | Some p -> Printf.sprintf "This is the value piped into `%s`, its parameter `%s`." fname p
         | None -> Printf.sprintf "This is the value piped into `%s`." fname)
      else
        let n = if piped then idx else idx + 1 in
        (match param with
         | Some p -> Printf.sprintf "This is argument #%d of `%s`, its parameter `%s`." n fname p
         | None -> Printf.sprintf "This is argument #%d of `%s`." n fname) in
    Some (RBecause (RFnArg (sp, idx), text))

(** What the expression being inferred is expected to be, for did-you-mean
    ranking only (X8 tier 1; [Typecheck_env.suggest_need]).  [infer_expr] has
    no expected type, so a caller that knows one ([check_expr]'s fallback to
    inference, [send]'s message) records it here, keyed by the span of the
    expression it is about to infer; the error path of that same expression
    reads it with [suggest_need_at].  The key keeps a sub-expression from
    seeing its parent's need.  It is read only when a name fails to resolve,
    so it cannot change inference. *)
let pending_suggest_need : (Ast.span * suggest_need) option ref = ref None

let with_suggest_need (e : Ast.expr) (need : suggest_need) (f : unit -> 'a) : 'a =
  match e with
  | Ast.ECon _ | Ast.EVar _ | Ast.EField _ | Ast.EApp _ ->
    let saved = !pending_suggest_need in
    pending_suggest_need := Some (span_of_expr e, need);
    Fun.protect ~finally:(fun () -> pending_suggest_need := saved) f
  | _ -> f ()

let suggest_need_at (sp : Ast.span) : suggest_need option =
  match !pending_suggest_need with
  | Some (s, n) when s = sp -> Some n
  | _ -> None

let suggest_type_at (sp : Ast.span) : ty option =
  match suggest_need_at sp with
  | Some (NeedType t) -> Some t
  | _ -> None

(** The diagnostics reported since [mark] (newest first). *)
let diags_since (env : env) (mark : Err.diagnostic list) : Err.diagnostic list =
  let rec go = function
    | l when l == mark -> []
    | [] -> []
    | d :: r -> d :: go r in
  go env.errors.Err.diagnostics

(** The report, made since [mark], that [name] is unknown, when it offered
    no spelling: "I cannot find `f`." or "Module `Q` does not export `f`."
    (X8 tier 2 adds the functions that fit the call to exactly these). *)
let unknown_callee_diag (env : env) (name : Ast.name) (mark : Err.diagnostic list)
  : Err.diagnostic option =
  let plain = match split_qualified name.txt with
    | Some (q, m) -> Printf.sprintf "Module `%s` does not export `%s`." q m
    | None -> Printf.sprintf "I cannot find `%s`." name.txt in
  List.find_opt (fun (d : Err.diagnostic) ->
      d.Err.span = name.span && d.Err.message = plain
      && (let sl = Err.slug_of_code d.Err.code in
          sl = Err.Code.unbound_variable || sl = Err.Code.unknown_qualified_name))
    (diags_since env mark)

(** [inner] lies within [outer]. *)
let span_within (inner : Ast.span) (outer : Ast.span) : bool =
  inner.Ast.file = outer.Ast.file
  && (inner.Ast.start_line, inner.Ast.start_col) >= (outer.Ast.start_line, outer.Ast.start_col)
  && (inner.Ast.end_line, inner.Ast.end_col) <= (outer.Ast.end_line, outer.Ast.end_col)

(** X8 tier 2, argument permutations: when a call of [name] reported a type
    mismatch in its arguments (since [mark]) and the function takes the
    same arguments in exactly one other order, say so on the first of those
    reports, with the reordered call as its fix. *)
let suggest_argument_order (env : env) (name : Ast.name) (args : Ast.expr list)
    (mark : Err.diagnostic list) : unit =
  if List.length args < 2 || String.contains name.txt '$' then ()
  else
    let arg_spans = List.map span_of_expr args in
    let in_args (d : Err.diagnostic) =
      Err.slug_of_code d.Err.code = Err.Code.type_mismatch
      && List.exists (span_within d.Err.span) arg_spans in
    match List.rev (List.filter in_args (diags_since env mark)) with
    | [] -> ()
    | first :: _ ->
      match lookup_var name.txt env with
      | None -> ()
      | Some sch ->
        match Typecheck_suggest.permutation env (scheme_body sch) args with
        | None -> ()
        | Some order ->
          let texts = List.map Typecheck_suggest.text_of arg_spans in
          let note, fix =
            if List.exists Option.is_none texts
            || List.exists (fun t -> String.contains (Option.get t) '\n') texts then
              let positions = List.map (fun i -> Printf.sprintf "#%d" (i + 1)) order in
              (Printf.sprintf "`%s` takes these arguments in another order: %s."
                 name.txt (String.concat ", " positions), None)
            else
              let texts = Array.of_list (List.map Option.get texts) in
              let reordered = String.concat ", " (List.map (fun i -> texts.(i)) order) in
              let first_sp = List.hd arg_spans
              and last_sp = List.nth arg_spans (List.length arg_spans - 1) in
              let what = if List.length args = 2 then "The two arguments are the other way round"
                else "These arguments are in the wrong order" in
              (Printf.sprintf "%s: `%s(%s)` fits." what name.txt reordered,
               Some (Err.FReplace { span = { first_sp with Ast.end_line = last_sp.Ast.end_line;
                                                           end_col = last_sp.Ast.end_col };
                                    text = reordered })) in
          env.errors.Err.diagnostics <- List.map (fun (x : Err.diagnostic) ->
              if x == first then
                { x with Err.notes = x.Err.notes @ [ note ];
                         fix = (match x.Err.fix with None -> Err.fix_opt fix | f -> f) }
              else x) env.errors.Err.diagnostics

(** What a name written as `spawn`'s actor (or a supervise block's child) is
    when it is certainly not an actor: [Some "a constructor of type `T`"],
    [Some "a message of actor `A`"] or [Some "a function"].  An actor's own
    name is a nullary constructor whose parent type is itself and is no
    declared type; a name bound to a [Pid] is an actor too.  [None] for an
    actor, and for a name nothing declares (lookup reports that one). *)
let spawn_non_actor env (name : string) : string option =
  let bare = match split_qualified name with Some (_, m) -> m | None -> name in
  let is_pid = match StrMap.find_opt name env.vars with
    | Some sch -> (match instantiate env.level env sch with
        | TCon ("Pid", _) -> true | _ -> false)
    | None -> false in
  (* A declared actor; failing that (an actor known only through another
     module's exports), a nullary constructor that is its own parent type and
     no declared type. *)
  let actor_name_ctor (ci : ctor_info) =
    Hashtbl.mem env.actor_names name || Hashtbl.mem env.actor_names bare
    || (not ci.ci_is_actor_msg && ci.ci_arg_tys = [] && ci.ci_type = bare
        && not (StrMap.mem ci.ci_type env.types)) in
  if is_pid then None
  else match StrMap.find_opt name env.ctors with
    | Some cis when List.exists actor_name_ctor cis -> None
    | Some (ci :: _) ->
      Some (match ci.ci_is_actor_msg, actor_of_msg_type ci.ci_type with
          | true, Some a -> Printf.sprintf "a message of actor `%s`" a
          | _ -> Printf.sprintf "a constructor of type `%s`" ci.ci_type)
    | Some [] | None ->
      (match StrMap.find_opt name env.vars with
       | Some _ -> Some (if StrMap.mem name env.fn_arities then "a function" else "a value")
       | None -> None)

(** The actor closest in spelling to [name], for a `spawn` or supervise
    child that names nothing: actor name constructors only. *)
let suggest_actor_name env (name : string) : string option =
  (* Never suggest a [@[stdlib_internal]] actor: `NodeQueue__Writer` would
     only lead to the stdlib_internal error. *)
  let actors = StrMap.fold (fun k cis acc ->
      if spawn_non_actor env k = None
      && not (Hashtbl.mem env.stdlib_internal_actors k)
      && List.exists (fun (ci : ctor_info) ->
          not ci.ci_is_actor_msg && ci.ci_arg_tys = [] && ci.ci_type = k) cis
      then (k, t_unit) :: acc else acc) env.ctors [] in
  suggest_field name actors

(** The error for `spawn`'s actor or a supervise block's child [n] that is
    not an actor, or names nothing; [false] when [n] is an actor. *)
let report_not_actor env ~(where : string) (n : Ast.name) : bool =
  match spawn_non_actor env n.txt with
  | Some what ->
    Err.error ~code:Err.Code.spawn_not_actor env.errors ~span:n.span
      (Printf.sprintf
         "`%s` is %s, not an actor, so %s cannot start it.\n\
          %s takes the name of an `actor` declaration, like `spawn(Counter)`."
         n.txt what where (String.capitalize_ascii where));
    true
  | None ->
    let known = StrMap.mem n.txt env.ctors || StrMap.mem n.txt env.vars in
    if known then false
    else begin
      let guess = suggest_actor_name env n.txt in
      let second = match guess with
        | Some g -> Printf.sprintf "\nDid you mean `%s`?" g
        | None -> "" in
      Err.report env.errors
        { Err.severity = Err.Error; span = n.span;
          message = Printf.sprintf "I don't know an actor called `%s`.%s" n.txt second;
          labels = []; notes = [];
          code = Err.Code.unknown_constructor;
          fix = Err.fix_opt (Option.map (fun g -> Err.FReplace { span = n.span; text = g }) guess) };
      true
    end

(** Where `let x = spawn(A)` bound [x]: the key [check_send_target] reads to
    point at the spawn that produced a pid. *)
let spawn_site_key (binder : Ast.span) =
  Printf.sprintf "spawnat:%s:%d:%d" binder.Ast.file binder.Ast.start_line binder.Ast.start_col

(** [send(pid, msg)]: reject a message the actor this pid points to cannot
    handle (finding 19, specs/lang/core-march-types.md §2.6.4).

    [msg]'s type is its owner's [<Actor>_Msg], and both backends route by that
    owner: compiled code gives every actor message a globally unique tag, so a
    message of another actor matches no branch of the target's dispatch and is
    dropped.  So the question is whether the OWNER's state could be the pid's.

    A pid's type is [Pid(state)], and an actor's state is a STRUCTURAL record,
    so the pid cannot name its actor; two actors with identically-shaped state
    share one [Pid] type.  The check is therefore one-sided.  "Could be" treats
    every unification variable and every non-record type as a wildcard, so it
    never rejects a program whose pid type it cannot see through (an
    unannotated or generic pid, a [Pid(SomeAlias)] that has not been expanded).
    What it misses, a message for an actor whose state has the same shape as
    the target's, is still dropped at run time on the compiled backend.

    A handler name two actors share is the sharp case: a bare [Get] resolves to
    ONE owner ([lookup_ctor]), so [send(other_pid, Get(1))] builds the wrong
    actor's message.  The interpreter dispatches by name and runs the target's
    handler anyway, while compiled code drops it.  When another actor with that
    handler fits the pid, the error says so; no qualified spelling selects an
    actor's message today, so the advice is to rename one handler. *)
let check_send_target env ~(span : Ast.span) (pid_ty : ty) ?pid_expr (msg : Ast.expr) (msg_ty : ty) : unit =
  let rec could_be a b =
    match repr a, repr b with
    | TVar _, _ | _, TVar _ -> true
    | TRecord fa, TRecord fb ->
      List.length fa = List.length fb
      && List.for_all2 (fun (na, ta) (nb, tb) -> na = nb && could_be ta tb) fa fb
    | TCon (na, aa), TCon (nb, ab) when na = nb ->
      List.length aa = List.length ab && List.for_all2 could_be aa ab
    | TCon (na, []), TCon (nb, []) ->
      (* Two different names are only certainly different types when neither
         can be an alias or a same-named nominal type from another module. *)
      let prim = [ "Int"; "Float"; "String"; "Bool"; "Char"; "Bytes"; "Atom"; "Unit" ] in
      not (List.mem na prim && List.mem nb prim)
    | TTuple aa, TTuple ab -> List.length aa = List.length ab && List.for_all2 could_be aa ab
    | (TRecord _ | TTuple _), (TRecord _ | TTuple _) -> false
    | _ -> true
  in
  let msg_sfx = "_Msg" in
  let actor_of_msg_type t =
    let n = String.length t and k = String.length msg_sfx in
    if n > k && String.sub t (n - k) k = msg_sfx then Some (String.sub t 0 (n - k)) else None
  in
  (* The state an actor's pid carries: [DActor] binds the actor name to
     [Pid(state)] in [env.vars] (bare, and module-qualified when nested). *)
  let state_of (ci : ctor_info) actor =
    let keys = actor :: (if ci.ci_module = "" then [] else [ci.ci_module ^ "." ^ actor]) in
    List.find_map (fun k ->
        match StrMap.find_opt k env.vars with
        | Some sch ->
          (match instantiate env.level env sch with
           | TCon ("Pid", [s]) -> Some s
           | _ -> None)
        | None -> None) keys
  in
  let fits pid_state ((a : string), (ci : ctor_info)) = match state_of ci a with
    | Some s -> could_be s pid_state
    | None -> true
  in
  (* Every actor-message constructor whose owner type satisfies [keep]. *)
  let actor_ctors keep =
    StrMap.fold (fun name cis acc ->
        List.fold_left (fun acc (ci : ctor_info) ->
            if ci.ci_is_actor_msg && keep name ci then
              match actor_of_msg_type ci.ci_type with
              | Some a when not (List.mem_assoc a acc) -> (a, ci) :: acc
              | _ -> acc
            else acc) acc cis)
      env.ctors []
  in
  match repr pid_ty, repr msg_ty with
  | TCon ("Pid", [pid_state]), TCon (owner_ty, []) when actor_of_msg_type owner_ty <> None ->
    (match repr pid_state with
     | TRecord _ ->
       let owner = actor_ctors (fun _ ci -> ci.ci_type = owner_ty) in
       if owner <> [] && not (List.exists (fits pid_state) owner) then begin
         let owner_name = fst (List.hd owner) in
         let ctor_name = match msg with
           | Ast.ECon (n, _, _) -> Some n.txt
           | _ -> None in
         let what = match ctor_name with
           | Some c -> Printf.sprintf "`%s`" c
           | None -> "this message" in
         (* Another actor that handles a message of the same name and fits. *)
         let alternatives = match ctor_name with
           | None -> []
           | Some c ->
             actor_ctors (fun name ci -> name = c && ci.ci_type <> owner_ty)
             |> List.filter (fits pid_state)
             |> List.map fst |> List.sort_uniq String.compare
         in
         let advice = match alternatives, ctor_name with
           | a :: _, Some c ->
             Printf.sprintf
               "`%s` is also a handler of %s, but a bare `%s` resolves to `%s`'s; \
                qualify it by the actor: `%s.%s`."
               c (String.concat ", " (List.map (fun a -> "`" ^ a ^ "`") alternatives))
               c owner_name a c
           | _ ->
             Printf.sprintf "Send it to a pid spawned from `%s`, or send this actor one \
                             of its own messages." owner_name
         in
         (* Name the pid's actor rather than its state record: the one actor
            declared in this file whose state this pid's state can be. *)
         let pid_actor =
           match actor_ctors (fun _ _ -> true)
                 |> List.filter (fun (a, ci) ->
                     a <> owner_name
                     && (match Hashtbl.find_opt env.decl_sites ("actor:" ^ a) with
                         | Some asp -> asp.Ast.file = span.Ast.file
                         | None -> false)
                     && (match state_of ci a with
                         | Some st -> could_be st pid_state
                         | None -> false)) with
           | [ (a, _) ] -> Some a
           | _ -> None
         in
         let spawn_site = match pid_expr with
           | Some (Ast.EVar x) ->
             (match StrMap.find_opt x.txt env.binder_spans with
              | Some bsp ->
                (match Hashtbl.find_opt env.decl_sites (spawn_site_key bsp) with
                 | Some ssp when ssp.Ast.file = span.Ast.file && ssp.Ast.start_line > 0 ->
                   Some (x.txt, ssp)
                 | _ -> None)
              | None -> None)
           | _ -> None
         in
         let pid_desc = match pid_actor, spawn_site with
           | Some a, Some (_, ssp) ->
             Printf.sprintf "this pid is an actor `%s` (spawned on line %d)" a ssp.Ast.start_line
           | Some a, None -> Printf.sprintf "this pid is an actor `%s`" a
           | None, _ -> Printf.sprintf "this pid points to an actor whose state is `%s`"
                       (pp_ty (repr pid_state))
         in
         let labels, notes = match pid_actor with
           | None -> [], []
           | Some a ->
             let own = StrMap.fold (fun cname cis acc ->
                 if not (String.contains cname '.')   (* bare keys, not `A.Msg` *)
                 && List.exists (fun (ci : ctor_info) ->
                     ci.ci_is_actor_msg && ci.ci_type = a ^ msg_sfx) cis
                 then cname :: acc else acc) env.ctors []
                       |> List.sort_uniq String.compare in
             (* The `spawn` that produced the pid when it is a `let` binder's
                 right-hand side; the actor's declaration otherwise. *)
             let labels = match spawn_site with
               | Some (x, ssp) ->
                 [ { Err.lbl_span = ssp;
                     lbl_message = Printf.sprintf "`%s` is spawned from `%s` here" x a } ]
               | None ->
                 match Hashtbl.find_opt env.decl_sites ("actor:" ^ a) with
                 | Some asp when asp.Ast.file = span.Ast.file && asp.Ast.start_line > 0 ->
                   [ { Err.lbl_span = asp;
                       lbl_message = Printf.sprintf "actor `%s` is declared here" a } ]
                 | _ -> []
             in
             (* One likely cause (§X4): when the advice already names this
                actor's own handler of the same message, listing what the
                actor handles only restates it. *)
             let notes =
               if List.mem a alternatives then []
               else match own with
                 | [] -> []
                 | ms -> [ Printf.sprintf "`%s` handles %s." a
                             (String.concat ", " (List.map (fun m -> "`" ^ m ^ "`") ms)) ]
             in
             labels, notes
         in
         Err.report env.errors
           { Err.severity = Err.Error; span;
             message = Printf.sprintf
                 "%s is a message for `%s`, but %s, so the message would be dropped.\n%s"
                 what owner_name pid_desc advice;
             labels; notes;
             code = Err.Code.send_wrong_actor; fix = None }
       end
     | _ -> ())
  | _ -> ()

(* ── Blame placement inside literals (diagnostics plan §X1) ───────────

   When a constructor application or a list / tuple / record literal fails
   to fit the type it is checked against, unification reports the mismatch
   on the whole literal ("Argument to constructor `Cons`" for a list).  This
   moves that one diagnostic onto the innermost part that is wrong and names
   the path to it ("In a list element of the `ports` field of …").

   It is diagnostics only: typing has already happened and nothing here
   binds a type variable.  Each part's type is read back from [type_map]
   (where [infer_expr] / [check_expr] recorded it) and compared with the
   part's expected type, which is computed from the expected type of the
   whole by substitution, never by unification.  The comparison is
   deliberately one-sided: two types are "apart" only when their heads
   plainly differ (another constructor, arity, tuple width or field set);
   anything undecided counts as fitting, so a correct part is never
   blamed. *)

(** Do [a] and [b] plainly disagree at some head?  [false] when unsure. *)
let rec types_apart env depth (a : ty) (b : ty) : bool =
  depth < 12 &&
  let expand t = match repr t with
    | TCon _ as c -> (match expand_record env c with Some r -> repr r | None -> c)
    | t -> t in
  match repr a, repr b with
  | (TVar _ | TError), _ | _, (TVar _ | TError) -> false
  | TLin (_, x), y | y, TLin (_, x) -> types_apart env (depth + 1) x y
  | TCon (na, aa), TCon (nb, ab) ->
    if na <> nb || List.length aa <> List.length ab then
      (* Two names for one record shape are not apart. *)
      (match expand a, expand b with
       | (TRecord _ as ra), (TRecord _ as rb) -> types_apart env (depth + 1) ra rb
       | _ -> true)
    else List.exists2 (types_apart env (depth + 1)) aa ab
  | TTuple aa, TTuple ab ->
    List.length aa <> List.length ab || List.exists2 (types_apart env (depth + 1)) aa ab
  | TArrow (a1, r1), TArrow (a2, r2) ->
    types_apart env (depth + 1) a1 a2 || types_apart env (depth + 1) r1 r2
  | TRecord fa, TRecord fb ->
    List.map fst fa <> List.map fst fb
    || List.exists2 (fun (_, x) (_, y) -> types_apart env (depth + 1) x y) fa fb
  | (TCon _ | TRecord _), (TCon _ | TRecord _) ->
    (match expand a, expand b with
     | (TRecord _ as ra), (TRecord _ as rb) -> types_apart env (depth + 1) ra rb
     | _ -> true)
  | TCon _, (TTuple _ | TArrow _) | (TTuple _ | TArrow _), TCon _
  | TTuple _, TArrow _ | TArrow _, TTuple _ -> true
  | _ -> false

(** A list literal is a chain of [Cons] nodes ending in [Nil] that all carry
    the literal's span (the parser's desugaring), so its tail has the node's
    own span; a written `Cons(x, Nil)` does not. *)
let is_list_literal_cons (name : Ast.name) args sp =
  name.txt = "Cons"
  && (match args with
      | [ _; Ast.ECon (t, _, tsp) ] -> (t.txt = "Cons" || t.txt = "Nil") && tsp = sp
      | _ -> false)

(** The innermost part of [e] whose recorded type is apart from what [exp]
    says it should be, with its path (outermost first), or [None]. *)
let rec locate_literal_part env (e : Ast.expr) (exp : ty) (path : string list)
  : (Ast.span * string list * ty * ty) option =
  let part_ty (p : Ast.expr) pexp =
    match Hashtbl.find_opt env.type_map (span_of_expr p) with
    | Some t when types_apart env 0 t pexp -> Some t
    | _ -> None in
  let first_apart parts =
    List.find_map (fun (p, pexp, seg) ->
        match seg with
        | None ->
          (* A list literal's tail: every node of the literal shares one
             span, so [type_map] can't tell them apart; walk on into it (its
             elements have spans of their own). *)
          locate_literal_part env p pexp path
        | Some s ->
          match part_ty p pexp with
          | None -> None
          | Some t ->
            let path' = path @ [ s ] in
            match locate_literal_part env p pexp path' with
            | Some _ as deeper -> deeper
            | None -> Some (span_of_expr p, path', t, pexp))
      parts in
  match e with
  | Ast.ECon (name, (_ :: _ as args), sp) ->
    let ci = match lookup_ctor_same_module name.txt env with
      | Some _ as r -> r | None -> lookup_ctor name.txt env in
    (match ci, repr exp with
     | Some ci, TCon (tn, eargs)
       when tn = ci.ci_type && List.length eargs = List.length ci.ci_params
            && List.length args = List.length ci.ci_arg_tys ->
       let saved = env.errors.Err.diagnostics in
       let tvars = ref (List.combine ci.ci_params eargs) in
       let arg_exps = List.map (surface_ty env ~tvars) ci.ci_arg_tys in
       env.errors.Err.diagnostics <- saved;
       let list_lit = is_list_literal_cons name args sp in
       let n = List.length args in
       first_apart (List.mapi (fun i (a, aexp) ->
           let seg =
             if list_lit then (if i = 0 then Some "a list element" else None)
             else if n = 1 then Some (Printf.sprintf "the argument of `%s`" name.txt)
             else Some (Printf.sprintf "argument %d of `%s`" (i + 1) name.txt) in
           (a, aexp, seg)) (List.combine args arg_exps))
     | _ -> None)
  | Ast.ETuple ((_ :: _ :: _ as es), _) ->
    (match repr exp with
     | TTuple ts when List.length ts = List.length es ->
       first_apart (List.mapi (fun i (p, t) ->
           (p, t, Some (Printf.sprintf "component %d" (i + 1)))) (List.combine es ts))
     | _ -> None)
  | Ast.ERecord (flds, _) ->
    (match expand_record env exp with
     | Some (TRecord req) ->
       first_apart (List.filter_map (fun ((n : Ast.name), fe) ->
           Option.map (fun t -> (fe, t, Some (Printf.sprintf "the `%s` field" n.txt)))
             (List.assoc_opt n.txt req)) flds)
     | _ -> None)
  | _ -> None

(** Move the type mismatch [check_expr] just reported on literal [e] (span
    [sp]) onto the part [locate_literal_part] finds, if any.  [mark] is the
    diagnostic list before the check. *)
let relocate_literal_mismatch env ~mark ~reason (e : Ast.expr) sp (expected : ty) =
  let cons_tail_check =
    (* A list literal's tail checked against its own [Cons]: the enclosing
       check of the whole literal shares this span and knows where the
       expected type came from, so it moves the diagnostic instead. *)
    match e, reason with
    | Ast.ECon (n, args, esp), Some r ->
      is_list_literal_cons n args esp && string_of_reason r = "Argument to constructor `Cons`."
    | _ -> false in
  match e with
  | _ when cons_tail_check -> ()
  | Ast.ECon (_, _ :: _, _) | Ast.ETuple (_ :: _ :: _, _) | Ast.ERecord _ ->
    let rec fresh l = if l == mark then [] else match l with [] -> [] | d :: r -> d :: fresh r in
    let added = fresh env.errors.Err.diagnostics in
    (match List.find_opt (fun (d : Err.diagnostic) ->
         d.Err.span = sp && Err.slug_of_code d.Err.code = Err.Code.type_mismatch) added with
     | None -> ()
     | Some d ->
       match locate_literal_part env e expected [] with
       | Some (psp, (_ :: _ as path), pty, pexp) when psp <> sp ->
         let segs = List.rev path in
         let path_note = Printf.sprintf "In %s." (String.concat " of " segs) in
         (* "Argument to constructor `C`." is what the path now says (and,
            for a list, the desugaring talking). *)
         let ctor_note = "Argument to constructor `" in
         let notes = List.filter (fun n ->
             not (String.length n >= String.length ctor_note
                  && String.sub n 0 (String.length ctor_note) = ctor_note)) d.Err.notes in
         let origin_lbl = "the expected type comes from here" in
         let has_origin = List.exists (fun (l : Err.label) -> l.Err.lbl_message = origin_lbl) d.Err.labels in
         let notes, labels =
           match reason with
           | Some r when not has_origin && span_of_reason r <> None ->
             let n = string_of_reason r in
             ((if List.mem n notes then notes else notes @ [ n ]),
              (match span_of_reason r with
               | Some rsp -> d.Err.labels @ [ { Err.lbl_span = rsp; lbl_message = origin_lbl } ]
               | None -> d.Err.labels))
           | _ -> (notes, d.Err.labels) in
         (* The headline is about this part, not the whole literal: its own
            pair, with a diff when the part differs further in (§X2). *)
         let diff_note = "The types differ here:" in
         let notes = List.filter (fun n ->
             not (String.length n >= String.length diff_note
                  && String.sub n 0 (String.length diff_note) = diff_note)) notes in
         let message, notes =
           match diff_mismatch_message env ~provided:pty ~required:pexp with
           | Some (h, note) -> (h, notes @ [ note ])
           | None ->
             (qualify_if_alike pexp pty (fun () ->
                  Printf.sprintf "expected %s but got %s."
                    (format_ty_for_error pexp) (format_ty_for_error pty)),
              notes @ List.filter (fun h -> not (List.mem h notes))
                        (common_mismatch_hint pty pexp)) in
         let d' = { d with Err.span = psp; message; notes = path_note :: notes; labels } in
         (* A wrong list element trips the [Cons] chain at more than one
            level, each a mismatch on the literal's span; they are all this
            one part's consequences, so only the moved one stays. *)
         let echo (x : Err.diagnostic) =
           x != d && List.memq x added && x.Err.span = sp
           && Err.slug_of_code x.Err.code = Err.Code.type_mismatch in
         env.errors.Err.diagnostics <-
           List.filter_map (fun x ->
               if x == d then Some d' else if echo x then None else Some x)
             env.errors.Err.diagnostics
       | _ -> ())
  | _ -> ()

(* -----------------------------------------------------------------
   Session channels in plain terms (§F3, mechanism 3).
   ----------------------------------------------------------------- *)

let a_ty t =
  let s = pp_ty t in
  let art = match s.[0] with 'A' | 'E' | 'I' | 'O' | 'U' -> "an" | _ -> "a" | exception _ -> "a" in
  Printf.sprintf "%s `%s`" art s

let either_label bs =
  match List.rev_map (fun (l, _) -> ":" ^ l) bs with
  | [] -> "a branch"
  | [ l ] -> "`" ^ l ^ "`"
  | last :: rest -> String.concat ", " (List.rev_map (fun l -> "`" ^ l ^ "`") rest) ^ " or `" ^ last ^ "`"

(** What a channel at [st] does next, as a verb phrase. *)
let rec session_step_text st =
  match st with
  | SSend (t, _) -> "send " ^ a_ty t
  | SRecv (t, _) -> "receive " ^ a_ty t
  | SMSend (r, t, _) -> Printf.sprintf "send %s to `%s`" (a_ty t) r
  | SMRecv (r, t, _) -> Printf.sprintf "receive %s from `%s`" (a_ty t) r
  | SChoose bs -> "choose " ^ either_label bs
  | SOffer bs | SOfferPending bs -> "wait for the other side to choose " ^ either_label bs
  | SEnd -> "be closed with `Chan.close`"
  | SRec _ -> session_step_text (unfold_srec st)
  | SVar _ | SError -> "go on"

(** The steps left on a channel at [st], up to a choice or four steps. *)
let session_plan st =
  let rec go n st acc =
    if n = 0 then List.rev ("…" :: acc) else
    match st with
    | SSend (_, k) | SRecv (_, k) | SMSend (_, _, k) | SMRecv (_, _, k) ->
      go (n - 1) k (session_step_text st :: acc)
    | SRec _ -> go n (unfold_srec st) acc
    | SEnd -> List.rev ("close" :: acc)
    | _ -> List.rev (session_step_text st :: acc) in
  String.concat ", then " (go 4 st [])

(** The protocol and role a channel at [st] follows, when exactly one
    protocol's projection has [st] as one of its states, and where in the
    protocol's steps that state is, when every state equal to it sits in
    one place. *)
let channel_origin env st =
  let rec states seen t =
    if List.exists (fun x -> x == t) seen then seen else
    let seen = t :: seen in
    match t with
    | SSend (_, k) | SRecv (_, k) | SMSend (_, _, k) | SMRecv (_, _, k) -> states seen k
    | SChoose bs | SOffer bs | SOfferPending bs -> List.fold_left (fun a (_, k) -> states a k) seen bs
    | SRec (_, body) -> states (states seen body) (unfold_srec t)
    | SEnd | SVar _ | SError -> seen in
  let hits = StrMap.fold (fun pname (pi : proto_info) acc ->
      List.fold_left (fun acc (role, proj) ->
          if List.exists (fun x -> session_ty_exact_equal x st) (states [] proj)
          then begin
            let places = List.sort_uniq compare (List.filter_map (fun (x, p) ->
                if session_ty_exact_equal x st then Some p else None)
                (Option.value ~default:[] (List.assoc_opt role pi.pi_positions))) in
            (pname, role, pi.pi_span, (match places with [ p ] -> Some p | _ -> None)) :: acc
          end else acc) acc pi.pi_projections)
      env.protocols [] in
  match hits with [ h ] -> Some h | _ -> None

(** A [Chan.*] call on a channel whose protocol is at another step:
    [doing] is what the call does ("send", "close this channel"). *)
let report_session_state env ~span ~op ~doing st =
  let origin = channel_origin env st in
  let labels = match origin with
    | Some (pname, role, psp, _) ->
      [ { Err.lbl_span = psp;
          lbl_message = Printf.sprintf "the channel is `%s`'s end of protocol `%s`, declared here" role pname } ]
    | None -> [] in
  (* The conversation drawn out to the step the channel is at.  The call
     is not a step of the protocol, so nothing marks what it tried. *)
  let diagram = match origin with
    | Some (pname, role, _, Some p) ->
      March_ast.Protocol_states.diagram ~proto:pname ~role
        ~subject:(Printf.sprintf "`%s`" role) ~here:p ()
    | _ -> None in
  Err.report env.errors
    { Err.severity = Error; span;
      message = Printf.sprintf "`%s` can't %s here: at this point the channel must %s."
          op doing (session_step_text st);
      labels;
      notes = ("What is left on this channel: " ^ session_plan st ^ ".") :: Option.to_list diagram;
      code = Err.Code.session_state_mismatch; fix = None }

(** The part of [t] at [path], seeing through linearity and nominal records. *)
let rec type_at env t path =
  match path, strip_lin t with
  | [], t -> Some t
  | DArg (_, i) :: rest, TCon (_, args) when i <= List.length args ->
    type_at env (List.nth args (i - 1)) rest
  | DComp i :: rest, TTuple ts when i <= List.length ts -> type_at env (List.nth ts (i - 1)) rest
  | DField n :: rest, (TRecord flds) ->
    Option.bind (List.assoc_opt n flds) (fun t -> type_at env t rest)
  | DField _ :: _, (TCon _ as tc) ->
    (match expand_nominal_record env tc with
     | Some (TRecord _ as r) -> type_at env r path | _ -> None)
  | DParam :: rest, TArrow (a, _) -> type_at env a rest
  | DResult :: rest, TArrow (_, b) -> type_at env b rest
  | _ -> None

(** Move the type mismatch [check_expr] just reported on call [e] (span
    [sp], inferred [inferred]) into the body of the one lambda argument
    that decides the wrong part (§X1, slice 2).  `List.map(xs, fn x -> x + 1)`
    against `List(String)`: [map]'s scheme returns `List(b)`, and only the
    lambda's result is `b`, so `x + 1` is what is wrong.  Read-only: the
    callee's generic scheme says which type variable the differing part of
    the result is, and the move happens only when exactly one argument
    mentions that variable, as a lambda's result. *)
let relocate_callback_mismatch env ~mark (e : Ast.expr) sp inferred expected =
  match e with
  | Ast.EApp (Ast.EVar fname, (_ :: _ as args), _) ->
    (match lookup_var fname.txt env with
     | Some (Poly (ids, _, sty)) ->
       let rec fresh l = if l == mark then [] else match l with [] -> [] | d :: r -> d :: fresh r in
       let added = fresh env.errors.Err.diagnostics in
       let is_mismatch (d : Err.diagnostic) =
         d.Err.span = sp && Err.slug_of_code d.Err.code = Err.Code.type_mismatch in
       (match List.find_opt is_mismatch added with
        | None -> ()
        | Some d ->
          (* Peel one arrow per argument: the parameters and the result. *)
          let rec peel n t acc = if n = 0 then Some (List.rev acc, t) else
              match strip_lin t with
              | TArrow (a, b) -> peel (n - 1) b (a :: acc) | _ -> None in
          let generic t = match strip_lin t with
            | TVar { contents = Unbound (id, _) } when List.mem id ids -> Some id | _ -> None in
          let rec mentions id t = match repr t with
            | TVar { contents = Unbound (i, _) } -> i = id
            | TCon (_, ts) | TTuple ts -> List.exists (mentions id) ts
            | TRecord fs -> List.exists (fun (_, t) -> mentions id t) fs
            | TArrow (a, b) -> mentions id a || mentions id b
            | TLin (_, t) -> mentions id t
            | _ -> false in
          (* Walk the scheme's result along [path] to the first generic
             variable on it: the variable, and the path from it on. *)
          let rec var_on t path = match generic t, path with
            | Some id, _ -> Some (id, path)
            | None, [] -> None
            | None, step :: rest ->
              Option.bind (type_at env t [ step ]) (fun t' -> var_on t' rest) in
          (match peel (List.length args) sty [], type_diffs env inferred expected with
           | Some (params, res), { td_path; _ } :: _ ->
             (match var_on res td_path with
              | Some (v, below) ->
                let decides (p, a) = match a with
                  | Ast.ELam (lps, body, _) ->
                    (match peel (List.length lps) p [] with
                     | Some (lparams, lres) when generic lres = Some v
                                                && not (List.exists (mentions v) lparams) ->
                       Some body
                     | _ -> None)
                  | _ -> None in
                let pairs = List.combine params args in
                (match List.filter_map decides pairs with
                 | [ body ] when List.length (List.filter (fun (p, _) -> mentions v p) pairs) = 1 ->
                   let last = match body with
                     | Ast.EBlock ((_ :: _ as es), _) -> List.nth es (List.length es - 1)
                     | b -> b in
                   let bsp = span_of_expr last in
                   let above = List.filteri (fun i _ -> i < List.length td_path - List.length below) td_path in
                   (match Hashtbl.find_opt env.type_map bsp, type_at env expected above with
                    | Some bty, Some want when bsp <> sp ->
                      (* A literal result narrows further, to its wrong part (slice 1). *)
                      let bsp, bty, want, path_note =
                        match locate_literal_part env last want [] with
                        | Some (psp, (_ :: _ as path), pty, pexp) when psp <> bsp ->
                          (psp, pty, pexp,
                           [ Printf.sprintf "In %s." (String.concat " of " (List.rev path)) ])
                        | _ -> (bsp, bty, want, []) in
                      let message, diff_note =
                        match diff_mismatch_message env ~provided:bty ~required:want with
                        | Some (h, n) -> (h, [ n ])
                        | None ->
                          (Printf.sprintf "expected %s but got %s."
                             (format_ty_for_error want) (format_ty_for_error bty),
                           common_mismatch_hint bty want) in
                      (* The signature's own variables, lettered from `a` in order
                         of appearance, so the note reads on its own. *)
                      let letters = ref [] in
                      let rec named t = match repr t with
                        | TVar { contents = Unbound (id, _) } when List.mem id ids ->
                          let l = match List.assoc_opt id !letters with
                            | Some l -> l
                            | None ->
                              let l = String.make 1 (Char.chr (Char.code 'a' + List.length !letters mod 26)) in
                              letters := !letters @ [ (id, l) ]; l in
                          TCon (l, [])
                        | TCon (n, ts) -> TCon (n, List.map named ts)
                        | TTuple ts -> TTuple (List.map named ts)
                        | TRecord fs -> TRecord (List.map (fun (n, t) -> (n, named t)) fs)
                        | TArrow (a, b) -> let a' = named a in TArrow (a', named b)
                        | TLin (l, t) -> TLin (l, named t)
                        | t -> t in
                      let sig_s = pp_ty (named sty) in
                      let why = Printf.sprintf
                          "`%s` has type `%s`, and this function's result is its `%s`."
                          fname.txt sig_s (List.assoc v !letters) in
                      let x2 = "The types differ here:" in
                      let keep n = not (String.length n >= String.length x2
                                        && String.sub n 0 (String.length x2) = x2)
                                   && not (List.mem n (common_mismatch_hint inferred expected)) in
                      let d' = { d with Err.span = bsp; message;
                                        notes = path_note @ (why :: List.filter keep d.Err.notes) @ diff_note } in
                      env.errors.Err.diagnostics <-
                        List.map (fun x -> if x == d then d' else x) env.errors.Err.diagnostics
                    | _ -> ())
                 | _ -> ())
              | None -> ())
           | _ -> ()))
     | _ -> ())
  | _ -> ()

(* -----------------------------------------------------------------
   Operands of a binary operator (§X1, slice 3).
   ----------------------------------------------------------------- *)

let binary_operators =
  [ "++"; "+"; "-"; "*"; "/"; "%"; "+."; "-."; "*."; "/.";
    "<"; "<="; ">"; ">="; "=="; "!="; "&&"; "||" ]

(* A literal value, possibly negated, or a bare atom: what `x == <it>`
   compares a value against, never a [Result]. *)
let rec plain_literal (e : Ast.expr) =
  match e with
  | Ast.ELit _ -> true
  | Ast.EAtom (_, [], _) -> true
  | Ast.EApp (Ast.EVar n, [ x ], _) when n.Ast.txt = "negate" -> plain_literal x
  | _ -> false

(* Operators whose operands are never a capability operation's
   [Result(T, CapError)] on purpose (`==` is: `println(x) == Ok(())`). *)
let cap_operand_operators =
  [ "++"; "+"; "-"; "*"; "/"; "%"; "+."; "-."; "*."; "/."; "<"; "<="; ">"; ">=" ]

(** The type a literal has on its face, if it is one. *)
let literal_ty (e : Ast.expr) =
  match e with
  | Ast.ELit (Ast.LitInt _, _) -> Some t_int
  | Ast.ELit (Ast.LitFloat _, _) -> Some t_float
  | Ast.ELit (Ast.LitString _, _) -> Some t_string
  | Ast.ELit (Ast.LitBool _, _) -> Some t_bool
  | _ -> None

(** The reason an operand of [op] (type [f_ty], operands [args]) is checked
    against its parameter type: a side of an operator, not "argument #1 of a
    function call".  The expected type's origin is the other operand when that
    one is known to have it: always, for an operator whose sides share a type
    variable (`x + "one"`: the left side decided it); for one with a fixed
    type (`x ++ "no"`), when the other side is a literal of that type or was
    already inferred as it. *)
let operand_reason env op f_ty args =
  let left, right = match args with [ l; r ] -> (l, r) | _ -> assert false in
  let side idx = if idx = 0 then "left" else "right" in
  (* Read now, before the left operand binds a shared variable. *)
  let generic = match repr f_ty with
    | TArrow (p, _) -> (match repr p with TVar _ -> true | _ -> false)
    | _ -> false in
  fun idx ->
    let other = if idx = 0 then right else left in
    let osp = span_of_expr other in
    match repr f_ty with
    | TArrow (p, _) ->
      (match repr p with
       | _ when generic ->
         let text = Printf.sprintf
             "This is the %s side of `%s`, and both sides of `%s` must have the same type."
             (side idx) op op in
         if idx = 1 then Some (RBecause (RFnArg (osp, idx), text)) else Some (RBuiltin text)
       | pt ->
         let text =
           if op = "++" then
             Printf.sprintf "This is the %s side of `++`, which joins two `String`s." (side idx)
           else Printf.sprintf "This is the %s side of `%s`, which takes two `%s`s."
               (side idx) op (pp_ty pt) in
         let other_ty = match literal_ty other with
           | Some t -> Some t
           | None when idx = 1 -> Hashtbl.find_opt env.type_map osp
           | None -> None in
         (match other_ty with
          | Some t when not (types_apart env 0 t pt) && (match repr t with TVar _ | TError -> false | _ -> true) ->
            Some (RBecause (RFnArg (osp, idx), text))
          | _ -> Some (RBuiltin text)))
    | _ -> None

(* -----------------------------------------------------------------
   `if` / `match do` branches against a known type (§X1, slice 3).
   ----------------------------------------------------------------- *)

let if_branches_note = "Both branches of an if expression must return the same type."
let cond_arms_note = "All arms of a `match do` must return the same type."

(** The diagnostics added since [mark], newest first. *)
let errors_since env ~mark =
  let rec fresh l = if l == mark then [] else match l with [] -> [] | d :: r -> d :: fresh r in
  fresh env.errors.Err.diagnostics

(** The expression a branch's value comes from: a block's last one. *)
let rec branch_leaf (e : Ast.expr) =
  match e with
  | Ast.EBlock ((_ :: _ as es), _) -> branch_leaf (List.nth es (List.length es - 1))
  | e -> e

(* ── cap_result_discarded ─────────────────────────────────────────
   A capability operation's [Result(T, CapError)] whose value is thrown
   away: a non-final block expression, or [main]'s result.  A warning, not an
   error.  Console output is exempt: a refused `println` has nowhere to report
   its refusal, and a statement `println(...)` is the documented way to print
   (specs/lang/capabilities.md), so the check looks at where the result comes
   from: the leaves of the expression (a block's last expression, every arm of
   an `if` or `match`), each a call of a console operation, of a diverging
   builtin, of a function defined in this check (decided by that function's
   own leaves once every body is inferred), or anything else, which warns.
   `let _ = e` is the explicit discard and stays silent.  Sites are recorded
   while [infer_block] and [check_fn] infer and judged by
   [report_cap_result_discards] at the end of the check: no extra AST pass. *)
type cap_leaf =
  | CapLeafQuiet              (* console output, a call that never returns,
                                 a call through a local binding, `Ok(...)` *)
  | CapLeafFn of Ast.span     (* a function defined in this check: its name span *)
  | CapLeafOther

(* The stdlib's console output operations ([Cap_ops] IO.Console rows'
   entry points, and the builtins they wrap). *)
let cap_console_ops =
  [ "println"; "print"; "print_line"; "print_stderr";
    "Prelude.println"; "IO.puts"; "IO.write"; "IO.warn" ]

let cap_diverging_calls = [ "panic"; "todo"; "unreachable" ]

(* Names bound by a module-level `let` in this check: a call of one is a call
   of a closure, like a call through a local binding. *)
let cap_module_let_names : (string, unit) Hashtbl.t = Hashtbl.create 16

(* Function name span -> the leaves of its body when the body has type
   [Result(_, CapError)], [None] for any other function checked in this run.
   A function not in the table (the seeded stdlib's) is judged by its name. *)
let cap_fn_leaves : (Ast.span, cap_leaf list option) Hashtbl.t = Hashtbl.create 64

(* Discarded results awaiting judgement: the diagnostics context, the span
   to underline, the leaves, whether it is [main]'s result, and whether the
   expression is a call (the [Authority.must] fix is offered only for one: a
   whole `if` or `match` wrapped reads worse than the hint). *)
type cap_discard_site = {
  cd_errors : Err.ctx;
  cd_span : Ast.span;
  cd_leaves : cap_leaf list;
  cd_main : bool;
  cd_call : bool;
}

let cap_discard_sites : cap_discard_site list ref = ref []

(* A block's last expression (by span) -> its leaves, recorded by
   [infer_block] in the block's own scope, where its local bindings are
   visible: a function body is judged from outside that scope. *)
let cap_block_tail_leaves : (Ast.span, cap_leaf list) Hashtbl.t = Hashtbl.create 64

let rec cap_leaves env (e : Ast.expr) : cap_leaf list =
  match e with
  | Ast.EBlock ((_ :: _ as es), _) ->
    let last = List.nth es (List.length es - 1) in
    (match Hashtbl.find_opt cap_block_tail_leaves (span_of_expr last) with
     | Some ls -> ls
     | None -> cap_leaves env last)
  | Ast.EIf (_, a, b, _) -> cap_leaves env a @ cap_leaves env b
  | Ast.EMatch (_, brs, _) ->
    List.concat_map (fun (b : Ast.branch) -> cap_leaves env b.Ast.branch_body) brs
  | Ast.ECond (arms, _) -> List.concat_map (fun (_, body) -> cap_leaves env body) arms
  | Ast.ERestrict (_, body, _) -> cap_leaves env body
  | Ast.EMock (_, _, body, _) -> cap_leaves env body
  | Ast.EAnnot (e, _, _) -> cap_leaves env e
  (* `Ok(...)` carries no refusal; an `Err(...)` may be one passed on. *)
  | Ast.ECon ({ Ast.txt = ("Ok" | "Result.Ok"); _ }, _, _) -> [ CapLeafQuiet ]
  | Ast.EApp (Ast.EVar f, _, _) ->
    let n = f.Ast.txt in
    if List.mem n cap_console_ops || List.mem n cap_diverging_calls then [ CapLeafQuiet ]
    else
      (match StrMap.find_opt n env.fn_arities with
       | Some (_, sp) -> [ CapLeafFn sp ]
       | None ->
         match StrMap.find_opt n env.qual_fn_arities with
         | Some (_, sp) -> [ CapLeafFn sp ]
         | None ->
           (* A call through a local binding (a parameter, `let g = fn ...`):
              the closure's body is out of sight, and a higher-order helper
              returning its callback's result is not discarding anything of
              its own. *)
           if StrMap.mem n env.binder_spans || StrMap.mem n env.lambda_arities
              || Hashtbl.mem cap_module_let_names n
           then [ CapLeafQuiet ] else [ CapLeafOther ])
  | _ -> [ CapLeafOther ]

let is_cap_result_ty t =
  match repr t with
  | TCon ("Result", [ _; err ]) -> is_cap_error_ty err
  | _ -> false

(* Record a discarded expression [e] of type [t], if [t] is a capability
   result.  [sp] defaults to [e]'s own span. *)
let note_cap_discard ?(main = false) env (e : Ast.expr) (t : ty) =
  if is_cap_result_ty t then
    let leaf = branch_leaf e in
    cap_discard_sites :=
      { cd_errors = env.errors; cd_span = span_of_expr leaf;
        cd_leaves = cap_leaves env e; cd_main = main;
        cd_call = (match leaf with Ast.EApp _ | Ast.EPipe _ -> true | _ -> false) }
      :: !cap_discard_sites

let report_cap_result_discards () =
  let memo : (Ast.span, bool) Hashtbl.t = Hashtbl.create 16 in
  let rec quiet visiting = function
    | CapLeafQuiet -> true
    | CapLeafOther -> false
    | CapLeafFn sp ->
      (match Hashtbl.find_opt memo sp with
       | Some b -> b
       | None ->
         if List.mem sp visiting then true
         else
           let b = match Hashtbl.find_opt cap_fn_leaves sp with
             | Some (Some ls) -> List.for_all (quiet (sp :: visiting)) ls
             (* Checked here, but its own result type was not a capability
                result: it is generic, and this call's result came from an
                argument, such as a callback's. *)
             | Some None -> true
             | None -> false in
           Hashtbl.replace memo sp b; b) in
  let seen : (Ast.span, unit) Hashtbl.t = Hashtbl.create 16 in
  List.iter (fun { cd_errors = errors; cd_span = sp; cd_leaves = leaves;
                   cd_main = main; cd_call = call } ->
      if not (List.for_all (quiet []) leaves) && not (Hashtbl.mem seen sp) then begin
        Hashtbl.replace seen sp ();
        Err.report errors
          { Err.severity = Err.Warning; span = sp;
            message =
              (if main then
                 "`main` returns this capability operation's result, so a \
                  refusal is silently dropped."
               else
                 "This capability operation's result is discarded, so a \
                  refusal is silently dropped.");
            labels = [];
            notes =
              [ "Handle the refusal (`match`, `let?`), write `Authority.must(...)` \
                 to panic if the operation is refused, or `let _ = ...` to \
                 discard it on purpose." ];
            code = Err.Code.cap_result_discarded;
            fix = (if call then Some (Err.fix (cap_wrap_fix "Authority.must(" sp))
                   else None) }
      end)
    (List.rev !cap_discard_sites);
  cap_discard_sites := []

(** A `let?` / `let*` checked against a known type is desugared code: its
    value is its continuation's, so a mismatch found on the whole binding
    (`let? n = get()` underlined for `Ok(n)`'s type two lines down) moves to
    the continuation's last expression, the code that produced the value. *)
let rec letq_value_leaf (e : Ast.expr) =
  match branch_leaf e with
  | Ast.ELetQ (_, _, k, _) | Ast.ELetStar (_, _, k, _) -> letq_value_leaf k
  | leaf -> leaf

let relocate_letq_mismatch env ~mark (e : Ast.expr) sp =
  let value_leaf = letq_value_leaf in
  match e with
  | Ast.ELetQ (_, _, k, _) | Ast.ELetStar (_, _, k, _) ->
    (match k with
     | Ast.EBlock ([], _) -> ()
     | _ ->
       let leaf_sp = span_of_expr (value_leaf k) in
       if leaf_sp <> sp && leaf_sp.Ast.start_line > 0 then begin
         let added = errors_since env ~mark in
         env.errors.Err.diagnostics <- List.map (fun (d : Err.diagnostic) ->
             if List.memq d added && d.Err.span = sp
                && Err.slug_of_code d.Err.code = Err.Code.type_mismatch
             then { d with Err.span = leaf_sp }
             else d) env.errors.Err.diagnostics
       end)
  | _ -> ()

(** Report [provided] where [required] was needed, as [unify] would (with a
    §X2 diff when they differ below the root), without unifying. *)
let report_pair env ~span ~reason ~provided prov req =
  match diff_mismatch_message env ~provided:prov ~required:req with
  | Some diff ->
    report_type_mismatch env ~span ~occurs_violation:false ~reason ~provided ~diff prov req
  | None -> report_mismatch env ~span ~reason ~provided prov req

(** The value positions of an `if` / `match do` in tail position, through
    nested ones: each leaf expression with its path (outermost first) and the
    span its branch-agreement check reports at. *)
let rec branch_leaves ?(else_if = false) (e : Ast.expr) path =
  let sub (b : Ast.expr) seg =
    let leaf = branch_leaf b in
    match leaf with
    | Ast.EIf _ | Ast.ECond _ -> branch_leaves leaf (path @ [ seg ])
    | _ -> [ (leaf, path @ [ seg ]) ] in
  match e with
  | Ast.EIf (_, t, f, _) ->
    (* An `else if` chain reads as one `if`: its branches are named
       `else if` and `else`, not an `else` of an `else`. *)
    sub t (if else_if then "an `else if` branch" else "the `if` branch")
    @ (match branch_leaf f with
       | Ast.EIf _ as inner -> branch_leaves ~else_if:true inner path
       | _ -> sub f "the `else` branch")
  | Ast.ECond (arms, _) ->
    let nth i = match i with
      | 0 -> "first" | 1 -> "second" | 2 -> "third" | 3 -> "fourth" | 4 -> "fifth"
      | i -> Printf.sprintf "%dth" (i + 1) in
    List.concat_map (fun x -> x)
      (List.mapi (fun i (_, b) -> sub b (Printf.sprintf "the %s arm" (nth i))) arms)
  | _ -> []

(** Move the type mismatch [check_expr] just reported on an `if` or
    `match do` [e] (span [sp]) against a known [expected] onto the branches
    that disagree with it.  `if b do "yes" else 2 end` in a function returning
    `Int` used to underline the whole `if`, and then `2` for not matching
    `"yes"`: the branch that is right.  Read-only, like the literal case:
    each branch's type comes from [type_map]. *)
let relocate_branch_mismatch env ~mark ~reason (e : Ast.expr) sp (expected : ty) =
  match e, repr expected with
  | (Ast.EIf _ | Ast.ECond _), (TCon _ | TTuple _ | TRecord _ | TArrow _) ->
    let leaves = branch_leaves e [] in
    let typed = List.filter_map (fun (l, path) ->
        Option.map (fun t -> (l, path, t))
          (Hashtbl.find_opt env.type_map (span_of_expr l))) leaves in
    let apart = List.filter (fun (_, _, t) -> types_apart env 0 t expected) typed in
    let added = errors_since env ~mark in
    let leaf_spans = List.map (fun (l, _) -> span_of_expr l) leaves in
    let agreement (d : Err.diagnostic) =
      Err.slug_of_code d.Err.code = Err.Code.type_mismatch
      && (List.mem if_branches_note d.Err.notes || List.mem cond_arms_note d.Err.notes)
      && List.mem d.Err.span leaf_spans in
    let outer (d : Err.diagnostic) =
      d.Err.span = sp && Err.slug_of_code d.Err.code = Err.Code.type_mismatch in
    let ours = List.filter (fun d -> agreement d || outer d) added in
    (* Only when every leaf's type is known, some disagree, and either one
       fits (so the others are plainly the wrong ones) or the branches also
       disagree among themselves.  Branches that all agree on the wrong type
       leave the error on the whole expression. *)
    if List.length typed = List.length leaves && apart <> [] && ours <> []
       && (List.length apart < List.length typed || List.exists agreement ours)
    then begin
      env.errors.Err.diagnostics <-
        List.filter (fun x -> not (List.memq x ours)) env.errors.Err.diagnostics;
      List.iter (fun (l, path, t) ->
          let before = env.errors.Err.diagnostics in
          (* A literal leaf narrows further, to its wrong part (slice 1). *)
          let psp, pty, pexp, path =
            match locate_literal_part env l expected [] with
            | Some (psp, (_ :: _ as lpath), pty, pexp) when psp <> span_of_expr l ->
              (psp, pty, pexp, path @ lpath)
            | _ -> (span_of_expr l, t, expected, path) in
          let provided =
            if psp = span_of_expr l then provided_of_expr l t
            else { p_span = psp; p_ty = pty; p_name = None } in
          report_pair env ~span:psp ~reason ~provided pty pexp;
          let note = Printf.sprintf "In %s." (String.concat " of " (List.rev path)) in
          env.errors.Err.diagnostics <-
            List.map (fun (x : Err.diagnostic) ->
                if List.memq x (errors_since env ~mark:before)
                then { x with Err.notes = note :: x.Err.notes } else x)
              env.errors.Err.diagnostics)
        apart
    end
  | _ -> ()

(** A `++` whose result is not what its context needs (§X1): its operands
    may each be wrong too, and those mismatches run the other way round
    (`x ++ "no"` in an `Int` function: `x` is not a `String`, and the result
    is not an `Int`), so say where the `String` comes from. *)
let explain_concat_result env ~mark (e : Ast.expr) sp =
  match e with
  | Ast.EApp (Ast.EVar { txt = "++"; _ }, [ _; _ ], _) ->
    let note = "`++` joins two `String`s, so its result is a `String`." in
    let target (d : Err.diagnostic) =
      d.Err.span = sp && Err.slug_of_code d.Err.code = Err.Code.type_mismatch
      && not (List.mem note d.Err.notes) in
    (* Rebuild the list only when there is something to change: callers
       detect "an error was added" by the list's physical identity (§X3
       poisoning), and a needless copy reads as a new error to them. *)
    if List.exists target (errors_since env ~mark) then begin
      let added = errors_since env ~mark in
      env.errors.Err.diagnostics <-
        List.map (fun (d : Err.diagnostic) ->
            if List.memq d added && target d
            then { d with Err.notes = d.Err.notes @ [ note ] } else d)
          env.errors.Err.diagnostics
    end
  | _ -> ()

(** Poison (§X3, F5): [e] failed its type check, an error was reported
    inside it, and its type came out [TError].  A linear value passed to it
    directly (`snik(t)` with `snik` misspelled, `t.foo` on a non-record) has
    an unknown fate, so no linearity error follows on it ([le_poisoned]).
    Only DIRECT operands: in `sink(t) + "x"` the call `sink(t)` checked fine
    and its consumption of [t] is real. *)
let poison_linear_operands env (e : Ast.expr) =
  let operands =
    match e with
    | Ast.EApp (_, args, _) | Ast.ECon (_, args, _) -> args
    | Ast.EField (base, _, _) -> [ base ]
    | _ -> []
  in
  let rec var_span (o : Ast.expr) =
    match o with
    | Ast.EVar _ | Ast.EField (Ast.EVar _, _, _) -> Some (span_of_expr o)
    | Ast.EAnnot (inner, _, _) -> var_span inner
    | _ -> None
  in
  let within (inner : Ast.span) (outer : Ast.span) =
    inner.file = outer.file
    && (inner.start_line, inner.start_col) >= (outer.start_line, outer.start_col)
    && (inner.end_line, inner.end_col) <= (outer.end_line, outer.end_col)
  in
  let spans = List.filter_map var_span operands in
  if spans <> [] then
    List.iter (fun le ->
        match !(le.le_first_use) with
        | Some u when List.exists (within u) spans -> le.le_poisoned := true
        | _ -> ())
      env.lin

(** A `match` over a capability operation's [Result(T, CapError)] written
    for the [T] (`match Process.env("HOME") do Some(v) -> ... end`, from
    before operations could be refused): report [cap_result_unhandled] on the
    scrutinee, with the [Authority.must] fix, and return [T] for the arms to
    check against.  Only when some arm's pattern is shaped like a value and
    none is an [Ok]/[Err] pattern: a match that handles the [Result] (or binds
    it whole) is left alone. *)
let cap_scrutinee env (scrut : Ast.expr) (scrut_ty : ty) (branches : Ast.branch list) : ty =
  match repr scrut_ty with
  | TCon ("Result", [ p; err ]) when is_cap_error_ty err ->
    let rec heads (pat : Ast.pattern) = match pat with
      | Ast.PatAs (q, _, _) -> heads q
      | Ast.PatOr (qs, _) -> List.concat_map heads qs
      | Ast.PatWild _ | Ast.PatVar _ -> []
      | Ast.PatCon (n, _) ->
        let short = match String.rindex_opt n.Ast.txt '.' with
          | Some i -> String.sub n.Ast.txt (i + 1) (String.length n.Ast.txt - i - 1)
          | None -> n.Ast.txt in
        [ (if short = "Ok" || short = "Err" then `Result else `Value) ]
      | _ -> [ `Value ] in
    let hs = List.concat_map (fun (b : Ast.branch) -> heads b.Ast.branch_pat) branches in
    (* Written for an operation's own Result, now nested inside the capability
       one (`match File.read(p) do ... Err(NotFound(_)) -> ... end`): some
       `Err(...)` arm names a constructor other than [CapError]. *)
    let nested_inner =
      (match repr p with TCon ("Result", [ _; _ ]) -> true | _ -> false)
      && List.exists (fun (b : Ast.branch) ->
          let rec err_ctor (pat : Ast.pattern) = match pat with
            | Ast.PatAs (q, _, _) -> err_ctor q
            | Ast.PatOr (qs, _) -> List.exists err_ctor qs
            | Ast.PatCon (n, [ Ast.PatCon (inner, _) ])
              when (n.Ast.txt = "Err" || n.Ast.txt = "Result.Err")
                   && inner.Ast.txt <> "CapError" -> true
            | _ -> false in
          err_ctor b.Ast.branch_pat) branches in
    if (hs <> [] && not (List.mem `Result hs)) || nested_inner then begin
      report_cap_result_unhandled env ~span:(span_of_expr scrut)
        ~provided:(provided_of_expr scrut scrut_ty) ~payload:p scrut_ty p;
      p
    end else scrut_ty
  | _ -> scrut_ty

(** [foo] for the arity variant [foo$2] of a fn with default arguments
    (`Desugar.expand_defaults_decl`). *)
let default_arg_base (k : string) : string option =
  match String.rindex_opt k '$' with
  | Some i when i > 0 && i < String.length k - 1
             && String.for_all (function '0'..'9' -> true | _ -> false)
                  (String.sub k (i + 1) (String.length k - i - 1)) ->
    Some (String.sub k 0 i)
  | _ -> None

(* [@[stdlib_internal]] members cannot be imported by `use` or `alias` from
   user code: an import rebinds the member under another key, which the
   reference gate's spelled name would not see. [import_blocked env sp k sch]
   is true when the member bound at [k] is one, and the import at [sp] is not
   itself stdlib code (stdlib modules may import each other's internals). *)
let import_blocked env (sp : Ast.span) k sch =
  not (span_may_name_internal sp)
  && (match Hashtbl.find_opt env.stdlib_internal_fns k with
      | Some (_, isch, _) -> isch == sch
      | None -> false)

(* The message of the [stdlib_internal] gate for function [shown].  The
   attribute's optional string, `@[stdlib_internal("use `ClusterNode`")]`,
   says where user code should go instead; without one the message points
   nowhere.  It used to say "use the handle API in `M`" for every module,
   which is wrong for the cluster plumbing (`NetKernel`, `NodeSend`, ...),
   whose public route is another module entirely. *)
let stdlib_internal_fn_msg shown (hint : string option) =
  match hint with
  | Some h -> Printf.sprintf "`%s` is internal to the standard library; %s." shown h
  | None -> Printf.sprintf "`%s` is internal to the standard library." shown

(* `@[deprecated("message")]` (specs/lang/compatibility.md): a reference to
   a deprecated function from outside the module that declares it is a
   warning carrying the message.  Inside the declaring module (and modules
   nested in it) the old name is still the implementation's to use. *)
let span_within (inner : Ast.span) (outer : Ast.span) =
  inner.Ast.file = outer.Ast.file
  && (inner.Ast.start_line, inner.Ast.start_col) >= (outer.Ast.start_line, outer.Ast.start_col)
  && (inner.Ast.end_line, inner.Ast.end_col) <= (outer.Ast.end_line, outer.Ast.end_col)

let warn_if_deprecated env (name : Ast.name) sch =
  match !(env.deprecated_fns) with
  | [] -> ()
  | fns ->
    (match List.find_opt (fun (dsch, _, _) -> dsch == sch) fns with
     | Some (_, home, msg) when not (span_within name.span home) ->
       let already =
         List.exists (fun (d : Err.diagnostic) ->
             d.Err.code = Err.Code.deprecated && d.Err.span = name.span)
           env.errors.Err.diagnostics in
       if not already then begin
         (* The author's message, closed with a full stop if they left it
            open, so the line reads as a sentence either way. *)
         let msg = String.trim msg in
         let stop =
           if msg = "" then ""
           else match msg.[String.length msg - 1] with '.' | '!' | '?' -> "" | _ -> "." in
         Err.warning ~code:Err.Code.deprecated env.errors ~span:name.span
           (if msg = "" then Printf.sprintf "`%s` is deprecated." name.txt
            else Printf.sprintf "`%s` is deprecated: %s%s" name.txt msg stop)
       end
     | _ -> ())

(* The [stdlib_internal] fix for a call of a gated capability builtin (ocap
   phase 4, Task 8): the call rewritten to the row's first entry point
   ([Cap_ops.gated]), wrapped so it keeps the call's type —
   `file_read(p)` -> `Authority.must(File.read(p))`, `print(s)` ->
   `Authority.ignore(IO.write(s))` — since the entry point returns the
   operation's [Result(T, CapError)].  Offered only when the entry point is a
   drop-in: the same parameters, and a [T] that is the builtin's own result
   type ([Cap_ops.rename_differs] lists the rows whose types line up but whose
   meaning does not).  None for a builtin called with `()` (`unix_time(())`:
   the entry point takes no argument), for a value reference (`process_cwd`,
   `let f = file_read`), and when the entry point's module cannot be loaded.
   [stdlib_only_call_spans] maps a callee's span to its call's, recorded by
   [infer_expr] on the way into the call. *)
let stdlib_only_call_spans : (Ast.span, Ast.span) Hashtbl.t = Hashtbl.create 16

(** Record-field call arity.  A function type `a -> b -> c` is the same type
    whether the function takes two arguments or takes one and returns a
    function (see [Typecheck_callarity]), so a record field declared
    `run : String -> Int -> String` accepts both `fn (s, n) -> …` and
    `fn s -> fn n -> …`.  At runtime they differ: `ops.run("x", 1)` applies
    the stored closure to two arguments, and a one-parameter closure called
    that way read garbage (native) or produced nothing (interpreted).

    Which one a field holds is only visible at its call sites, so both sides
    are recorded while checking and compared once the whole program has been
    seen ([check_field_call_arities]).  A record type is identified by its
    sorted field names.

    [field_access_keys]: a field access's span -> (record key, field), for a
    field read from a record value (not a module member).
    [field_call_arities]: (record key, field) -> the argument count of each
    call `r.field(args)` with at least one argument.
    [field_fn_values]: a function stored in a field by a record literal or
    update whose parameter count is known: (record key, field, what, count,
    span). *)
let field_access_keys : (Ast.span, string * string) Hashtbl.t = Hashtbl.create 64
let field_call_arities : (string * string, int) Hashtbl.t = Hashtbl.create 64
let field_fn_values : (string * string * string * int * Ast.span) list ref = ref []

let record_key (flds : (string * 'a) list) : string =
  String.concat "," (List.sort_uniq String.compare (List.map fst flds))

let stdlib_only_fix name (name_span : Ast.span) env : Err.fix_kind option =
  let body = function Mono t | Poly (_, _, t) -> t in
  let rec arrows n t =
    if n = 0 then Some ([], t)
    else match repr t with
      | TArrow (a, r) ->
        Option.map (fun (ps, ret) -> (a :: ps, ret)) (arrows (n - 1) r)
      | _ -> None in
  let rec arity t =
    match repr t with TArrow (_, r) -> 1 + arity r | _ -> 0 in
  let unit_first t =
    match repr t with
    | TArrow (a, _) -> (match repr a with TTuple [] -> true | _ -> false)
    | _ -> true in
  let rec rebuild ps ret = match ps with [] -> ret | p :: rest -> TArrow (p, rebuild rest ret) in
  if List.mem_assoc name March_caps.Cap_ops.rename_differs then None
  else
    match List.assoc_opt name March_caps.Cap_ops.gated,
          List.assoc_opt name builtin_bindings,
          Hashtbl.find_opt stdlib_only_call_spans name_span with
    | Some (entry :: _), Some bsch, Some call_span ->
      let bty = body bsch in
      let n = arity bty in
      if n = 0 || unit_first bty then None
      else
        let esch =
          match lookup_var entry env with
          | Some sch -> Some sch
          | None -> snd (resolve_qualified_var entry env) in
        (match Option.map body esch with
         | None -> None
         | Some ety ->
           match arrows n ety, arrows n bty with
           | Some (eps, eret), Some (_, bret) ->
             (match repr eret with
              | TCon ("Result", [ payload; err ]) when is_cap_error_ty err ->
                let tr = Typecheck_suggest.new_trial () in
                if not (Typecheck_suggest.try_unify tr bty (rebuild eps payload)) then None
                else
                  let wrap =
                    match repr bret with
                    | TTuple [] -> "Authority.ignore("
                    | _ -> "Authority.must(" in
                  (match cap_fix_text call_span with
                   | Some text when String.starts_with ~prefix:name text ->
                     let rest = String.sub text (String.length name)
                         (String.length text - String.length name) in
                     Some (Err.FReplace { span = call_span;
                                          text = wrap ^ entry ^ rest ^ ")" })
                   | _ -> None)
              | _ -> None)
           | _ -> None)
    | _ -> None

(** [infer_expr env e] synthesises the type of [e], accumulating any
    errors into [env.errors]. *)
let rec vault_element_key ty =
  let children prefix types =
    let keys = List.map vault_element_key types in
    if List.exists Option.is_none keys then None
    else Some (prefix ^ "[" ^ String.concat "," (List.filter_map Fun.id keys) ^ "]")
  in
  match repr ty with
  | TCon ("Unit", []) | TTuple [] -> Some "unit"
  | TCon (name, args) -> children (Printf.sprintf "con%S" name) args
  | TTuple args -> children "tuple" args
  | TArrow (a, b) -> children "arrow" [a; b]
  | TRecord fields ->
    let names = List.map (fun (name, _) -> Printf.sprintf "%S" name) fields in
    children ("record(" ^ String.concat "," names ^ ")") (List.map snd fields)
  | TNat n -> Some ("nat" ^ string_of_int n)
  | TLin (_, t) | TRefine (t, _, _) -> vault_element_key t
  | TChan _ | TNatOp _ | TVar _ | TError -> None

(* The stdlib check may come from the persistent typechecking cache. Resolve
   stamps from its solved span map as well as from freshly inferred calls. *)
let vault_type_map = ref None

let set_vault_type_map (env : env) =
  let type_map = env.type_map in
  let calls = env.vault_calls in
  if not (Option.fold ~none:false ~some:(fun current -> current == type_map) !vault_type_map)
  then begin
    vault_type_map := Some type_map;
    March_ast.Vault_dispatch.stamp := (fun name args sp ->
      Option.map (fun op ->
      let open March_ast.Vault_dispatch in
      let at sp = Option.map repr (Hashtbl.find_opt type_map sp) in
      let vault t = match repr t with TCon ("Vault", [v]) -> Some v | _ -> None in
      let element = match op, args, at sp with
        | Open, [_], Some (TCon ("Result", [t; _])) -> vault t
        | Whereis, [_], Some (TCon ("Result", [t; _])) ->
          (match repr t with TCon ("Option", [t]) -> vault t | _ -> None)
        | Get, [_; _], Some (TCon ("Result", [t; _])) ->
          (match repr t with TCon ("Option", [v]) -> Some v | _ -> None)
        | Set, [_; _; v], _ -> at (span_of_expr v)
        | _ -> None
      in
      (op, Option.value (Option.bind element vault_element_key) ~default:""))
        (match Hashtbl.find_opt calls sp with
         | Some (original, op) when original = name -> Some op
         | _ -> None))
  end

(** Record, for [check_field_call_arities], each field of a record literal
    or update whose value is a function of known parameter count: a lambda,
    or a named module function. *)
let note_field_fn_values env (key : string) (flds : (string * Ast.expr) list) =
  let rec strip = function Ast.EAnnot (e, _, _) -> strip e | e -> e in
  List.iter (fun (fname, e) ->
      let known =
        match strip e with
        | Ast.ELam (params, _, lsp) ->
          Some ("This lambda", List.length params, lsp)
        | Ast.EVar v ->
          (match StrMap.find_opt v.txt env.fn_arities,
                 StrMap.find_opt v.txt env.lambda_arities with
           | Some (n, _), _ -> Some (Printf.sprintf "`%s`" v.txt, n, v.span)
           | None, Some (n, _, _) ->
             Some (Printf.sprintf "`%s` (a lambda)" v.txt, n, v.span)
           | None, None -> None)
        | _ -> None in
      match known with
      | Some (what, n, span) when n >= 1 ->
        field_fn_values := (key, fname, what, n, span) :: !field_fn_values
      | _ -> ()) flds

(** [Some t] when a parameter annotation is `Reply(t)` meaning the builtin
    reply channel: `Actor.Reply(t)` always, a bare `Reply(t)` unless a type
    named `Reply` is in scope (then it is that type). *)
let reply_annotation env (ty : Ast.ty option) : Ast.ty option =
  match ty with
  | Some (Ast.TyCon ({ txt = "Actor.Reply"; _ }, [t])) -> Some t
  | Some (Ast.TyCon ({ txt = "Reply"; _ }, [t])) when lookup_type "Reply" env = None -> Some t
  | _ -> None

(* ── Where a reply channel may be (reply_misplaced) ───────────────────────
   A Reply(T) is a handler's parameter, a variable, a state field (alone, in
   an Option, or as a LinearMap value) or a message's argument: the places
   the runtime's open-call table can follow it to a holder (design,
   Deviation 7). *)

let is_reply_ty_name env (n : Ast.name) =
  n.txt = "Actor.Reply" || (n.txt = "Reply" && lookup_type "Reply" env = None)

(** The first reply channel inside a surface type. A [Pid]'s argument is
    skipped: it names the actor's state, and a pid carries none of it, so a
    pid of an actor that keeps a reply channel in its state holds no
    channel. *)
let rec find_reply_ty env (t : Ast.ty) : Ast.span option =
  match t with
  | Ast.TyCon (n, [_]) when is_reply_ty_name env n -> Some n.span
  | Ast.TyCon ({ txt = ("Pid" | "Actor.Pid"); _ }, _) -> None
  | Ast.TyCon (_, ts) | Ast.TyTuple ts -> List.find_map (find_reply_ty env) ts
  | Ast.TyArrow (a, b) ->
    (match find_reply_ty env a with Some s -> Some s | None -> find_reply_ty env b)
  | Ast.TyRecord fs -> List.find_map (fun (_, t) -> find_reply_ty env t) fs
  | Ast.TyLinear (_, t) | Ast.TyScoped t | Ast.TyNeeds (t, _) | Ast.TyRefine (t, _, _) ->
    find_reply_ty env t
  | _ -> None

let report_reply_misplaced env ~(span : Ast.span) (where : string) =
  Err.report env.errors
    { severity = Err.Error; span;
      message = Printf.sprintf
          "A reply channel (`Reply(T)`) cannot be %s. It can be a handler's \
           parameter, a variable, a state field (alone, in an `Option`, or as a \
           `LinearMap` value), or an argument of a message that is not a call."
          where;
      labels = []; notes = []; code = Err.Code.reply_misplaced; fix = None }

(** A reply type's own value type may not be a reply. *)
let check_reply_payload env (t : Ast.ty) =
  match t with
  | Ast.TyCon (n, [v]) when is_reply_ty_name env n ->
    Option.iter (fun span -> report_reply_misplaced env ~span "the value a reply carries")
      (find_reply_ty env v)
  | _ -> ()

(** Declarations: a type's fields, an actor's state fields and handler
    parameters. *)
let check_reply_placement_decl env (d : Ast.decl) =
  match d with
  | Ast.DType (_, _, _, td, _) ->
    let tys = match td with
      | Ast.TDVariant vs -> List.concat_map (fun (v : Ast.variant) -> v.var_args) vs
      | Ast.TDRecord fs -> List.map (fun (f : Ast.field) -> f.fld_ty) fs
      | _ -> [] in
    List.iter (fun t ->
        Option.iter (fun span -> report_reply_misplaced env ~span "a field of a type")
          (find_reply_ty env t)) tys
  | Ast.DActor (_, _, actor, _) ->
    List.iter (fun (f : Ast.field) ->
        match f.fld_ty with
        | Ast.TyCon (n, [_]) when is_reply_ty_name env n -> check_reply_payload env f.fld_ty
        | Ast.TyCon ({ txt = "Option"; _ }, [inner])
        | Ast.TyCon ({ txt = "LinearMap"; _ }, [_; inner])
          when (match inner with Ast.TyCon (n, [_]) -> is_reply_ty_name env n | _ -> false) ->
          check_reply_payload env inner
        | t ->
          Option.iter (fun span ->
              report_reply_misplaced env ~span
                "inside a state field's type other than `Option` or a `LinearMap` value")
            (find_reply_ty env t)) actor.actor_state;
    List.iter (fun (h : Ast.actor_handler) ->
        let is_call = match h.ah_params with
          | p :: _ -> reply_annotation env p.Ast.param_ty <> None | [] -> false in
        List.iteri (fun i (p : Ast.param) ->
            match p.param_ty with
            | None -> ()
            | Some (Ast.TyCon (n, [_]) as t) when is_reply_ty_name env n ->
              if is_call && i > 0 then
                report_reply_misplaced env ~span:n.span "part of a call's payload"
              else check_reply_payload env t
            | Some t ->
              Option.iter (fun span ->
                  report_reply_misplaced env ~span "inside a message parameter's type")
                (find_reply_ty env t)) h.ah_params) actor.actor_handlers
  | _ -> ()

(* ── Typed Actor.call: call-site checks ──────────────────────────────────
   specs/2026-12-15-typed-actor-call-design.md. A call constructor builds an
   [Actor.Request(<Actor>_Msg, a)], which only [Actor.call] takes; the
   untyped call form is [Actor.call_untyped]. *)

(** The actor a message type belongs to: `Counter` for `Counter_Msg`. *)
let actor_of_msg_type_name (t : string) : string option =
  let t = Typecheck_nominal.display t in
  let sfx = "_Msg" in
  let n = String.length t and k = String.length sfx in
  if n > k && String.sub t (n - k) k = sfx then Some (String.sub t 0 (n - k)) else None

(** The constructor a message expression names, for a message. *)
let msg_ctor_name (msg : Ast.expr) : string option =
  match msg with
  | Ast.ECon (n, _, _) | Ast.EVar n -> Some n.txt
  | _ -> None

(** A call request used as a plain message (`send`, a cast, a timer). *)
let check_not_request env ~(span : Ast.span) ?(how = "`send`") (msg : Ast.expr) (msg_ty : ty) : unit =
  match repr msg_ty with
  | TCon ("Actor.Request", [m; _]) ->
    let actor = match repr m with
      | TCon (mt, _) -> actor_of_msg_type_name mt | _ -> None in
    let what = match msg_ctor_name msg with
      | Some c -> Printf.sprintf "`%s`" c | None -> "This message" in
    Err.report env.errors
      { severity = Err.Error; span;
        message = Printf.sprintf
            "%s is a call handler%s: its handler answers through a reply channel, \
             so it is sent with `Actor.call`, not %s."
            what
            (match actor with Some a -> Printf.sprintf " of `%s`" a | None -> "")
            how;
        labels = []; notes = [];
        code = Err.Code.call_sent_as_cast; fix = None }
  | _ -> ()

(** The callee of an application, with the span of the part a rename edits:
    [(name, span, span_is_whole_name)]. *)
let app_callee (f : Ast.expr) : (string * Ast.span * bool) option =
  match f with
  | Ast.EVar n ->
    let sp = n.Ast.span in
    let whole = sp.Ast.start_line = sp.Ast.end_line
                && sp.Ast.end_col - sp.Ast.start_col = String.length n.txt in
    Some (n.txt, sp, whole)
  | Ast.EField ((Ast.EVar m | Ast.ECon (m, [], _)), n, _) -> Some (m.txt ^ "." ^ n.txt, n.span, false)
  | _ -> None

(** An untyped call written with the handler's own constructor and a
    placeholder for the channel (`actor_call(pid, Add(0), t)`): the handler's
    first parameter has no annotation, which [register_actor_ctors] records as
    the type variable `$p0_<Handler>`. *)
let untyped_call_shape env (msg_type : string) (msg : Ast.expr) : bool =
  match msg, msg_ctor_name msg with
  | Ast.ECon (_, _ :: _, _), Some c ->
    let bare = match String.rindex_opt c '.' with
      | Some i -> String.sub c (i + 1) (String.length c - i - 1) | None -> c in
    (match lookup_ctor_in_type bare msg_type env with
     | Some { ci_arg_tys = Ast.TyVar { txt; _ } :: _; ci_reply = None; _ } ->
       String.length txt > 4 && String.sub txt 0 4 = "$p0_"
     | _ -> false)
  | _ -> false

(** Diagnostics reported since [mark] (the list as it was then). *)
let diags_since env mark =
  let rec fresh acc = function
    | l when l == mark -> acc
    | [] -> acc
    | d :: rest -> fresh (d :: acc) rest in
  fresh [] env.errors.Err.diagnostics

(** Remove those of [ds] that [p] holds of from the diagnostic list. *)
let drop_diags env (ds : Err.diagnostic list) (p : Err.diagnostic -> bool) =
  let gone = List.filter p ds in
  if gone <> [] then
    env.errors.Err.diagnostics <-
      List.filter (fun d -> not (List.memq d gone)) env.errors.Err.diagnostics

let is_mismatch_at sp (d : Err.diagnostic) =
  d.Err.span = sp
  && (Err.slug_of_code d.Err.code = Err.Code.type_mismatch
      || d.Err.code = Err.Code.call_failure_string)

(** [x == "actor died"] (or [!=], either side) where [x] is an
    [Actor.CallFailure]: [call_failure_string] on the string, whose fix
    writes the constructor.  [mark] is the diagnostic list before the
    operands were checked. *)
let migrate_call_failure_compare env ~mark (op : string) (args : Ast.expr list) =
  if op = "==" || op = "!=" then
    let pick = match args with
      | [ (Ast.EVar v); Ast.ELit (Ast.LitString s, lsp) ]
      | [ Ast.ELit (Ast.LitString s, lsp); (Ast.EVar v) ] -> Some (v, s, lsp)
      | _ -> None in
    match pick with
    | Some (v, s, lsp) ->
      let is_cf = match lookup_var v.Ast.txt env with
        | Some sch -> is_call_failure_ty (scheme_body sch)
        | None -> false in
      if is_cf then begin
        let fresh = diags_since env mark in
        drop_diags env fresh (fun d -> is_mismatch_at lsp d || is_mismatch_at v.Ast.span d);
        match call_failure_of_string s with
        | Some c ->
          report_call_failure env ~span:lsp
            ~note:(Printf.sprintf "Compare it with the constructor: `%s`." c)
            (Some (Err.FReplace { span = lsp; text = c }))
        | None ->
          report_call_failure env ~span:lsp
            ~note:"No `CallFailure` is this string; compare with a constructor, or \
                   with `Actor.CallFailure.to_string(...)`."
            None
      end
    | None -> ()

(** A match on an [Actor.call] result written for the String error: an arm
    [Err("actor died")] gets [call_failure_string] at the string, its fix
    the constructor; an arm [Err(e) when e == "actor died"], whose body does
    not use [e], gets one whose fix is [Err(Actor.ActorDied)] with the guard
    dropped.  Replaces the type mismatches those arms raised since [mark]. *)
let migrate_call_failure_arms env ~mark (scrut_ty : ty) (branches : Ast.branch list) =
  match repr scrut_ty with
  | TCon ("Result", [ _; err ]) when is_call_failure_ty err ->
    let is_err (n : Ast.name) = n.Ast.txt = "Err" || n.Ast.txt = "Result.Err" in
    List.iter (fun (br : Ast.branch) ->
        match br.Ast.branch_pat with
        | Ast.PatCon (en, [ Ast.PatLit (Ast.LitString s, lsp) ]) when is_err en ->
          let fresh = diags_since env mark in
          drop_diags env fresh (fun d -> is_mismatch_at en.Ast.span d || is_mismatch_at lsp d);
          (match call_failure_of_string s with
           | Some c ->
             report_call_failure env ~span:lsp
               ~note:(Printf.sprintf "Match the constructor: `Err(%s)`." c)
               (Some (Err.FReplace { span = lsp; text = c }))
           | None ->
             report_call_failure env ~span:lsp
               ~note:"No `CallFailure` is this string; match a constructor \
                      (`Actor.CallTimeout`, `Actor.Abandoned(reason)`, `Actor.ActorDied`, \
                      `Actor.NotAlive`, `Actor.ActorNotFound`)."
               None)
        | Ast.PatCon (en, [ Ast.PatVar v ]) when is_err en ->
          (match br.Ast.branch_guard with
           | Some (Ast.EApp (Ast.EVar op, [ Ast.EVar v'; Ast.ELit (Ast.LitString s, lsp) ], _) as g)
             when op.Ast.txt = "==" && v'.Ast.txt = v.Ast.txt
                  && not (March_ast.Calls.exists_subexpr
                            (function Ast.EVar x -> x.Ast.txt = v.Ast.txt | _ -> false)
                            br.Ast.branch_body) ->
             (match call_failure_of_string s with
              | Some c ->
                let fresh = diags_since env mark in
                drop_diags env fresh (fun d -> is_mismatch_at lsp d);
                let gsp = span_of_expr g in
                let span = { en.Ast.span with Ast.end_line = gsp.Ast.end_line;
                                              end_col = gsp.Ast.end_col } in
                report_call_failure env ~span
                  ~note:(Printf.sprintf "Match the constructor: `Err(%s)`." c)
                  (Some (Err.FReplace { span; text = "Err(" ^ c ^ ")" }))
              | None -> ())
           | _ -> ())
        | _ -> ()) branches
  | _ -> ()

(** [Actor.call] / [actor_call] given something other than a call request.
    Runs after the application was inferred: [msg_ty] is the message's own
    type, and the type mismatch the application raised against [Request]
    (since [errors_mark]) is replaced by this one diagnostic. *)
let check_call_site env ~errors_mark ~(callee : string * Ast.span * bool)
    ~(pid : Ast.expr) ~(pid_ty : ty) ~(msg : Ast.expr) ~(msg_ty : ty) : unit =
  let msg_span = span_of_expr msg in
  let drop_mismatch () =
    let rec fresh acc = function
      | l when l == errors_mark -> acc
      | [] -> acc
      | d :: rest -> fresh (d :: acc) rest in
    let mine = List.filter (fun (d : Err.diagnostic) ->
        d.code = Err.Code.type_mismatch && d.span = msg_span)
        (fresh [] env.errors.Err.diagnostics) in
    env.errors.Err.diagnostics <-
      List.filter (fun d -> not (List.memq d mine)) env.errors.Err.diagnostics in
  let report message fix =
    drop_mismatch ();
    Err.report env.errors
      { severity = Err.Error; span = msg_span; message; labels = []; notes = [];
        code = Err.Code.call_not_a_request; fix } in
  match repr msg_ty with
  | TVar _ | TError -> ()
  | TCon ("Actor.Request", [m; _]) ->
    check_send_target env ~span:msg_span ~pid_expr:pid pid_ty msg (repr m)
  | TCon (mt, []) when actor_of_msg_type_name mt <> None
                       && not (untyped_call_shape env mt msg) ->
    let what = match msg_ctor_name msg with
      | Some c -> Printf.sprintf "`%s`" c | None -> "This message" in
    report (Printf.sprintf
              "%s does not take a reply channel, so it is not a call. Send it with \
               `Actor.cast`, or give its handler a `Reply(T)` first parameter." what)
      None
  | _ ->
    let (name, sp, whole) = callee in
    let text =
      if name = "actor_call" then "actor_call_untyped"
      else if whole then "Actor.call_untyped" else "call_untyped" in
    report "This is the untyped call form, a plain value as the message. It is now \
            `Actor.call_untyped`; `Actor.call` takes a call handler's constructor."
      (Some (Err.fix (Err.FReplace { span = sp; text })))

(* ── Checked Datalog rule literals ──────────────────────────────────────

   `~dl"..."` is `Datalog.of_string_exn("...")` after desugaring.  Here the text is checked while the program is
   compiled ([March_dlcheck.Dl_check]): its syntax, one width per relation,
   variable safety and stratification, as the engine will check them, and
   then against the relations in scope.

   A relation `edge` is in scope when a function `edge_relation` is, with
   result type `Datalog.DlRelation(T)`: that is what `derive Relation for T`
   writes, and how an `import` brings a relation along.  Its columns are T's
   fields in written order. *)

let dl_relation_of_name env (pred : string) : March_dlcheck.Dl_check.relation option =
  (* Record types are structural here: the function's result reads
     `DlRelation({ from : String, to : String })`, fields sorted.  The written
     order is the declaration's, so find it: a record type whose name gives
     this relation's name and whose fields are these. *)
  let rec result t =
    match repr t with
    | TArrow (_, r) -> result r
    | TCon (c, [ arg ]) when c = "DlRelation" || c = "Datalog.DlRelation" ->
      (match repr arg with
       | TRecord fs -> Some (List.map fst fs)
       | _ -> None)
    | _ -> None
  in
  let short tn =
    match String.rindex_opt tn '.' with
    | Some i -> String.sub tn (i + 1) (String.length tn - i - 1)
    | None -> tn
  in
  match lookup_var (pred ^ "_relation") env with
  | None -> None
  | Some sch ->
    let ty = match sch with Mono t -> t | Poly (_, _, t) -> t in
    (match result ty with
     | None -> None
     | Some field_names ->
       let col (f, (t : Ast.ty)) =
         match t with
         | Ast.TyCon ({ txt = "String"; _ }, []) -> Some (f, March_dlcheck.Dl_check.Sym)
         | Ast.TyCon ({ txt = "Int"; _ }, []) -> Some (f, March_dlcheck.Dl_check.Int)
         | _ -> None
       in
       StrMap.fold (fun name (tparams, fs) found ->
           match found with
           | Some _ -> found
           | None ->
             if tparams = []
             && March_desugar.Desugar_derive.relation_name_of_type (short name) = pred
             && List.sort compare (List.map fst fs) = field_names then
               let cols = List.filter_map col fs in
               if List.length cols = List.length fs then
                 Some { March_dlcheck.Dl_check.rel_type = short name; rel_cols = cols }
               else None
             else None)
         env.records None)

(* Where byte [off] of the literal's text stands in the file, as a span of
   [len] bytes.  The literal's span covers `~dl` and the quotes, and the text
   is the source between the quotes unless an escape was written.  So the
   layout is tried (sigil or plain call, one quote or three) and kept only if
   it predicts the literal's own end; otherwise the whole literal is the
   span. *)
let dl_sub_span ~(app_span : Ast.span) ~(lit_span : Ast.span) (text : string) (off : int) (len : int)
  : Ast.span option =
  let n = String.length text in
  let newlines = ref 0 and last_bol = ref 0 in
  String.iteri (fun i c -> if c = '\n' then (incr newlines; last_bol := i + 1)) text;
  let prefix = if app_span = lit_span then 3 else 0 in
  let fits quote =
    lit_span.end_line = lit_span.start_line + !newlines
    && lit_span.end_col
       = (if !newlines = 0 then lit_span.start_col + prefix + quote + n + quote
          else n - !last_bol + quote)
  in
  match List.find_opt fits [ 1; 3 ] with
  | None -> None
  | Some quote ->
    let pos o =
      let line = ref 0 and bol = ref 0 in
      String.iteri (fun i c -> if i < o && c = '\n' then (incr line; bol := i + 1)) text;
      (lit_span.start_line + !line,
       if !line = 0 then lit_span.start_col + prefix + quote + o else o - !bol)
    in
    let off = min off n in
    let stop = min n (off + max len 1) in
    (* One line only: a caret span that runs over a line break reads badly. *)
    let stop =
      match String.index_from_opt text off '\n' with
      | Some nl when nl < stop -> max nl (off + 1)
      | _ -> stop
    in
    let sl, sc = pos off in
    let _, ec = pos stop in
    Some { lit_span with start_line = sl; start_col = sc; end_line = sl;
                         end_col = (if stop > off then max ec (sc + 1) else sc + 1) }

let check_dl_literal env ~(app_span : Ast.span) ~(lit_span : Ast.span) (text : string) : unit =
  let module D = March_dlcheck.Dl_check in
  let known =
    StrMap.fold (fun name _ acc ->
        let suffix = "_relation" in
        let ln = String.length name and ls = String.length suffix in
        if ln > ls && String.sub name (ln - ls) ls = suffix && not (String.contains name '.') then
          let pred = String.sub name 0 (ln - ls) in
          (match dl_relation_of_name env pred with Some _ -> pred :: acc | None -> acc)
        else acc)
      env.vars []
  in
  let problems = D.check ~schema:(dl_relation_of_name env) ~known text in
  List.iter (fun (p : D.problem) ->
      let span, where =
        match dl_sub_span ~app_span ~lit_span text p.off p.len with
        | Some sp -> (sp, [])
        | None ->
          (lit_span,
           [ Printf.sprintf "This is at line %d, column %d of the rule text." p.line p.col ])
      in
      Err.report env.errors
        { severity = Err.Error; span; message = p.msg; labels = [];
          notes = (match p.note with Some n -> [ n ] | None -> []) @ where;
          code = Err.Code.dl_rule; fix = None })
    problems


let rec infer_expr env (e : Ast.expr) : ty =
  set_vault_type_map env;
  let errors_mark = env.errors.Err.diagnostics in
  (match e with
   | Ast.EApp (Ast.EVar n, _, sp) when List.mem_assoc n.Ast.txt !stdlib_only ->
     Hashtbl.replace stdlib_only_call_spans n.Ast.span sp
   | _ -> ());
  let result =
    match e with
    (* ── Literals ─────────────────────────────────────────────────── *)
    | Ast.ELit (lit, _) ->
      ty_of_lit lit

    (* ── Variables ────────────────────────────────────────────────── *)
    | Ast.EVar name ->
      record_use name.txt name.span env;
      if not !suppress_whole_record_use then
        record_whole_use name.txt name.span env;
      (* Stdlib-only builtins (specs/progress/2026-09-22-stdlib-only-builtins.md
         and the 2026-09-24 bypass fixes): the gate sits at resolution, on the
         reference itself. A name in [stdlib_only] that still resolves to the
         builtin (no user binding has rebound it, [env.gated_shadowed]) may be
         named only from a span the stdlib loader owns, or from the compiler's
         generated control wiring ([span_may_name_internal]: since ocap phase
         4 the wiring's clock reads and task spawns are gated builtins). A
         value reference counts as much as a call (`let f = pid_of_int`, and
         `let pid_of_int = pid_of_int`, whose right-hand side is checked before
         the new binding exists), and every declaration kind that types an
         expression -- impl and default methods, tests, actor handlers, the
         REPL's fragments -- arrives here. *)
      (match List.assoc_opt name.txt !stdlib_only with
       | Some hint
         when not (StringSet.mem name.txt env.gated_shadowed)
           && not (span_may_name_internal name.span) ->
         let msg =
           Printf.sprintf "`%s` is internal to the standard library; %s." name.txt hint in
         (match stdlib_only_fix name.txt name.span env with
          | Some fix ->
            Err.error_with_fix ~code:Err.Code.stdlib_internal env.errors ~span:name.span
              ~fix msg
          | None -> Err.error ~code:Err.Code.stdlib_internal env.errors ~span:name.span msg)
       | _ -> ());
      (* [@[stdlib_internal]] stdlib functions (ocap phase 2): the same gate,
         for a function instead of a builtin. [env.stdlib_internal_fns] is
         keyed by the qualified name a reference spells (`Socket.raw_fd`), so a
         user's own bare `raw_fd` never matches; a stdlib span (including the
         defining module itself) is exempt, exactly as for builtins. *)
      (if Hashtbl.length env.stdlib_internal_fns > 0
          && not (span_may_name_internal name.span) then
         match Hashtbl.find_opt env.stdlib_internal_fns name.txt with
         | Some (_, isch, hint)
           when (match lookup_var name.txt env with
                 | Some sch -> sch == isch | None -> false) ->
           Err.error ~code:Err.Code.stdlib_internal env.errors ~span:name.span
             (stdlib_internal_fn_msg name.txt hint)
         | _ -> ());
      (match lookup_var name.txt env with
       | Some sch ->
         warn_if_deprecated env name sch;
         warn_untyped_builtin env name;
         (if StrMap.mem name.txt env.local_fns && !(env.current_decl) <> "" then
            env.refs := { callee = qualify_ref_name env.current_module name.txt;
                          caller = !(env.current_decl);
                          ref_kind = `Call;
                          ref_file = name.span.Ast.file;
                          ref_line = name.span.Ast.start_line } :: !(env.refs)
          else if String.contains name.txt '.' && StrMap.mem name.txt env.qual_fn_names
                  && !(env.current_decl) <> "" then
            (* Already-qualified "Mod.name" resolved directly out of env.vars —
               this is how same-compilation cross-module DMod exports work (see
               the [Ast.DMod] branch of [check_decl], which binds "Mod.member"
               straight into the outer env.vars rather than routing through
               [resolve_qualified_var]/[Module_registry]). The [qual_fn_names]
               membership check excludes a qualified reference to a public
               top-level [DLet] constant/value — [DMod]'s export step binds
               those into [env.vars] the exact same way it binds a [DFn], so a
               bare dotted-name check alone cannot tell them apart; only
               [qual_fn_names] (populated exclusively from [DFn]s, see its doc
               comment) can. *)
            env.refs := { callee = name.txt;
                          caller = !(env.current_decl);
                          ref_kind = `Call;
                          ref_file = name.span.Ast.file;
                          ref_line = name.span.Ast.start_line } :: !(env.refs));
         let t = instantiate ~use_span:name.span ~use_name:name.txt env.level env sch in
         (* A builtin typed with a qualified name (`Csv.CsvRow`) gets the same
            qualified->bare canonicalization [surface_ty] gives an annotation;
            the physical-equality check leaves a user binding that shadows
            the builtin alone.  A cached (Marshalled) stdlib env loses that
            identity, so a stdlib-only builtin no binding has rebound
            ([env.gated_shadowed], the stdlib-only gate's own test) counts
            too: the ocap phase 4 slot builtins (`Authority.Layer`). *)
         if StringSet.mem name.txt qualified_type_builtins
            && (match List.assoc_opt name.txt builtin_bindings with
                | Some b ->
                  b == sch
                  || (List.mem_assoc name.txt !stdlib_only
                      && not (StringSet.mem name.txt env.gated_shadowed))
                | None -> false)
         then canon_builtin_sig env t
         else t
       | None when (match own_module_fn env name.txt with
           | Some bare -> lookup_var bare env <> None | None -> false) ->
         (* `Parser.a` written by desugar for a bare call of this nested
            module's own `a` (see [own_module_fn]).  A public fn is bound
            under that key up front; a `pfn` is not, and the registry lookup
            below would answer for a STDLIB module of the same name ("Module
            `Parser` does not export `a`"). *)
         let bare = Option.get (own_module_fn env name.txt) in
         let sch = Option.get (lookup_var bare env) in
         warn_if_deprecated env name sch;
         instantiate ~use_span:name.span ~use_name:bare env.level env sch
       | None     ->
         (* Try qualified module resolution: "Mod.func" *)
         match resolve_qualified_var name.txt env with
         | env', Some sch ->
           warn_if_deprecated env name sch;
           (* [env'] is the env AFTER [load_module_into_env] merged the
              resolved module's exports — [qual_fn_names] is only populated
              there for the ExFn case, so this correctly excludes a qualified
              reference to a registry-loaded module's public [DLet]
              value/constant (ExValue). See [qual_fn_names]'s doc comment. *)
           (if StrMap.mem name.txt env'.qual_fn_names && !(env.current_decl) <> "" then
              env.refs := { callee = name.txt;
                            caller = !(env.current_decl);
                            ref_kind = `Call;
                            ref_file = name.span.Ast.file;
                            ref_line = name.span.Ast.start_line } :: !(env.refs));
           instantiate ~use_span:name.span ~use_name:name.txt env.level env sch
         | _ when is_confirmed_private_qualified name.txt env ->
           (* A confirmed privacy violation (`Mod.priv_fn`) must be reported
              as such — falling through to the dot-suffix fallback below would
              let it silently resolve to an unrelated global of the same bare
              name (e.g. `Auth.hash` matching the builtin `hash` from the
              `Hash` interface), bypassing the visibility check entirely. *)
           Err.error ~code:Err.Code.unknown_qualified_name env.errors ~span:name.span (qualified_error_msg name.txt env);
           TError
         | _ when (match split_qualified name.txt with
                   | Some (mod_name, _) -> March_modules.Module_registry.ensure_loaded mod_name <> None
                   | None -> false) ->
           (* The qualifier's first component IS a genuinely known module (a
              real, loaded stdlib module — [ensure_loaded] succeeded) and
              [resolve_qualified_var] just confirmed it does not export this
              member. That is decisive: fall straight through to the
              dot-suffix fallback below would let e.g. `String.length` (no
              such export; the real API is `byte_size`/`codepoint_count`)
              silently resolve to the unrelated `List.length` bare binding,
              producing a baffling `expected List(u2) but got String` instead
              of "Module `String` does not export `length`". The dot-suffix
              fallback exists for a DIFFERENT case — multi-component paths
              like "Conduit.Storage.workflow_load" whose first component
              ("Conduit") is a local/app module never registered in
              [Module_registry] (only the REPL calls [register]; compiled
              builds only lazily populate the registry with real stdlib
              modules) — so this guard cannot misfire on that case. *)
           Err.error ~code:Err.Code.unknown_qualified_name env.errors ~span:name.span (qualified_error_msg name.txt env);
           TError
         | _ when (match split_qualified name.txt with
                   | Some (q, member) when not (String.contains member '.') ->
                     q <> env.current_module
                     && not (StrMap.mem q env.local_mods)
                     && (StrMap.mem q env.types || StrMap.mem q env.records
                         || StrMap.mem q env.ty_aliases)
                   | _ -> false) ->
           (* A type is not a value namespace. The suffix fallback used to
              type Int.to_string as to_string while leaving the qualified
              AST name unresolved in both execution backends. Real module
              and interface exports have already resolved above. The current
              module may also name a type (including its implicit capability);
              its own qualified private calls still need the suffix fallback. *)
           let q, member = Option.get (split_qualified name.txt) in
           let hint = match lookup_var member env with
             | Some _ -> Printf.sprintf " Write `%s` without the type qualifier." member
             | None -> " Use an exported module member or an unqualified function." in
           Err.error ~code:Err.Code.unknown_qualified_name env.errors ~span:name.span
             (Printf.sprintf "`%s` is a type, not a module.%s" q hint);
           TError
         | _ ->
           (* Final fallback: for multi-component names like "Conduit.Storage.workflow_load",
              interface methods are registered without the outer module prefix
              (e.g. as "Storage.workflow_load"). Try progressively stripping
              leading dot-separated components. *)
           let rec try_suffix n =
             match String.index_opt n '.' with
             | None -> None
             | Some i ->
               let rest = String.sub n (i + 1) (String.length n - i - 1) in
               (match lookup_var rest env with
                | Some sch -> Some sch
                | None -> try_suffix rest)
           in
           (* A single-qualifier `Q.member` whose `Q` names nothing at all
              (no registry module — the guard above —, no type, no in-file
              module, no `Q.`-prefixed binding) is a misspelled module, not a
              path to strip: stripping `Lsit.` off `Lsit.length` resolved the
              builtin `length`, so the typo checked clean and failed only at
              run time with "unbound variable: Lsit.length". Type qualifiers
              are rejected separately above. *)
           let unknown_single_qualifier =
             match split_qualified name.txt with
             | Some (q, member) when not (String.contains member '.') ->
               let prefix = q ^ "." in
               (* The module being checked is not registered yet: a sibling
                  `let` named `Cst.inc` from inside `Cst` (module-level `let
                  inc2 = compose(inc, inc)`) is not a misspelled module. *)
               let cur = env.current_module in
               not (cur = q || String.ends_with ~suffix:("." ^ q) cur)
               (* Nor is a module around it. *)
               && not (List.mem q (String.split_on_char '.' env.cap_qual_prefix))
               && not (StrMap.mem q env.types)
               && not (StrMap.mem q env.records)
               && not (StrMap.mem q env.ty_aliases)
               && not (StrMap.mem q env.local_mods)
               && not (StrMap.exists (fun k _ -> String.starts_with ~prefix k) env.vars)
             | _ -> false
           in
           (match (if unknown_single_qualifier then None else try_suffix name.txt) with
            | Some sch -> instantiate ~use_span:name.span ~use_name:name.txt env.level env sch
            | None ->
              let msg, guess =
                if String.contains name.txt '.' then
                  qualified_error_msg name.txt env, qualified_fix name.txt env
                else begin
                  let base = Printf.sprintf "I cannot find `%s`." name.txt in
                  match suggest_var_in_scope ?need:(suggest_type_at name.span) name.txt env with
                  | Some s -> base ^ Printf.sprintf " Did you mean `%s`?" s, Some s
                  | None   -> base, None
                end
              in
              let code =
                if String.contains name.txt '.' then Err.Code.unknown_qualified_name
                else Err.Code.unbound_variable in
              (* The one name the message suggests is the fix; `--check-json`
                 re-checks it before calling it machine-applicable. *)
              (match guess with
               (* The root capability value was retired in ocap phase 7b:
                  authority is requested with `needs` on `main` and checked
                  by each operation, and a proof capability is minted with
                  [mint_cap()]. *)
               | _ when name.txt = "root_cap" ->
                 Err.error ~code:Err.Code.root_cap_reference env.errors ~span:name.span
                   (render_parts [
                     MPCode "root_cap";
                     MPText " no longer exists: there is no root capability value. ";
                     MPText "A program asks for authority with a ";
                     MPCode "needs"; MPText " clause on "; MPCode "main";
                     MPText " (e.g. "; MPCode "fn main() : () needs IO.Console do";
                     MPText "), and each operation checks it.";
                     MPBreak;
                     MPText "help: remove the reference; a function that took the root capability no longer needs it, and a proof capability is minted with ";
                     MPCode "mint_cap()"; MPText "." ])
               (* Retired with the values it narrowed (ocap phase 7b);
                  [Typecheck_retire] reports every reference. *)
               | _ when name.txt = "cap_narrow" -> ()
               | _ when name.txt = "return" ->
                 (* The habit from languages with statements: March has
                    none, so the fix deletes the word and its space. *)
                 Err.error_with_fix ~code env.errors ~span:name.span
                   ~fix:(Err.FReplace { span = { name.span with
                                                 Ast.end_col = name.span.Ast.end_col + 1 };
                                        text = "" })
                   "March has no `return`: a function's value is its last expression.\n\
                    Write the value on its own as the block's last line. To leave a \
                    function early, use `if ... do ... else ... end` or `match`."
               | Some g ->
                 Err.error_with_fix ~code env.errors ~span:name.span
                   ~fix:(Err.FReplace { span = name.span; text = g }) msg
               | None -> Err.error ~code env.errors ~span:name.span msg);
              TError))

    (* ── Type annotations ─────────────────────────────────────────── *)
    | Ast.EAnnot (e, ann, sp) ->
      let tvars = ref [] in
      let expected = surface_ty env ~tvars ann in
      check_expr env e expected ~reason:(Some (RAnnotation sp));
      expected

    (* ── Typed holes ──────────────────────────────────────────────── *)
    | Ast.EHole (name, sp) ->
      let t = fresh_var env.level in
      let label = match name with Some n -> "?" ^ n.txt | None -> "?" in
      Err.report env.errors
        { Err.severity = Hint; span = sp;
          message = Printf.sprintf "Typed hole %s has type `%s`" label (pp_ty t);
          labels  = [];
          notes   = [ "Fill this hole with an expression of the type shown above." ];
          code    = Err.Code.typed_hole; fix = None };
      t

    | Ast.EApp (_, _, sp) when March_ast.Bounded_pred.view e <> None ->
      if not env.in_logical_predicate then begin
        Err.error ~code:Err.Code.type_mismatch env.errors ~span:sp
          "Bounded quantifiers are predicate-only: use a refinement or an erased proof assertion.";
        TError
      end else begin
        let q = Option.get (March_ast.Bounded_pred.view e) in
        let binder_ty = match q.domain with
          | March_ast.Bounded_pred.Range (lo, hi) ->
            check_expr env lo t_int ~reason:None;
            check_expr env hi t_int ~reason:None;
            t_int
          | March_ast.Bounded_pred.Elements set ->
            (match repr (infer_expr env set) with
             | TCon ("$LogicSet", [a]) -> a
             | _ -> Err.error ~code:Err.Code.type_mismatch env.errors ~span:sp "A quantified set domain must be elts(xs) or keys(map)."; TError) in
        let local = bind_var q.binder.txt (Mono binder_ty) env in
        Hashtbl.replace env.type_map q.binder.span binder_ty;
        check_expr local q.body t_bool ~reason:None;
        Hashtbl.replace env.type_map sp t_bool;
        t_bool
      end
    | Ast.EApp (Ast.EVar {txt = "dispatches_attached"; _}, subject :: cap :: method_name :: args, sp)
      when env.in_symbolic_predicate ->
      ignore (infer_expr env subject);
      ignore (infer_expr env cap);
      check_expr env method_name t_string ~reason:None;
      List.iter (fun a -> ignore (infer_expr env a)) args;
      Hashtbl.replace env.type_map sp t_bool;
      t_bool
    | Ast.EApp (Ast.EVar {txt = ("on_result" | "on_results") as form; _}, subject :: rest, sp)
      when (List.length rest = (if form = "on_result" then 3 else 5)) && env.in_symbolic_predicate ->
      let pair a b =
        let ty = fresh_var env.level in
        check_expr env a ty ~reason:None;
        check_expr env b ty ~reason:None in
      let rec pairs = function
        | [expected] -> pair subject expected
        | request :: reply :: tail -> pair request reply; pairs tail
        | _ -> assert false in
      pairs rest;
      Hashtbl.replace env.type_map sp t_bool;
      t_bool
    | Ast.EApp (Ast.EVar {txt = "denial_propagates"; _}, call :: checks, sp)
      when env.in_symbolic_predicate ->
      check_expr env call (TCon ("Result", [fresh_var env.level; TCon ("CapError", [])])) ~reason:None;
      List.iter (fun e -> check_expr env e t_string ~reason:None) checks;
      Hashtbl.replace env.type_map sp t_bool;
      t_bool
    (* Structural equality in a symbolic proposition requires two values
       of the same type. There is no runtime Eq dispatch. *)
    | Ast.EApp (Ast.EVar {txt = ("==" | "!=" | "same_value"); _}, [lhs; rhs], sp)
      when env.in_symbolic_predicate ->
      let ty = fresh_var env.level in
      check_expr env lhs ty ~reason:None;
      check_expr env rhs ty ~reason:None;
      Hashtbl.replace env.type_map sp t_bool;
      t_bool
    | Ast.EApp (Ast.EVar {txt = "nth"; _}, [xs; i], sp) when env.in_logical_predicate ->
      let a = fresh_var env.level in
      check_expr env xs (TCon ("List", [a])) ~reason:None;
      check_expr env i t_int ~reason:None;
      Hashtbl.replace env.type_map sp a;
      a
    | Ast.EApp (Ast.EVar {txt = "multiset"; _}, [xs], sp) when env.in_logical_predicate ->
      let elem = fresh_var env.level in
      check_expr env xs (TCon ("List", [elem])) ~reason:None;
      let ty = TCon ("$LogicMultiset", [elem]) in
      Hashtbl.replace env.type_map sp ty;
      ty
    | Ast.EApp (Ast.EVar {txt = ("multiset_add" | "multiset_count" | "multiset_sum") as op; _}, [bag; x], sp)
        when env.in_logical_predicate ->
      let elem = fresh_var env.level in
      let bag_ty = TCon ("$LogicMultiset", [elem]) in
      check_expr env bag bag_ty ~reason:None;
      check_expr env x (if op = "multiset_sum" then bag_ty else elem) ~reason:None;
      let ty = if op = "multiset_count" then t_int else bag_ty in
      Hashtbl.replace env.type_map sp ty;
      ty
    | Ast.EApp (Ast.EVar {txt = ("elts" | "keys") as m; _}, [xs], sp) when env.in_logical_predicate ->
      let a = fresh_var env.level in
      let actual = infer_expr env xs in
      if m = "keys" then unify env ~span:sp ~reason:None actual (TCon ("Map", [a; fresh_var env.level]))
      else (match repr actual with
        | TCon ("Set", [elem]) -> unify env ~span:sp ~reason:None elem a
        | _ -> unify env ~span:sp ~reason:None actual (TCon ("List", [a])));
      let ty = TCon ("$LogicSet", [a]) in
      Hashtbl.replace env.type_map sp ty;
      ty

    (* ── Function application ─────────────────────────────────────── *)
    (* ── Session channel operations (special casing for session type advancement) ── *)

    (* Normalize Mod.method(args) → EVar("Mod.method")(args) so that Chan.send etc.
       work whether written as `Chan.send(ch, v)` (field access) or `Chan.send(ch, v)`. *)
    | Ast.EApp (Ast.EField (Ast.ECon ({txt = mod_name; _}, [], _),
                             {txt = meth; _}, _),
                args, sp) ->
      let norm = Ast.EApp (Ast.EVar {txt = mod_name ^ "." ^ meth;
                                     span = Ast.dummy_span}, args, sp) in
      infer_expr env norm

    (* Chan.new(proto_name_string_or_atom) →
         (linear Chan(RoleA, Proto), linear Chan(RoleB, Proto))
       The protocol name is the sole argument; we look it up to generate typed endpoints. *)
    | Ast.EApp (Ast.EVar { txt = "Chan.new"; _ }, [proto_expr], sp) ->
      let proto_name = match proto_expr with
        | Ast.ELit (LitString s, _) | Ast.ELit (LitAtom s, _) -> Some s
        | Ast.EVar n -> Some n.txt
        | Ast.ECon (n, [], _) -> Some n.txt   (* bare Protocol name: Chan.new(MyProto) *)
        | _ -> None
      in
      (match proto_name with
       | None ->
         Err.error ~code:Err.Code.session_protocol_arg env.errors ~span:sp
           "Chan.new: argument must be a protocol name (string, atom, or bare name).";
         TError
       | Some pname ->
         (match StrMap.find_opt pname env.protocols with
          | None ->
            Err.error ~code:Err.Code.unknown_protocol env.errors ~span:sp
              (Printf.sprintf "Chan.new: protocol `%s` is not declared." pname);
            TError
          | Some pi ->
            (match pi.pi_projections with
             | [(_, sty_a); (_, sty_b)] ->
               (* Return (linear Chan(A, Proto), linear Chan(B, Proto)) *)
               let ty_a = TLin (Ast.Linear, TChan (ref sty_a)) in
               let ty_b = TLin (Ast.Linear, TChan (ref sty_b)) in
               TTuple [ty_a; ty_b]
             | [_] ->
               Err.error ~code:Err.Code.session_role_count env.errors ~span:sp
                 (Printf.sprintf "Chan.new: protocol `%s` has only one role." pname);
               TError
             | [] ->
               Err.error ~code:Err.Code.session_role_count env.errors ~span:sp
                 (Printf.sprintf "Chan.new: protocol `%s` has no roles." pname);
               TError
             | projs ->
               Err.error ~code:Err.Code.session_role_count env.errors ~span:sp
                 (Printf.sprintf
                    "Chan.new: protocol `%s` has %d roles but Chan.new needs \
                     exactly 2. Use MPST.new for multi-party protocols."
                    pname (List.length projs));
               TError)))

    (* Chan.send(ch, value) → linear Chan at continuation session state.
       Pre-condition: ch must be at SSend(T, S). Post: ch is consumed; returns Chan at S. *)
    | Ast.EApp (Ast.EVar { txt = "Chan.send"; _ }, [ch_expr; val_expr], sp) ->
      let ch_ty = repr (infer_expr env ch_expr) in
      let inner_chan_ty = match ch_ty with
        | TLin (_, t) -> repr t
        | t -> t
      in
      (match inner_chan_ty with
       | TChan r when offer_unrefined_error env sp r "Chan.send" -> TError
       | TChan r ->
         (match unfold_srec !r with
          | SSend (payload_ty, cont) ->
            check_expr env val_expr payload_ty
              ~reason:(Some (RBuiltin "Payload type of Chan.send"));
            TLin (Ast.Linear, TChan (ref cont))
          | SError -> TError
          | other ->
            report_session_state env ~span:sp ~op:"Chan.send" ~doing:"send" other;
            TError)
       | TError -> TError
       | _ ->
         Err.error ~code:Err.Code.session_state_mismatch env.errors ~span:sp
           (Printf.sprintf
              "Chan.send: expected a channel endpoint but got `%s`."
              (pp_ty ch_ty));
         TError)

    (* Chan.recv(ch) → (value, linear Chan at continuation).
       Pre-condition: ch must be at SRecv(T, S). Post: ch consumed; returns (T, Chan at S). *)
    | Ast.EApp (Ast.EVar { txt = "Chan.recv"; _ }, [ch_expr], sp) ->
      let ch_ty = repr (infer_expr env ch_expr) in
      let inner_chan_ty = match ch_ty with
        | TLin (_, t) -> repr t
        | t -> t
      in
      (match inner_chan_ty with
       | TChan r when offer_unrefined_error env sp r "Chan.recv" -> TError
       | TChan r ->
         (match unfold_srec !r with
          | SRecv (payload_ty, cont) ->
            TTuple [payload_ty; TLin (Ast.Linear, TChan (ref cont))]
          | SError -> TError
          | other ->
            report_session_state env ~span:sp ~op:"Chan.recv" ~doing:"receive" other;
            TError)
       | TError -> TError
       | _ ->
         Err.error ~code:Err.Code.session_state_mismatch env.errors ~span:sp
           (Printf.sprintf
              "Chan.recv: expected a channel endpoint but got `%s`."
              (pp_ty ch_ty));
         TError)

    (* Chan.close(ch) → Unit.
       Pre-condition: ch must be at SEnd. *)
    | Ast.EApp (Ast.EVar { txt = "Chan.close"; _ }, [ch_expr], sp) ->
      let ch_ty = repr (infer_expr env ch_expr) in
      let inner_chan_ty = match ch_ty with
        | TLin (_, t) -> repr t
        | t -> t
      in
      (match inner_chan_ty with
       | TChan r when offer_unrefined_error env sp r "Chan.close" -> TError
       | TChan r ->
         (match unfold_srec !r with
          | SEnd -> t_unit
          | SError -> TError
          | other ->
            report_session_state env ~span:sp ~op:"Chan.close" ~doing:"close this channel" other;
            TError)
       | TError -> TError
       | _ ->
         Err.error ~code:Err.Code.session_state_mismatch env.errors ~span:sp
           (Printf.sprintf
              "Chan.close: expected a channel endpoint but got `%s`."
              (pp_ty ch_ty));
         TError)

    (* Chan.choose(ch, :label) → linear Chan at chosen branch continuation.
       Pre-condition: ch must be at SChoose(branches). *)
    | Ast.EApp (Ast.EVar { txt = "Chan.choose"; _ }, [ch_expr; label_expr], sp) ->
      let ch_ty = repr (infer_expr env ch_expr) in
      let inner_chan_ty = match ch_ty with
        | TLin (_, t) -> repr t
        | t -> t
      in
      let label_str = match label_expr with
        | Ast.EAtom (s, [], _) -> Some s
        | Ast.ELit (LitAtom s, _) -> Some s
        | _ -> None
      in
      (match inner_chan_ty with
       | TChan r when offer_unrefined_error env sp r "Chan.choose" -> TError
       | TChan r ->
         (match unfold_srec !r with
          | SChoose branches ->
            (match label_str with
             | None ->
               Err.error ~code:Err.Code.session_choice_label env.errors ~span:sp
                 "Chan.choose: label must be an atom literal (e.g. :ok).";
               TError
             | Some lbl ->
               (match List.assoc_opt lbl branches with
                | Some cont -> TLin (Ast.Linear, TChan (ref cont))
                | None ->
                  Err.error ~code:Err.Code.session_choice_label env.errors ~span:sp
                    (Printf.sprintf
                       "Chan.choose: label `:%s` is not a valid branch of this protocol." lbl);
                  TError))
          | SError -> TError
          | other ->
            report_session_state env ~span:sp ~op:"Chan.choose" ~doing:"choose a branch" other;
            TError)
       | TError -> TError
       | _ ->
         Err.error ~code:Err.Code.session_state_mismatch env.errors ~span:sp
           (Printf.sprintf
              "Chan.choose: expected a channel endpoint but got `%s`."
              (pp_ty ch_ty));
         TError)

    (* Chan.offer(ch) → (Atom, linear Chan at some continuation).
       Pre-condition: ch must be at SOffer(branches).
       Returns (label_atom, new_chan) where new_chan is at the continuation
       for whichever branch the other side chose.  The exact continuation is
       not known statically without dependent types, so we return the first
       branch's continuation type as a conservative approximation that still
       lets users write match expressions over the returned atom. *)
    | Ast.EApp (Ast.EVar { txt = "Chan.offer"; _ }, [ch_expr], sp) ->
      let ch_ty = repr (infer_expr env ch_expr) in
      let inner_chan_ty = match ch_ty with
        | TLin (_, t) -> repr t
        | t -> t
      in
      (match inner_chan_ty with
       | TChan r when offer_unrefined_error env sp r "Chan.offer" -> TError
       | TChan r ->
         (match unfold_srec !r with
          | SOffer branches ->
            (match branches with
             | (_, sty) :: _ ->
               (* Hand back a channel at the FIRST branch's continuation as the
                  default (keeps the previously-accepted programs that offer then
                  drive without matching the label — the approximation is exact
                  when the peer chose the first branch).  But ALSO register this
                  fresh session ref against the full branch map so that a later
                  `match <label>` can refine it PER ARM to the branch actually
                  taken (F5 path-dependent refinement). *)
               (* If the branches continue differently, the first-branch type
                  would be a GUESS: the channel's state is then [SOfferPending],
                  which no [Chan.*] operation accepts until a `match` on the
                  label refines it ([with_offer_refinement]). *)
               let differing =
                 match branches with
                 | (_, first) :: rest -> not (List.for_all (fun (_, s) -> session_ty_exact_equal s first) rest)
                 | [] -> false
               in
               let cont_ref = ref (if differing then SOfferPending branches else sty) in
               env.offer_conts := (cont_ref, branches) :: !(env.offer_conts);
               TTuple [t_atom; TLin (Ast.Linear, TChan cont_ref)]
             | [] ->
               TTuple [t_atom; TError])
          | SError -> TError
          | other ->
            report_session_state env ~span:sp ~op:"Chan.offer" ~doing:"wait for a choice" other;
            TError)
       | TError -> TError
       | _ ->
         Err.error ~code:Err.Code.session_state_mismatch env.errors ~span:sp
           (Printf.sprintf
              "Chan.offer: expected a channel endpoint but got `%s`."
              (pp_ty ch_ty));
         TError)

    (* ── MPST multi-party session operations ─────────────────────────
       These mirror Chan.* but work with multi-party protocols (N>2 roles).
       MPST.new(Proto)            → (ep_r1, ep_r2, ..., ep_rN) sorted by role name
       MPST.send(ep, :Role, val)  → new_ep  (must be at SMSend(Role, T, S))
       MPST.recv(ep, :Role)       → (val, new_ep) (must be at SMRecv(Role, T, S))
       MPST.close(ep)             → ()  (must be at SEnd)
    ──────────────────────────────────────────────────────────────────── *)

    | Ast.EApp (Ast.EVar { txt = "MPST.new"; _ }, [proto_expr], sp) ->
      (* Look up the protocol and return a tuple of one TChan per role. *)
      let proto_name = match proto_expr with
        | Ast.ELit (Ast.LitString s, _) -> Some s
        | Ast.EAtom (s, [], _)           -> Some s
        | Ast.ECon (n, [], _)            -> Some n.txt
        | Ast.EVar n                     -> Some n.txt
        | _ -> None
      in
      (match proto_name with
       | None ->
         Err.error ~code:Err.Code.session_protocol_arg env.errors ~span:sp
           "MPST.new: argument must be a protocol name.";
         TError
       | Some pname ->
         (match StrMap.find_opt pname env.protocols with
          | None ->
            Err.error ~code:Err.Code.unknown_protocol env.errors ~span:sp
              (Printf.sprintf "MPST.new: protocol `%s` is not declared." pname);
            TError
          | Some pi ->
            let n = List.length pi.pi_projections in
            if n < 3 then begin
              Err.error ~code:Err.Code.session_role_count env.errors ~span:sp
                (Printf.sprintf
                   "MPST.new: protocol `%s` has %d role(s) but MPST.new \
                    requires at least 3. Use Chan.new for binary protocols."
                   pname n);
              TError
            end else
              (* Return tuple of TChan endpoints, sorted by role (same as projections order) *)
              TTuple (List.map (fun (_, s_ty) ->
                  TLin (Ast.Linear, TChan (ref s_ty))
                ) pi.pi_projections)))

    | Ast.EApp (Ast.EVar { txt = "MPST.send"; _ }, [ch_expr; role_expr; val_expr], sp) ->
      (* MPST.send(ch, Server, value) — ch must be at SMSend(Server, T, S).
         The role can be written as a bare uppercase name (ECon) or atom (:server). *)
      let ch_ty = repr (infer_expr env ch_expr) in
      let inner_chan_ty = match ch_ty with
        | TLin (_, t) -> repr t
        | t -> t
      in
      (match inner_chan_ty with
       | TChan r ->
         (match unfold_srec !r with
          | SMSend (target_role, payload_ty, cont) ->
            (* Verify the role argument matches *)
            let actual_role = match role_expr with
              | Ast.ECon (n, [], _) -> Some n.txt
              | Ast.EVar n           -> Some n.txt
              | Ast.EAtom (s, [], _) -> Some s
              | Ast.ELit (Ast.LitAtom s, _) -> Some s
              | _ -> None
            in
            (match actual_role with
             | None ->
               Err.error ~code:Err.Code.session_role_mismatch env.errors ~span:sp
                 "MPST.send: second argument must be a role name (e.g. Server).";
               TError
             | Some ar when ar <> target_role ->
               Err.error ~code:Err.Code.session_role_mismatch env.errors ~span:sp
                 (Printf.sprintf
                    "MPST.send: channel expects to send to `%s` but you said `%s`."
                    target_role ar);
               TError
             | _ ->
               check_expr env val_expr payload_ty
                 ~reason:(Some (RBuiltin "Payload type of MPST.send"));
               TLin (Ast.Linear, TChan (ref cont)))
          | SError -> TError
          | other ->
            report_session_state env ~span:sp ~op:"MPST.send" ~doing:"send" other;
            TError)
       | TError -> TError
       | _ ->
         Err.error ~code:Err.Code.session_state_mismatch env.errors ~span:sp
           (Printf.sprintf
              "MPST.send: expected a multi-party channel endpoint but got `%s`."
              (pp_ty ch_ty));
         TError)

    | Ast.EApp (Ast.EVar { txt = "MPST.recv"; _ }, [ch_expr; role_expr], sp) ->
      (* MPST.recv(ch, Source) — ch must be at SMRecv(Source, T, S).
         The role can be written as a bare uppercase name or atom.
         Returns (value, new_chan). *)
      let ch_ty = repr (infer_expr env ch_expr) in
      let inner_chan_ty = match ch_ty with
        | TLin (_, t) -> repr t
        | t -> t
      in
      (match inner_chan_ty with
       | TChan r ->
         (match unfold_srec !r with
          | SMRecv (source_role, payload_ty, cont) ->
            let actual_role = match role_expr with
              | Ast.ECon (n, [], _) -> Some n.txt
              | Ast.EVar n           -> Some n.txt
              | Ast.EAtom (s, [], _) -> Some s
              | Ast.ELit (Ast.LitAtom s, _) -> Some s
              | _ -> None
            in
            (match actual_role with
             | None ->
               Err.error ~code:Err.Code.session_role_mismatch env.errors ~span:sp
                 "MPST.recv: second argument must be a role name (e.g. Client).";
               TError
             | Some ar when ar <> source_role ->
               Err.error ~code:Err.Code.session_role_mismatch env.errors ~span:sp
                 (Printf.sprintf
                    "MPST.recv: channel expects to receive from `%s` but you said `%s`."
                    source_role ar);
               TError
             | _ ->
               TTuple [payload_ty; TLin (Ast.Linear, TChan (ref cont))])
          | SError -> TError
          | other ->
            report_session_state env ~span:sp ~op:"MPST.recv" ~doing:"receive" other;
            TError)
       | TError -> TError
       | _ ->
         Err.error ~code:Err.Code.session_state_mismatch env.errors ~span:sp
           (Printf.sprintf
              "MPST.recv: expected a multi-party channel endpoint but got `%s`."
              (pp_ty ch_ty));
         TError)

    | Ast.EApp (Ast.EVar { txt = "MPST.close"; _ }, [ch_expr], sp) ->
      (* MPST.close(ch) — ch must be at SEnd. *)
      let ch_ty = repr (infer_expr env ch_expr) in
      let inner_chan_ty = match ch_ty with
        | TLin (_, t) -> repr t
        | t -> t
      in
      (match inner_chan_ty with
       | TChan r ->
         (match unfold_srec !r with
          | SEnd -> t_unit
          | SError -> TError
          | other ->
            Err.error ~code:Err.Code.session_state_mismatch env.errors ~span:sp
              (Printf.sprintf
                 "MPST.close: channel is at `%s` but the session must be complete \
                  (End) before closing."
                 (pp_session_ty other));
            TError)
       | TError -> TError
       | _ ->
         Err.error ~code:Err.Code.session_state_mismatch env.errors ~span:sp
           (Printf.sprintf
              "MPST.close: expected a multi-party channel endpoint but got `%s`."
              (pp_ty ch_ty));
         TError)

    (* Any other `MPST.*` / `Chan.*` spelling reaching this point either (a) is
       one of the six real `Chan.*` ops called with the wrong shape (the
       arity-specific arms above only match the CORRECT arg count, so falling
       through to here with one of these six exact names, still bound to the
       compiler's OWN untouched placeholder, means the call is malformed) or
       (b) does not resolve as an ordinary bound name at all (a misspelling,
       an unimplemented `MPST.choose`/`MPST.offer`, etc). Both are treated as
       a session-op diagnostic rather than a library-lookup failure — falling
       through to the generic qualified-name path would otherwise produce a
       misleading "Unknown module `MPST`".

       The distinction between "still the compiler's placeholder" and "a user
       module shadowed this name" is made STRUCTURALLY, not by a hand-kept
       name list: `builtin_bindings` (the table a few hundred lines above
       that seeds `Chan.new`/`send`/`recv`/`close`/`choose`/`offer` into
       `base_env` as generic curried placeholders — see the comment there,
       "these entries just put the names in scope; the real typing is done in
       the Chan.* EApp branches") is evaluated exactly once at program
       startup, so each entry's `scheme` is a single fixed heap object. A
       fresh top-level `env` starts with that EXACT object bound under each
       name (`bind_vars` calls `StrMap.add`, which stores the value, not a
       copy). If a user later writes `mod Chan do fn recv(a, b) do ... end
       end`, module-export folding REBINDS "Chan.recv" in `env.vars` to a
       brand-new scheme built while typechecking that function — a different
       heap object. So `sch == placeholder_sch` (physical equality) is true
       iff the name was never shadowed: exactly the "still a bare, unshadowed
       compiler builtin, and we already fell through its arity-specific arm"
       case this branch needs to catch, with no risk of a false positive on a
       real user binding and no separate list to keep in sync with the table.
       MPST has no placeholder table entries at all, so `MPST.*` names always
       take the `None`-from-`lookup_var` branch below (mirroring the two
       resolution steps the ordinary `EVar` fallthrough, above, tries first)
       — a genuinely-defined `MPST.helper` (a user module actually named
       `MPST`) is left alone and reaches that path unharmed; only names that
       would ALSO fail there get the session-op message. *)
    | Ast.EApp (Ast.EVar ({ txt = op; _ } as n), _, sp)
      when ((String.length op > 5 && String.sub op 0 5 = "MPST.")
         || (String.length op > 5 && String.sub op 0 5 = "Chan."))
        && (match lookup_var op env with
            | None -> (match resolve_qualified_var op env with (_, Some _) -> false | (_, None) -> true)
            | Some sch ->
              (match List.assoc_opt op builtin_bindings with
               | Some placeholder_sch -> sch == placeholder_sch
               | None -> false)) ->
      Err.error ~code:Err.Code.unknown_session_op env.errors ~span:sp
        (Printf.sprintf
           "`%s` is not a session-channel operation I know, or it was called \
            with the wrong number of arguments.\n\
            Binary channels: Chan.new/send/recv/close/choose/offer. \
            Multi-party: MPST.new/send/recv/close — multi-party `choose`/`offer` \
            are not implemented yet."
           n.txt);
      TError

    (* mint_cap (Part 2): the GATED proof-cap mint.  The gate — target must be a proof cap whose
       declaring module is the enclosing module, and the enclosing fn must be
       public — is enforced by the post-checking sweep because
       the result var is not pinned until the surrounding unification runs.  We
       capture the enclosing fn/module CONTEXT here (env.cur_fn_public,
       env.current_module — lambdas inherit the enclosing fn's public-ness) since
       that context is unavailable at sweep time. *)
    | Ast.EApp (Ast.EVar { txt = "mint_cap"; _ } as fv, ([] | [ _ ] as args), sp) ->
      let f_ty = infer_expr env fv in
      let rty =
        match args with
        | [ arg ] ->
          (* The old form, [mint_cap(root)]: the root [Cap(IO)] it took was
             retired in ocap phase 7b.  The argument granted nothing (caps are
             erased), so the fix only drops it. *)
          Err.error_with_fix ~code:Err.Code.mint_cap_invalid env.errors ~span:sp
            ~fix:(Err.FReplace { span = sp; text = "mint_cap()" })
            (render_parts [
              MPCode "mint_cap"; MPText " takes no argument: the root capability it took was retired. ";
              MPText "Write "; MPCode "mint_cap()"; MPText "." ]);
          ignore arg;
          (match f_ty with
           | TArrow (_, r) -> r
           | _ -> infer_app env sp f_ty [] 0)
        | _ -> infer_app env sp f_ty [] 0
      in
      (* Value restriction: a mint_cap application is
         expansive and must not let-generalize, so the gate sweep sees the
         concrete pinned cap rather than an unbound quantified var. *)
      demote_to_monomorphic rty;
      env.mint_cap_sites :=
        (sp, rty, env.cur_fn_public, env.current_module) :: !(env.mint_cap_sites);
      rty

    (* cap_impl (dictionaries): attach a runtime dictionary to a capability.
       Supplying a dictionary IS forging the capability's BEHAVIOUR, so the gate
       is [mint_cap]'s gate and it is enforced by the same kind of post-checking
       sweep, for the same reason: the result cap is pinned by LATER
       unification (usually the enclosing fn's return annotation), so neither
       the gate nor the dictionary's declared type can be decided here.  We
       capture the enclosing fn/module context now because it is unavailable at
       sweep time. *)
    | Ast.EApp (Ast.EVar { txt = "cap_impl"; _ } as fv, [cap_arg; dict_arg], sp) ->
      let f_ty = infer_expr env fv in
      let rty = infer_app env sp f_ty [cap_arg; dict_arg] 0 in
      (* The dictionary argument's own type, read back solved at sweep time.
         Inferring it here (rather than re-walking at sweep time) is what lets
         the sweep compare it against the capability's declared `with` type. *)
      let dict_ty = infer_expr env dict_arg in
      (* Same value restriction as mint_cap: a cap_impl application is
         expansive and must not let-generalize, or the sweep would see an
         unbound quantified var instead of the concrete pinned capability —
         which is the polymorphic-supplier forge vector. *)
      demote_to_monomorphic rty;
      env.cap_impl_sites :=
        (sp, rty, dict_ty, env.cur_fn_public, env.current_module)
        :: !(env.cap_impl_sites);
      rty

    (* cap_dict: read a capability's dictionary back as an [Option].  Unlike
       cap_impl this resolves AT THE SITE, because the result type is PRODUCED
       (from the capability's declared `with` type) rather than checked, and a
       deferred sweep cannot produce a type that the surrounding expression has
       already been checked against.  In practice the argument is an annotated
       parameter, so its type is known; when it is not, say so rather than
       silently yielding an unconstrained [Option(a)]. *)
    (* cap_ops_empty: the all-None base of an IO capability's dictionary, for
       the retired [with_cap] mocks.  Ocap phase 7 replaced those with [mock]
       blocks, whose handler literal names only the fields it overrides. *)
    | Ast.EApp (Ast.EVar { txt = "cap_ops_empty"; _ }, [cap_arg], sp) ->
      ignore (infer_expr env cap_arg);
      Err.error ~code:Err.Code.cap_dict_misuse env.errors ~span:sp
        (render_parts [
          MPCode "cap_ops_empty"; MPText " was retired with ";
          MPCode "with_cap"; MPText ".";
          MPBreak;
          MPText "hint: in a test, mock an IO capability with a block whose handler \
                  names only the operations it takes over: ";
          MPCode "mock IO.Console with { print_line: Some(f) } do ... end";
          MPText "." ]);
      TError

    | Ast.EApp (Ast.EVar { txt = "cap_dict"; _ }, [cap_arg], sp) ->
      env.cap_dict_sites := sp :: !(env.cap_dict_sites);
      let arg_ty = infer_expr env cap_arg in
      let reject parts = Err.error ~code:Err.Code.cap_dict_misuse env.errors ~span:sp (render_parts parts); TError in
      (match repr arg_ty with
       | TError -> TError
       | TCon ("Cap", [inner]) ->
         (match repr inner with
          | TCon (p, []) ->
            (match Cap_dict_resolve.dict_ty_of_cap env p with
             | Some dict -> TCon ("Option", [dict])
             | None ->
               reject [
                 MPCode ("Cap(" ^ p ^ ")");
                 MPText " declares no runtime dictionary, so there is nothing for ";
                 MPCode "cap_dict"; MPText " to read.";
                 MPBreak;
                 MPText "hint: declare one on the capability — ";
                 MPCode ("proof cap " ^ cap_bare_name p ^ " with SomeRecordType");
                 MPText " — where the record type is declared in the same module." ])
          | _ ->
            reject [
              MPCode "cap_dict";
              MPText " needs to know which capability it is reading here, but the \
                      argument's type is still undetermined at this point.";
              MPBreak;
              MPText "hint: annotate the capability (e.g. ";
              MPCode "c : Cap(Mod.Name)"; MPText ")." ])
       | _ ->
         reject [
           MPCode "cap_dict"; MPText " expects a capability, but got ";
           MPCode (pp_ty arg_ty); MPText "." ])

    (* Capability unforgeability (R3): record the three unconstrained JSON
       builtins for the post-checking sweep.  [f_ty] is the FRESHLY
       INSTANTIATED [a -> b]; [infer_app] unifies [a] with the argument and
       [b] with the result in place, so the arrow recorded here reads back
       solved at sweep time.  No [demote_to_monomorphic] here — see
       [check_json_cap_sites] for why an unsolved var is handled by the sweep
       rather than forced at the call site. *)
    (* `Node.send(peer, to, msg)`: an ordinary stdlib function, typed and
       applied exactly as written -- plus the site is RECORDED, so the
       end-of-module sweep ([Typecheck_caps.check_node_send_sites]) can demand
       a `derive Json` codec for `msg`'s solved type and mint the wire type
       tag from it.  The arrow is demoted for the same reason [from_json]'s is
       just below: the recorded node must be the one the later pin flows into.
       Only the exact qualified spelling at full arity is a typed send;
       a partial application or an alias is an ordinary call of a function
       whose body refuses to run (see stdlib/node.march).
       `Node.enqueue(q, to, msg, policy)` is the same contract through a
       NodeQueue: its message is the third argument too.  `Node.accepts(d,
       fn (_ : T) -> ())` is the receiver's half (generated by `@[remote]`,
       Desugar_remote): the tag is minted from the witness's parameter type. *)
    | Ast.EApp ((Ast.EVar { txt = ("Node.send" | "Node.enqueue" | "Node.accepts" | "Node.accepts_tag"
                                 | "Node.schema_matches" | "Node.schema_of") as callee; _ }) as fv, args, sp)
      when March_ast.Json_dispatch.tagged_callee callee (List.length args) <> None ->
      let f_ty = infer_expr env fv in
      let rty = infer_app env sp f_ty args 0 in
      demote_to_monomorphic f_ty;
      env.node_send_sites := (sp, callee, f_ty) :: !(env.node_send_sites);
      rty

    (* A `~dl"..."` rule literal (desugared to `Datalog.of_string_exn("...")`): checked
       here, against the relations in scope, before it is ever run. *)
    | Ast.EApp ((Ast.EVar { txt = "Datalog.of_string_exn"; _ }) as fv,
                [(Ast.ELit (Ast.LitString text, lit_sp)) as arg], sp) ->
      check_dl_literal env ~app_span:sp ~lit_span:lit_sp text;
      infer_app env sp (infer_expr env fv) [arg] 0

    | Ast.EApp ((Ast.EVar { txt = ("to_json" | "from_json" | "from_json_events"); _ }) as fv,
                [arg], sp) ->
      let jname = (match fv with Ast.EVar n -> n.txt | _ -> assert false) in
      let f_ty = infer_expr env fv in
      let rty = infer_app env sp f_ty [arg] 0 in
      (* Value restriction, for exactly the reason spelled out at
         [demote_to_monomorphic]: without it, [let x = from_json(s)]
         generalizes [x] to [∀b. b], every use instantiates a FRESH var pinned
         to that use's type, and the single node recorded here stays an
         unbound quantified var forever.  The sweep then reads [TVar], reports
         nothing, and the forge is reopened in precisely the let-flow position
         reject/t143 exercises.
         Consequence, and it is a real one: a single [from_json] application
         can no longer be used at two DIFFERENT result types. Decoding one
         string as two unrelated types is already meaningless at run time —
         [from_json] dispatches on a single determinable target type — so this
         costs nothing that worked. *)
      demote_to_monomorphic f_ty;
      env.json_cap_sites := (sp, f_ty, jname) :: !(env.json_cap_sites);
      rty

    (* Value restriction for [record_get], for the same reason as [from_json]
       above and for one more that is specific to it: the RUNTIME
       REPRESENTATION of the result is chosen once, at this call site.
       [march_record_get] takes an [expected_kind] that codegen derives from
       the result's static type — [Option(Float)] asks for a BOXED [Some] cell
       (kind 'f'), an unresolved [Option('_)] asks for the erased NICHE
       encoding (kind 'g', payload verbatim).  A [record_get] APPLICATION is
       expansive, so if [let d = record_get(r, "z")] generalizes [d] to
       [∀b. Option(b)], every USE instantiates a fresh [b] and the binding's
       own type — the one codegen reads — stays unbound forever.  The call site
       then emits kind 'g' while [d == Some(0.5)] builds a boxed
       [Option(Float)] on the other side, and the two encodings compare
       unequal: [d == Some(0.5)] answered [false] compiled and [true]
       interpreted.
       Demoting the payload var to level 0 lets the use site's type flow back
       to the binding, so the call site emits the kind the consumer decodes.
       Consequence, and it is a real one: a single [record_get] application can
       no longer be used at two DIFFERENT payload types.  That was never
       meaningful — one stored field has one representation, and reading it as
       both [Option(Float)] and [Option(String)] type-checked only because the
       erasure hid the contradiction. *)
    | Ast.EApp (Ast.EVar { txt = "record_get"; _ } as fv, ([_; _] as args), sp) ->
      let f_ty = infer_expr env fv in
      let rty = infer_app env sp f_ty args 0 in
      demote_to_monomorphic rty;
      rty

    (* [record_put]'s scheme gives the result the type of the record it was
       given, which is wrong when the call adds a field or changes one's type:
       compiled code would then read the result by the old layout.  A literal
       key says which field it is, so the result's type is known here. *)
    | Ast.EApp (Ast.EVar { txt = "record_put"; _ } as fv,
                ([_; Ast.ELit (Ast.LitString key, _); value] as args), sp)
      when lookup_var "record_put" env
           = List.assoc_opt "record_put" builtin_bindings ->
      let rec_ty = infer_app env sp (infer_expr env fv) args 0 in
      let value_ty = Hashtbl.find_opt env.type_map (span_of_expr value) in
      (match value_ty, expand_record env (strip_lin rec_ty) with
       | Some value_ty, Some (TRecord flds) ->
         (match List.assoc_opt key flds with
          | Some fty when type_diffs env value_ty fty = [] ->
            unify env ~span:sp fty value_ty;
            rec_ty
          | _ ->
            TRecord (List.sort (fun (a, _) (b, _) -> String.compare a b)
                       ((key, value_ty) :: List.remove_assoc key flds)))
       | Some value_ty, None when unknown_record_var rec_ty <> None ->
         (* Not the variable of the record it was given: that one may be known
            to hold this field at another type, or turn out not to hold it. *)
         let result = fresh_var env.level in
         need_field env ~span:sp result key value_ty;
         result
       | _ -> rec_ty)

    (* Variadic builtins.  The generic path below cannot type these: a builtin's
       type comes from its name via [instantiate], with no view of the argument
       list, so the arity is fixed before the call is in scope.  Here it is in
       scope.  See [Builtins.variadic_builtins] for the table and why the
       mechanism stops at the typechecker -- the application is typed at its
       ACTUAL arity, so every pass downstream sees an ordinary n-argument
       builtin call and needs no variadic notion of its own.

       Guarded on the name being unshadowed: a user function called
       `string_concat_n` must keep its own type. *)
    | Ast.EApp (Ast.EVar ({ txt = bname; _ } as bn), args, sp)
      when (match variadic_builtin bname with
            | None -> false
            | Some _ ->
              (* Unshadowed check.  The builtin lives in [env.vars] like any
                 other binding, so presence proves nothing; a user function of
                 the same name would simply have replaced it.  Compare the
                 scheme in scope against the one this table registered — both
                 are ground [Mono] types, so structural equality is exact. *)
              (match lookup_var bname env, List.assoc_opt bname builtin_bindings with
               | Some in_scope, Some registered -> in_scope = registered
               | _ -> false)) ->
      let (arg_ty, ret_ty, min_arity) =
        match variadic_builtin bname with
        | Some t -> t
        | None -> assert false (* guarded above *)
      in
      Hashtbl.replace env.type_map bn.Ast.span ret_ty;
      if List.length args < min_arity then begin
        Err.error ~code:Err.Code.builtin_arity env.errors ~span:sp
          (Printf.sprintf
             "`%s` needs at least %d arguments, but I see %d here."
             bname min_arity (List.length args));
        TError
      end else begin
        List.iteri (fun i a ->
          ignore (check_expr env a arg_ty ~reason:(Some (RFnArg (sp, i))))) args;
        ret_ty
      end

    | Ast.EApp (f, args, sp) ->
      (* Default-arg call resolution.  [expand_defaults_decl] emits a default-arg
         fn as mangled `foo$R`..`foo$N` decls (one per supplied arity) with NO
         bare `foo` decl; the interpreter (VMultiarity) and TIR
         (_default_dispatch) reconstruct the base-name dispatch downstream, but
         the typechecker runs BETWEEN desugar and both consumers and binds only
         the mangled names — so a source-level call `foo(args)` to a default-arg
         fn otherwise fails with "I cannot find `foo`".  Redirect a call of an
         UNBOUND bare/qualified name to its `name$<n_args>` arity variant when
         that variant is in scope (the codegen/eval paths lower the ORIGINAL
         `foo(args)` independently, so this rewrite is typing-only). *)
      let f =
        match f with
        | Ast.EVar name when lookup_var name.txt env = None ->
          let mangled = Printf.sprintf "%s$%d" name.txt (List.length args) in
          (match lookup_var mangled env with
           | Some _ -> Ast.EVar { name with txt = mangled }
           | None -> f)
        | _ -> f
      in
      (* X8 tier 2: what the call must produce, and the diagnostics before
         the callee is inferred, so an unknown callee's report can be found
         and given the functions that fit the call. *)
      let call_need = suggest_type_at sp in
      let mark_callee = env.errors.Err.diagnostics in
      let f_ty = infer_expr env f in
      (match f with
       | Ast.EVar name -> note_early_args ~callee:name.span (List.map span_of_expr args)
       | _ -> ());
      (match f, args with
       | Ast.EField (_, _, fsp), _ :: _ ->
         (match Hashtbl.find_opt field_access_keys fsp with
          | Some k -> Hashtbl.add field_call_arities k (List.length args)
          | None -> ())
       | _ -> ());
      (* An empty-parens call `f()` of a LOCAL value whose type is not yet
         known — typically an unannotated parameter, `fn apply(f) do f() end`
         — makes it a thunk `Unit -> r`.  A zero-parameter lambda infers to
         `Unit -> T` (see the [Ast.ELam] arm), so leaving the variable free
         would type `apply` as `a -> a` and `apply(fn -> 7)` as the thunk
         rather than `7`.  Named fns are excluded ([fn_arities], qualified
         names): a zero-arg `fn` is typed as its bare return type, and its
         own forward/self-reference placeholder is an unbound var that must
         stay free to meet that type. *)
      (match f, args, repr f_ty with
       | Ast.EVar name, [], TVar _
         when not (String.contains name.txt '.')
           && not (StrMap.mem name.txt env.fn_arities)
           && (match lookup_var name.txt env with
               | Some (Mono _) -> true | _ -> false) ->
         unify env ~span:sp f_ty (TArrow (t_unit, fresh_var env.level))
       | _ -> ());
      (* Reject wrong-arity calls of known (module-defined) functions.  March
         has no partial application: under-application panics at runtime (and
         the compiler miscompiles it into a body call with a garbage arg), and
         curried-style over-application of a function-returning function also
         panics.  infer_app, being curried, silently accepts these.  We only
         flag a direct call of a name in [fn_arities] whose actual callee type
         is at least as deep as its declared arity — so a local binding that
         shadows the name (different shape) is never falsely rejected. *)
      let rec count_arrows t =
        match repr t with TArrow (_, r) -> 1 + count_arrows r | _ -> 0 in
      let arity_error =
        match f with
        | Ast.EVar name ->
          (match StrMap.find_opt name.txt env.fn_arities with
           | Some (arity, def_span) ->
             let n_args = List.length args in
             if n_args <> arity && count_arrows f_ty >= arity then Some (name, arity, n_args, Some def_span)
             else None
           | None when String.contains name.txt '.'
                    && StrMap.mem name.txt env.qual_fn_arities ->
             (* A qualified call (`List.map([1, 2])`) of a function another
                module exports: the same rule.  Under-application used to
                typecheck, then panic interpreted and SIGSEGV compiled (and
                kill the REPL). *)
             let (arity, def_span) = StrMap.find name.txt env.qual_fn_arities in
             let n_args = List.length args in
             (* Point at the definition only when it is in the caller's file:
                the renderer reads the related span's lines from the primary
                span's source, so a stdlib definition printed a blank line of
                the user's file. *)
             let related =
               if def_span.Ast.file = name.span.Ast.file then Some def_span else None in
             if n_args <> arity && count_arrows f_ty >= arity then Some (name, arity, n_args, related)
             else None
           | None when (match own_module_fn env name.txt with
               | Some bare -> StrMap.mem bare env.fn_arities | None -> false) ->
             (* A bare call of a sibling fn inside a NESTED module: desugar's
                [qualify_level] rewrote `pv(s, 1)` to `B.pv(s, 1)` (its prefix
                is this module's [cap_qual_prefix]).  That key is in neither
                table: [fn_arities] is keyed bare, and [qual_fn_arities] only
                gets this module's fns at its export step, after its body is
                checked (a `pfn`, never).  So an under-application here was
                typed as a partial application and accepted, or failed later
                with a confusing arrow-type mismatch.  Report it under the
                name the user wrote. *)
             let bare = Option.get (own_module_fn env name.txt) in
             let (arity, def_span) = StrMap.find bare env.fn_arities in
             let n_args = List.length args in
             if n_args <> arity && count_arrows f_ty >= arity then
               Some ({ name with txt = bare }, arity, n_args, Some def_span)
             else None
           | None ->
             (* The same rule for a BUILTIN, under-application only: its scheme
                is a curried arrow chain, so `monitor(p)` (two parameters)
                used to typecheck as a `Pid(a) -> Int` value -- a partial
                application the language does not have, which `let _ =`
                then discarded silently, so the monitor was never set.  A
                local `let` of the same name is not a builtin (plain_let_names). *)
             if StringSet.mem name.txt env.plain_let_names then None
             else
               (match List.assoc_opt name.txt builtin_bindings with
                | Some scheme ->
                  let sch_ty = match scheme with Mono t -> t | Poly (_, _, t) -> t in
                  let arity = count_arrows sch_ty in
                  let n_args = List.length args in
                  (* Some arguments, fewer than the parameters.  A zero-argument
                     call is never flagged: a nullary builtin is typed as
                     `() -> T` and called `f()`, which infer_app's base case
                     accepts by design (see [noncallable_error] below). *)
                  if n_args >= 1 && n_args < arity && count_arrows f_ty >= arity then Some (name, arity, n_args, None)
                  else None
                | None -> None))
        | _ -> None
      in
      (* Reject a zero-arg call of a plain, non-function VALUE — e.g.
         `root_cap()`, or `let x = 5; x()`, or `let zf = answer; zf()`
         aliasing a genuine zero-arg fn.  infer_app's `| [], t -> t` base
         case exists so a zero-param user `fn` (whose type collapses to its
         bare return type — see the [pmap_threshold] comment) can still be
         invoked as `f()`; without this check it also silently accepts
         calling any non-function value with `()`, since a plain value and a
         "disguised" zero-arg function are indistinguishable by type alone
         once no arguments remain to unify against.

         The case: a name in [env.plain_let_names] — i.e. one
            most recently bound by a simple `let name = expr` (see the
            [Ast.ELet] case of [infer_block]) — whose resolved type is a
            *concrete* non-arrow (excluding [TVar], which means "not yet
            known" — e.g. mid-inference of a self-recursive call — and
            [TError], already reported elsewhere).  Deliberately does NOT
            use "not in [env.fn_arities]" as the discriminator: that field
            is cleared by [bind_var] on ANY rebinding of the same name
            (correct for its own arity-check purpose — see its comment —
            but a bulk `import Mod` rebinds every imported name via
            [bind_var] too), so at multi-file program scale one importing
            module's `import Shared` would wipe [fn_arities]'s "helper" entry
            for every OTHER module checked afterward in the same threaded
            env, and a plain, unaliased `helper()` call would be misflagged.
            [plain_let_names] avoids that: it is only ever ADDED to at one
            site, so it can't be emptied by an unrelated binding elsewhere. *)
      let noncallable_error =
        match f, args with
        | Ast.EVar name, [] when StringSet.mem name.txt env.plain_let_names ->
          (match repr f_ty with
           | TArrow _ | TVar _ | TError -> None
           | _ -> Some name)
        | _ -> None
      in
      (* The same rule for a let-bound lambda literal ([lambda_arities]):
         `let cb = fn _ -> 42` then `cb()` panics at runtime and today
         typechecks as the lambda itself (an empty-parens call of a known
         arrow applies nothing). A zero-parameter lambda is left alone:
         `fn -> e` has the surface type `Unit -> T`, which `g(())` may
         legitimately apply. *)
      let lambda_arity_error =
        match f with
        | Ast.EVar name when not (String.contains name.txt '.') ->
          (match StrMap.find_opt name.txt env.lambda_arities with
           | Some (arity, lam_sp, wildcard)
             when arity >= 1 && List.length args <> arity
                  && count_arrows f_ty >= arity ->
             Some (name, arity, List.length args, lam_sp, wildcard)
           | _ -> None)
        | _ -> None
      in
      (* The same rule for an alias of a known function ([fn_aliases]):
         `let h = add` then `h(1)` called the two-parameter `add` with one
         argument. *)
      let alias_arity_error =
        match f, lambda_arity_error with
        | Ast.EVar name, None when not (String.contains name.txt '.') ->
          (match StrMap.find_opt name.txt env.fn_aliases with
           | Some (arity, orig)
             when arity >= 1 && List.length args <> arity
                  && count_arrows f_ty >= arity ->
             Some (name, arity, List.length args, orig)
           | _ -> None)
        | _ -> None
      in
      (match arity_error, noncallable_error, lambda_arity_error with
       | None, None, None when alias_arity_error <> None ->
         let (name, arity, n_args, orig) = Option.get alias_arity_error in
         List.iter (fun a -> ignore (infer_expr env a)) args;
         let plural n = if n = 1 then "" else "s" in
         Err.report env.errors
           { Err.severity = Err.Error; span = sp;
             message = Printf.sprintf
               "`%s` is bound to `%s`, which takes %d argument%s, but is called \
                with %d argument%s.\n\
                March has no partial application — a call must supply all arguments."
               name.txt orig arity (plural arity) n_args (plural n_args);
             labels = (match StrMap.find_opt name.txt env.binder_spans with
                 | Some b -> [{ Err.lbl_span = b;
                                Err.lbl_message = Printf.sprintf "bound to `%s` here" orig }]
                 | None -> []);
             notes = [];
             code = Err.Code.arity_mismatch; fix = None };
         (* Under-application is the curried reading (`let g = h(1)` then
            `g(2)`): its result has no type to give, so do not cascade one. *)
         if n_args < arity then TError
         else
           let rec peel n t =
             if n <= 0 then t
             else match repr t with TArrow (_, r) -> peel (n - 1) r | other -> other in
           peel arity f_ty
       | None, None, Some (name, arity, n_args, lam_sp, wildcard) ->
         List.iter (fun a -> ignore (infer_expr env a)) args;
         let plural n = if n = 1 then "" else "s" in
         let fix_here = n_args = 0 && wildcard <> None in
         Err.report env.errors
           { Err.severity = Err.Error; span = sp;
             message = Printf.sprintf
               "`%s` is a lambda with %d parameter%s, but is called with %d argument%s.\n\
                March has no partial application — a call must supply all arguments."
               name.txt arity (plural arity) n_args (plural n_args);
             labels = [{ Err.lbl_span = lam_sp;
                         Err.lbl_message = Printf.sprintf "bound here with %d parameter%s"
                             arity (plural arity) }];
             notes = (if fix_here then
                        [ "`fn _ -> …` takes one argument and ignores it; a \
                           zero-argument lambda is written `fn -> …`." ]
                      else []);
             code = Err.Code.arity_mismatch;
             fix = (match wildcard with
                    | Some w when fix_here -> Some (Err.fix (Err.FReplace { span = w; text = "fn" }))
                    | _ -> None) };
         let rec peel n t =
           if n <= 0 then t
           else match repr t with TArrow (_, r) -> peel (n - 1) r | other -> other in
         peel arity f_ty
       | Some (name, arity, n_args, _), _, _
         when n_args >= 2 && n_args < arity
              && (match March_ast.Protocol_states.find_call name.txt with
                  | Some i -> List.length i.ps_branches = arity - 2
                  | None -> false) ->
         (* An offer with a branch callback left out (§F3): name the branches
            the protocol's choice has and the ones this call is missing. *)
         let i = Option.get (March_ast.Protocol_states.find_call name.txt) in
         List.iter (fun a -> ignore (infer_expr env a)) args;
         let given = n_args - 2 in
         let missing = List.filteri (fun k _ -> k >= given) i.ps_branches in
         let ticks ls = match List.rev_map (fun (l, _) -> "`" ^ l ^ "`") ls with
           | [] -> "" | [ l ] -> l
           | last :: rest -> String.concat ", " (List.rev rest) ^ " and " ^ last in
         let close_call = match String.rindex_opt i.ps_call '.' with
           | Some k -> String.sub i.ps_call 0 k ^ ".close" | None -> "close" in
         (* A missing branch after which the conversation ends has a body that
            always fits: close it.  Any other needs the user's own code. *)
         let fix = match args with
           | Ast.EVar s :: _ :: _ when List.for_all snd missing ->
             let last = span_of_expr (List.nth args (n_args - 1)) in
             let text = String.concat "" (List.map (fun _ ->
                 Printf.sprintf ", fn (_v, st) -> %s(%s, st)" close_call s.txt) missing) in
             Some (Err.FReplace { span = { last with start_line = last.end_line;
                                                     start_col = last.end_col };
                                  text })
           | _ -> None in
         Err.report env.errors
           { Err.severity = Err.Error; span = sp;
             message = Printf.sprintf
                 "`%s` takes one callback for each branch `%s` can choose in protocol `%s` (%s), \
                  but this call leaves out %s."
                 name.txt (match String.index_opt i.ps_doing '`' with
                     | Some a -> (match String.index_from_opt i.ps_doing (a + 1) '`' with
                         | Some b -> String.sub i.ps_doing (a + 1) (b - a - 1)
                         | None -> "the other side")
                     | None -> "the other side")
                 i.ps_proto (ticks i.ps_branches) (ticks missing);
             labels = (match i.ps_span with
                 | Some csp -> [ { Err.lbl_span = csp;
                                   Err.lbl_message = "the choice is declared here" } ]
                 | None -> []);
             notes = (if fix <> None then
                        [ Printf.sprintf "After %s the conversation ends, so the fix closes it; \
                                          put any other work for that branch before the `close`."
                            (ticks missing) ]
                      else
                        [ Printf.sprintf "Add a callback `fn (value, next_state) -> ...` for %s, \
                                          in the order the protocol lists the branches."
                            (ticks missing) ]);
             code = Err.Code.session_offer_nonexhaustive; fix = Err.fix_opt fix };
         TError
       | Some (name, arity, n_args, def_span), _, _ ->
         List.iter (fun a -> ignore (infer_expr env a)) args;
         Err.report env.errors
           { Err.severity = Err.Error; span = sp;
             message = Printf.sprintf
               "Function `%s` expects %d argument%s, but got %d.\n\
                March has no partial application — a call must supply all arguments."
               name.txt arity (if arity = 1 then "" else "s") n_args;
             labels =
               (match def_span with
                | Some def_span ->
                  [{ Err.lbl_span = def_span;
                     Err.lbl_message = Printf.sprintf "defined here with %d parameter%s"
                       arity (if arity = 1 then "" else "s") }]
                | None -> []);
             notes = (if def_span = None then
                        [ Printf.sprintf "`%s` %s %d argument%s." name.txt
                            (if StrMap.mem name.txt env.qual_fn_arities then "takes"
                             else "is a builtin taking")
                            arity (if arity = 1 then "" else "s") ]
                      else []);
             code = Err.Code.arity_mismatch; fix = None };
         (* Return the declared return type so downstream inference stays sane. *)
         let rec peel n t =
           if n <= 0 then t
           else match repr t with TArrow (_, r) -> peel (n - 1) r | other -> other in
         peel arity f_ty
       | None, Some name, _ ->
         Err.error ~code:Err.Code.not_a_function env.errors ~span:sp
           (Printf.sprintf
              "`%s` is not a function — it has type `%s`.\n\
               Remove the `()` and use `%s` directly."
              name.txt (pp_ty (repr f_ty)) name.txt);
         TError
       | None, None, _
         when (match f with
             | Ast.EVar name -> unknown_callee_diag env name mark_callee <> None
             | _ -> false) ->
         (* An unknown callee whose spelling matched nothing (X8 tier 2):
            infer the arguments as the [TError] callee would, then name the
            functions in scope that take them. *)
         check_callback_arities env f args;
         let name = match f with Ast.EVar n -> n | _ -> assert false in
         let d = Option.get (unknown_callee_diag env name mark_callee) in
         let arg_tys = List.map (fun a -> infer_expr env a) args in
         let qual, member = match split_qualified name.txt with
           | Some (q, m) -> Some q, m
           | None -> None, name.txt in
         let fits = Typecheck_suggest.search_by_call env ~qual ~name:member
             ~arg_tys ~ret:call_need in
         (match Typecheck_suggest.call_fits_note ~qual fits with
          | Some note ->
            env.errors.Err.diagnostics <- List.map (fun (x : Err.diagnostic) ->
                if x == d then { x with Err.notes = x.Err.notes @ [ note ] } else x)
                env.errors.Err.diagnostics
          | None -> ());
         TError
       | None, None, _ ->
         check_callback_arities env f args;
         (* A generated protocol step's payload (§F3): a mismatch there names
            the step and points at it, not at the call. *)
         let payload = match f with
           | Ast.EVar name ->
             (match March_ast.Protocol_states.find_call name.txt with
              | Some i when i.ps_branches = [] ->
                let at = Option.value i.ps_span ~default:sp in
                Some (fun idx -> if idx <> 2 then None else
                       Some (RBecause (RFnArg (at, 2),
                                   Printf.sprintf "This is the step's payload: protocol `%s` says `%s` must %s here."
                                     i.ps_proto i.ps_role i.ps_doing)))
              | _ when List.mem name.txt binary_operators && List.length args = 2 ->
                Some (operand_reason env name.txt f_ty args)
              | _ -> Some (call_arg_payload env name.txt args sp))
           | _ -> None in
         let mark_args = env.errors.Err.diagnostics in
         let cap_op = match f, args with
           | Ast.EVar name, [ _; right ] ->
             List.mem name.txt cap_operand_operators
             (* `==`/`!=` compare Results on purpose (`println(x) == Ok(())`);
                against a plain literal (`Env.get(k, "") == "1"`) it is the
                value that was meant. *)
             || ((name.txt = "==" || name.txt = "!=") && plain_literal right)
           | _ -> false in
         let res = infer_app ?payload ~cap_op env sp f_ty args 0 in
         (match f with
          | Ast.EVar name ->
            suggest_argument_order env name args mark_args;
            migrate_call_failure_compare env ~mark:mark_args name.txt args;
            record_untyped_form_call env name args
          | _ -> ());
         res)

    (* ── Scope expressions (ocap phase 5, decision 3) ─────────────────
       A constructor written with a capability path is a scope: `Scope`
       when every argument is literal (validated now, with the `needs`
       validator), `Result(Scope, ScopeError)` when a string is computed
       (validated when the value is built). *)
    | Ast.ECon (name, _, sp) when March_caps.Scope_expr.is_cap_path name.Ast.txt ->
      let t_scope = TCon ("Scope", []) in
      let unknown () =
        match March_caps.Cap_lattice.suggest_cap name.Ast.txt with
        | Some known ->
          Err.error ~code:Err.Code.unknown_capability env.errors ~span:name.Ast.span
            (Printf.sprintf
               "`%s` is not a known capability.\n\
                help: did you mean `%s`?" name.Ast.txt known);
          true
        | None -> false
      in
      (match March_caps.Scope_expr.classify e with
       | March_caps.Scope_expr.Literal entries ->
         if not (unknown ()) then Typecheck_caps.validate_cap_scopes env.errors ~sp entries;
         t_scope
       | March_caps.Scope_expr.Computed { strings; _ } ->
         ignore (unknown ());
         List.iter
           (fun s ->
              check_expr env s t_string
                ~reason:(Some (RBuiltin "A scope's string arguments must be Strings.")))
           strings;
         t_result t_scope (TCon ("ScopeError", []))
       | March_caps.Scope_expr.Not_scope ->
         Err.error ~code:Err.Code.invalid_cap_scope env.errors ~span:sp
           (Printf.sprintf
              "`%s(...)` is not a scope expression: its strings come first, then \
               its options, and an option is written literally.\n\
               hint: write the options as in a `needs` line, e.g. \
               `IO.NetConnect(host, methods(get), prefix(\"/v1/\"), no_redirects)`."
              name.Ast.txt);
         TError)

    (* ── Constructor application ──────────────────────────────────── *)
    | Ast.ECon (name, args, sp) ->
      (let ci_opt = match lookup_ctor_same_module name.txt env with
         | Some _ as r -> r
         | None ->
         match lookup_ctor name.txt env with
         | Some _ as r -> r
         | None ->
           (* Try qualified module resolution: "Mod.Ctor" *)
           let _, resolved = resolve_qualified_ctor name.txt env in
           resolved
       in
       (* `@[stdlib_internal]` actors (ocap phase 2b): their name and message
          constructors are buildable only by the stdlib, so user code can
          neither spawn one nor send it a message carrying a forged descriptor. *)
       (match ci_opt with
        | Some ci when Hashtbl.length env.stdlib_internal_actors > 0
                    && not (span_may_name_internal sp) ->
          (match Hashtbl.find_opt env.stdlib_internal_actors ci.ci_type with
           | Some actor ->
             Err.error ~code:Err.Code.stdlib_internal env.errors ~span:sp
               (Printf.sprintf
                  "`%s` belongs to the actor `%s`, which is internal to the standard library; \
                   use the public API of its module instead."
                  name.txt actor)
           | None -> ())
        | _ -> ());
       (match ci_opt with
        | Some ci when !(env.current_decl) <> "" ->
          env.refs := { callee = qualify_ref_name ci.ci_module
                          (if String.contains name.txt '.'
                           then (let i = String.rindex name.txt '.' in
                                 String.sub name.txt (i + 1) (String.length name.txt - i - 1))
                           else name.txt);
                        caller = !(env.current_decl);
                        ref_kind = `Ctor;
                        ref_file = sp.Ast.file;
                        ref_line = sp.Ast.start_line } :: !(env.refs)
        | Some _ | None -> ());
       match ci_opt, (if ci_opt = None then private_ctor_msg ~use:`Build name.txt env else None) with
       | None, Some msg ->
         Err.error ~code:Err.Code.private_constructor env.errors ~span:name.span msg;
         List.iter (fun a -> ignore (infer_expr env a)) args;
         TError
       | None, None ->
         let need = suggest_need_at sp in
         let hint = unknown_ctor_hint ?need name.txt env in
         let msg = Printf.sprintf "I don't know a constructor called `%s`.%s" name.txt hint in
         (match unknown_ctor_fix ?need name.txt env with
          | Some k ->
            Err.error_with_fix ~code:Err.Code.unknown_constructor env.errors ~span:name.span
              ~fix:(Err.FReplace { span = name_only name; text = k }) msg
          | None -> Err.error ~code:Err.Code.unknown_constructor env.errors ~span:name.span msg);
         List.iter (fun a -> ignore (infer_expr env a)) args;
         TError
       | Some ci, _ ->
         (* A bare, unqualified reference whose candidates span more than one
            DECLARING MODULE (not just more than one bare type name — two
            candidates from the SAME module sharing a ctor name across
            unrelated types is the pre-existing, harmless case below) is
            genuinely ambiguous when the current module owns none of them. *)
         (if not (String.contains name.txt '.') then begin
           let candidates = all_ctor_candidates_named name.txt env in
           let distinct_modules = List.sort_uniq compare (List.map snd candidates) in
           let local_owns_one =
             List.exists
               (fun (_, m) ->
                  m = env.current_module
                  || List.exists (same_package_namespace m)
                       (local_module_paths env))
               candidates in
           if List.length distinct_modules > 1 && not local_owns_one then begin
             let lines = List.map (fun (t, m) ->
                 Printf.sprintf "  • `%s.%s` — from type `%s` in module `%s`"
                   m name.txt t m) candidates in
             Err.error ~code:Err.Code.ambiguous_constructor env.errors ~span:name.span
               (Printf.sprintf
                  "Constructor `%s` is ambiguous between multiple modules:\n%s\n\
                   Use a qualified form to disambiguate."
                  name.txt (String.concat "\n" lines))
           end else begin
             let all_types = all_ctors_named name.txt env in
             if List.length all_types > 1 then
               Err.hint ~code:Err.Code.ambiguous_constructor env.errors ~span:name.span
                 (ambiguous_ctor_hint env name.txt all_types)
           end
         end);
         let arg_tys, result_ty = instantiate_ctor env ci in
         let n_expected = List.length arg_tys in
         let n_got      = List.length args in
         if n_expected <> n_got then begin
           Err.error ~code:Err.Code.constructor_arity env.errors ~span:sp
             (Printf.sprintf
                "Constructor `%s` expects %d argument(s) but I got %d."
                name.txt n_expected n_got);
           List.iter (fun a -> ignore (infer_expr env a)) args;
           TError
         end else begin
           List.iteri (fun i (arg, arg_ty) ->
               check_expr env arg arg_ty ~reason:(Some (ctor_arg_reason env ci name.txt i))
             ) (List.combine args arg_tys);
           (* Message-payload sendability. The overall constructor RESULT
              type (e.g. TCon("Worker_Msg", [])) can never carry this
              information -- actor message sum types are registered with
              ci_params = [] (see ci_is_actor_msg's doc comment), so their
              type never varies with payload. The instantiated ARGUMENT
              types (arg_tys, already solved by the check_expr loop above)
              are the only place a RingBuf/NativeIntArr/NativeFloatArr
              hidden in a message payload is actually visible. Runs once,
              here, at message-construction time -- covers every current
              and future way to move the resulting value (send,
              send_checked, Actor.cast, Actor.call, or just storing it in a
              variable first), not just the builtin used at THIS callsite. *)
           if ci.ci_is_actor_msg then
             List.iter (check_sendable env sp) arg_tys;
           result_ty
         end)

    (* ── Lambdas ──────────────────────────────────────────────────── *)
    | Ast.ELam (params, body, lsp) ->
      (* Snapshot which outer linear vars are unused before entering the lambda.
         Any that become used during body checking were captured by the closure.
         Capturing a linear value in a closure is unsound because the closure
         could be called multiple times, violating the exactly-once guarantee. *)
      let captures = capture_snapshot env in
      let param_tys, env' = bind_lam_params env params in
      let body_ty = moved_ty env' body (infer_expr env' body) in
      (* A linear parameter must be consumed by the time the lambda body
         ends, as it must for a named function's parameters. *)
      check_scope_consumed ~before:env ~after:env' ~scope_span:lsp;
      check_captures env ~span:lsp captures;
      (* A zero-parameter lambda (`fn -> e` / `fn () -> e`) is a thunk of
         type `Unit -> T` — the same type the surface `() -> T` denotes and
         the one the [check_expr] ELam arm already gives it when checked
         against a declared `Unit -> T`.  Folding an empty param list used to
         collapse it to plain `T` here, so a lambda typed WITHOUT an expected
         arrow in hand (a record-literal field, an unannotated `let g = fn ->
         e`) could never satisfy a `() -> T` field or parameter: "expected
         `() -> Int` but got `Int`".  Calling it is unaffected — [infer_app]
         applies the implicit unit for an empty-parens call `g()`. *)
      (match param_tys with
       | [] -> TArrow (t_unit, body_ty)
       | _ -> List.fold_right (fun pt acc -> TArrow (pt, acc)) param_tys body_ty)

    (* ── do/end block ─────────────────────────────────────────────── *)
    | Ast.EBlock (exprs, _) ->
      infer_block env exprs

    (* ── let binding (block-scoped) ───────────────────────────────── *)
    | Ast.ELet (b, sp) ->
      (* When ELet appears as the last expression in a block it's a
         programmer error, but we give it type Unit and move on.  Still honour
         a type annotation on the binding (`let x : T = e`) so the RHS is
         checked against it, mirroring the normal infer_block ELet arm. *)
      let rhs_ty = infer_let_annotated env sp b.bind_ty b.bind_expr in
      let (bindings, pat_ty), wilds =
        with_wildcards (fun () -> infer_pattern ~expected:rhs_ty env b.bind_pat) in
      let reason = Some (RLetBind sp) in
      unify env ~span:sp ~reason ~provided:(provided_of_expr b.bind_expr rhs_ty) rhs_ty pat_ty;
      check_wildcard_discards env wilds;
      check_wildcard_let_discard env b.bind_pat b.bind_expr rhs_ty;
      (* Record variable name type for hover even in tail position *)
      (match b.bind_pat with
       | Ast.PatVar name -> Hashtbl.replace env.type_map name.span (repr rhs_ty)
       | _ -> ());
      ignore bindings;
      t_unit

    (* ── match ────────────────────────────────────────────────────── *)
    | Ast.EMatch (scrut, branches, sp) ->
      let scrut_ty = cap_scrutinee env scrut (infer_expr env scrut) branches in
      infer_match env sp scrut scrut_ty branches

    (* ── Tuples ───────────────────────────────────────────────────── *)
    | Ast.ETuple ([], _)  -> t_unit
    | Ast.ETuple (es, _)  ->
      TTuple (List.map (fun e -> moved_ty env e (infer_expr env e)) es)

    (* ── Record literals ──────────────────────────────────────────── *)
    | Ast.ERecord (flds, _) ->
      let fld_tys = List.map (fun (n, e) -> (n.Ast.txt, infer_expr env e)) flds in
      note_field_fn_values env
        (record_key fld_tys)
        (List.map (fun ((n : Ast.name), e) -> (n.Ast.txt, e)) flds);
      TRecord (List.sort (fun (a, _) (b, _) -> String.compare a b) fld_tys)

    (* ── Record update: { base with f = e, … } ───────────────────── *)
    | Ast.ERecordUpdate (base, updates, sp) ->
      let base_ty   = with_record_base base (fun () -> infer_expr env base) in
      (match base with
       | Ast.EVar v ->
         record_update_base_use v.txt
           ~updated:(List.map (fun ((n : Ast.name), _) -> n.txt) updates) sp env
       | _ -> ());
      let update_tys =
        List.map (fun ((n : Ast.name), e) -> (n.Ast.txt, n.Ast.span, infer_expr env e)) updates
      in
      (match expand_record env (repr base_ty) with
       | Some (TRecord all_flds) ->
         note_field_fn_values env (record_key all_flds)
           (List.map (fun ((n : Ast.name), e) -> (n.Ast.txt, e)) updates);
         List.iter (fun (fname, fsp, uty) ->
             match List.assoc_opt fname all_flds with
             | Some fty ->
               unify env ~span:sp
                 ~reason:(Some (RBuiltin
                   (Printf.sprintf "field `%s` must keep its original type" fname)))
                 fty uty
             | None ->
               (* `{ state with … }` in a handler: say whose state it is. *)
               let whose = match base with
                 | Ast.EVar { txt = "state"; _ } ->
                   (match actor_enclosing env sp with
                    | Some a -> Printf.sprintf "`%s`'s state" a
                    | None -> "This record")
                 | _ -> "This record"
               in
               let guess = suggest_field ~need:uty fname all_flds in
               let second = match guess with
                 | Some g -> Printf.sprintf "Did you mean `%s`?" g
                 | None -> Printf.sprintf "The fields I know about are: %s"
                             (String.concat ", " (List.map fst all_flds))
               in
               let span = if fsp.Ast.start_line > 0 then fsp else sp in
               Err.report env.errors
                 { Err.severity = Err.Error; span;
                   message = Printf.sprintf "%s does not have a field called `%s`.\n%s"
                       whose fname second;
                   labels = []; notes = [];
                   code = Err.Code.unknown_record_field;
                   fix = Option.map (fun g ->
                       Err.fix ~tier:(field_guess_tier fname all_flds g)
                         (Err.FReplace { span = fsp; text = g }))
                       (if span == fsp then guess else None) }
           ) update_tys;
         base_ty
       | _ ->
       (match repr base_ty with
       | TVar _ ->
         (* Base type not yet known, or known only at run time: ask for the
            updated fields and leave the rest of the record open. *)
         List.iter (fun (n, _, t) -> need_field env ~span:sp base_ty n t) update_tys;
         base_ty
       | other ->
         Err.error ~code:Err.Code.record_update_non_record env.errors ~span:sp
           (Printf.sprintf
              "I can only use `{ … with … }` on a record, but this \
               expression has type `%s`." (pp_ty other));
         TError))

    (* ── Field access: e.name ─────────────────────────────────────── *)
    | Ast.EField (e, name, sp) ->
      (* Module member access: if e is a module path (ECon or chained EField),
         try looking up "A.B.name" in env.vars before falling back to record field. *)
      let rec module_path = function
        | Ast.ECon (n, [], _) -> Some n.txt
        | Ast.EField (e2, f, _) ->
          (match module_path e2 with
           | Some prefix -> Some (prefix ^ "." ^ f.txt)
           | None -> None)
        | _ -> None
      in
      let mod_access =
        match module_path e with
        | Some prefix ->
          let qualified = prefix ^ "." ^ name.txt in
          (match lookup_var qualified env with
           | Some sch -> Some (instantiate ~use_span:sp ~use_name:qualified env.level env sch)
           | None ->
             (* For multi-component paths like Conduit.Storage.workflow_load,
                the interface method may be registered as just "Storage.workflow_load"
                (interface-qualified) without the outer module prefix.
                Try progressively stripping leading path components. *)
             let member = name.txt in
             let rec try_suffix p =
               match String.index_opt p '.' with
               | None -> None
               | Some i ->
                 let rest = String.sub p (i + 1) (String.length p - i - 1) in
                 let candidate = rest ^ "." ^ member in
                 (match lookup_var candidate env with
                  | Some sch -> Some (instantiate ~use_span:sp ~use_name:candidate env.level env sch)
                  | None -> try_suffix rest)
             in
             try_suffix prefix)
        | None -> None
      in
      (match mod_access with
       | Some ty -> ty
       | None ->
      let e_ty = with_record_base e (fun () -> infer_expr env e) in
      (match expand_record env (repr e_ty) with
       | Some (TRecord flds) ->
         (match List.assoc_opt name.txt flds with
          | Some t ->
            Hashtbl.replace field_access_keys sp (record_key flds, name.txt);
            (* If the field type is linear/affine, accessing it consumes the
               field.  When the record is held in a named variable, a second
               access on the same variable is caught by [record_use].
               For non-variable expressions we emit a diagnostic here. *)
            (match field_linearity env t with
             | Some lin ->
               (match e with
                | Ast.EVar vname ->
                  (* Record is held in a named variable: check per-field sentinel.
                     Sentinel "varname#fieldname" was registered by bind_lam_param /
                     bind_pattern_bindings when the variable was bound.  If it
                     exists, record_use will catch a second access; if it doesn't
                     (e.g., variable is outer-scope), fall back to checking the
                     whole-record linear entry via record_use on the variable itself. *)
                  let sentinel = vname.txt ^ "#" ^ name.txt in
                  if List.exists (fun le -> le.le_name = sentinel) env.lin then
                    record_use sentinel sp env
                  else begin
                    (* Sentinel not present — warn that we can't track this field. *)
                    ignore lin;
                    Err.warning ~code:Err.Code.linear_field_untracked env.errors ~span:sp
                      (Printf.sprintf
                         "Field `%s` has a linear type but linearity tracking \
                          is not available for `%s` at this binding site.\n\
                          Ensure `%s` is a locally-bound variable."
                         name.txt vname.txt vname.txt)
                  end
                | _ ->
                  Err.error ~code:Err.Code.linear_field_untracked env.errors ~span:sp
                    (Printf.sprintf
                       "Field `%s` has a linear type; accessing it through \
                        a complex expression loses linearity tracking.\n\
                        Bind the record to a variable first."
                       name.txt))
             | _ -> ());
            t
          | None   ->
            let guess = suggest_field ?need:(suggest_type_at sp) name.txt flds in
            let msg = Printf.sprintf
                 "This record does not have a field called `%s`.%s\n\
                  The fields I see are: %s"
                 name.txt
                 (match guess with
                  | Some f -> Printf.sprintf " Did you mean `%s`?" f
                  | None -> "")
                 (String.concat ", " (List.map fst flds)) in
            (match guess with
             | Some g when name.span.Ast.start_line > 0 ->
               Err.error_with_fix ~code:Err.Code.unknown_record_field env.errors ~span:sp
                 ~tier:(field_guess_tier name.txt flds g)
                 ~fix:(Err.FReplace { span = name.span; text = g }) msg
             | _ -> Err.error ~code:Err.Code.unknown_record_field env.errors ~span:sp msg);
            TError)
       | _ ->
         (match repr e_ty with
          | TVar _ ->
            (* Field-access on an unknown record type: the type an update or
               a pattern asked of this field, else a fresh var for now.
               A row-polymorphism extension would constrain this properly. *)
            (match needed_field_ty env e_ty name.txt with
             | Some t -> t
             | None ->
               let t = fresh_var env.level in
               (* The record an early use will turn out to give: ask for the
                  field, so the read is checked when the use is settled. *)
               if awaits_early_use e_ty || is_json_payload env e_ty
               then need_field ~read:true env ~span:sp e_ty name.txt t;
               t)
          | other ->
            (* Name what the user actually wrote when we can. A bare variable
               is by far the common shape (`l.value`), and "`l` has type ..."
               with a copy-pasteable `match l do ...` beats "this expression"
               plus an abstract `<expr>` template the reader has to
               re-instantiate by hand. *)
            let subject = match e with
              | Ast.EVar v -> Some v.txt
              | _ -> None
            in
            let subj_desc = match subject with
              | Some v -> Printf.sprintf "`%s`" v
              | None   -> "this expression"
            in
            let subj_code = match subject with
              | Some v -> v
              | None   -> "<expr>"
            in
            (* An unresolved payload renders as an internal fresh-variable
               name (`Option(l2)`), which means nothing to the reader and
               changes from run to run. Print `_` for it instead — "some
               Option, contents not yet known" is the honest reading, and it
               keeps the reader's attention on the wrapper, which is the
               actual problem. *)
            let shown_ty =
              match other with
              | TCon (("Option" | "Result") as c, (_ :: _ as args)) ->
                let arg_str a =
                  match repr a with TVar _ -> "_" | t -> pp_ty t in
                Printf.sprintf "%s(%s)" c
                  (String.concat ", " (List.map arg_str args))
              | t -> pp_ty t
            in
            (* `Option`/`Result` are the overwhelmingly common case someone
               hits this on: the field access itself is right, it is just
               aimed at the wrapper instead of the payload inside it. Say why
               (it may be absent) and hand over working code. *)
            let unwrap_note =
              match other with
              | TCon ("Option", [_]) ->
                [ Printf.sprintf
                    "%s may be `None`, so there is not always a value to read \
                     `%s` from. Handle both cases: `match %s do Some(x) -> \
                     x.%s  None -> ... end`. Or, to keep the result wrapped: \
                     `Option.map(%s, fn x -> x.%s)`."
                    subj_desc name.txt subj_code name.txt subj_code name.txt ]
              | TCon ("Result", [_; _]) ->
                [ Printf.sprintf
                    "%s may be an `Err`, so there is not always a value to \
                     read `%s` from. Handle both cases: `match %s do Ok(x) -> \
                     x.%s  Err(e) -> ... end`. Or, to keep the result wrapped: \
                     `Result.map(%s, fn x -> x.%s)`."
                    subj_desc name.txt subj_code name.txt subj_code name.txt ]
              | _ -> []
            in
            Err.report env.errors
              { Err.severity = Error; span = sp;
                message =
                  Printf.sprintf
                    "I cannot access field `%s` because %s has type `%s`, \
                     which is not a record." name.txt subj_desc shown_ty;
                labels = []; notes = unwrap_note; code = Err.Code.field_access_non_record; fix = None };
            TError))
      (* close the None branch of mod_access match *)
      )

    (* ── restrict e1, ..., en do ... end (ocap phase 5) ──────────────
       The block has its body's type.  Each entry is a [Scope] (`()` is the
       empty scope).  A computed scope expression is a
       [Result(Scope, ScopeError)], which `restrict` does not take: it is
       bound with `let?` first, and the mismatch says so.  A literal
       restrict's reach is proved by [Typecheck_caps] (the bound point keyed
       [<fn>$restrict@<line>:<col>]), not here. *)
    | Ast.ERestrict (es, body, _) ->
      let t_scope = TCon ("Scope", []) in
      List.iter
        (fun (entry : Ast.expr) ->
           match entry with
           | Ast.ETuple ([], _) -> ()
           | _ ->
             let esp = span_of_expr entry in
             let t = infer_expr env entry in
             (match repr t with
              | TCon ("Result", [ s; _ ])
                when (match repr s with TCon ("Scope", []) -> true | _ -> false) ->
                (* The hint shows the entry as written when it is a scope
                   expression or a name (final review F7), and a neutral
                   placeholder otherwise. *)
                let rec render (e : Ast.expr) : string option =
                  let args xs =
                    let rs = List.map render xs in
                    if List.for_all Option.is_some rs then
                      Some (String.concat ", " (List.map Option.get rs))
                    else None
                  in
                  match e with
                  | Ast.EVar n -> Some n.Ast.txt
                  | Ast.ELit (Ast.LitString str, _) ->
                    (* As March source, not OCaml's `%S`: that prints every
                       non-ASCII byte as a decimal escape. *)
                    let b = Buffer.create (String.length str + 2) in
                    Buffer.add_char b '"';
                    String.iter (function
                        | '"' -> Buffer.add_string b "\\\""
                        | '\\' -> Buffer.add_string b "\\\\"
                        | '\n' -> Buffer.add_string b "\\n"
                        | '\t' -> Buffer.add_string b "\\t"
                        | '\r' -> Buffer.add_string b "\\r"
                        | c -> Buffer.add_char b c) str;
                    Buffer.add_char b '"';
                    Some (Buffer.contents b)
                  | Ast.ECon (c, [], _) -> Some c.Ast.txt
                  | Ast.ECon (c, xs, _) -> Option.map (Printf.sprintf "%s(%s)" c.Ast.txt) (args xs)
                  | Ast.EApp (Ast.EVar f, xs, _)
                    when f.Ast.txt <> ""
                      && (match f.Ast.txt.[0] with
                          | 'a' .. 'z' | 'A' .. 'Z' | '_' -> true | _ -> false) ->
                    Option.map (Printf.sprintf "%s(%s)" f.Ast.txt) (args xs)
                  | Ast.EField (x, f, _) ->
                    Option.map (fun r -> r ^ "." ^ f.Ast.txt) (render x)
                  | _ -> None
                in
                let bind =
                  match render entry with
                  | Some r -> Printf.sprintf "`let? s = %s`" r
                  | None -> "`let? s = <the scope expression>`"
                in
                Err.report env.errors
                  { Err.severity = Err.Error; span = esp;
                    message =
                      Printf.sprintf "expected `Scope` but got `%s`." (pp_ty t);
                    labels = [];
                    notes =
                      [ Printf.sprintf
                          "A computed scope expression can fail, so `restrict` cannot \
                           take it directly. Bind it with `let?` first: \
                           %s, then `restrict s do ... end`." bind ];
                    code = Err.Code.type_mismatch; fix = None }
              | _ ->
                unify env ~span:esp
                  ~reason:(Some (RBuiltin "Each scope of a `restrict` must be a `Scope`."))
                  t t_scope))
        es;
      infer_expr env body

    (* ── mock e1, ..., en with h do ... end (ocap phase 7) ───────────
       Test builds only.  The entries are literal scopes of ONE capability
       kind, which fixes the handler's type: that kind's operation record
       ([Io_ops_gen.mock_fields]).  A record literal in the `with` position
       may name only the fields it overrides (the rest are [None]; [Lower]
       and the interpreter fill them in), so it is checked field by field and
       the whole record type is recorded at its span.  The block has its
       body's type. *)
    | Ast.EMock (es, h, body, sp) ->
      let kw = { sp with Ast.end_line = sp.Ast.start_line; end_col = sp.Ast.start_col + 4 } in
      if not !test_build then
        Err.error ~code:Err.Code.mock_outside_test env.errors ~span:kw
          "`mock` is only allowed in a test build (`march test`, `forge test`, or \
           `--test`): it replaces real capability operations with a handler.";
      let kind =
        match March_caps.Scope_expr.restrict_entries es with
        | None ->
          Err.error ~code:Err.Code.mock_scope_invalid env.errors ~span:kw
            "The scope of a `mock` must be written literally, for example \
             `mock IO.Console with ... do`: its capability kind decides the \
             handler's type.";
          None
        | Some [] ->
          Err.error ~code:Err.Code.mock_scope_invalid env.errors ~span:kw
            "A `mock` needs a capability to mock, for example `mock IO.Clock with ... do`.";
          None
        | Some entries ->
          let kinds =
            List.sort_uniq compare
              (List.map (fun ((ns : Ast.name list), _) ->
                   String.concat "." (List.map (fun (n : Ast.name) -> n.Ast.txt) ns)) entries)
          in
          (match kinds with
           | [ k ] when Io_ops_gen.mock_fields k <> [] -> Some k
           | [ k ] ->
             Err.error ~code:Err.Code.mock_scope_invalid env.errors ~span:kw
               (Printf.sprintf
                  "`%s` cannot be mocked: it has no operations a handler can take \
                   over. These can: %s." k
                  (String.concat ", "
                     (List.map (Printf.sprintf "`%s`") (Io_ops_gen.mock_caps ()))));
             None
           | _ ->
             Err.error ~code:Err.Code.mock_scope_invalid env.errors ~span:kw
               (Printf.sprintf
                  "A `mock` covers one capability kind, but this one names %s: \
                   write one `mock` block per kind, nested."
                  (String.concat " and " (List.map (Printf.sprintf "`%s`") kinds)));
             None)
      in
      (match kind with
       | None -> ignore (infer_expr env h)
       | Some k ->
         let flds = Io_ops_gen.mock_fields k in
         (match h with
          | Ast.ERecord (given, hsp) ->
            List.iter
              (fun ((n : Ast.name), ex) ->
                 match List.assoc_opt n.Ast.txt flds with
                 | Some fty ->
                   check_expr env ex fty
                     ~reason:(Some (RBuiltin
                       (Printf.sprintf "The `%s` field of a `%s` mock handler." n.Ast.txt k)))
                 | None ->
                   Err.error ~code:Err.Code.mock_handler_field env.errors ~span:n.Ast.span
                     (Printf.sprintf
                        "The handler of a `mock %s` has no field `%s`. Its fields are: %s."
                        k n.Ast.txt
                        (String.concat ", "
                           (List.map (fun (f, _) -> Printf.sprintf "`%s`" f) flds)));
                   ignore (infer_expr env ex))
              given;
            Hashtbl.replace env.type_map hsp (TRecord flds)
          | _ ->
            let t = infer_expr env h in
            unify env ~span:(span_of_expr h)
              ~reason:(Some (RBuiltin
                (Printf.sprintf "The handler of a `%s` mock is that kind's operation record." k)))
              t (TRecord flds)));
      infer_expr env body

    (* ── if/do/else/end ───────────────────────────────────────────── *)
    | Ast.EIf (cond, then_, else_, _sp) ->
      (* The condition runs on BOTH paths, so it is checked before the
         mutual-exclusion snapshot below: a linear value consumed here is
         still consumed inside either branch. *)
      check_expr env cond t_bool
        ~reason:(Some (RBuiltin "The condition of an if expression must be Bool."));
      (* The two branches are mutually exclusive, so each may consume the same
         outer linear value once — the same rule match arms get. *)
      let r_then = ref TError and r_else = ref TError in
      iter_paths_linear ~all_note:"both branches consume it" env ~span:_sp
        [ (Some then_, Some "the `if` branch", fun () -> r_then := infer_expr env then_);
          (Some else_, Some "the `else` branch", fun () -> r_else := infer_expr env else_) ];
      let t_then = !r_then in
      let t_else = !r_else in
      (* Point primary error at the else branch; label points at then branch
         (the source of the expected type), making both branches visible. *)
      let then_sp = span_of_expr (branch_leaf then_) in
      let else_sp = span_of_expr (branch_leaf else_) in
      unify env ~span:else_sp
        ~reason:(Some (RBecause (RMatchArm then_sp,
          "Both branches of an if expression must return the same type.")))
        ~provided:(provided_of_expr else_ t_else)
        t_else t_then;
      t_then

    (* ── match do cond_arm* end ───────────────────────────────────── *)
    | Ast.ECond (arms, sp) ->
      (match arms with
       | [] ->
         Err.error ~code:Err.Code.empty_match env.errors ~span:sp
           "A `match do` expression needs at least one arm.";
         TError
       | (first_cond, first_body) :: rest ->
         (* Only the BODIES are mutually exclusive here, so this cannot use
            [iter_paths_linear] wholesale. The conditions are evaluated in
            order until one holds, so a later condition genuinely co-occurs
            with every earlier one on the fall-through path and they must
            share linear-use state. A body, by contrast, runs only when its
            own condition was the first true one — at which point no later
            condition is ever evaluated — so each body is its own path,
            starting from the state its own condition left behind.

            Hence: check conditions against the shared state, run each body
            rolled back, and join what the bodies consumed once at the end,
            judged against the state on entry (a value consumed only by a later
            condition is not consumed on an earlier body's path). *)
         let snapshot =
           List.map (fun le -> (le, !(le.le_used), !(le.le_first_use))) env.lin
         in
         let results = ref [] in
         let run_body body_e =
           let saved =
             List.map (fun le -> (le, !(le.le_used), !(le.le_first_use)))
               env.lin
           in
           let ty = infer_expr env body_e in
           results :=
             (Some body_e,
              Some (Printf.sprintf "the arm on line %d" (span_of_expr body_e).Ast.start_line),
              List.map (fun (le, _, _) -> (!(le.le_used), !(le.le_first_use))) snapshot)
             :: !results;
           List.iter (fun (le, was, was_span) ->
               le.le_used := was; le.le_first_use := was_span) saved;
           ty
         in
         check_expr env first_cond t_bool
           ~reason:(Some (RBuiltin "Each condition in `match do` must be Bool."));
         let result_ty = run_body first_body in
         List.iter (fun (cond_e, body_e) ->
             check_expr env cond_e t_bool
               ~reason:(Some (RBuiltin "Each condition in `match do` must be Bool."));
             let arm_ty = run_body body_e in
             (* Unify as before (the order decides which variable links to
                which), but report a disagreement at this arm, against the
                first arm's type (§X1): the whole `match do` was underlined,
                with the two types the wrong way round. *)
             let saved = env.errors.Err.diagnostics in
             unify env ~span:sp ~reason:(Some (RMatchArm sp)) result_ty arm_ty;
             let added = errors_since env ~mark:saved in
             if added <> []
                && List.for_all (fun (d : Err.diagnostic) ->
                    d.Err.span = sp && Err.slug_of_code d.Err.code = Err.Code.type_mismatch) added
             then begin
               env.errors.Err.diagnostics <- saved;
               let leaf = branch_leaf body_e in
               report_pair env ~span:(span_of_expr leaf)
                 ~reason:(Some (RBecause (RMatchArm (span_of_expr (branch_leaf first_body)),
                                          cond_arms_note)))
                 ~provided:(provided_of_expr leaf arm_ty) arm_ty result_ty
             end
           ) rest;
         join_linear_paths ~all_note:"every arm consumes it" env ~span:sp snapshot
           (List.rev !results);
         result_ty)

    (* ── Pipes / Sigils — must be desugared before reaching us ───── *)
    | Ast.EPipe _ ->
      failwith
        "March type checker: encountered EPipe — \
         the desugaring pass must run before type checking."

    | Ast.ESigil _ ->
      failwith
        "March type checker: encountered ESigil — \
         the desugaring pass must run before type checking."
    | Ast.ERefineMsg _ ->
      failwith
        "March type checker: encountered ERefineMsg — \
         it only occurs in a refinement predicate, which desugar strips."

    (* ── Atoms ────────────────────────────────────────────────────── *)
    | Ast.EAtom (_, args, _) ->
      List.iter (fun a -> ignore (infer_expr env a)) args;
      t_atom

    (* ── Actor messaging ──────────────────────────────────────────── *)
    | Ast.ESend (cap, msg, _sp) ->
      let pid_ty = infer_expr env cap in
      (* Message-payload sendability (RingBuf/NativeIntArr/NativeFloatArr)
         is checked once, at message-CONSTRUCTION time, in the ECon arm
         (guarded by ci_is_actor_msg) -- not here. The overall type of `msg`
         (a bare TCon("<Actor>_Msg", []), since actor message sum types are
         registered with ci_params = []) never varies with payload and so
         could never see a mutable-buffer type nested in it; checking it
         here was a no-op regardless of what check_sendable's argument was. *)
      let msg_ty =
        with_suggest_need msg (NeedSendTo pid_ty) (fun () -> infer_expr env msg) in
      check_send_target env ~span:(span_of_expr msg) ~pid_expr:cap pid_ty msg msg_ty;
      check_not_request env ~span:(span_of_expr msg) msg msg_ty;
      (* send() returns Option(Unit): Some(()) when the message was enqueued,
         None when the target actor is dead/unknown (fire-and-forget drop).
         This is the ACTUAL contract of both backends — the interpreter's ESend
         only ever produces `Some(VUnit)` / `None` (sends are async; the
         handler result never flows back), and the compiled runtime's
         march_send returns the equivalent boxed Option(Unit).  The previous
         `fresh_var` typing ("returns the handler's result — unconstrained")
         was stale AND actively harmful compiled: the erased Option('a) at a
         `match send(...)` scrutinee made emit_case's abstract-arg niche
         recovery guess the NICHE decode for march_send's BOXED values, so
         `send(dead_pid, M)` decoded as Some while the interpreter said None. *)
      TCon ("Option", [t_unit])

    | Ast.ESpawn (actor, sp) ->
      (* spawn(A, a, b) carries the `init` arguments as the name ctor's args
         (see ast.ml).  Peel them off before inferring the bare name: the
         actor's nullary ctor registration would otherwise report them as a
         constructor-arity mismatch instead of against `init`'s signature. *)
      let actor, init_args = match actor with
        | Ast.ECon (n, (_ :: _ as args), csp) -> (Ast.ECon (n, [], csp), args)
        | other -> (other, [])
      in
      (* A name that is not an actor (a type's constructor, a function) or
         that nothing declares gets the actor-worded error here, not the
         constructor-arity or unknown-constructor one [infer_expr] would give. *)
      let not_actor = match actor with
        | Ast.ECon (n, [], _) | Ast.EVar n -> report_not_actor env ~where:"`spawn`" n
        | _ -> false in
      if not not_actor then ignore (infer_expr env actor);
      (match actor with
       | (Ast.ECon (_, [], _) | Ast.EVar _) when not_actor ->
         List.iter (fun a -> ignore (infer_expr env a)) init_args
       | Ast.ECon (n, [], _) | Ast.EVar n ->
         check_spawn_args env ~site_span:sp
           ~spelling:(Printf.sprintf "`spawn(%s%s)`" n.txt
                        (if init_args = [] then "" else ", …"))
           n.txt init_args
       | _ -> List.iter (fun a -> ignore (infer_expr env a)) init_args);
      (* Both backends dispatch `spawn` by the actor's *name*, resolved at
         compile time (it selects a statically generated `<Actor>_spawn`
         function).  There is no runtime actor-descriptor value, so the argument
         must be a plain actor name — not a computed expression.  The TIR
         lowering assumes exactly this shape (`ECon(_, [], _)` / `EVar`); reject
         anything else here with a clean diagnostic rather than letting a
         well-typed program reach the internal `failwith` in lowering. *)
      (match actor with
       | Ast.ECon (_, [], _) | Ast.EVar _ -> ()
       | _ ->
         Err.error ~code:Err.Code.spawn_computed_actor env.errors ~span:(span_of_expr actor)
           "`spawn` needs a plain actor name written directly, like \
            `spawn(Counter)`.\n\
            A computed actor expression (from an `if`, `match`, or function \
            call) isn't supported: March resolves which actor to spawn at \
            compile time from its name.");
      (* Return Pid[state] rather than Pid[fresh]: [DActor] binds the actor
         NAME to `Pid[state_ty]` in [env.vars], but the nullary-constructor
         registration (needed so `spawn(Counter)` parses/checks as a name)
         shadows that binding at every ECon occurrence — so the state type
         never reached an observable Pid and every spawn site got an
         unconstrained variable that unified opportunistically (finding 18,
         core-march-types.md §2.6.3).  Reach the vars binding directly by
         name here.  Unknown names (error recovery) keep the fresh var. *)
      let actor_name = match actor with
        | Ast.ECon (n, [], _) -> Some n.txt
        | Ast.EVar n          -> Some n.txt
        | _ -> None in
      (match actor_name with
       | Some n ->
         (match StrMap.find_opt n env.vars with
          | Some sch ->
            (match instantiate env.level env sch with
             | TCon ("Pid", _) as pid_ty -> pid_ty
             | _ -> TCon ("Pid", [fresh_var env.level]))
          | None -> TCon ("Pid", [fresh_var env.level]))
       | None -> TCon ("Pid", [fresh_var env.level]))

    (* ── REPL result reference ─────────────────────────────────────── *)
    | Ast.EResultRef _ ->
      (* Return a fresh unification variable — EResultRef is substituted
         by the REPL loop before typechecking, so this is a fallback. *)
      fresh_var env.level

    (* ── Debugger breakpoint / value trace ────────────────────────── *)
    | Ast.EDbg (None, _) -> t_unit
    | Ast.EDbg (Some inner, _) -> infer_expr env inner

    (* ── Test assertion ─────────────────────────────────────────────── *)
    | Ast.EAssert (inner, sp) ->
      (* The inner expression must be Bool. Assert evaluates to Unit. *)
      check_expr {env with in_logical_predicate = env.in_proof_hints} inner t_bool ~reason:(Some (RBuiltin "assert expects a Bool expression"));
      Hashtbl.replace env.type_map sp t_unit;
      t_unit

    (* ── Proof hints (ghost; erased after the refinement checker) ─────── *)
    | Ast.EProof (p, sp) ->
      let hints env hs = List.iter (fun h -> ignore (infer_expr {env with in_proof_hints = true} h)) hs in
      let ty =
        match p with
        | Ast.PAssertBy (pred, hs) ->
          check_expr {env with in_logical_predicate = true} pred t_bool ~reason:(Some (RBuiltin "assert … by expects a Bool expression"));
          let hint_env =
            match March_ast.Bounded_pred.forall_view pred with
            | Some q ->
              let ty = Option.value ~default:TError (Hashtbl.find_opt env.type_map q.binder.span) in
              bind_var q.binder.txt (Mono ty) env
            | None -> env
          in
          hints hint_env hs;
          t_unit
        | Ast.PExistsBy (pred, witness) ->
          check_expr {env with in_logical_predicate = true} pred t_bool ~reason:None;
          (match March_ast.Bounded_pred.exists_view pred with
           | Some q ->
             let ty = Option.value ~default:TError (Hashtbl.find_opt env.type_map q.binder.span) in
             check_expr {env with in_proof_hints = true} witness ty ~reason:None
           | None ->
             Err.error ~code:Err.Code.invalid_lemma env.errors ~span:sp
               "`by witness` requires a bounded `exists` assertion.");
          t_unit
        | Ast.PReveal f ->
          ignore (infer_expr env f);
          t_unit
        | Ast.PWithFuel (f, _, body) ->
          ignore (infer_expr env f);
          infer_block env body
        | Ast.PCalc (e0, steps) ->
          (* Each step is `prev op rhs`, typed as that comparison would be. *)
          ignore
            (List.fold_left
               (fun prev (st : Ast.calc_step) ->
                 let cmp = Ast.EApp (Ast.EVar { Ast.txt = st.Ast.cs_op; Ast.span = st.Ast.cs_span }, [ prev; st.Ast.cs_rhs ], st.Ast.cs_span) in
                 check_expr env cmp t_bool ~reason:(Some (RBuiltin "a calc step compares its two sides"));
                 hints env st.Ast.cs_hint;
                 st.Ast.cs_rhs)
               e0 steps);
          t_unit
      in
      Hashtbl.replace env.type_map sp ty;
      ty

    (* ── Local recursive named function (block-scoped) ─────────────── *)
    | Ast.ELetFn (name, params, ret_ann, body, sp) ->
      (* Typecheck the local fn and return the type of its closure.
         When appearing as a standalone expression (last in block), return
         the function type; the binding is only in effect for block context. *)
      let fn_ty = fresh_var env.level in
      let env_with_self = bind_var name.txt (Mono fn_ty) env in
      let param_tys, env_inner = bind_lam_params env_with_self params in
      let captures = capture_snapshot env in
      let body_ty = infer_block env_inner [body] in
      (* Same closes as the block-position [ELetFn] in [infer_block]. *)
      check_scope_consumed ~before:env_with_self ~after:env_inner ~scope_span:sp;
      check_captures env ~span:sp captures;
      let ret_ty  = match ret_ann with
        | None -> body_ty
        | Some ann ->
          let tvars = ref [] in
          let expected = surface_ty env ~tvars ann in
          unify env ~span:sp ~reason:None body_ty expected;
          expected
      in
      check_opt_in_params env ~fn_name:name.txt (List.combine params param_tys);
      let arrow_ty = List.fold_right (fun pt acc -> TArrow (pt, acc)) param_tys ret_ty in
      unify env ~span:sp ~reason:None fn_ty arrow_ty;
      arrow_ty

    | Ast.ELetQ (p, result_expr, body, sp) ->
      (* let? p = result_expr; body
         - result_expr  : Result(t_ok, t_err)
         - p            : t_ok  (binds on Ok branch)
         - body         : Result(t_r, t_err)  (continuation)
         Returns Result(t_r, t_err), propagating Err upward automatically. *)
      (match body with
       | Ast.EBlock ([], _) ->
         Err.error ~code:Err.Code.let_question_last env.errors ~span:sp
           "`let?` cannot be the last expression in a block.\n\
            Add a Result-producing expression after it — for example:\n\
            \n\
            \    let? x = might_fail()\n\
            \    Ok(x + 1)";
         TError
       | _ ->
         let result_ty = infer_expr env result_expr in
         let t_ok  = fresh_var env.level in
         let t_err = fresh_var env.level in
         unify env ~span:sp ~provided:(provided_of_expr result_expr result_ty)
           ~reason:(Some (RBuiltin
             "The right-hand side of `let?` must be a Result value."))
           result_ty (t_result t_ok t_err);
         (* [t_ok] is no longer a bare fresh var — the unify above bound it to
            the RHS's Ok payload — so it is a usable expected type here, and a
            record pattern needs it to open its field list. *)
         let (bindings, pat_ty), wilds =
           with_wildcards (fun () -> infer_pattern ~expected:t_ok env p) in
         unify env ~span:sp
           ~reason:(Some (RLetBind sp))
           t_ok pat_ty;
         check_wildcard_discards env wilds;
         let env' = bind_pattern_bindings result_expr bindings env in
         (* `let?` returns early on `Err`: everything after it is one path, the
            early return the other.  A linear value still unconsumed here and
            consumed in the continuation is dropped on the early return. *)
         let before_cont =
           List.map (fun le -> (le, !(le.le_used))) env.lin in
         let body_ty = infer_expr env' body in
         List.iter (fun (le, was) ->
             if not was && !(le.le_used) then
               match le.le_pending with
               | Some _ -> if !(le.le_mixed) = None then le.le_mixed := Some sp
               | None when le.le_lin = Ast.Linear && not !(le.le_poisoned) ->
                 let name = lin_display_name le.le_name in
                 Err.error ~code:Err.Code.linear_unconsumed_early_return env.errors ~span:sp
                   (Printf.sprintf
                      "The linear value `%s` is still unconsumed when `let?` returns early on `Err`.\n\
                       On that path the value is dropped. Consume it before the `let?`, \
                       or match on the result and consume it on the `Err` branch too." name)
               | None -> ())
           before_cont;
         let t_r = fresh_var env.level in
         (* At the expression that produces the continuation's value: the
            check is about it, not the `let?` line. *)
         let leaf_sp =
           let l = span_of_expr (letq_value_leaf body) in
           if l.Ast.start_line > 0 then l else sp in
         unify env ~span:leaf_sp
           ~reason:(Some (RBuiltin
             "The code after `let?` must produce a Result with the same error type."))
           body_ty (t_result t_r t_err);
         body_ty)

    | Ast.ELetStar (p, result_expr, body, sp) ->
      (* let* p = result_expr; body
         Generalizes let?: `M` is whatever type constructor result_expr's
         type turns out to be (Option, Result, List, a user type, ...),
         resolved by convention -- M's `flat_map` lives in the module of
         the SAME name as M (Option.flat_map, Result.flat_map, ...). March
         has no Bind/Monad interface (interfaces take exactly one type
         parameter; Self is never applied to an argument), so this cannot
         be ordinary constrained polymorphism -- the dispatch happens HERE,
         by inferred type, at typecheck time. See
         specs/lang/let-star-generalized-bind.md and
         specs/plans/2026-08-09-parsing-and-string-search.md §4.3.
         TIR lowering (lib/tir/lower.ml) expands this into an ordinary call
         `M.flat_map(result_expr, fn p -> body end)` once types are fixed;
         this case only needs to CHECK that shape is consistent. *)
      (match body with
       | Ast.EBlock ([], _) ->
         Err.error ~code:Err.Code.let_star_last env.errors ~span:sp
           "`let*` cannot be the last expression in a block.\n\
            Add an expression of the same type as the right-hand side \
            after it — for example, if the right-hand side is an \
            `Option`:\n\
            \n\
            \    let* x = might_be_none()\n\
            \    Some(x + 1)";
         TError
       | _ ->
         let result_ty = infer_expr env result_expr in
         (match repr result_ty with
          | TCon (head_name, _) ->
            let flat_map_name = head_name ^ ".flat_map" in
            (* Look in the CURRENT SCOPE first, and only then fall back to
               loading a stdlib module off disk.  [resolve_qualified_var] can
               only find a module that has a FILE whose snake_case name
               matches it ([Module_registry.ensure_loaded]) — true of
               Option/Result/List, false of every user-defined type, whether
               declared in this file or imported.  Those are already bound in
               [env.vars] under their qualified name, so consulting the env
               first is what makes `let*`'s documented extension point ("define
               `flat_map` in a module named `M`") actually work for user types.
               Resolving env-first also matches how an ordinary hand-written
               `Box.flat_map(...)` call already resolves, so `let*` can never
               disagree with the equivalent explicit call.  Regression witness:
               specs/lang/types/accept/t184_letstar_user_defined_type.march. *)
            let env', scheme_opt =
              match lookup_var flat_map_name env with
              | Some s -> env, Some s
              | None   -> resolve_qualified_var flat_map_name env
            in
            (match scheme_opt with
             | None ->
               Err.error ~code:Err.Code.let_star_no_flat_map env'.errors ~span:sp
                 (Printf.sprintf
                    "`let*` needs `%s`, but it doesn't exist.\n\
                     Define `flat_map(x : %s(a), f : a -> %s(b)) : %s(b)` \
                     in a module named `%s` to make `let*` work with `%s`."
                    flat_map_name head_name head_name head_name
                    head_name head_name);
               TError
             | Some scheme ->
               let flat_map_ty = instantiate env'.level env' scheme in
               (match repr flat_map_ty with
                | TArrow (m_arg, TArrow (TArrow (a_ty, m_b1), m_b2)) ->
                  unify env' ~span:sp
                    ~reason:(Some (RBuiltin
                      (Printf.sprintf
                         "The right-hand side of `let*` must match `%s`'s \
                          own type." flat_map_name)))
                    result_ty m_arg;
                  unify env' ~span:sp ~reason:(Some (RLetBind sp)) m_b1 m_b2;
                  let (bindings, pat_ty), wilds =
                    with_wildcards (fun () -> infer_pattern ~expected:a_ty env' p) in
                  unify env' ~span:sp ~reason:(Some (RLetBind sp)) a_ty pat_ty;
                  check_wildcard_discards env' wilds;
                  let env'' = bind_pattern_bindings result_expr bindings env' in
                  let body_ty = infer_expr env'' body in
                  unify env'' ~span:sp
                    ~reason:(Some (RBuiltin
                      (Printf.sprintf
                         "The code after `let*` must also produce `%s`."
                         head_name)))
                    body_ty m_b2;
                  let callee, callback, param = Ast.let_star_spans sp in
                  Hashtbl.replace env.type_map callee flat_map_ty;
                  Hashtbl.replace env.type_map callback (TArrow (a_ty, m_b1));
                  Hashtbl.replace env.type_map param a_ty;
                  body_ty
                | _ ->
                  Err.error ~code:Err.Code.let_star_bad_flat_map env'.errors ~span:sp
                    (Printf.sprintf
                       "`%s` doesn't have the shape `let*` needs: \
                        `%s(a) -> (a -> %s(b)) -> %s(b)`."
                       flat_map_name head_name head_name head_name);
                  TError))
          | _ ->
            Err.error ~code:Err.Code.let_star_unknown_type env.errors ~span:sp
              "`let*`'s right-hand side must have a concrete type (e.g. \
               `Option(a)`, `Result(a, e)`) so `let*` can find its \
               `flat_map` — its type could not be determined here.";
            TError))
  in
  if env.lin <> [] && (match repr result with TError -> true | _ -> false)
     && Err.error_since env.errors errors_mark then
    poison_linear_operands env e;
  Hashtbl.replace env.type_map (span_of_expr e) (repr result);
  (* Typed Actor.call: where a reply channel went, and what a call, a cast
     or a timer was handed. *)
  let ty_of ex = match Hashtbl.find_opt env.type_map (span_of_expr ex) with
    | Some t -> Some (repr t) | None -> None in
  let rec is_reply = function
    | Some (TCon ("Actor.Reply", _)) -> true
    | Some (TLin (_, t)) -> is_reply (Some (repr t))
    | _ -> false in
  let misplaced_args where args =
    List.iter (fun a -> if is_reply (ty_of a) then
                  report_reply_misplaced env ~span:(span_of_expr a) where) args in
  (match e with
   | Ast.ETuple (es, _) -> misplaced_args "part of a tuple" es
   | Ast.ECon (_, (_ :: _ as args), _) ->
     (match repr result with
      | TCon ("Option", _) -> ()
      | TCon ("Actor.Request", _) -> misplaced_args "part of a call's payload" args
      | TCon (t, []) when actor_of_msg_type_name t <> None -> ()
      | _ -> misplaced_args "a constructor's argument" args)
   | Ast.EApp (f, [_; v], _) ->
     (match app_callee f with
      | Some (("Actor.reply" | "actor_reply"), _, _) ->
        misplaced_args "the value a reply carries" [v]
      | _ -> ())
   | _ -> ());
  (match e with
   | Ast.EApp (f, args, _) ->
     let ty_of ex = match Hashtbl.find_opt env.type_map (span_of_expr ex) with
       | Some t -> t | None -> fresh_var env.level in
     (match app_callee f, args with
      | Some ((("Actor.call" | "actor_call"), _, _) as callee), [pid; msg; _] ->
        check_call_site env ~errors_mark ~callee ~pid ~pid_ty:(ty_of pid) ~msg ~msg_ty:(ty_of msg)
      | Some (("Actor.cast" | "actor_cast"), _, _), [_; msg] ->
        check_not_request env ~span:(span_of_expr msg) ~how:"`Actor.cast`" msg (ty_of msg)
      | Some (("send_checked"), _, _), [_; msg] ->
        check_not_request env ~span:(span_of_expr msg) ~how:"`send_checked`" msg (ty_of msg)
      | Some (("Actor.send_after" | "actor_send_after"), _, _), _ :: msg :: _ ->
        check_not_request env ~span:(span_of_expr msg) ~how:"a timer" msg (ty_of msg)
      | _ -> ())
   | _ -> ());
  (match e with
   | Ast.EApp (Ast.EVar callee, _, sp) ->
     let member = Typecheck_nominal.short_of callee.txt in
     let qualified = "Vault." ^ member in
     (match March_ast.Vault_dispatch.operation qualified with
      | Some op ->
        let original = lookup_var qualified env in
        let same_binding =
          callee.txt = qualified ||
          (match lookup_var callee.txt env, original with
           | Some actual, Some original -> actual == original
           | _ -> false)
        in
        let is_vault_source (sp : Ast.span) =
          Filename.basename sp.file = "vault.march" &&
          Typecheck_builtins.span_is_stdlib sp
        in
        let is_stdlib =
          same_binding &&
          (match StrMap.find_opt qualified env.qual_fn_arities with
           | Some (_, decl) -> is_vault_source decl
           | None ->
             (match March_modules.Module_registry.ensure_loaded "Vault" with
              | Some exports ->
                List.exists (fun (entry : March_modules.Module_registry.export_entry) ->
                  entry.ex_name = member &&
                  Option.fold ~none:false
                    ~some:(fun f -> is_vault_source f.Ast.fn_name.span)
                    entry.ex_fn) exports.me_entries
              | None -> false))
        in
        if is_stdlib then Hashtbl.replace env.vault_calls sp (callee.txt, op)
        else Hashtbl.remove env.vault_calls sp
      | None -> ())
   | _ -> ());
  result

(** [check_expr env e expected ~reason] verifies [e] has type [expected].
    Uses the "checking" direction for lambdas (peels off arrows) and for
    match expressions (checks each arm against [expected]).  Falls back
    to infer + unify for everything else. *)
and check_expr env (e : Ast.expr) (expected : ty) ~reason =
  let sp = span_of_expr e in
  Hashtbl.replace env.type_map sp (repr expected);
  match e, repr expected with

  (* Lambda in check mode: peel arrow types one-by-one *)
  | Ast.ELam (params, body, lsp), _ ->
    report_duplicate_params env params;
    let env0 = env in
    (* Must-use for the parameters bound on the way down, once the body has
       been checked in the innermost env.  Not in the fallback arm below: that
       re-enters [infer_expr]'s ELam arm, which runs its own check. *)
    let captures = capture_snapshot env0 in
    let close env =
      check_scope_consumed ~before:env0 ~after:env ~scope_span:lsp;
      check_captures env0 ~span:lsp captures
    in
    let rec peel ps ty env =
      match ps, repr ty with
      | [], TArrow (param_ty, ret_ty)
        when (match repr param_ty with TTuple [] -> true | _ -> false) ->
        (* A 0-arg lambda `fn -> body` (or the equivalent `fn () -> body`,
           which parses identically to [ELam ([], ...)]) checked against a
           declared `Unit -> T` is accepted as a unit-consuming thunk: there is
           no surface parameter to bind (the unit domain is implicit), so we
           simply check the body against the arrow's result type.  This lets
           `fn -> body` satisfy a `Unit -> Unit` callback param — the natural
           spelling — without forcing the `fn _ -> body` (1-arg discard) idiom.
           The symmetric call side (`cb()`) is handled in [infer_app]. *)
        check_expr env body ret_ty ~reason;
        close env
      | [], body_ty ->
        check_expr env body body_ty ~reason;
        close env
      | p :: rest, TArrow (arg_ty, ret_ty) ->
        let env' = bind_lam_param env lsp p (Some arg_ty) in
        peel rest ret_ty env'
      | _, _ ->
        let inferred = infer_expr env (Ast.ELam (params, body, lsp)) in
        unify env ~span:lsp ~reason
          ~provided:(provided_of_expr (Ast.ELam (params, body, lsp)) inferred)
          inferred expected
    in
    (* `fn (a, b) -> e` is a TWO-parameter (curried) lambda, not a lambda over
       a pair.  Checked against a ONE-argument callback over an n-tuple
       (`List.map(pairs, fn (k, v) -> v)`, expected `(K, V) -> r`), the plain
       peel binds `a` to the whole tuple and then unifies the result variable
       with an arrow: either a silently nonsense type (`List(b -> b)`) or the
       misleading "infinitely recursive … forget to apply it" error.  Fire only
       when the expected arrow chain is SHORTER than the parameter list, so a
       genuinely curried callback — `fold_left`'s `b -> a -> b`, even with a
       tuple accumulator — is untouched.  To avoid cascading errors, recover by
       checking the body with each parameter bound to its tuple component,
       which is what the author meant. *)
    let n_params = List.length params in
    let rec arrow_depth t =
      match repr t with TArrow (_, r) -> 1 + arrow_depth r | _ -> 0
    in
    (match repr expected with
     | TArrow (param_ty, ret_ty)
       when n_params >= 2 && arrow_depth expected < n_params
            && (match repr param_ty with
                | TTuple comps -> List.length comps = n_params
                | _ -> false) ->
       let comps = match repr param_ty with TTuple cs -> cs | _ -> [] in
       let names =
         String.concat ", "
           (List.map (fun (p : Ast.param) -> p.param_name.Ast.txt) params) in
       Err.report env.errors
         { Err.severity = Err.Error; span = lsp; labels = []; notes = [];
           code = Err.Code.curried_lambda_over_tuple; fix = None;
           message = Printf.sprintf
             "This lambda takes %d arguments, but it is passed where a \
              function of ONE argument, a %d-tuple `%s`, is expected.\n\
              `fn (%s) -> …` is a %d-parameter (curried) lambda, not a lambda \
              over a tuple.\n\
              To destructure the tuple, match on it:\n    \
              fn pair -> match pair do (%s) -> … end"
             n_params n_params (pp_ty param_ty) names n_params names };
       let env' =
         List.fold_left2 (fun env p t -> bind_lam_param env lsp p (Some t))
           env params comps in
       check_expr env' body ret_ty ~reason;
       close env'
     | TVar _ when params = [] ->
       (* A zero-parameter lambda checked against a not-yet-known type (a
          polymorphic parameter, `id(fn -> 3)`) is a `Unit -> T` thunk, the
          same type [infer_expr]'s ELam arm gives it.  Without this the plain
          peel below checked the BODY against the variable and typed the
          lambda as its result. *)
       unify env ~span:lsp ~reason expected (TArrow (t_unit, fresh_var env.level));
       peel params expected env
     | _ -> peel params expected env)

  (* Match in check mode: check each arm against expected *)
  | Ast.EMatch (scrut, branches, msp), _ ->
    let scrut_ty = cap_scrutinee env scrut (infer_expr env scrut) branches in
    let mark_arms = env.errors.Err.diagnostics in
    iter_arms_linear env ~span:msp branches (fun (br : Ast.branch) ->
        let (bindings, pat_ty), wilds =
          with_wildcards (fun () -> infer_pattern ~expected:scrut_ty env br.branch_pat) in
        unify env ~span:msp ~reason:(Some (RMatchArm msp))
          ~provided:(provided_of_expr scrut scrut_ty) scrut_ty pat_ty;
        (* A diverging arm drops nothing that matters: nothing after it runs. *)
        if not (path_diverges br.branch_body) then check_wildcard_discards env wilds;
        (* Propagate linearity from scrutinee to pattern-bound variables. *)
        let env' = bind_pattern_bindings scrut bindings env in
        (match br.branch_guard with
         | Some g ->
           check_expr env' g t_bool
             ~reason:(Some (RBuiltin "Match guards must be Bool."))
         | None -> ());
        with_offer_refinement env scrut br (fun () ->
          check_expr env' br.branch_body expected ~reason)
      );
    migrate_call_failure_arms env ~mark:mark_arms scrut_ty branches;
    if not (check_offer_label_exhaustiveness env msp scrut branches) then
      check_exhaustiveness env msp scrut_ty branches;
    check_redundant_arms env scrut_ty branches

  (* Constructor in check mode: when the bare constructor name is ambiguous
     across types, use the expected type to pick the candidate whose parent
     type matches — mirroring the pattern path ([infer_pattern]'s by_expected
     logic). Without this, the catch-all below would route through [infer_expr],
     whose [lookup_ctor] makes a registration-order-dependent pick; if it
     guesses the wrong type the result fails to unify. Resolving by expected
     type also lets nested constructors disambiguate recursively (the args are
     checked against the chosen constructor's field types). *)
  | Ast.ECon (name, args, sp), exp_ty
    when (not (String.contains name.txt '.'))
         && (match exp_ty with TCon _ -> true | _ -> false)
         && List.length (all_ctors_named name.txt env) > 1 ->
    (match (match exp_ty with
            | TCon (tn, _) -> lookup_ctor_in_type name.txt tn env
            | _ -> None) with
     | Some ci ->
       let arg_tys, result_ty = instantiate_ctor env ci in
       let n_expected = List.length arg_tys in
       let n_got      = List.length args in
       if n_expected <> n_got then begin
         Err.error ~code:Err.Code.constructor_arity env.errors ~span:sp
           (Printf.sprintf
              "Constructor `%s` expects %d argument(s) but I got %d."
              name.txt n_expected n_got);
         List.iter (fun a -> ignore (infer_expr env a)) args
       end else begin
         List.iteri (fun i (arg, arg_ty) ->
             check_expr env arg arg_ty ~reason:(Some (ctor_arg_reason env ci name.txt i))
           ) (List.combine args arg_tys);
         unify env ~span:sp ~reason result_ty expected
       end
     | None ->
       (* Expected type doesn't name a type defining this constructor —
          fall back to inference so the normal mismatch error is produced. *)
       let inferred = infer_expr env e in
       unify env ~span:sp ~reason ~provided:(provided_of_expr e inferred) inferred expected)

  (* All other expressions: infer then unify.  A mismatch reported on a whole
     constructor / literal is then moved onto its wrong part (§X1). *)
  | _ ->
    let mark = env.errors.Err.diagnostics in
    let inferred =
      with_suggest_need e (NeedType expected) (fun () -> infer_expr env e) in
    (* A block whose value is a capability operation's Result: the
       cap_result_unhandled fix belongs on that last expression, not the
       block. *)
    let provided_e = match repr inferred with
      | TCon ("Result", [ _; err ]) when is_cap_error_ty err -> branch_leaf e
      | _ -> e in
    (* Only the expected-type check below may be moved onto a `let?`'s
       continuation: an error inferring the binding itself (`let? x = 42`)
       is about the binding. *)
    let mark_check = env.errors.Err.diagnostics in
    unify env ~span:sp ~reason ~provided:(provided_of_expr provided_e inferred)
      (moved_ty env e inferred) expected;
    relocate_literal_mismatch env ~mark ~reason e sp expected;
    relocate_letq_mismatch env ~mark:mark_check e sp;
    relocate_callback_mismatch env ~mark e sp inferred expected;
    relocate_branch_mismatch env ~mark ~reason e sp expected;
    explain_concat_result env ~mark e sp

(** Thread function application through argument list, tracking arg index. *)
and infer_app ?payload ?(cap_op = false) env span f_ty args idx =
  match args, repr f_ty with
  | [], t ->
    (* A call written with empty parens — `f()`, i.e. zero surface arguments
       at [idx = 0] — against a `Unit -> T` value applies the implicit unit
       argument and yields `T`.  This mirrors March's 0-arg convention: a
       0-arg function is typed as its return type, and a 0-arg lambda
       `fn -> body` checks against `Unit -> T` (see the [ELam] arm in
       [check_expr]).  The [idx = 0] guard keeps a partial application that
       merely leaves a trailing `Unit -> T` (e.g. `g(x)` with
       `g : Int -> Unit -> T`) returning the arrow — only the literal
       empty-parens call form applies the implicit unit. *)
    (match idx, t with
     | 0, TArrow (param_ty, ret_ty)
       when (match repr param_ty with TTuple [] -> true | _ -> false) ->
       ret_ty
     | _ -> t)
  | arg :: rest, TArrow (param_ty, ret_ty) ->
    let mark = env.errors.Err.diagnostics in
    (* The parameter's type variables, bound or not: an earlier argument may
       already have bound one (`List.append([1], ["a"])` binds `a` to `Int`
       before `["a"]` is checked), which is how the cascade starts. *)
    let param_vars =
      let acc = ref [] in
      let rec walk t = match t with
        | TVar ({ contents = Unbound _ } as r) -> acc := r :: !acc
        | TVar ({ contents = Link t' } as r) -> acc := r :: !acc; walk t'
        | TCon (_, ts) | TTuple ts -> List.iter walk ts
        | TRecord fs -> List.iter (fun (_, t) -> walk t) fs
        | TArrow (a, b) -> walk a; walk b
        | TLin (_, t) | TRefine (t, _, _) -> walk t
        | _ -> () in
      walk param_ty; !acc in
    check_expr env arg param_ty
      ~reason:(Some (match payload with
          | Some f -> Option.value (f idx) ~default:(RFnArg (span, idx))
          | None -> RFnArg (span, idx)));
    (* Poison (§X3): when an argument fails its type check and the call's
       result shares a type variable with that parameter, the variable is
       now bound to whatever the failed check left it, so the result is
       [TError] and absorbs what it meets.  `need_int(id(Box("hi")))` then
       reports the argument, not also every later use of `id`'s result.  A
       result the callee declares outright (`parse : String -> Option(Int)`)
       is kept, so a `match` over it still checks exhaustiveness and a field
       of it still checks its type, as independent errors.  Only a type
       mismatch counts: a capability, linearity or visibility error in the
       argument says nothing about the result's type. *)
    let rec shares t = match t with
      | TVar r -> List.memq r param_vars || (match !r with Link t' -> shares t' | _ -> false)
      | TCon (_, ts) | TTuple ts -> List.exists shares ts
      | TRecord fs -> List.exists (fun (_, t) -> shares t) fs
      | TArrow (a, b) -> shares a || shares b
      | TLin (_, t) | TRefine (t, _, _) -> shares t
      | _ -> false in
    let failed =
      param_vars <> [] && shares ret_ty
      && (let rec any l = l != mark && (match l with
          | [] -> false
          | (d : Err.diagnostic) :: r ->
            Err.slug_of_code d.Err.code = Err.Code.type_mismatch || any r) in
          any env.errors.Err.diagnostics) in
    (* An operator's operand that is a capability operation's
       [Result(T, CapError)] (`System.now_ms() + 1000`) has just bound the
       operator's shared type variable to the [Result]; report it with its
       [Authority.must] fix and re-link the variable to [T], so the other
       operand and the operator's constraint check against the value. *)
    if cap_op then
      List.iter (fun r ->
          match !r with
          | Link t ->
            (match repr t with
             | TCon ("Result", [ p; err ])
               when is_cap_error_ty err && Typecheck_suggest.informative p ->
               report_cap_result_unhandled env ~span:(span_of_expr arg)
                 ~provided:(provided_of_expr arg t) ~payload:p t p;
               r := Link p
             | _ -> ())
          | Unbound _ -> ())
        param_vars;
    let result = infer_app ?payload ~cap_op env span ret_ty rest (idx + 1) in
    if failed then TError else result
  | arg :: rest, TVar _ ->
    (* f_ty not yet known — constrain it *)
    let arg_ty = infer_expr env arg in
    let ret_ty = fresh_var env.level in
    unify env ~span
      ~reason:(Some (RBuiltin "A value being applied like a function must have a function type."))
      f_ty (TArrow (arg_ty, ret_ty));
    infer_app env span ret_ty rest (idx + 1)
  | _, TError ->
    List.iter (fun a -> ignore (infer_expr env a)) args;
    TError
  | _, other ->
    Err.error ~code:Err.Code.not_a_function env.errors ~span
      (Printf.sprintf
         "This is not a function — it has type `%s`.\n\
          I cannot apply it to arguments." (pp_ty other));
    List.iter (fun a -> ignore (infer_expr env a)) args;
    TError

(** Extract the branch label an atom arm selects (nullary `:L`), if any. *)
and offer_arm_label (br : Ast.branch) =
  match br.branch_pat with
  | Ast.PatAtom (l, [], _)          -> Some l
  | Ast.PatLit (Ast.LitAtom l, _)   -> Some l
  | _                               -> None

(** Exhaustiveness for a `match` whose scrutinee is an OFFER LABEL variable.
    The label's universe is the protocol's branch set — closed — not the open
    `Atom` universe the generic checker assumes.  Returns [true] when this
    specialised check ran (so the caller skips the generic one). *)
and check_offer_label_exhaustiveness env span scrut (branches : Ast.branch list) =
  match scrut with
  | Ast.EVar name ->
    (match List.assoc_opt name.txt env.offer_labels with
     | None -> false
     | Some (_r, proto_branches) ->
       let has_catch_all =
         List.exists (fun (br : Ast.branch) ->
             match br.branch_pat with
             | Ast.PatWild _ | Ast.PatVar _ -> br.branch_guard = None
             | _ -> false) branches
       in
       let handled =
         List.filter_map (fun (br : Ast.branch) ->
             if br.branch_guard = None then offer_arm_label br else None) branches
       in
       let missing =
         List.filter (fun (lbl, _) -> not (List.mem lbl handled)) proto_branches
       in
       (* An arm naming a label the protocol does not offer can never be taken —
          almost always a typo (`:okk` for `:ok`).  A warning, not an error: a
          redundant arm is dead code, not a soundness problem. *)
       List.iter (fun (br : Ast.branch) ->
           match offer_arm_label br with
           | Some lbl when not (List.mem_assoc lbl proto_branches) ->
             Err.warning ~code:Err.Code.session_unreachable_branch env.errors ~span
               (Printf.sprintf
                  "This `match` has an arm for `:%s`, which is not one of the \
                   protocol's `offer` branches — it can never be taken.\n\
                   The branches are: %s."
                  lbl
                  (String.concat ", " (List.map (fun (l, _) -> ":" ^ l) proto_branches)))
           | _ -> ()) branches;
       (if not has_catch_all && missing <> [] then
          Err.error ~code:Err.Code.session_offer_nonexhaustive env.errors ~span
            (Printf.sprintf
               "This `match` doesn't handle every branch the peer can choose — \
                missing: %s.\n\
                The protocol's `offer` branches are: %s."
               (String.concat ", " (List.map (fun (l, _) -> ":" ^ l) missing))
               (String.concat ", " (List.map (fun (l, _) -> ":" ^ l) proto_branches))));
       true)
  | _ -> false

(** Run [f] with the offer channel's session ref transiently refined to the
    branch [br] selects (F5).  When [scrut] is an offer label variable (linked
    in [env.offer_labels]) and [br]'s pattern names a known branch label, point
    the shared session ref at that branch's continuation for the duration of
    [f], then restore it — so the channel bound alongside the label types at the
    branch the peer ACTUALLY chose inside each arm, not always the first. *)
and with_offer_refinement env scrut (br : Ast.branch) (f : unit -> unit) =
  let applied =
    match scrut with
    | Ast.EVar name ->
      (match List.assoc_opt name.txt env.offer_labels, offer_arm_label br with
       | Some (r, branches), Some lbl ->
         (match List.assoc_opt lbl branches with
          | Some cont -> let saved = !r in r := cont; Some (r, saved)
          | None -> None)
       | _ -> None)
    | _ -> None
  in
  match applied with
  | Some (r, saved) ->
    (* The ref holds the arm's branch for the duration of [f] and goes back
       to what it held ([SOfferPending] when the branches differ) after. *)
    Fun.protect ~finally:(fun () -> r := saved) f
  | None ->
    (* No refinement applied.  If the scrutinee IS an offer label but this arm
       names no branch (a `_`/variable catch-all), the user demonstrably DID
       write a `match` — record that so any unrefined-channel diagnostic raised
       inside the arm explains why the catch-all does not count (F7). *)
    let is_offer_catchall =
      match scrut with
      | Ast.EVar name ->
        List.mem_assoc name.txt env.offer_labels
        && (match br.branch_pat with
            | Ast.PatWild _ | Ast.PatVar _ -> true
            | _ -> false)
      | _ -> false
    in
    if is_offer_catchall then begin
      incr offer_catchall_depth;
      Fun.protect ~finally:(fun () -> decr offer_catchall_depth) f
    end else f ()

(** Check each match arm as a mutually-exclusive path with respect to
    linear-value use.  Because at most one arm runs on any execution path, a
    linear value bound OUTSIDE the match may be consumed once in EACH arm
    without violating "use exactly once".  Snapshot the outer linear-use flags,
    reset them before every arm, and union afterwards (a var used in any arm is
    marked consumed) — eliminating the spurious "used more than once" a shared
    mutable flag would otherwise raise across arms, while still catching a
    genuine double-use WITHIN a single arm. *)
and iter_arms_linear env ~span (branches : Ast.branch list) (f : Ast.branch -> unit) : unit =
  iter_paths_linear ~all_note:"every arm consumes it" env ~span
    (List.map (fun (br : Ast.branch) ->
         (Some br.branch_body, Some (describe_arm br), fun () -> f br)) branches)

(** The mutual-exclusion discipline itself, over an arbitrary list of paths.
    Every branching construct in the language shares it: [EMatch] arms via
    [iter_arms_linear], the two branches of an [EIf], and (through
    [join_linear_paths] directly) the bodies of an [ECond], because "at most
    one of these runs" is the only property it needs.  Each path is run with
    the linear-use flags reset to their state on entry; [join_linear_paths]
    then decides the state after the construct.

    What this deliberately does NOT cover is code that runs on EVERY path: an
    [EIf]'s condition, or an [ECond]'s conditions, must be checked OUTSIDE the
    paths (before the relevant snapshot is taken), so that a value consumed
    there is still seen as consumed inside each branch.  Resetting around the
    condition too would turn a genuine double-use into an accepted program —
    the one way this helper can be misused.

    [le_first_use] is saved and restored alongside [le_used]. If it were not,
    the first path to consume a value would leave its span behind, and a
    genuine double-use in a LATER path would point at a line in a sibling path
    that never ran on the same execution. *)
and iter_paths_linear ?all_note env ~span
    (paths : (Ast.expr option * string option * (unit -> unit)) list) : unit =
  let snapshot =
    List.map (fun le -> (le, !(le.le_used), !(le.le_first_use))) env.lin
  in
  let results =
    List.map (fun (body, desc, run_path) ->
        List.iter (fun (le, was, was_span) ->
            le.le_used := was; le.le_first_use := was_span) snapshot;
        run_path ();
        (body, desc, List.map (fun (le, _, _) -> (!(le.le_used), !(le.le_first_use))) snapshot))
      paths
  in
  join_linear_paths ?all_note env ~span snapshot results

(** Infer the result type of a match expression. *)
and infer_match env span scrut scrut_ty branches =
  let result_ty = fresh_var env.level in
  let mark_arms = env.errors.Err.diagnostics in
  iter_arms_linear env ~span branches (fun (br : Ast.branch) ->
      let (bindings, pat_ty), wilds =
        with_wildcards (fun () -> infer_pattern ~expected:scrut_ty env br.branch_pat) in
      unify env ~span ~reason:(Some (RMatchArm span))
        ~provided:(provided_of_expr scrut scrut_ty) scrut_ty pat_ty;
      if not (path_diverges br.branch_body) then check_wildcard_discards env wilds;
      (* Propagate linearity from scrutinee to pattern-bound variables. *)
      let env' = bind_pattern_bindings scrut bindings env in
      (match br.branch_guard with
       | Some g ->
         check_expr env' g t_bool
           ~reason:(Some (RBuiltin "Match guards must be Bool."))
       | None -> ());
      with_offer_refinement env scrut br (fun () ->
        check_expr env' br.branch_body result_ty
          ~reason:(Some (RMatchArm span)))
    );
  migrate_call_failure_arms env ~mark:mark_arms scrut_ty branches;
  if not (check_offer_label_exhaustiveness env span scrut branches) then
    check_exhaustiveness env span scrut_ty branches;
  check_redundant_arms env scrut_ty branches;
  result_ty

(** Whether every diagnostic in [scratch] stems from a data constructor used
    in type position — a phantom/typestate tag like `Handle(Open)`, where
    `Open` is a constructor of some ADT rather than a type name, which
    [surface_ty] legitimately cannot resolve (it emits [qualified_error_msg]'s
    unqualified-name form, "I cannot find `Open`.", for the ctor name).
    Recognised by checking that the unresolved name IS a known constructor
    ([env.ctors]) — genuinely bogus names (typo'd/renamed types, unknown
    modules) are never registered there, so this returns [false] for those
    and the caller must surface the error instead of discarding it. *)
and annotation_errors_are_phantom_tags_only env (scratch : March_errors.Errors.ctx) =
  let prefix = "I cannot find `" in
  let plen = String.length prefix in
  List.for_all (fun (d : March_errors.Errors.diagnostic) ->
    let msg = d.March_errors.Errors.message in
    String.length msg >= plen + 2
    && String.sub msg 0 plen = prefix
    && String.sub msg (String.length msg - 2) 2 = "`."
    && StrMap.mem (String.sub msg plen (String.length msg - plen - 2)) env.ctors
  ) scratch.March_errors.Errors.diagnostics

(** Compute the type of a `let`-binding RHS, honouring an optional type
    annotation (`let x : T = e`, finding 16).  When [bind_ty] is present the
    annotation becomes a CHECKING context for the RHS (via [check_expr]) — a
    mismatch like `let x : Int = "foo"` is rejected, while a polymorphic RHS
    bound at a more specific instance (`let f : (Int) -> Int = fn x -> x`)
    still typechecks.

    The annotation is resolved into a scratch error context first.  If
    [surface_ty] fails ONLY because of a phantom/typestate tag used in type
    position (`let h : Handle(Open) = …`), we discard the scratch errors and
    fall back to plain inference — the pre-finding-16 behaviour for
    annotations the type grammar can't express.  But if any failure is a
    genuinely unresolvable name (unknown module, typo'd/renamed type — see
    the `RRB`/`Vec(Int) = "not a vec"` soundness hole), the annotation is
    real and broken: surface the scratch diagnostics as real errors instead
    of silently ignoring the annotation. *)
and infer_let_annotated env sp bind_ty bind_expr =
  match bind_ty with
  | None -> infer_expr env bind_expr
  | Some ann ->
    let scratch = March_errors.Errors.create () in
    let tvars = ref [] in
    let ann_ty = surface_ty { env with errors = scratch } ~tvars ann in
    if March_errors.Errors.has_errors scratch then begin
      if not (annotation_errors_are_phantom_tags_only env scratch) then
        List.iter (fun (d : March_errors.Errors.diagnostic) ->
          March_errors.Errors.error env.errors ~code:d.March_errors.Errors.code
            ~span:d.March_errors.Errors.span d.March_errors.Errors.message
        ) scratch.March_errors.Errors.diagnostics;
      (* Annotation not (fully) expressible as a resolvable type — infer from
         the RHS alone; any genuine error was already surfaced above. *)
      infer_expr env bind_expr
    end else begin
      check_expr env bind_expr ann_ty ~reason:(Some (RAnnotation sp));
      ann_ty
    end

(** A syntactic value in the ML sense: building it runs no user code, so its
    type may be let-generalized.  See the value restriction in [infer_block]. *)
and is_syntactic_value (e : Ast.expr) : bool =
  match e with
  | Ast.ELit _ | Ast.EVar _ | Ast.ELam _ -> true
  | Ast.ECon (_, args, _) | Ast.ETuple (args, _) | Ast.EAtom (_, args, _) ->
    List.for_all is_syntactic_value args
  | Ast.ERecord (fields, _) -> List.for_all (fun (_, fe) -> is_syntactic_value fe) fields
  | Ast.EAnnot (inner, _, _) -> is_syntactic_value inner
  | _ -> false

(** Infer types of all expressions in a block, threading [ELet] bindings. *)
and infer_block env exprs =
  match exprs with
  | [] -> t_unit
  | [ e ] ->
    let t = infer_expr env e in
    if is_cap_result_ty t then
      Hashtbl.replace cap_block_tail_leaves (span_of_expr e) (cap_leaves env e);
    moved_ty env e t
  | Ast.ELet (b, sp) :: rest ->
    (* Use enter_level so the RHS is checked at a fresh level.  This ensures
       that `occurs` lowers any TVars that escape into outer-scope types (e.g.
       the return type of a curried application f(acc) where f is a parameter)
       before generalize is called.  Without the level bump, those intermediate
       TVars share the function-body level and get incorrectly quantified, causing
       `let f1 = f(acc); f1(k)` to instantiate a fresh TVar for f1 rather than
       unifying the original t_r1 that links f's curried return chain. *)
    let env_rhs = enter_level env in
    (* If the binding carries a type annotation (`let x : T = e`), CHECK the
       RHS against the annotated type rather than inferring it bare.  Using
       check_expr (not just a post-hoc unify) gives a legitimately polymorphic
       RHS a checking context, so `let f : (Int) -> Int = fn x -> x` still
       works while `let x : Int = "foo"` is rejected.  The annotated type then
       becomes the binding's type, so the pattern unifies against it. *)
    let rhs_ty = infer_let_annotated env_rhs sp b.bind_ty b.bind_expr in
    (* Drive the pattern from the RHS type, exactly as the match path drives
       arms from the scrutinee type.  A record pattern needs this to know the
       record's full field list — without it, it synthesizes a CLOSED record
       from just the fields it names and `let { code: c } = p` fails to unify
       against a wider `p`.  The [unify] below is then a no-op for records and
       unchanged for every other pattern shape. *)
    let (bindings, pat_ty), wilds =
      with_wildcards (fun () -> infer_pattern ~expected:rhs_ty env_rhs b.bind_pat) in
    unify env_rhs ~span:sp ~reason:(Some (RLetBind sp))
      ~provided:(provided_of_expr b.bind_expr rhs_ty) rhs_ty pat_ty;
    check_wildcard_discards env_rhs wilds;
    check_wildcard_let_discard env_rhs b.bind_pat b.bind_expr rhs_ty;
    (* Record the binding type in type_map so LSP hover over `let x = …` shows
       the RHS type rather than the enclosing block's return type. *)
    Hashtbl.replace env.type_map sp (repr rhs_ty);
    (match b.bind_pat with
     | Ast.PatVar name ->
       Hashtbl.replace env.type_map name.span (repr rhs_ty);
       (* `let t = Vault.new("x")`: a later use of [t] that wanted the value
          gets its cap_result_unhandled fix here, on the operation. *)
       (match repr rhs_ty with
        | TCon ("Result", [ _; err ]) when is_cap_error_ty err ->
          Hashtbl.replace cap_result_rhs name.span (span_of_expr b.bind_expr)
        | _ -> ());
       (match b.bind_expr with
        | Ast.ESpawn (_, ssp) -> Hashtbl.replace env.decl_sites (spawn_site_key name.span) ssp
        | _ -> ())
     | _ -> ());
    (* Generalise the binding if it's a simple variable — let-polymorphism.
       Use env.level (not env.level - 1) as the generalization threshold: only
       TVars created inside env_rhs (level env.level+1) that did NOT escape into
       outer types via occurs-check lowering are quantified.  Lambda-bound TVars
       created at env_rhs.level stay at that level (no outer reference lowers
       them) and are correctly quantified; function-call result TVars that are
       linked to outer-scope TVars get lowered to env.level and are not
       quantified. *)
    (* Vault handles are the ML [ref []] case: `let t = Vault.new("t")` is an
       application, and generalizing its element type would let each use pick a
       different one.  Skipped when the binding is annotated — writing the type
       out is the explicit opt-out.  Inside a fn body the element type is pinned
       for that fn (not the whole program) when a parameter type names it; see
       [vault_pin_frames]. *)
    if b.bind_ty = None then demote_block_vault_handle_vars rhs_ty;
    (* Value restriction for non-function data.  An application (or any other
       non-value RHS: a block, match, if, ...) whose type is not a function
       does not let-generalize.  Generalizing `let xs = List.map(r, fn _ -> None)`
       to [∀a. List(Option(a))] let each use instantiate its own [a] while the
       ONE value the compiler lowers kept the unbound var, which [Mono]
       defaulted, so the compiled list held [None]s in another payload type's
       representation than its consumers read (a null-tag segfault).
       Demoting the escaping vars to this block's level, not to 0, leaves them
       free for the enclosing fn's own generalization.
       Exempt: a function type (a closure is erased, so each use may still
       instantiate it), and a bare variable, the type of a dynamic value
       such as [record_from_list]'s result, which must stay erased at every
       use (`{ built with a: 1 }` lowers to [march_record_update_dyn] only
       while [built]'s type is not pinned to the update's fields). *)
    if not (is_syntactic_value b.bind_expr)
       && (match repr rhs_ty with TArrow _ | TVar _ -> false | _ -> true)
    then demote_to_level env.level rhs_ty;
    settle_fields env ~span:sp;
    let gen_binding bnd = match bnd with
      | (name, Mono t) ->
        (name, lift_pending_constraints env env.level (generalize env.level t))
      | other          -> other
    in
    let bindings' = match b.bind_pat with
      | Ast.PatVar _ -> List.map gen_binding bindings
      | _            -> bindings
    in
    (* Propagate linearity: if bind_lin is Linear/Affine (written as
       `linear let x = ...` or `affine let x = ...`), override the
       normal binding and register the variable as linear/affine.
       If bind_lin is Unrestricted but the RHS type is an always-linear type
       constructor, auto-promote the binding to Linear.
       Otherwise, propagate linearity from the RHS expression type. *)
    let auto_lin =
      (* `ghost let` is erased; it binds like a plain `let`. *)
      match (if b.bind_lin = Ast.Ghost then Ast.Unrestricted else b.bind_lin) with
      | Ast.Unrestricted ->
        let rty = repr rhs_ty in
        (match rty with
         (* L8: a `linear`/`affine` RHS type — e.g. a call to
            `fn mk() : linear Res` — propagates its linearity to the plain
            `let h = mk()` binding, so the return-position qualifier is not
            merely decorative.  EXCLUDE channels: a `TLin`-wrapped `TChan`
            (session endpoint) has its own tracking (offer_conts / affine param
            / End-drop create-and-drop leniency) and was Unrestricted here
            before — promoting it to strict-linear would regress that. *)
         | TLin (lin, inner) when lin <> Ast.Unrestricted
             && (match repr inner with TChan _ -> false | _ -> true) -> lin
         | t when held_lin env t <> Ast.Unrestricted -> held_lin env t
         (* A plain-typed RHS that IS a linear binding (`let h2 = h`, `h` a
            `linear h : Res` parameter) hands its obligation to the new
            binder — see [rebound_binding_lin].  Channels keep their own
            accounting, as above. *)
         | TLin (_, inner) when (match repr inner with TChan _ -> true | _ -> false) ->
           Ast.Unrestricted
         | TChan _ -> Ast.Unrestricted
         | _ ->
           (match b.bind_pat with
            | Ast.PatVar _ -> rebound_binding_lin env b.bind_expr
            | _ -> Ast.Unrestricted))
      | lin -> lin
    in
    let env' = match auto_lin with
      | Ast.Unrestricted ->
        bind_pattern_bindings b.bind_expr bindings' env
      | lin ->
        (* For linear/affine bindings, extract the underlying type from Poly schemes
           too — phantom type params cause gen_binding to generalize, but the binding
           is still a single concrete value that must be consumed exactly once. *)
        (* A destructuring pattern over a value that is linear only because of
           what its type holds binds each component by its own type
           ([inherits_linearity]): `let (n, m2) = LinearMap.size(m)` leaves
           [n] an ordinary Int.  An explicit `linear let` keeps every binder
           linear. *)
        let by_own_type =
          b.bind_lin = Ast.Unrestricted
          && (match b.bind_pat with Ast.PatVar _ -> false | _ -> true)
        in
        List.fold_left (fun acc_env (bname, sch) ->
            let t = match sch with
              | Mono t | Poly (_, _, t) -> t
            in
            if by_own_type
               && not (inherits_linearity env ~scrut_ty:(Some rhs_ty) t) then
              (* A non-variable scrutinee: nothing to inherit, so the
                 binding is linear only if its own type makes it so. *)
              bind_pattern_bindings (Ast.ELit (Ast.LitInt 0, sp)) [ (bname, sch) ] acc_env
            else
              bind_linear bname lin t acc_env
          ) env bindings'
    in
    (* Mark a simple, unrestricted `let name = expr` binding as a genuine
       plain VALUE (see [plain_let_names]) — this is the ONLY site that adds
       to it, so it's a precise, narrow, positively-identified signal (as
       opposed to [fn_arities]'s broader "not a known function" absence,
       which the [Ast.EApp] handler's zero-arg noncallable check used to
       lean on for this and proved unsafe: a bulk `import Mod` re-binds
       every imported name via [bind_var] too, which — by design (see the
       comment above [bind_var]) — clears any [fn_arities] entry for that
       name as part of ordinary shadow discipline, so a large multi-file
       program whose modules cross-import a same-module zero-arg fn made
       EVERY later reference to it look "not a known function").  Only a
       true `let x = e` (single-variable pattern, non-linear) is marked —
       destructuring patterns, lambda/fn params, and match arms are left
       alone (narrower scope, no false positives there either way).

       Critically, ALSO exclude an RHS that is itself a lambda literal
       (`Ast.ELam`, i.e. `let g = fn ... -> body`).  A lambda literal is
       never a "disguised alias of something else": it always means exactly
       what it says.  (A ZERO-param lambda used to infer to its body's
       result type, the very "collapsed non-arrow type" shape this check
       targets; it now infers to `Unit -> T` — see the [Ast.ELam] arm of
       [infer_expr] — so the exclusion is belt-and-braces for
       `let g = fn -> println("b"); g()`,
       test/native/unit_callback_zero_arg.march.) *)
    let env' =
      match b.bind_pat, auto_lin, b.bind_expr with
      | Ast.PatVar name, Ast.Unrestricted, Ast.ELam (params, body_of_lam, lam_sp) ->
        (* Remember the lambda's arity for the call-site check (D4): see
           [lambda_arities]. `fn _ -> e` also records the `fn _` extent,
           which is the text the fix replaces with `fn`. *)
        let wildcard =
          match params with
          | [ p ] when p.Ast.param_name.Ast.txt = "_" ->
            Some { lam_sp with Ast.end_line = p.Ast.param_name.Ast.span.Ast.end_line;
                               Ast.end_col = p.Ast.param_name.Ast.span.Ast.end_col }
          | _ -> None
        in
        (* And how its body applies each parameter, so a call of it is
           callback-arity checked like a call of a module fn
           ([check_callback_arities]); keyed by the let name at the lambda's
           span. Resolved in the pre-binding [env]. *)
        let lookup n =
          Option.map (fun ps -> (lam_sp, ps)) (callee_call_arities env n) in
        let ps = Typecheck_callarity.lambda ~lookup params body_of_lam in
        { env' with lambda_arities =
            StrMap.add name.txt (List.length params, lam_sp, wildcard) env'.lambda_arities;
                    param_call_arities =
            StrMap.add name.txt (lam_sp, ps) env'.param_call_arities }
      | Ast.PatVar name, Ast.Unrestricted, rhs ->
        let env' =
          { env' with plain_let_names = StringSet.add name.txt env'.plain_let_names } in
        (* `let g = f`, [f] a function value of known arity: [g] is [f]
           ([lambda_arities] / [fn_aliases]). Looked up in the pre-binding
           [env], so `let f = f` sees the outer [f]. *)
        let rec strip = function Ast.EAnnot (e, _, _) -> strip e | e -> e in
        (match strip rhs with
         | Ast.EVar v when String.contains v.txt '.' ->
           (match StrMap.find_opt v.txt env.qual_fn_arities with
            | Some (n, _) when n >= 1 ->
              { env' with fn_aliases = StrMap.add name.txt (n, v.txt) env'.fn_aliases }
            | _ -> env')
         | Ast.EVar v ->
           (match StrMap.find_opt v.txt env.fn_arities,
                  StrMap.find_opt v.txt env.lambda_arities,
                  StrMap.find_opt v.txt env.fn_aliases with
            | Some (n, _), _, _ when n >= 1 ->
              { env' with fn_aliases = StrMap.add name.txt (n, v.txt) env'.fn_aliases }
            | None, Some ((_, lam_sp, _) as la), _ ->
              { env' with
                lambda_arities = StrMap.add name.txt la env'.lambda_arities;
                param_call_arities =
                  (match StrMap.find_opt v.txt env.param_call_arities with
                   | Some (sp', ps) when sp' = lam_sp ->
                     StrMap.add name.txt (sp', ps) env'.param_call_arities
                   | _ -> env'.param_call_arities) }
            | None, None, Some al ->
              { env' with fn_aliases = StrMap.add name.txt al env'.fn_aliases }
            | _ -> env')
         | _ -> env')
      | _ -> env'
    in
    (* F5 path-dependent OFFER refinement: if this let destructures a
       `Chan.offer` result — a 2-tuple whose 2nd component is a channel whose
       session ref was registered in [offer_conts] — link the label variable
       (1st tuple component) to that channel's ref + branch map, so a later
       `match <label>` can refine the channel per arm.  Detected purely from
       the (repr'd) RHS type + the tuple-of-vars pattern shape, so it fires for
       both the `Chan.offer(x)` and `Mod.offer`-normalized call spellings. *)
    let env' =
      match b.bind_pat, repr rhs_ty with
      | Ast.PatTuple ([Ast.PatVar lbl; Ast.PatVar _chan], _),
        TTuple [_; chan_ty] ->
        (match repr chan_ty with
         | TLin (_, TChan r) | TChan r ->
           (match List.find_opt (fun (r', _) -> r' == r) !(env.offer_conts) with
            | Some (r', branches) ->
              { env' with offer_labels = (lbl.txt, (r', branches)) :: env'.offer_labels }
            | None -> env')
         | _ -> env')
      | _ -> env'
    in
    let result_ty = infer_block env' rest in
    (* After the rest of the block has run, verify that any linear let
       bindings introduced here were consumed (used exactly once). *)
    (match auto_lin with
     | Ast.Unrestricted -> ()
     | _lin ->
       let linear_names = List.map fst bindings' in
       check_linear_all_consumed env' ~scope_span:sp linear_names);
    (* R4: a record bound here must have every linear field used by now. *)
    let added = lin_entries_added ~before:env ~after:env' in
    List.iter (fun le ->
        if le.le_lin = Ast.Linear && not !(le.le_used)
        && String.contains le.le_name '#' then
          report_linear_never_used env' ~scope_span:sp le) added;
    (* A binding of what an early use gives: see [bind_pattern_bindings]. *)
    judge_pending env' ~scope_span:sp added;
    (* Session-specific must-close accounting (F7 hole a): a channel binding
       whose session state is `End` MUST be closed — dropping it leaks the
       endpoint.  This is NARROWER than full linear consumption on purpose: a
       freshly-created channel still at a Send/Recv/Choose/Offer state that is
       never driven stays legal (the accept corpus deliberately creates-and-
       drops such endpoints, e.g. t42/t44), matching the documented scope
       (mid-protocol drop is the out-of-scope F6, only `End`-drop is caught).
       A channel that reaches `End` and IS passed to `Chan.close` counts as
       used (its EVar fires [record_use]); only a dropped `End` channel — never
       referenced after the binding — is flagged. *)
    List.iter (fun (n, sch) ->
        let bty = match sch with Mono t -> t | Poly (_, _, t) -> t in
        let at_end = match repr bty with
          | TLin (_, TChan r) | TChan r ->
            (match unfold_srec !r with SEnd -> true | _ -> false)
          | _ -> false
        in
        if at_end then
          match List.find_opt (fun le -> le.le_name = n) env'.lin with
          | Some le when not !(le.le_used) ->
            Err.error ~code:Err.Code.session_not_closed env.errors ~span:sp
              (Printf.sprintf
                 "Session channel `%s` reached `End` but was never closed.\n\
                  A channel at `End` must be passed to `Chan.close` — dropping \
                  it leaks the endpoint." n)
          | _ -> ()
      ) bindings';
    result_ty
  (* Local named recursive function: fn go(params) : ret_ty do body end *)
  | Ast.ELetFn (name, params, ret_ann, body, sp) :: rest ->
    (* Check the local fn one level deeper, as [ELet] does for its RHS, and
       generalize back at the enclosing level.  Its own params and return
       were created at the ENCLOSING level before, so `generalize (level - 1)`
       below also quantified the type variables of everything it captures:
       in `fn union(a, b, cmp) do fn go(acc, x) do insert(acc, x, cmp) end
       … end` the element type of `cmp` became go's own parameter, came
       apart from `a`'s, and compiled code specialised `Set.union` at the
       wrong element type (String hashing applied to Int keys, SIGSEGV). *)
    let outer_level = env.level in
    let env = enter_level env in
    (* Introduce a fresh type for the function, check recursively *)
    let fn_ty = fresh_var env.level in
    let env_with_self = bind_var name.txt (Mono fn_ty) env in
    let param_tys, env_inner = bind_lam_params env_with_self params in
    (* Record each param's inferred type in the type_map at its name span.
       check_fn does this for top-level DFn params (line ~3706), but ELetFn
       goes through bind_lam_params which uses dummy_span and skips this.
       Without it, lower.ml's ty_of_span(p.param_name.span) returns TVar "_"
       for every ELetFn param, collapsing all params to a single unknown type
       that breaks monomorphization of inner functions (e.g. Map.from_list's
       inner `go` getting TVar "_" instead of TVar "_17776" / "_17775"). *)
    List.iter2 (fun (p : Ast.param) pty ->
        Hashtbl.replace env.type_map p.param_name.span (repr pty)
      ) params param_tys;
    let captures = capture_snapshot env in
    let body_ty = infer_block env_inner [body] in
    check_scope_consumed ~before:env_with_self ~after:env_inner ~scope_span:sp;
    check_captures env ~span:sp captures;
    (* Track whether the return-annotation unify (below) already reported a
       mismatch, so the later self-type/arrow-type reconciliation does not
       rediscover and DOUBLE-REPORT the identical conflict once it flows
       through the self-reference `fn_ty` (finding 13).  We compare the
       diagnostic count before/after rather than a boolean, so a genuinely
       distinct error from the self-reference (which grows the count on the
       arrow unify but NOT here) is still surfaced. *)
    let errs_before_ret = List.length env.errors.March_errors.Errors.diagnostics in
    let ret_ty  = match ret_ann with
      | None ->
        (* Same Vault return-position value restriction as the top-level `fn`
           path — a local `fn t() do Vault.open("x") end` is a handle factory
           too.  See [demote_vault_handle_vars]. *)
        demote_vault_handle_vars body_ty; body_ty
      | Some ann ->
        let tvars = ref [] in
        let expected = surface_ty env ~tvars ann in
        unify env ~span:sp ~reason:None body_ty expected;
        expected
    in
    let ret_annot_reported =
      List.length env.errors.March_errors.Errors.diagnostics > errs_before_ret
    in
    check_opt_in_params env ~fn_name:name.txt (List.combine params param_tys);
    let arrow_ty = List.fold_right (fun pt acc -> TArrow (pt, acc)) param_tys ret_ty in
    if ret_annot_reported then
      (* The return-annotation unify already reported this mismatch; run the
         arrow reconciliation for its type-linking side effects only, routing
         any (duplicate) report to a scratch context that we discard. *)
      unify { env with errors = March_errors.Errors.create () }
        ~span:sp ~reason:None fn_ty arrow_ty
    else
      unify env ~span:sp ~reason:None fn_ty arrow_ty;
    settle_fields env ~span:sp;
    let gen_ty =
      lift_pending_constraints env (env.level - 1)
        (generalize (env.level - 1) arrow_ty) in
    let env' = bind_var name.txt gen_ty env in
    (* Register this local fn's arity in [fn_arities] (mirrors the top-level
       `DFn` registration — see the [env_rec] comment above [check_fn]) so
       the [arity_error] wrong-arg-count check in [Ast.EApp]'s handler also
       covers direct calls of a local `fn ... end` binding, not just a
       top-level `fn` decl — e.g. `fn helper(a, b) do ... end; helper(1)`
       inside a block now reports the same "expects 2 arguments" diagnostic
       a top-level `helper` would.  (This is NOT needed for the zero-arg
       "calling a non-function value" check just above — that one uses
       [plain_let_names], which a local `fn ... end` binding never enters,
       so `helper()`/a sibling local fn calling `helper()` already
       typechecks regardless of this registration.)  [bind_var] just above
       already cleared any stale entry under this name (shadow semantics),
       so this is a plain (re-)add, not a merge. *)
    let env' =
      { env' with level = outer_level;
                  fn_arities =
          StrMap.add name.txt (List.length params, name.span) env'.fn_arities } in
    infer_block env' rest
  | e :: rest ->
    note_cap_discard env e (infer_expr env e);
    infer_block env rest

(** Check the `init` arguments supplied for actor [actor_name] — by
    `spawn(A, args)` or by a supervise block's `A field(args)` — against the
    signature the [DActor] arm recorded (D24).  An unknown actor is not
    reported here: the name itself is inferred by the caller and gets the
    unknown-constructor diagnostic there. *)
and check_spawn_args env ~site_span ~spelling (actor_name : string)
    (args : Ast.expr list) : unit =
  match Hashtbl.find_opt env.actor_init_sigs actor_name with
  | None -> List.iter (fun a -> ignore (infer_expr env a)) args
  | Some sig_ ->
    let n_sig = List.length sig_ and n_args = List.length args in
    if n_sig <> n_args then begin
      List.iter (fun a -> ignore (infer_expr env a)) args;
      let show_sig =
        if sig_ = [] then "init { … }"
        else
          Printf.sprintf "init(%s) { … }"
            (String.concat ", "
               (List.map (fun (p, t) -> Printf.sprintf "%s : %s" p (pp_ty (repr t))) sig_))
      in
      let plural n = if n = 1 then "" else "s" in
      let labels = match Hashtbl.find_opt env.decl_sites ("actorinit:" ^ actor_name) with
        | Some isp ->
          [ { Err.lbl_span = isp;
              lbl_message =
                if sig_ = [] then Printf.sprintf "`%s`'s `init` takes no parameters" actor_name
                else Printf.sprintf "`%s`'s `init` parameter%s" actor_name (plural n_sig) } ]
        | None -> [] in
      Err.report env.errors
        { Err.severity = Err.Error; span = site_span; labels; notes = [];
          code = Err.Code.actor_init_arity; fix = None;
          message =
        (if sig_ = [] then
           Printf.sprintf
             "Actor `%s` declares no `init` parameters, but %s supplies %d argument%s.\n\
              Its init is `%s`; to take a value at spawn time, declare the \
              parameters: `init(config : Config) { … }`."
             actor_name spelling n_args (plural n_args) show_sig
         else
           Printf.sprintf
             "Actor `%s`'s init takes %d argument%s, but %s supplies %d.\n\
              Its signature is `%s`."
             actor_name n_sig (plural n_sig) spelling n_args show_sig) }
    end else
      List.iter2 (fun a (p, t) ->
          check_expr env a t
            ~reason:(Some (RBuiltin
                             (Printf.sprintf "the `init` parameter `%s` of actor `%s`"
                                p actor_name))))
        args sig_

(* Bind lambda parameters into the environment, returning (types, env). *)
and bind_lam_params env params =
  report_duplicate_params env params;
  List.fold_right
    (fun p (tys, env) ->
       let t = fresh_var env.level in
       let env' = bind_lam_param env Ast.dummy_span p (Some t) in
       (t :: tys, env'))
    params ([], env)

and bind_lam_param env _sp (p : Ast.param) ann_ty =
  let t = match p.param_ty, ann_ty with
    | Some ann, expected ->
      let tvars = ref [] in
      let ann_t = surface_ty env ~tvars ann in
      (* RECONCILE the annotation with the type the caller expects this
         parameter to have (F5 residual, 2026-07-27).  [bind_lam_params] mints a
         fresh var per parameter, builds the lambda's ARROW type from those vars
         and passes each one here; [check_expr]'s lambda-peel passes the arrow
         component of the expected type.  Before this unify, an ANNOTATED
         parameter simply ignored that type: the body was checked against the
         annotation while the arrow — and therefore every call site — kept the
         unrelated variable.  So a lambda (or a named `fn` nested in a function
         body, which routes here too) had its parameter annotations checked
         against NOTHING, and an argument flowing into an annotated parameter
         reached neither the [Chan.*] operation arms nor [unify]'s `TChan`
         laundering guard — letting an unrefined `Chan.offer` continuation be
         washed clean by `fn (c : Chan(R, P)) -> ...`.  The top-level [check_fn]
         `FPNamed` loop never had this gap, which is why only the inner forms
         leaked. *)
      (match expected with
       | Some t0 ->
         unify env ~span:p.param_name.Ast.span
           ~reason:(Some (RAnnotation p.param_name.Ast.span)) t0 ann_t
       | None -> ());
      ann_t
    | None, Some t -> t
    | None, None   -> fresh_var env.level
  in
  if p.param_lin = Ast.Linear || p.param_lin = Ast.Affine then mark_linear_ok env t;
  let effective_lin = match p.param_lin with
    (* A ghost parameter is erased; it carries no use obligation. *)
    | Ast.Ghost -> Ast.Unrestricted
    | Ast.Unrestricted ->
      (match repr t with
       | t when held_lin env t <> Ast.Unrestricted -> held_lin env t
       (* A parameter whose resolved type is a linear/affine wrapper — e.g. a
          session channel `ch : Chan(Client, Echo)` resolving to
          `TLin(Linear, TChan …)` — is tracked as AFFINE so a re-read of the
          endpoint is caught (F7 hole b) while a never-driven endpoint stays
          legal (create-and-drop leniency; see the matching note in [check_fn]'s
          parameter loop).  The old code only recognized `always_linear` [TCon]s
          here, so such a parameter slipped past the use-tracker entirely; a
          let-bound channel was already tracked via [bind_pattern_bindings]. *)
       | TLin (lin, _) when lin <> Ast.Unrestricted -> Ast.Affine
       | _ -> Ast.Unrestricted)
    | lin -> lin
  in
  (* Track the linear parameter at its INNER (unwrapped) type, matching how
     [bind_pattern_bindings] registers linear let-bindings. *)
  let bind_ty = match repr t with TLin (_, inner) -> inner | _ -> t in
  (* A `_` parameter can never be referenced, so a linear value bound to it is
     dropped on the spot — the same discard as `let _ = …`. *)
  if p.param_name.txt = "_" && effective_lin = Ast.Linear then
    check_wildcard_discards env [ (p.param_name.span, t) ];
  match effective_lin with
  | Ast.Unrestricted when is_unbound_var t ->
    (* Not known yet: the body may still fix it to a linear type. *)
    bind_pending ~span:p.param_name.span p.param_name.txt t env
  | Ast.Unrestricted ->
    let env1 = bind_var ~span:p.param_name.span p.param_name.txt (Mono t) env in
    bind_linear_field_sentinels p.param_name.txt t env1
  | lin -> bind_linear ~span:p.param_name.span p.param_name.txt lin bind_ty env

(* =================================================================
   §6  Declaration checking
   ================================================================= *)

(** Emit unused-variable warnings for fn params not referenced in the body.
    The wildcard [_] and names starting with [_] are silently ignored. *)
let warn_unused_params env (params : Ast.fn_param list) (body : Ast.expr) _fn_span =
  (* A parameter a refinement names is used: in
     `fn f(t : {Tree | size(t) < 1})` the predicate reads `t`, and the
     `_t` rename this warning offered left `size(t)` unbound. *)
  let rec refine_uses (t : Ast.ty) =
    match t with
    | Ast.TyRefine (b, _, pred) -> free_vars_expr [] pred @ refine_uses b
    | Ast.TyCon (_, ts) | Ast.TyTuple ts -> List.concat_map refine_uses ts
    | Ast.TyArrow (a, b) | Ast.TyNatOp (_, a, b) -> refine_uses a @ refine_uses b
    | Ast.TyRecord fs -> List.concat_map (fun (_, t) -> refine_uses t) fs
    | Ast.TyLinear (_, t) | Ast.TyScoped t | Ast.TyNeeds (t, _) -> refine_uses t
    | Ast.TyVar _ | Ast.TyNat _ | Ast.TyChan _ -> []
  in
  let param_tys = List.filter_map (function
      | Ast.FPNamed p | Ast.FPDefault (p, _) -> p.param_ty
      | Ast.FPPat _ -> None) params in
  let used = free_vars_expr [] body @ List.concat_map refine_uses param_tys in
  (* A capability value is a runtime-erased grant token: it is normal, and
     often correct, for it never to be mentioned in the body. Warning on it
     made the right code noisy and pushed users to spell every grant `_cap`.

     Deliberately NOT [Cap_surface_ty.caps_in_ty], which recurses into ANY
     type structure and returns non-empty as soon as a [Cap(...)] appears
     ANYWHERE inside it — so `List(Cap(IO.Console))`, `(Int, Cap(IO.Console))`,
     and `Cap(IO.Console) -> ()` all satisfied it, exempting a genuinely dead
     list/tuple/closure parameter from the warning it should still get: the
     "never referenced, and that's fine" rationale only holds for a value
     that *is* a capability, not one that merely contains one. This checks
     the DIRECT form only — the same recognition [caps_in_ty] itself uses at
     its own top match arm (`cap_surface_ty.ml`'s `TyCon (con, [arg]) when
     con.txt = "Cap"`) — so every plain `Cap(X)` parameter stays exempt, while a capability merely nested inside
     a container or arrow type does not. *)
  let is_cap_ty = function
    | Some (Ast.TyCon (con, [_])) -> con.txt = "Cap"
    | Some _ | None -> false
  in
  let check_name name span =
    if name <> "_" && not (String.length name > 0 && name.[0] = '_')
       && not (List.mem name used) then
      Err.warning_with_code_and_fix ~code:Err.Code.unused_binding env.errors ~span
        ~fix:(Err.FReplace { span; text = "_" ^ name })
        (Printf.sprintf "Unused variable `%s`.\n\
                         Use `_` to mark intentionally unused params." name)
  in
  List.iter (fun fp ->
    match fp with
    | Ast.FPNamed p ->
      if not (is_cap_ty p.param_ty) then check_name p.param_name.txt p.param_name.span
    | Ast.FPPat (Ast.PatVar n) -> check_name n.txt n.span
    | Ast.FPPat _ -> ()
    | Ast.FPDefault (p, _) ->
      if not (is_cap_ty p.param_ty) then check_name p.param_name.txt p.param_name.span
  ) params

(** Apply a function's [@[trusted_linear(v)]] attributes: each [v] must name
    a type variable of the annotated signature that is still generic, and is
    added to [linear_ok_ids] at its FINAL representative, the id [generalize]
    is about to quantify (marking the annotation's id while the body is checked
    would lose the mark if unification linked it elsewhere).  Reserved for the
    standard library: its bodies are a trusted base, so it is kept small.  The
    gate is enforced when the driver has registered the stdlib's files
    ([stdlib_source_files]); a harness that has not (LSP, unit tests) is left
    permissive rather than risk a false error inside the stdlib itself. *)
let mark_trusted_linear_vars env (def : Ast.fn_def) ~fn_span ~fn_tvars vars =
  if vars <> [] && !stdlib_source_files <> [] && not (span_is_stdlib fn_span) then
    Err.error ~code:Err.Code.trusted_linear_reserved env.errors ~span:def.fn_name.span
      "`@[trusted_linear]` is reserved for the standard library.\n\
       Its function bodies are trusted, not checked, to use each value once. \
       To let a generic function accept a linear value, mark the parameter \
       instead: `linear x : a`."
  else
    List.iter (fun v ->
        match List.assoc_opt v fn_tvars with
        | None ->
          Err.error ~code:Err.Code.trusted_linear_invalid env.errors ~span:def.fn_name.span
            (Printf.sprintf
               "`@[trusted_linear(%s)]` names no type variable of `%s`'s signature."
               v def.fn_name.txt)
        | Some t ->
          (match repr t with
           | TVar { contents = Unbound (id, _) } ->
             Hashtbl.replace env.linear_ok_ids id ()
           | t' ->
             Err.error ~code:Err.Code.trusted_linear_invalid env.errors ~span:def.fn_name.span
               (Printf.sprintf
                  "`@[trusted_linear(%s)]`: `%s` is not generic in `%s`; the body \
                   fixed it to `%s`."
                  v v def.fn_name.txt (pp_ty t'))))
      vars

(** How a body failed to leave a signature type variable generic.
    [Tyvar_concrete t]: the body fixed it to the non-variable type [t].
    [Tyvar_aliased other]: the body unified it with [other], an
    earlier-written type variable of the same signature. *)
type tyvar_fixing =
  | Tyvar_concrete of ty
  | Tyvar_aliased of string

(** The first span at which the signature of [def] mentions type variable
    [v], searching the parameter annotations, the return annotation, and
    the bounds in source order. *)
let signature_tyvar_span (def : Ast.fn_def) v =
  let rec find (t : Ast.ty) = match t with
    | Ast.TyVar n when n.txt = v -> Some n.span
    | Ast.TyVar _ | Ast.TyNat _ | Ast.TyChan _ -> None
    | Ast.TyCon (_, ts) | Ast.TyTuple ts -> List.find_map find ts
    | Ast.TyArrow (a, b) | Ast.TyNatOp (_, a, b) ->
      (match find a with Some s -> Some s | None -> find b)
    | Ast.TyRecord fs -> List.find_map (fun (_, t) -> find t) fs
    | Ast.TyLinear (_, t) | Ast.TyScoped t | Ast.TyNeeds (t, _) | Ast.TyRefine (t, _, _) -> find t
  in
  let params = match def.fn_clauses with
    | c :: _ -> List.filter_map (function
        | Ast.FPNamed p | Ast.FPDefault (p, _) -> p.param_ty
        | Ast.FPPat _ -> None) c.Ast.fc_params
    | [] -> [] in
  let bounds = List.filter_map (fun ((n : Ast.name), _) ->
      if n.txt = v then Some n.span else None) def.fn_bounds in
  match List.find_map find (params @ Option.to_list def.fn_ret_ty) with
  | Some s -> Some s
  | None -> (match bounds with s :: _ -> Some s | [] -> None)

(** The signature type variables of [def] ([fn_tvars], as [check_fn] built
    them) that its now-checked body did not leave generic, in the order the
    signature writes them.  Only variables written in the signature are
    considered: a variable with no source occurrence there (none today, but
    a desugar-synthesised annotation would be one) is skipped. *)
let annotated_tyvar_fixings (def : Ast.fn_def) fn_tvars =
  let seen = Hashtbl.create 8 in
  let written = List.filter_map (fun (v, t) ->
      if Hashtbl.mem seen v then None
      else begin
        Hashtbl.replace seen v ();
        match signature_tyvar_span def v with
        | Some sp -> Some (v, sp, t)
        | None -> None
      end) fn_tvars in
  let ordered = List.sort (fun (_, (a : Ast.span), _) (_, (b : Ast.span), _) ->
      compare (a.start_line, a.start_col) (b.start_line, b.start_col)) written in
  let ids = Hashtbl.create 8 in
  List.filter_map (fun (v, sp, t) ->
      match repr t with
      | TError -> None
      | TVar { contents = Unbound (id, _) } ->
        (match Hashtbl.find_opt ids id with
         | Some other -> Some (v, sp, Tyvar_aliased other)
         | None -> Hashtbl.replace ids id v; None)
      | t' -> Some (v, sp, Tyvar_concrete t'))
    ordered

let rec ty_mentions_var t = match repr t with
  | TVar _ -> true
  | TCon (_, ts) | TTuple ts -> List.exists ty_mentions_var ts
  | TArrow (a, b) | TNatOp (_, a, b) -> ty_mentions_var a || ty_mentions_var b
  | TRecord fs -> List.exists (fun (_, t) -> ty_mentions_var t) fs
  | TLin (_, t) | TRefine (t, _, _) -> ty_mentions_var t
  | TError | TNat _ | TChan _ -> false

(** Reject, at its first mention in the signature, each type variable of
    [def] that its body did not leave generic: annotation type variables are
    rigid (specs/progress/2026-10-11-annotated-tyvars-rigid.md; option (a) of
    the 2026-09-18 todo, a Warning under option (b) from 2026-09-22).  Both a
    variable fixed to a concrete type and one made equal to another of the
    signature's variables are errors: each is a signature that promises
    callers a freedom the body does not give them.  Checked after the body,
    not by skolemising during it, so the error points at the signature and
    names the type the body needed. *)
let check_annotated_tyvar_fixings env (def : Ast.fn_def) fn_tvars =
  List.iter (fun (v, span, fixing) ->
      let message, note = match fixing with
        | Tyvar_concrete t ->
          let shown = pp_ty t in
          Printf.sprintf
            "The type variable `%s` in `%s`'s signature is not generic: the \
             body fixes it to `%s`, so every caller gets `%s` in its place."
            v def.fn_name.txt shown shown,
          if ty_mentions_var t then
            Printf.sprintf
              "hint: write the type the body needs in place of `%s`, or make \
               the body generic in `%s`." v v
          else
            Printf.sprintf
              "hint: write `%s` in place of `%s` if that is what you mean, or \
               make the body generic in `%s`." shown v v
        | Tyvar_aliased other ->
          Printf.sprintf
            "The type variables `%s` and `%s` in `%s`'s signature are not \
             independent: the body makes `%s` the same type as `%s`."
            other v def.fn_name.txt v other,
          Printf.sprintf
            "hint: write `%s` in place of `%s` if they are meant to be the \
             same type, or make the body generic in each." other v
      in
      Err.report env.errors
        { Err.severity = Err.Error; span; message; labels = [];
          notes = [ note ]; code = Err.Code.annotated_tyvar_fixed; fix = None })
    (annotated_tyvar_fixings def fn_tvars)

(** The path a module's own functions are registered under: the nested module
    being checked, or the entry module. *)
let own_path env =
  if env.cap_qual_prefix = "" then env.current_module else env.cap_qual_prefix

(** What [f]'s annotations say about it ([Typecheck_env.early_shape_of]).
    They are read only from inside [f]'s own module, where its type names mean
    what they mean at the definition; another module sees what pass 1 could
    read off them, or the arity. *)
let early_shape env (f : early_fn) : early_shape =
  let level = open_level + 1 in
  let env = { env with level; errors = Err.create () } in
  let own = f.ef_module = own_path env in
  match f.ef_def, f.ef_prebound with
  | _, Some sch when not own -> Declared sch
  | Some ({ Ast.fn_clauses = [ clause ]; _ } as def), _ ->
    let all = ref own and tvars = ref [] in
    let part = function
      | Some ann when own ->
        let t = with_no_caller env (fun () -> surface_ty env ~tvars ann) in
        if Err.has_errors env.errors then begin
          all := false; env.errors.Err.diagnostics <- []; fresh_var level
        end else t
      | _ -> all := false; fresh_var level in
    let params = List.map (function
        | Ast.FPNamed p | Ast.FPDefault (p, _) -> part p.Ast.param_ty
        | Ast.FPPat _ -> part None) clause.Ast.fc_params in
    let ret = part def.Ast.fn_ret_ty in
    let sch =
      generalize open_level (List.fold_right (fun p r -> TArrow (p, r)) params ret) in
    if !all then Declared sch else Partly sch
  | _ -> Partly (generalize open_level (fresh_var level))

let () = Typecheck_env.early_shape_of := early_shape

(** Check a function definition.

    Strategy:
    1. Enter a fresh generalization level.
    2. Add a monomorphic self-reference (allows recursion).
    3. Bind each parameter into the env.
    4. Infer/check the body.
    5. Leave level and generalize the function type.
    6. Return the scheme so the caller can update the env.

    [early] is the function's record when its module pre-bound it.  The body
    is checked two levels up, so that a variable at [open_level], a part of the
    type that rests on an early use, is left out of the generalization of
    step 5; [early_define] closes the scheme. *)
let check_fn ?early env (def : Ast.fn_def) fn_span : scheme =
  Typecheck_kernel.check env.errors def ~resolves_float:(fun ty ->
      match repr (surface_ty env ~tvars:(ref []) ty) with
      | TCon ("Float", []) -> true
      | _ -> false);
  (* [current_decl] is a single shared ref, not a stack — save/restore around
     the whole body so it never leaks into whatever gets checked next once
     this fn's body is done (nested fns, a later top-level decl, etc.). This
     mirrors [with_no_caller]'s save/restore pattern but restores the PREVIOUS
     caller rather than blanking to "", since [check_fn] can itself be nested
     (a closure body containing a locally-defined named fn). *)
  let saved_caller = !(env.current_decl) in
  env.current_decl := qualify_ref_name env.current_module def.fn_name.txt;
  Fun.protect ~finally:(fun () -> env.current_decl := saved_caller) (fun () ->
  let open_env = enter_level env in
  let env'    = enter_level open_env in
  (* Block-`let` Vault handles in this body; settled against the parameter
     types before generalization (see [vault_pin_frames]). *)
  with_vault_pin_frame env'.level @@ fun settle_vault_pins ->
  (* Captured BEFORE the self-bind below (which unconditionally clears any
     [local_fns] entry for this name, per [bind_var]'s shadowing discipline)
     so we know whether to restore it afterward — this fn is only a genuine
     top-level Call-recording target if it already was one; an impl method
     (checked via [check_fn] too, but never registered in [local_fns] to
     begin with) must not spuriously become one. *)
  let was_local_fn = StrMap.mem def.fn_name.txt env'.local_fns in
  (* Self-reference for recursion — a fresh var that will get unified
     with the actual type as the body is checked.
     For default-arg wrappers (multiple DFn with the same name), the full-arity
     version is processed first.  When a wrapper is checked, the function name
     is already bound to a concrete type in the environment.  In that case we
     reuse the existing binding so the wrapper body can call the full function
     at a different arity without a self-type conflict. *)
  let self_ty, env_rec =
    let sv = fresh_var env'.level in
    match early, StrMap.find_opt def.fn_name.txt env'.vars with
    | Some f, _ ->
      f.ef_state <- Checking sv;
      (sv, bind_var def.fn_name.txt (Mono sv) env')
    | None, Some (Mono (TVar _)) | None, None ->
      (sv, bind_var def.fn_name.txt (Mono sv) env')
    | None, Some existing_sch ->
      (* Already concretely typed (e.g. full-arity default-arg fn) — keep it
         so the wrapper body resolves calls at the full arity correctly. *)
      (sv, bind_var def.fn_name.txt existing_sch env')
  in
  (* The self-bind above cleared any fn_arities/local_fns entry for this name
     (shadow semantics — correct when a NESTED fn shadows a top-level fn of
     different arity).  Re-register the CURRENT def's own arity so recursive
     calls in the body are still arity-checked, against the right arity
     either way — and re-register [local_fns] so a recursive call to this
     same top-level fn is still recorded as a genuine Call reference (see
     [bind_var]'s [local_fns] shadowing-discipline comment; [check_fn] is
     only ever called for actual top-level/impl-method fns, never a nested
     local `fn`, so it is always correct to restore this membership here). *)
  let env_rec =
    let arity = match def.fn_clauses with
      | c :: _ -> List.length c.Ast.fc_params | [] -> 0 in
    { env_rec with fn_arities =
        StrMap.add def.fn_name.txt (arity, def.fn_name.span) env_rec.fn_arities;
      local_fns =
        if was_local_fn then StrMap.add def.fn_name.txt () env_rec.local_fns
        else env_rec.local_fns } in

  let sch = match def.fn_clauses with
    | [] ->
      Err.error ~code:Err.Code.internal_error env.errors ~span:fn_span
        (Printf.sprintf "Function `%s` has no clauses." def.fn_name.txt);
      Mono TError

    | [clause] ->
      (* Shared type variable mapping for this function's signature.
         Using a single ref across all param annotations, return type, and
         class constraints ensures that the same type variable name (e.g. `a`)
         in `fn foo(x : a, y : a) : a when Eq(a)` maps to the same
         unification variable everywhere. *)
      let fn_tvars = ref [] in
      let diag_mark = Err.mark env.errors in

      (* Pre-register explicit bound type variables from fn_bounds and build
         bound constraints.  Bounds like [s : ConnState] pre-register `s` in
         fn_tvars so that param annotations referencing `s` (e.g.
         Handle(Conn, s)) share the same unification variable. *)
      let bound_constraints =
        List.filter_map (fun ((var_name : Ast.name), bound_surface) ->
            let tv = match List.assoc_opt var_name.txt !fn_tvars with
              | Some t -> t
              | None ->
                let fv = fresh_var env'.level in
                fn_tvars := (var_name.txt, fv) :: !fn_tvars;
                fv
            in
            match bound_surface with
            | Ast.TyNat _ -> Some (CTNatBound tv)
            | Ast.TyCon (n, []) ->
              if n.txt = "Nat" then Some (CTNatBound tv)
              else if StrMap.mem n.txt env.interfaces
              then (record_use n.txt n.span env; Some (CInterface (n.txt, tv)))
              else begin
                (* Validate that the ADT exists in scope *)
                match lookup_type n.txt env with
                | None ->
                  Err.error ~code:Err.Code.invalid_type_bound env.errors ~span:n.span
                    (Printf.sprintf
                       "Bound `%s` is not a known ADT or interface name."
                       n.txt);
                  None
                | Some _ -> Some (CADTBound (n.txt, tv))
              end
            | _ ->
              Err.error ~code:Err.Code.invalid_type_bound env.errors ~span:var_name.span
                (Printf.sprintf
                   "Bound `%s` on type variable `%s` must be an ADT name, \
                    interface name, or `Nat`."
                   (Ast.show_ty bound_surface) var_name.txt);
              None
          ) def.fn_bounds
      in

      (* Bind parameters *)
      report_duplicate_fn_params env' clause.fc_params;
      let param_tys, body_env =
        List.fold_right (fun fp (tys, env) ->
            match fp with
            | Ast.FPNamed p ->
              let t = match p.param_ty with
                | Some ann -> surface_ty env' ~tvars:fn_tvars ann
                | None -> fresh_var env'.level
              in
              if p.param_lin = Ast.Linear || p.param_lin = Ast.Affine then mark_linear_ok env' t;
              let effective_lin = match p.param_lin with
                | Ast.Ghost -> Ast.Unrestricted
                | Ast.Unrestricted ->
                  (match repr t with
                   | t when held_lin env' t <> Ast.Unrestricted -> held_lin env' t
                   (* A session-channel parameter (`ch : Chan(Role, Proto)`)
                      resolves to a [TLin] wrapper.  Track it as AFFINE so a
                      RE-READ of the endpoint inside the body is caught (F7 hole
                      b) while a channel parameter merely declared and never
                      driven stays legal — the create-and-drop leniency the
                      session corpus already relies on for endpoints (a param at
                      a mid-protocol state is not required to be consumed; only
                      the `End`-drop of a LET-bound channel is an error, handled
                      in [infer_block]).  Full linear consumption of endpoints is
                      the stricter F6 direction, deliberately out of scope. *)
                   | TLin (lin, _) when lin <> Ast.Unrestricted -> Ast.Affine
                   | _ -> Ast.Unrestricted)
                | lin -> lin
              in
              (* Track the linear param at its inner (unwrapped) type. *)
              let bind_ty = match repr t with TLin (_, inner) -> inner | _ -> t in
              let env' = match effective_lin with
                | Ast.Unrestricted ->
                  (* Register per-field linear sentinels for a record-typed param
                     with `linear`/`affine` fields (L3): mirrors [bind_lam_param]
                     so a top-level `fn f(p : Rec)` tracks `p.field` double-use as
                     an ERROR, not a warning — previously only let-bound and lambda
                     params registered these, so fn-param field linearity was
                     silently warning-only. *)
                  let env1 = bind_var ~span:p.param_name.span p.param_name.txt (Mono t) env in
                  bind_linear_field_sentinels p.param_name.txt t env1
                | lin              -> bind_linear ~span:p.param_name.span p.param_name.txt lin bind_ty env
              in
              (t :: tys, env')
            | Ast.FPPat (Ast.PatVar name) ->
              (* Single variable pattern — trivially named.  Its type is not
                 known yet, so its linearity is decided at the body's close. *)
              let t = fresh_var env'.level in
              let env' = bind_pending ~span:name.span name.txt t env in
              (t :: tys, env')
            | Ast.FPPat pat ->
              (* Complex pattern parameter: should have been desugared into a
                 match, but handle gracefully by binding inferred pattern vars *)
              let t = fresh_var env'.level in
              let pat_bindings, _ = infer_pattern env pat in
              let env' = bind_vars pat_bindings env in
              (t :: tys, env')
            | Ast.FPDefault (p, _) ->
              (* Default should have been expanded by desugar; handle gracefully *)
              let t = match p.param_ty with
                | Some ann -> surface_ty env' ~tvars:fn_tvars ann
                | None -> fresh_var env'.level
              in
              let env' = bind_var p.param_name.txt (Mono t) env in
              (t :: tys, env')
          ) clause.fc_params ([], env_rec)
      in

      (* Proof-cap mint gate context: the body is inside a PUBLIC fn iff fn_vis
         is Public. Set on body_env so the `mint_cap` EApp special-case can
         require declaring-module + public provenance. Lambdas inherit this
         (they don't call check_fn); nested named fns/modules reset it via their
         own check_fn. *)
      let body_env = { body_env with cur_fn_public = (def.fn_vis = Ast.Public);
        in_logical_predicate = false; in_proof_hints = List.mem "lemma" def.fn_attrs } in

      (* `@[trusted_linear(v)]` (specs/progress/2026-09-18-linear-map.md): the
         stdlib's LinearMap kernel.  Callers may instantiate the signature's
         type variable [v] with a linear type (marked below, once the scheme's
         variable is final); the body's pattern bindings take linearity from
         their own types only, and its moving each [v] exactly once is reviewed,
         not checked. *)
      let trusted_vars =
        List.filter_map (fun a ->
            let pre = "trusted_linear:" in
            let n = String.length pre in
            if String.length a > n && String.sub a 0 n = pre
            then Some (String.sub a n (String.length a - n)) else None)
          def.fn_attrs
      in
      let body_env =
        if trusted_vars = [] then body_env
        else { body_env with trusted_linear_body = true } in

      (* `@[net_dest(p)]`: parameter [p] carries a URL destination, so a
         host-scoped caller's argument is checked against its scope
         (specs/2026-11-09-host-scoped-network-capabilities-design.md §4).
         What the body does with [p] is checked on the compile path
         (lib/tir/net_scope.ml); here only that [p] names a parameter. *)
      (match March_caps.Net_dest.net_dest_attr def.fn_attrs with
       | None -> ()
       | Some p ->
         let names =
           match def.fn_clauses with
           | c :: _ ->
             List.filter_map (function
                 | Ast.FPNamed prm | Ast.FPDefault (prm, _) -> Some prm.Ast.param_name.txt
                 | Ast.FPPat (Ast.PatVar n) -> Some n.txt
                 | Ast.FPPat _ -> None) c.Ast.fc_params
           | [] -> []
         in
         if not (List.mem p names) then
           Err.error ~code:Err.Code.cap_host_annotation env.errors
             ~span:def.fn_name.span
             (Printf.sprintf
                "`@[net_dest(%s)]` on `%s` names no parameter: `%s` should be \
                 the parameter that carries the URL.\n\
                 hint: the parameters are %s."
                p def.fn_name.txt p
                (if names = [] then "unnamed patterns"
                 else String.concat ", " (List.map (fun n -> "`" ^ n ^ "`") names))));

      (* ── A set-valued `@[measure]` body is LOGIC, not code ──────────────────
         (specs/2026-09-13-set-refinements-design.md §4.4, plan §2.1 option 1.)
         Its body may use the refinement checker's set vocabulary — `union`,
         `inter`, `diff`, `singleton`, `member`, `subset`, `empty` — which are
         not functions anywhere else.  They are bound here, for THIS body only,
         at the obvious types over the builtin `Set(a)` constructor, so the
         body typechecks without those names leaking into ordinary code.  The
         refinement checker separately rejects any expression-position CALL of
         such a measure, since it has no runtime meaning. *)
      let body_env =
        let rec is_set_ty = function
          | Ast.TyRefine (b, _, _) | Ast.TyLinear (_, b) -> is_set_ty b
          | Ast.TyCon ({ Ast.txt = "Set"; _ }, [ _ ]) -> true
          | _ -> false
        in
        if List.mem "measure" def.fn_attrs
           && (match def.fn_ret_ty with Some t -> is_set_ty t | None -> false)
        then begin
          let poly1 f =
            let a = fresh_var 0 in
            let id = match a with TVar r -> (match !r with Unbound (id, _) -> id | _ -> 0) | _ -> 0 in
            Poly ([ id ], [], f a)
          in
          let t_set a = TCon ("Set", [ a ]) in
          let t_bool = TCon ("Bool", []) in
          bind_vars
            [ ("union", poly1 (fun a -> TArrow (t_set a, TArrow (t_set a, t_set a))));
              ("inter", poly1 (fun a -> TArrow (t_set a, TArrow (t_set a, t_set a))));
              ("diff", poly1 (fun a -> TArrow (t_set a, TArrow (t_set a, t_set a))));
              ("singleton", poly1 (fun a -> TArrow (a, t_set a)));
              ("member", poly1 (fun a -> TArrow (a, TArrow (t_set a, t_bool))));
              ("subset", poly1 (fun a -> TArrow (t_set a, TArrow (t_set a, t_bool))));
              ("empty", poly1 (fun a -> t_set a));
              (* A list's elements, the predicate vocabulary's [elts]: a
                 HAMT branch's collision bucket is a [List(a)]. *)
              ("elts", poly1 (fun a -> TArrow (TCon ("List", [ a ]), t_set a))) ]
            body_env
        end
        else body_env
      in

      (* Record each named parameter's type in the type map *)
      List.iter2 (fun fp pty ->
          match fp with
          | Ast.FPNamed p ->
            Hashtbl.replace env.type_map p.param_name.span (repr pty)
          | Ast.FPPat (Ast.PatVar name) ->
            Hashtbl.replace env.type_map name.span (repr pty)
          | Ast.FPPat _ -> ()
          | Ast.FPDefault (p, _) ->
            Hashtbl.replace env.type_map p.param_name.span (repr pty)
        ) clause.fc_params param_tys;

      (* Process the when-clause: distinguish class constraints from guards.
         A class constraint looks like `ECon("Eq", [EVar "a"])` where "Eq"
         is a known interface name.  Such guards are treated as type-class
         constraints added to the function scheme rather than checked as Bool
         expressions. *)
      let class_constraints =
        match clause.fc_guard with
        | None -> []
        | Some (Ast.ECon (iface_name, args, bound_sp))
          when StrMap.mem iface_name.txt env.interfaces ->
          (* It's a class constraint: Eq(a), Ord(b), etc. *)
          record_use iface_name.txt iface_name.span env;
          Hashtbl.replace env.decl_sites
            ("when:" ^ def.fn_name.txt ^ "|" ^ iface_name.txt) bound_sp;
          List.filter_map (fun arg ->
              match arg with
              | Ast.EVar v ->
                let ty = match List.assoc_opt v.txt !fn_tvars with
                  | Some t -> t
                  | None   ->
                    (* Not a signature type-variable name (e.g. the annotation
                       type-var `a` in `fn f(x : a) when Eq(a)`, or a bound
                       `[s : I]`).  In `fn same(a, b) when Eq(a)` the `a` names
                       a VALUE PARAMETER whose type is a fresh var bound in
                       body_env — resolve to THAT type so the constraint rides
                       on the parameter's own type variable and is re-checked at
                       call sites (finding 15).  Only if the name is neither a
                       signature type var nor a bound value do we fall back to a
                       fresh, registered placeholder. *)
                    (match lookup_var v.txt body_env with
                     | Some (Mono t) -> t
                     | Some (Poly (_, _, t)) -> t
                     | None ->
                       let fv = fresh_var env'.level in
                       fn_tvars := (v.txt, fv) :: !fn_tvars;
                       fv)
                in
                Some (CInterface (iface_name.txt, ty))
              | _ -> None
            ) args
        | Some g ->
          (* Normal expression guard: type-check it as Bool *)
          check_expr body_env g t_bool
            ~reason:(Some (RBuiltin "Function guards must be Bool."));
          []
      in

      (* Check or infer the body, sharing fn_tvars with the return annotation.
         Under [with_deferred_pending]: a lambda argument whose parameter type
         a later argument fixes is judged once the body is solved. *)
      (* A computation theorem is a March Bool expression. Check the whole
         expression, including branches that normalization won't visit. *)
      (match def.fn_ret_ty with
       | Some (Ast.TyRefine (_, _, p)) when (List.mem "by_reduction" def.fn_attrs || List.mem "symbolic" def.fn_attrs) && List.mem "lemma" def.fn_attrs ->
         check_expr {body_env with in_symbolic_predicate = List.mem "symbolic" def.fn_attrs}
           p t_bool ~reason:(Some (RBuiltin "lemma predicate must be Bool"))
       | _ -> ());
      let body_ty = with_deferred_pending body_env @@ fun () -> match def.fn_ret_ty with
        | Some ann ->
          let expected = surface_ty env' ~tvars:fn_tvars ann in
          check_expr body_env clause.fc_body expected
            ~reason:(Some (RFnReturn (def.fn_name.txt, fn_span)));
          expected
        | None ->
          let t = infer_expr body_env clause.fc_body in
          (* A fn that RETURNS a Vault handle without saying what the table
             holds must not hand every caller a freshly-instantiated element
             type — that is the same erasure as an unannotated `let`, moved
             one call frame out.  Annotating the return (`: Vault(v)`) is the
             deliberate opt-out and is what the handle factories
             (Vault.new/open/whereis) use.  See
             [demote_vault_handle_vars]. *)
          demote_vault_handle_vars t;
          t
      in

      (* Check linear params were all consumed *)
      let param_names = List.filter_map (function
          | Ast.FPNamed p -> Some p.param_name.txt
          | Ast.FPDefault (p, _) -> Some p.param_name.txt
          | Ast.FPPat _ -> None) clause.fc_params in
      let param_sentinels =
        List.filter_map (fun le ->
            match String.index_opt le.le_name '#' with
            | Some i when List.mem (String.sub le.le_name 0 i) param_names -> Some le.le_name
            | _ -> None) body_env.lin in
      check_linear_all_consumed body_env ~scope_span:fn_span (param_names @ param_sentinels);
      let pat_var_names = List.filter_map (function
          | Ast.FPPat (Ast.PatVar n) -> Some n.txt
          | _ -> None) clause.fc_params in
      judge_pending ~defer:false body_env ~scope_span:fn_span
        (List.filter (fun le -> List.mem le.le_name (param_names @ pat_var_names))
           body_env.lin);

      (* Every parameter holding an opted-in type variable must be marked
         ([check_opt_in_params]).  A function-typed parameter (`f : a -> Int`)
         holds no [a]; a [@[trusted_linear]] body is reviewed, not checked. *)
      if trusted_vars = [] then
        check_opt_in_params body_env ~fn_name:def.fn_name.txt
          (List.concat (List.map2 (fun fp t ->
               match fp with
               | Ast.FPNamed p | Ast.FPDefault (p, _) -> [(p, t)]
               | Ast.FPPat _ -> [])
               clause.fc_params param_tys));

      (* Warn about unrestricted params not referenced in the body.  Not for
         a `@[lemma]`: it never runs, and a parameter its theorem names is
         the point of it (reflection design §4.1). *)
      if not (List.mem "lemma" def.fn_attrs) then
        warn_unused_params env clause.fc_params clause.fc_body fn_span;

      (* cap_result_discarded: what a caller discarding this function's
         result would be discarding, and [main]'s own result. *)
      if is_cap_result_ty body_ty then begin
        Hashtbl.replace cap_fn_leaves def.fn_name.span
          (Some (cap_leaves body_env clause.fc_body));
        if def.fn_name.txt = "main" then
          note_cap_discard ~main:true body_env clause.fc_body body_ty
      end else Hashtbl.replace cap_fn_leaves def.fn_name.span None;
      let fn_ty =
        List.fold_right (fun pt acc -> TArrow (pt, acc)) param_tys body_ty
      in
      (* Record the function's overall type at the function name's span *)
      Hashtbl.replace env.type_map def.fn_name.span (repr fn_ty);
      (* Unify self_ty so recursive calls get the correct type *)
      unify env' ~span:fn_span self_ty fn_ty;

      (* A signature type variable the body fixed is a signature that claims
         more genericity than the function has; say so at the definition,
         rather than leaving the first caller at another type to report a
         mismatch at the call.  Skipped when the body reported an error: its
         unifications are then unreliable evidence of what the author meant. *)
      settle_fields env ~span:fn_span;
      if not (Err.error_since env.errors diag_mark) then begin
        check_annotated_tyvar_fixings env def !fn_tvars;
        (* The uses the type rests on can still fix a variable: look again
           once they are settled. *)
        if !fn_tvars <> [] && not (Err.error_since env.errors diag_mark) then
          Option.iter (fun f ->
              f.ef_on_close <-
                Some (fun () -> check_annotated_tyvar_fixings env def !fn_tvars)) early
      end;

      (* Generalize; attach bound constraints and any when-clause class constraints *)
      let all_constraints = bound_constraints @ class_constraints in
      mark_trusted_linear_vars env def ~fn_span ~fn_tvars:!fn_tvars trusted_vars;
      settle_vault_pins param_tys;
      let base_sch = generalize open_env.level fn_ty in
      lift_pending_constraints env open_env.level @@
      (match all_constraints with
       | [] -> base_sch
       | cs  ->
         match base_sch with
         | Poly (ids, existing_cs, t) -> Poly (ids, cs @ existing_cs, t)
         | Mono t ->
           (* Collect ids of quantified vars referenced in constraints so they
              are properly generalized even when not referenced in the type *)
           let constraint_tv = function
             | CInterface (_, tv) | CADTBound (_, tv) | CTNatBound tv -> Some tv
             | CNum tv | CAdd tv | COrd tv | CField (tv, _, _) -> Some tv
           in
           let extra_ids = List.filter_map (fun c ->
               match constraint_tv c with
               | None -> None
               | Some tv ->
                 (match repr tv with
                  | TVar r ->
                    (match !r with
                     | Unbound (id, l) when l > open_env.level -> Some id
                     | _ -> None)
                  | _ -> None)
             ) cs in
           Poly (extra_ids, cs, t))

    | _ ->
      (* Multi-clause fn — desugar pass should have eliminated these *)
      Err.error ~code:Err.Code.internal_error env.errors ~span:fn_span
        (Printf.sprintf
           "Internal error: fn `%s` has multiple clauses after desugaring."
           def.fn_name.txt);
      Mono TError
  in

  ignore (leave_level env');
  sch)

(** [impl_matches_ty impl_ty target_ty] returns true if [target_ty] could be
    satisfied by an implementation typed as [impl_ty].  Free unification
    variables in [impl_ty] (from parameterised impls like [List(a)]) are
    treated as wildcards that match any type. *)
let rec impl_matches_ty impl_ty target_ty =
  match repr impl_ty, repr target_ty with
  | TVar _, _ -> true  (* polymorphic impl var — matches anything *)
  | _, TVar _ -> false (* target still unresolved — cannot confirm *)
  | TCon (n1, as1), TCon (n2, as2)
    when n1 = n2 && List.length as1 = List.length as2 ->
    List.for_all2 impl_matches_ty as1 as2
  | TArrow (a1, b1), TArrow (a2, b2) ->
    impl_matches_ty a1 a2 && impl_matches_ty b1 b2
  | TTuple ts1, TTuple ts2 when List.length ts1 = List.length ts2 ->
    List.for_all2 impl_matches_ty ts1 ts2
  | TRecord f1, TRecord f2
    when List.map fst f1 = List.map fst f2 ->
    List.for_all2 (fun (_, t1) (_, t2) -> impl_matches_ty t1 t2) f1 f2
  | TLin (_, t1), TLin (_, t2) -> impl_matches_ty t1 t2
  | TError, _ | _, TError -> true
  | a, b -> a = b

(** Pre-register an interface implementation's SHAPE (pass 1) so that
    CInterface constraints from modules checked earlier in the unit can be
    discharged against impls declared in modules checked later.  Conversion
    is lenient — [impl_matches_ty] only compares constructor names and
    shapes, so unresolved type names are embedded as-is rather than resolved
    against the (still incomplete) pass-1 environment.  The full registration
    with properly instantiated types still happens in check_decl's DImpl
    case; duplicates are harmless because discharge uses List.exists. *)
(* Do two impl HEAD types OVERLAP — i.e. is there a substitution of their free
   type variables making them equal?  This is the coherence-overlap test
   (T-ImplCoherent), covering BOTH Stage 1 (exact / alpha-equal heads: two
   `impl Speak(Dog)`, or `impl Show(List(a))` × 2) AND Stage 2 (parametric:
   `impl Show(List(a))` vs `impl Show(List(Int))` overlap with `a ↦ Int`).
   Non-overlapping: `Dog`/`Cat`, `List(a)`/`Option(a)` (different head ctor),
   `Pair(a,a)`/`Pair(Int,Bool)` (`a` can't be both).

   PURE and non-mutating: it never touches the stored heads' [TVar] refs — a
   local id-keyed substitution stands in for unification, so a var bound once
   must match consistently on every later occurrence (that is what rejects the
   `Pair(a,a)` row).  Both heads carry DISTINCT fresh var ids (from
   [lenient_ty]/[surface_ty]), so their bindings never collide. *)
let types_overlap (a0 : ty) (b0 : ty) : bool =
  let subst : (int, ty) Hashtbl.t = Hashtbl.create 8 in
  let rec go t1 t2 =
    let t1 = repr t1 and t2 = repr t2 in
    match t1, t2 with
    | TVar r1, _ ->
      (match !r1 with
       | Unbound (id, _) ->
         (match Hashtbl.find_opt subst id with
          | Some bound -> go bound t2
          | None -> Hashtbl.replace subst id t2; true)
       | Link _ -> go t1 t2)
    | _, TVar r2 ->
      (match !r2 with
       | Unbound (id, _) ->
         (match Hashtbl.find_opt subst id with
          | Some bound -> go t1 bound
          | None -> Hashtbl.replace subst id t1; true)
       | Link _ -> go t1 t2)
    | TCon (n1, a1), TCon (n2, a2) ->
      n1 = n2 && List.length a1 = List.length a2 && List.for_all2 go a1 a2
    | TTuple l1, TTuple l2 ->
      List.length l1 = List.length l2 && List.for_all2 go l1 l2
    | TRecord f1, TRecord f2 ->
      List.length f1 = List.length f2
      && List.for_all2 (fun (n1, x1) (n2, x2) -> n1 = n2 && go x1 x2) f1 f2
    | TArrow (p1, r1), TArrow (p2, r2) -> go p1 p2 && go r1 r2
    | TLin (_, x1), TLin (_, x2) -> go x1 x2
    | TLin (_, x1), _ -> go x1 t2
    | _, TLin (_, x2) -> go t1 x2
    | TNat n1, TNat n2 -> n1 = n2
    | TError, _ | _, TError -> false
    | _ -> t1 = t2
  in go a0 b0

let register_impl_shape ?(decl_module="") ?(own_types=[]) env (idef : Ast.impl_def) =
  let module M = Map.Make (String) in
  let tvars = ref M.empty in
  let rec lenient_ty (t : Ast.ty) : ty =
    match t with
    | Ast.TyVar n ->
      (match M.find_opt n.txt !tvars with
       | Some v -> v
       | None ->
         let v = fresh_var 1 in
         tvars := M.add n.txt v !tvars;
         v)
    | Ast.TyCon (n, args) when Typecheck_nominal.ref_identity n <> None ->
      TCon (Option.get (Typecheck_nominal.ref_identity n), List.map lenient_ty args)
    | Ast.TyCon (n, args)  ->
      let args' = List.map lenient_ty args in
      (* Expand a record type name to its structural form, exactly as
         [surface_ty] (and so [check_decl]'s DImpl handler) does. Without this,
         an impl on a record type is registered here under the NOMINAL name
         (`TCon "T"`) while the dispatch site sees the structural record
         (`TRecord [...]`); they don't unify, so `impl Iface(Record)` is invisible
         to a call in a module checked before the impl's own module — which is
         exactly the cross-module / multi-file case. Variant types are unaffected
         (they are not in [env.records] and stay nominal) — except a variant
         whose bare name collides with a record from another module, which
         [name_is_variant] guards against exactly as [surface_ty] does. *)
      (match StrMap.find_opt n.txt env.records with
       | Some (params, field_decls)
         when List.length params = List.length args'
              && record_expandable env n.txt ->
         let saved = !tvars in
         List.iter2 (fun pname arg -> tvars := M.add pname arg !tvars) params args';
         let flds = List.map (fun (fn, fty) -> (fn, lenient_ty fty)) field_decls in
         tvars := saved;
         TRecord (List.sort (fun (a, _) (b, _) -> String.compare a b) flds)
       | _ -> TCon (n.txt, args'))
    | Ast.TyArrow (a, b)   -> TArrow (lenient_ty a, lenient_ty b)
    | Ast.TyTuple ts       -> TTuple (List.map lenient_ty ts)
    | Ast.TyRecord fs      ->
      TRecord (List.map (fun ((n : Ast.name), ft) -> (n.txt, lenient_ty ft)) fs)
    | Ast.TyLinear (l, t') -> TLin (l, lenient_ty t')
    | Ast.TyScoped t' | Ast.TyNeeds (t', _) -> lenient_ty t'
    | Ast.TyNat _ | Ast.TyNatOp _ | Ast.TyChan _ -> fresh_var 1
    | Ast.TyRefine (base, _, _) -> lenient_ty base
  in
  let inst_ty = lenient_ty idef.impl_ty in
  let bounds = List.concat_map (fun ((name : Ast.name), ts) ->
      List.map (fun t -> name.txt, lenient_ty t) ts) idef.impl_constraints in
  let key = idef.impl_iface.txt in
  let sp  = idef.impl_iface.span in
  let lst = Option.value ~default:[] (StrMap.find_opt key env.impls) in
  (* Resolve the head type's DECLARING MODULE (verified 2026-07-20):
     - qualified head "Mod.T" → the "Mod" prefix (the type's real module,
       regardless of where the impl is written — keeps orphan impls colliding);
     - bare head "T" declared locally by the impl's own module → decl_module
       ([decl_module ^ ".T"] is registered in env.types by the pass-1 prebind);
       the ENTRY module's own types are bound under their bare names only
       until pass 1b, so its call site names them in [own_types] instead.
       Without that the entry's `impl Eq(Event)` had no module, and was
       reported as overlapping another module's `Event` (a stdlib module
       checked as the entry: swim_driver against JsonStream.Event);
     - otherwise None → conservative (treated as overlapping, no false negative,
       e.g. two modules both implementing the SAME imported type). *)
  let head_type_module =
    match idef.impl_ty with
    | Ast.TyCon (n, _) ->
      let name = n.txt in
      (match String.rindex_opt name '.' with
       | Some i -> Some (String.sub name 0 i)
       | None ->
         if decl_module <> ""
            && (StrMap.mem (decl_module ^ "." ^ name) env.types
                || List.mem name own_types)
         then Some decl_module
         else None)
    | _ -> None
  in
  let modules_distinct m1 m2 =
    match m1, m2 with Some a, Some b -> a <> b | _ -> false in
  (* Declaring-module coherence relaxation (FQN dispatch, all stages landed):
     two same-short-name types declared in DIFFERENT modules are genuinely
     distinct, so each may implement the SAME interface without overlapping.
     This is sound for EVERY interface — not just the type-dispatched built-ins
     Eq/Ord/Show/Hash — because Stage 3 taught the native backend to give each
     colliding type a globally-unique runtime tag, force uniform Boxed repr,
     mangle each impl to a module-qualified symbol, and route ambiguous call
     sites through a generated runtime tag-switch dispatch fn; the interpreter
     qualifies iface_method_tbl the same way. A general interface therefore
     dispatches on the value's real type in BOTH backends (verified
     `from-A`/`from-B` — accept/t89, test/imports/speak_collision_native).

     This relaxation is now UNCONDITIONAL — no residual ctor-sharing carve-out.
     Even when the two colliding types ALSO share a constructor NAME (a "double
     collision", e.g. both `type Thing = Shared | …`), the constructor module-
     qualified identity plan resolves ctor identity upstream: native
     ECon/pattern-match qualify a colliding type's ctor key with its declaring
     module, and the interpreter qualifies the VCon tag the same way, so the
     backends and interpreter route each module's `Shared` to its OWN impl body
     (was the interim Task-6b `ctor_sets_disjoint` stopgap, removed at this
     plan's flag-day; verified accept/t90,
     test/imports/speak_double_collision_native). See
     specs/plans/2026-07-20-fqn-impl-dispatch-identity.md. *)
  (* Coherence (T-ImplCoherent), Stage 1 exact overlap: at most ONE impl per
     (interface, type-head).  A second impl whose head is alpha-equal to an
     already-registered one is a compile error — this is what makes the two
     backends agree by construction (interp's last-write-wins `impl_tbl` vs the
     monomorphizer's list order would otherwise run DIFFERENT method bodies).
     [register_impl_shape] runs per-impl across the Pass-1 folds and may see the
     SAME impl twice (nested/entry re-registration), so distinguish by SPAN:
     same span = re-registration (no-op); different span = genuine duplicate. *)
  (* A DIFFERENT-span USER entry whose head OVERLAPS this one is a coherence
     violation (exact duplicate OR parametric overlap); our own entry (same
     span, from a Pass-1 re-registration) is not.  Built-in impls live in
     [env.impls] too (seeded with [dummy_span] by [base_env]) but are SKIPPED
     here: a user impl on a primitive (`impl Eq(Int)`) coexisting with the
     built-in is the pre-existing behavior and is heavily used by the interface-
     machinery test fixtures — rejecting it (DECIDE-1) is deferred as a follow-on
     so this ships without that disruptive change. *)
  match List.find_opt
          (fun (t, s, m_old, _) ->
             s <> sp && s <> Ast.dummy_span
             && types_overlap t inst_ty
             && not (modules_distinct m_old head_type_module))
          lst with
  | Some (_, prev_sp, _, _) ->
    (* A generated impl (a `derive`, `@[endpoints]`) carries a span with no
       source file; naming its "position" printed `<none>:29:266475457`. *)
    let where =
      if prev_sp.Ast.file = "" || prev_sp.Ast.file = "<none>" then
        "a generated implementation"
      else
        Printf.sprintf "the implementation at %s:%d:%d"
          prev_sp.Ast.file prev_sp.Ast.start_line prev_sp.Ast.start_col
    in
    Err.error ~code:Err.Code.overlapping_impl env.errors ~span:sp
      (Printf.sprintf
         "Overlapping implementation: `impl %s(%s)` conflicts with %s — \
          their heads overlap.\n\
          A type may implement an interface at most once (coherence). If you \
          meant a different behavior, wrap the type in a newtype and implement \
          the interface on that."
         key (pp_ty inst_ty) where);
    env   (* keep the first impl — deterministic *)
  | None ->
    (* No conflict. Register (unless our own same-span entry is already present
       from a Pass-1 re-registration, in which case this is a no-op). *)
    if List.exists (fun (t, s, _, _) -> s = sp && types_overlap t inst_ty) lst
    then env
    else { env with impls =
             StrMap.add key ((inst_ty, sp, head_type_module, bounds) :: lst) env.impls }

(** Register the impls of the module at [path] and of every module in it, so
    that a use anywhere in the program finds them whatever the order modules
    are checked in.  Only the first level was registered: a nested module's
    impls were found from the entry, and not when the same code was a library,
    one level further down. *)
let rec register_module_impls ~path env decls =
  List.fold_left (fun env d -> match d with
      | Ast.DImpl (idef, _) -> register_impl_shape env idef ~decl_module:path
      | Ast.DMod (n, _, inner, _) ->
        register_module_impls ~path:(path ^ "." ^ n.Ast.txt) env inner
      | _ -> env) env decls

(** Pre-register a forward-reference interface declared in [prefix]: its name
    (qualified `Mod.Iface` AND bare `Iface`) plus each method (qualified and
    bare) with an interface-constrained scheme, so a sibling module's `impl` /
    method call resolves even when that module is checked before the interface's
    own module. Shared by the pre-passes of [check_module_core] and
    [check_module_with_env] so the two cannot diverge — a divergence here (the
    incremental pass omitted interfaces entirely) previously hid sibling
    interfaces from the LSP's per-file analysis ("Unknown interface"). *)
let prebind_interface_decl ~prefix (idef : Ast.interface_def) (e : env) : env =
  let iface_qname = prefix ^ "." ^ idef.iface_name.txt in
  let iface_sname = idef.iface_name.txt in
  let e1 = if StrMap.mem iface_qname e.interfaces then e
           else { e with interfaces = StrMap.add iface_qname idef e.interfaces } in
  let e1 = if StrMap.mem iface_sname e1.interfaces then e1
           else { e1 with interfaces = StrMap.add iface_sname idef e1.interfaces } in
  if StrMap.mem (prefix ^ "." ^ idef.iface_name.txt ^ "." ^
                 (match idef.iface_methods with m :: _ -> m.md_name.txt | [] -> ""))
       e.vars
  then e1  (* already bound — skip to avoid duplicate work *)
  else
  List.fold_left (fun e (m : Ast.method_decl) ->
    let full_qualified = prefix ^ "." ^ idef.iface_name.txt ^ "." ^ m.md_name.txt in
    let iface_qualified = idef.iface_name.txt ^ "." ^ m.md_name.txt in
    if StrMap.mem full_qualified e.vars then e
    else begin
      let tmp_errors = Err.create () in
      let tmp_env = { e with errors = tmp_errors } in
      let a = fresh_var 1 in
      let tvars = ref [(idef.iface_param.txt, a)] in
      (* Prebinding an interface method's own signature has no enclosing
         function either — see [with_no_caller]. [tmp_env] shares [refs] and
         [current_decl] with [e] (record-copy, not clone of the ref cells),
         so blanking through [tmp_env] is equally visible to the [TyCon]
         hook. *)
      let ty = with_no_caller tmp_env (fun () -> surface_ty tmp_env ~tvars m.md_ty) in
      let a_id = match a with
        | TVar r -> (match !r with Unbound (id, _) -> id | _ -> 0)
        | _ -> 0
      in
      let base_sch = generalize 0 ty in
      let sch = match base_sch with
        | Poly (ids, cs, t) -> Poly (ids, CInterface (idef.iface_name.txt, a) :: cs, t)
        | Mono t -> Poly ([a_id], [CInterface (idef.iface_name.txt, a)], t)
      in
      (* Both dotted keys bound here ([full_qualified] = "Mod.Iface.method",
         [iface_qualified] = "Iface.method") are genuine function bindings —
         an interface method, never a [DLet] value — so both are also
         registered in [qual_fn_names]. This is a THIRD source of qualified
         function names (alongside [Ast.DMod] exports and registry [ExFn]
         entries): call syntax like `Show.show(x)` normalizes to
         [Ast.EVar "Show.show"] (the [Ast.EApp (Ast.EField (Ast.ECon ...))]
         rule) and resolves straight out of [env.vars] here, bypassing both
         of the other two sources entirely — so without this, the [EVar]
         reference-recording hook's [qual_fn_names] gate would wrongly treat
         every qualified interface-method call as non-function-backed and
         silently drop it. See [qual_fn_names]'s doc comment. *)
      let e1 = { e with vars = StrMap.add full_qualified sch e.vars;
                        qual_fn_names = StrMap.add full_qualified () e.qual_fn_names } in
      let e1 = if StrMap.mem iface_qualified e1.vars then e1
               else { e1 with vars = StrMap.add iface_qualified sch e1.vars;
                              qual_fn_names = StrMap.add iface_qualified () e1.qual_fn_names } in
      if StrMap.mem m.md_name.txt e1.vars then e1
      else { e1 with vars = StrMap.add m.md_name.txt sch e1.vars;
                     gated_shadowed = note_gated_rebind m.md_name.txt e1.gated_shadowed }
    end
  ) e1 idef.iface_methods

(* Resolve conditional impls without unifying their stored head variables:
   those variables are shared by every use site. Bounds use the same variable
   ids as the head, so a local substitution specialises them for this call. *)
let interface_satisfied env iface target =
  let rec strip t = match repr t with TLin (_, t) -> strip t | t -> t in
  let within_size_budget ty =
    let remaining = ref 4096 in
    let rec visit t =
      decr remaining;
      !remaining >= 0 && match strip t with
      | TCon (_, ts) | TTuple ts -> List.for_all visit ts
      | TArrow (a, b) -> visit a && visit b
      | TRecord fs -> List.for_all (fun (_, t) -> visit t) fs
      | _ -> true
    in
    visit ty
  in
  let failed = Hashtbl.create 16 in
  let rec satisfies depth seen iface target =
    let target = strip target in
    match target with
    | TVar _ | TError -> true
    | _ when depth >= 128 || not (within_size_budget target) -> false
    | TTuple ts when iface = "Eq" -> List.for_all (satisfies depth seen iface) ts
    (* Ord only through 5-tuples: the prelude's per-arity impls are what
       compiled `compare` and `<` dispatch to. *)
    | TTuple ts when iface = "Ord" && List.length ts >= 2 && List.length ts <= 5 ->
      List.for_all (satisfies depth seen iface) ts
    | _ ->
      let key = iface ^ ":" ^ pp_ty target in
      (* Expanding bounds need not repeat an obligation. A proof budget
         terminates those too; memoising failures prevents duplicate registered
         heads from turning a failed search into exponential work. Depth
         and the active obligations are part of the key: both affect which
         proofs remain available. *)
      if List.mem key seen || Hashtbl.mem failed (key, depth, seen) then false
      else
        let failure_key = key, depth, seen in
        let seen = key :: seen in
        let matches (head, _, _, bounds) =
          let subst = Hashtbl.create 8 in
          let rec match_head head target =
            match strip head, strip target with
            | TVar r, t ->
              (match !r with
               | Unbound (id, _) ->
                 (match Hashtbl.find_opt subst id with
                  | Some old -> types_overlap old t
                  | None -> Hashtbl.add subst id t; true)
               | Link _ -> assert false)
            | TCon (n, xs), TCon (m, ys) when n = m && List.length xs = List.length ys ->
              List.for_all2 match_head xs ys
            | TTuple xs, TTuple ys when List.length xs = List.length ys ->
              List.for_all2 match_head xs ys
            | TArrow (a, b), TArrow (c, d) -> match_head a c && match_head b d
            | TRecord xs, TRecord ys when List.map fst xs = List.map fst ys ->
              List.for_all2 (fun (_, x) (_, y) -> match_head x y) xs ys
            | x, y -> impl_matches_ty x y
          in
          let rec specialise t = match repr t with
            | TVar r ->
              (match !r with
               | Unbound (id, _) -> Option.value ~default:t (Hashtbl.find_opt subst id)
               | Link _ -> assert false)
            | TCon (n, ts) -> TCon (n, List.map specialise ts)
            | TTuple ts -> TTuple (List.map specialise ts)
            | TArrow (a, b) -> TArrow (specialise a, specialise b)
            | TRecord fs -> TRecord (List.map (fun (n, t) -> n, specialise t) fs)
            | TLin (l, t) -> TLin (l, specialise t)
            | t -> t
          in
          match_head head target &&
          List.for_all (fun (name, ty) ->
            satisfies (depth + 1) seen name (specialise ty)) bounds
        in
        let result = List.exists matches (Option.value ~default:[] (StrMap.find_opt iface env.impls)) in
        if not result then Hashtbl.replace failed failure_key ();
        result
  in
  satisfies 0 [] iface target

(** The line under a [missing_impl] headline that names the use needing the
    impl: "`<` needs it here.", "The call to `same` needs it here." *)
let missing_impl_use_line (site : constraint_site option) =
  match site with
  | Some { cs_name; _ } when cs_name <> "" ->
    (match cs_name.[0] with
     | 'a' .. 'z' | 'A' .. 'Z' | '_' -> Printf.sprintf "The call to `%s` needs it here." cs_name
     | _ -> Printf.sprintf "`%s` needs it here." cs_name)
  | _ -> ""

(** Interfaces `derive` can write ([Desugar_derive]). *)
let derivable_ifaces = [ "Eq"; "Ord"; "Show"; "Hash" ]

(** [missing_impl] for a type that is not [Int]/[Float]/[String]: the type
    does not implement [iface] ("Num", "Ord", or a user interface), reported at
    the use that needed it.  When the type is declared in this file and the
    interface is derivable, the fix is `derive Iface for T` after its
    declaration (not for an `always_linear` type, which `derive` refuses);
    when the need comes from a generic function's `when Iface(..)` bound,
    that bound is labelled. *)
let report_missing_impl ?(builtin_class = false) env ~span ~site iface ty =
  let tname = match repr ty with TCon (n, _) -> Some n | _ -> None in
  let headline =
    if builtin_class then Printf.sprintf "`%s` does not implement %s." (pp_ty ty) iface
    else Printf.sprintf "`%s` does not implement interface `%s`." (pp_ty ty) iface
  in
  let msg = match missing_impl_use_line site with
    | "" -> headline
    | l -> headline ^ "\n" ^ l
  in
  let bound_label = match site with
    | Some { cs_name; _ } ->
      let bare = match String.rindex_opt cs_name '.' with
        | Some i -> String.sub cs_name (i + 1) (String.length cs_name - i - 1)
        | None -> cs_name
      in
      (match Hashtbl.find_opt env.decl_sites ("when:" ^ bare ^ "|" ^ iface) with
       | Some bsp when bsp.Ast.file = span.Ast.file && bsp.Ast.start_line > 0 ->
         [ { Err.lbl_span = bsp;
             lbl_message = Printf.sprintf "`%s` requires `%s` here" bare iface } ]
       | _ -> [])
    | None -> []
  in
  let type_site = match tname with
    | Some n ->
      (match Hashtbl.find_opt env.decl_sites ("type:" ^ n) with
       | Some tsp when tsp.Ast.file = span.Ast.file && tsp.Ast.start_line > 0 -> Some tsp
       | _ -> None)
    | None -> None
  in
  let name = Option.value tname ~default:(pp_ty ty) in
  (* `derive` is refused on an `always_linear` / `always_affine` type
     ([unknown_derive], [Desugar_derive.expand_derive]).  Suggesting it there sends the user straight into a second error; an
     `impl` is accepted, so that is the only suggestion
     (specs/todos/2026-12-20-derive-on-always-linear-types.md). *)
  let derivable = List.mem iface derivable_ifaces
                  && not (match tname with
                          | Some n ->
                            List.mem n env.always_linear_types || resolves_always_linear n env
                            || List.mem (always_affine_key n) env.always_linear_types
                            || resolves_always_affine n env
                          | None -> false) in
  let fix, notes = match type_site with
    | Some tsp when derivable ->
      let text = String.make (max 0 tsp.Ast.start_col) ' ' ^ "derive " ^ iface ^ " for " ^ name in
      Some (Err.FInsert { after_line = tsp.Ast.end_line; text }),
      [ Printf.sprintf "Add `derive %s for %s` after the type to get the structural one, \
                        or write `impl %s(%s) do ... end`." iface name iface name ]
    | _ when iface = "Num" ->
      None, [ "Only `Int` and `Float` implement `Num`." ]
    | _ ->
      None, [ Printf.sprintf "Add `impl %s(%s) do ... end` to provide an implementation."
                iface name ]
  in
  Err.report env.errors
    { Err.severity = Err.Error; span; message = msg; labels = bound_label; notes;
      code = Err.Code.missing_impl; fix = Err.fix_opt fix }

(** Drop the fields asked of records still unknown at the end of a
    declaration, except those an early use may still find. *)
let drop_pending_fields env =
  env.pending_fields :=
    List.filter (fun n ->
        match unknown_record_var n.need_rec with
        | Some r -> awaits_early_use (TVar r)
        | None -> false) !(env.pending_fields)

(** Discharge all pending Num/Ord/CInterface constraints accumulated during
    inference.  Called at each declaration boundary (DFn, DLet) to verify
    that constrained type variables were unified with a compatible type.
    [keep_fields]: leave the fields asked of a record that is still unknown,
    for the binding about to be generalized over it. *)
let discharge_constraints ?(keep_fields = false) env span =
  if not keep_fields then settle_json_records env ~span;
  settle_fields env ~span;
  if not keep_fields then drop_pending_fields env;
  (* Linearity is transparent to constraint discharge: `linear T` satisfies
     exactly the constraints `T` satisfies.  impl_matches_ty already strips
     TLin (its TLin/TLin arm) and unification coerces TLin transparently —
     but the discharge arms below match on the repr'd type directly, so
     without this strip an expression-position `linear Int` (a linear
     record-field access, or a `linear Int`-returning call, used in
     arithmetic) falls to the catch-all and rejects with "`linear Int` does
     not implement Num" before the linearity tracker ever runs (slice-7
     finding L2). *)
  let rec strip_lin t = match repr t with
    | TLin (_, inner) -> strip_lin inner
    | t' -> t'
  in
  (* Dedup CInterface constraints: when the same concrete type is constrained
     on the same interface multiple times (e.g., 10 calls to Storage.get on
     the same storage variable), we only need to check the impl once.
     Uses pp_ty on the repr'd type as a canonical string key. *)
  let seen = Hashtbl.create 16 in
  let decl_span = span in
  let awaiting, now =
    if !early.et_unsettled = 0 then ([], !(env.pending_constraints))
    else List.partition (fun (c, _) ->
        List.exists (fun t -> awaits_early_use (strip_lin t)) (constraint_types c))
        !(env.pending_constraints) in
  List.iter (fun (c, site) ->
      (* Report at the use that needed the impl (the `<`, the call to a
         generic function), not at the enclosing declaration. *)
      let span = match site with
        | Some { cs_span; _ } when cs_span.Ast.start_line > 0 -> cs_span
        | _ -> decl_span
      in
      let dominated = match c with
        | CInterface (name, t) ->
          let rt = strip_lin t in
          (match rt with
           | TVar _ -> false  (* polymorphic -- will be skipped anyway *)
           | _ ->
             let key = name ^ ":" ^ pp_ty rt in
             if Hashtbl.mem seen key then true
             else (Hashtbl.add seen key (); false))
        | _ -> false
      in
      if not dominated then
      match c with
      | CNum t | CAdd t | COrd t ->
        let ty   = strip_lin t in
        (* [CAdd] is reported as [Num]: `"a" + "b"` keeps its wording. *)
        let kind = match c with CNum _ | CAdd _ -> "Num" | COrd _ -> "Ord" | _ -> assert false in
        (match ty with
         | TCon ("Int",   []) | TCon ("Float", []) -> ()   (* Num + Ord *)
         | TCon ("Scope", []) when (match c with CAdd _ -> true | _ -> false) -> ()  (* union *)
         | TCon ("String",[]) ->
           (match c with
            | COrd _ -> ()   (* String is Ord *)
            | _ ->
              let msg = match missing_impl_use_line site with
                | "" -> "String does not implement Num (only Int and Float do)."
                | l -> "String does not implement Num (only Int and Float do).\n" ^ l in
              (* `"total: " + n`: the habit from languages where `+` joins
                 strings. *)
              let notes = match site with
                | Some { cs_name = "+"; _ } ->
                  [ "March joins strings with `++`, not `+`. To put a number in a \
                     string, convert it first: `\"total: \" ++ int_to_string(n)`." ]
                | _ -> [] in
              Err.report env.errors
                { Err.severity = Err.Error; span; message = msg; labels = []; notes;
                  code = Err.Code.missing_impl; fix = None })
         | TVar r ->
           (match c with
            | CNum _ | CAdd _ -> r := Link (TCon ("Int", []))  (* numeric defaulting: unresolved Num → Int *)
            | _ -> ())  (* COrd unresolved — leave polymorphic *)
         | _ -> report_missing_impl ~builtin_class:true env ~span ~site kind ty)
      | CInterface (iface_name, t) ->
        let ty = strip_lin t in
        (match ty with
         | TVar _ -> ()   (* Still polymorphic — cannot check yet *)
         | TCon ("$LogicMultiset", [_]) when iface_name = "Eq" -> ()
         | _ ->
           (* A tuple is Eq (Ord) when every component is: both backends
              compare tuples structurally (Ord: lexicographically, via the
              prelude's per-arity impls when compiled), and no impl can be
              written for every arity. A component that is still a type variable is
              polymorphic, like the top-level case above. *)
           let satisfied = interface_satisfied env iface_name ty in
           if not satisfied then begin
             (* Record field auto-satisfy: discharge a single-method
                accessor-shaped interface against an anonymous TRecord when
                the record has a field whose name and type match the method.
                Eligibility: anonymous TRecord, exactly one interface method,
                method shape `a -> T` (a = iface param), matching field. *)
             let auto_satisfied =
               match ty with
               | TRecord flds ->
                 (match StrMap.find_opt iface_name env.interfaces with
                  | Some iface when List.length iface.iface_methods = 1 ->
                    let m = List.hd iface.iface_methods in
                    (match m.md_ty with
                     | Ast.TyArrow (Ast.TyVar param, ret_surface)
                       when param.txt = iface.iface_param.txt ->
                       let tvars = ref [(iface.iface_param.txt, ty)] in
                       let ret_ty = surface_ty env ~tvars ret_surface in
                       (match List.assoc_opt m.md_name.txt flds with
                        | Some fld_ty -> impl_matches_ty (repr fld_ty) ret_ty
                        | None -> false)
                     | _ -> false)
                  | _ -> false)
               | _ -> false
             in
             if not auto_satisfied then
               report_missing_impl env ~span ~site iface_name ty
           end)
      | CADTBound (adt_name, t) ->
        let ty = repr t in
        (match ty with
         | TVar _ -> ()  (* still polymorphic — cannot check yet *)
         | TCon (ctor_name, []) ->
           (* Check ctor_name is a constructor whose parent type matches adt_name.
              ci_type may be module-qualified (e.g. "Conn.ConnState"), so we accept
              an exact match OR a ".<adt_name>" suffix match. *)
           let matches_adt ci_type =
             ci_type = adt_name ||
             let n = String.length adt_name in
             let len = String.length ci_type in
             len > n && ci_type.[len - n - 1] = '.' &&
             String.sub ci_type (len - n) n = adt_name
           in
           let found = match StrMap.find_opt ctor_name env.ctors with
             | None -> false
             | Some cis -> List.exists (fun ci -> matches_adt ci.ci_type) cis
           in
           if not found then
             Err.error ~code:Err.Code.not_a_variant env.errors ~span
               (Printf.sprintf "`%s` is not a variant of `%s`."
                  ctor_name adt_name)
         | _ ->
           Err.error ~code:Err.Code.not_a_variant env.errors ~span
             (Printf.sprintf "Expected a variant of `%s`, got `%s`."
                adt_name (pp_ty ty)))
      | CTNatBound t ->
        let ty = repr t in
        (match ty with
         | TVar _            -> ()  (* still polymorphic *)
         | TNat _            -> ()  (* exact TNat — OK *)
         | TNatOp _          -> ()  (* type-level nat arithmetic — OK *)
         | _ ->
           Err.error ~code:Err.Code.not_a_nat env.errors ~span
             (Printf.sprintf "Expected a type-level natural number (Nat), got `%s`."
                (pp_ty ty)))
      | CField _ -> ()   (* in [pending_fields], settled above *)
    ) now;
  env.pending_constraints :=
    List.map (fun (c, site) ->
        (c, match site with
          | None -> Some { cs_span = decl_span; cs_name = "" }
          | site -> site)) awaiting

(** Type one REPL expression and check the interface constraints it left
    pending ([x == y] needs [Eq] of the operand type), so a missing impl is
    reported on this input. [infer_expr] alone only queues them, and the
    queue is shared by every later input: the interpreter REPL used to report
    the error on the NEXT input (which then failed), and the native REPL
    never reported it. A constraint still on a type variable stays
    unchecked, as at a top-level [let]. *)
let infer_repl_expr env (e : Ast.expr) : ty =
  env.pending_constraints := [];
  env.pending_fields := [];
  let t = infer_expr env e in
  discharge_constraints env (span_of_expr e);
  t

(** Structural equality after repr — works for concrete types; may give
    false-positive wrong-type hints when two distinct unresolved TVars
    happen not to be linked yet (acceptable in actor handler context). *)
let types_equal a b = repr a = repr b

(** Build hint strings explaining why an actor handler body has the wrong type.
    state_ty and inferred_ty should both be repr-ed before calling. *)
let actor_handler_hints state_ty inferred_ty =
  match inferred_ty with
  | TRecord inferred_fields ->
    (match state_ty with
     | TRecord [] ->
       ["The state has no fields: return the empty record `{}`."]
     | TRecord state_fields ->
       let state_names    = List.map fst state_fields in
       let inferred_names = List.map fst inferred_fields in
       let extra   = List.filter (fun n -> not (List.mem n state_names)) inferred_names in
       let missing = List.filter (fun n -> not (List.mem n inferred_names)) state_names in
       let wrong_type = List.filter_map (fun (fname, st) ->
           match List.assoc_opt fname inferred_fields with
           | Some it when not (types_equal st it) ->
             Some (Printf.sprintf
               "Field `%s` is a `%s` here, but the state declares it as `%s`."
               fname (pp_ty (repr it)) (pp_ty (repr st)))
           | _ -> None) state_fields in
       List.map (fun n -> Printf.sprintf
         "Field `%s` is not part of the state: remove it, or add it to the \
          `state` declaration." n) extra
       @ List.map (fun n -> Printf.sprintf
         "Field `%s` is missing from the returned record; `{ state with … }` keeps \
          the fields you don't change." n) missing
       @ wrong_type
     | _ -> [])
  | t ->
    (* A handler returning a value of one field's type usually computed that
       field's new value and forgot to put it back into the state. *)
    (match state_ty with
     | TRecord fields ->
       (match List.filter (fun (_, ft) -> types_equal (repr ft) t) fields with
        | [ (f, _) ] ->
          [ Printf.sprintf
              "If this is the new value of `%s`, return `{ state with %s: … }` with it." f f ]
        | _ -> [ "Return the whole state, for example `{ state with … }`." ])
     | _ -> [])

(** Validate the island module protocol.

    If a module defines types named [State] and [Msg] and at least one of
    [init], [update], or [render], we treat it as an island module and check
    that the required functions are present:

    - [update(State, Msg) -> State]   — required
    - [render(State) -> IOList]        — required
    - [create(Props) -> State]          — recommended (warning if missing)
    - [merge(State, State) -> State]   — optional, no warning *)
let validate_island_protocol (env : env) (mod_name : Ast.name) (decls : Ast.decl list) =
  (* Inspect the module's OWN declarations, not the accumulated environment:
     inner_env inherits every bare type/fn name exported by previously
     checked sibling modules, so once any island module defined State/Msg,
     every later module with a fn named update/render/create was falsely
     flagged as an incomplete island. *)
  let has_type n =
    List.exists (function
      | Ast.DType (_, tn, _, _, _) | Ast.DAlwaysLinearType (_, _, tn, _, _, _) -> tn.Ast.txt = n
      | _ -> false) decls
  in
  let has_fn n =
    List.exists (function
      | Ast.DFn (def, _) -> def.fn_name.txt = n
      | _ -> false) decls
  in
  if not (has_type "State" && has_type "Msg") then ()
  else begin
    let has_update = has_fn "update" in
    let has_render = has_fn "render" in
    let has_create = has_fn "create" in
    (* Only validate if at least one protocol function exists — avoids
       false positives on modules that coincidentally have State/Msg types. *)
    if has_update || has_render || has_create then begin
      if not has_update then
        Err.error ~code:Err.Code.island_missing_fn env.errors ~span:mod_name.span
          (Printf.sprintf
             "Island module `%s` is missing required function `update`.\n  \
              Island modules with State and Msg types must define:\n  \
              \  fn update(state : State, msg : Msg) : State"
             mod_name.txt);
      if not has_render then
        Err.error ~code:Err.Code.island_missing_fn env.errors ~span:mod_name.span
          (Printf.sprintf
             "Island module `%s` is missing required function `render`.\n  \
              Island modules with State and Msg types must define:\n  \
              \  fn render(state : State) : IOList"
             mod_name.txt);
      if not has_create then
        Err.warning ~code:Err.Code.island_missing_fn env.errors ~span:mod_name.span
          (Printf.sprintf
             "Island module `%s` does not define `create`.\n  \
              Consider adding: fn create(props : Props) : State"
             mod_name.txt)
    end
  end

(* =================================================================
   The capability / [needs] checker — now lib/typecheck/typecheck_caps.ml.
   [include] for the same reason as the modules above; six of these names are
   declared in typecheck.mli.
   ================================================================= *)
include Typecheck_caps
(* =================================================================
   §7  Top-level declaration dispatch and import warnings

   [check_decl] — the per-declaration dispatcher the module entry point folds
   over — and [warn_unused_imports].  The session-type projection this header
   used to name moved to lib/typecheck/typecheck_session.ml on 2026-08-27
   (see the include just below); the header was renumbered by Phase 6's task
   6.9 and had been describing the wrong band ever since.
   ================================================================= *)

(* =================================================================
   Session-type projection and duality — now
   lib/typecheck/typecheck_session.ml.  [include], not [open], for the same
   reason as the modules above.
   ================================================================= *)
include Typecheck_session

(* =================================================================
   Declaration dependency ordering — now
   lib/typecheck/typecheck_reorder.ml.  [include], not [open]: only
   [include] re-exports these names as part of [Typecheck]'s own surface,
   and consumers reach them through [let open] and through aliases
   (Tc., TC., T.) that no grep can see.
   ================================================================= *)
include Typecheck_reorder

(* ── Dependency-ordered module groups, the typechecker side (see [Typecheck_reorder]) ── *)

(** The boundary of a strongly connected group of sibling modules, reached
    once its last member is checked (top level only;
    [check_decls_with_callarity]).

    1. (A use of one member of the group checked before another is an early
       use like any other: it was compared with the definition when that was
       checked, see [Typecheck_early].)
    2. The group's exported schemes are closed: an [Unbound] variable left
       free in one (a [Mono] a later module could still fix, or a free
       variable beside a [Poly]'s quantified ones) is quantified.  No
       variable of the group is then reachable from a later module through
       its interface.
    3. Stale qualified placeholder keys are dropped: a key bound to ANOTHER
       key's placeholder.  A module whose public type is named like a
       sibling module re-exports, under `Mod.Sibling.f`, the placeholder
       `Sibling.f` had while `Mod` was checked (`Channel.ChannelSocket.*` in
       the stdlib).  No such function exists, and the key would otherwise
       keep an unreconciled variable in the environment.

    Cost: each step walks only the group's own keys (a range of the sorted
    [vars] map per member) and placeholders, not the whole environment. *)
let close_dep_group (env : env) ~(siblings : StringSet.t) (members : string list) : env =
  (* A key belongs to the sibling whose name is its LONGEST dotted prefix:
     `Actor.Theory.f` is `Actor.Theory`'s, not `Actor`'s. *)
  let owner_of k =
    let best = ref None in
    String.iteri (fun i c ->
        if c = '.' && i > 0 then
          let pre = String.sub k 0 i in
          if StringSet.mem pre siblings then best := Some pre) k;
    !best in
  (* A variable an early use may still find is not generalized over. *)
  let awaited = lazy (
    let ids = Hashtbl.create 16 in
    let rec go t = match repr t with
      | TVar { contents = Unbound (id, _) } -> Hashtbl.replace ids id ()
      | TVar _ | TChan _ | TNat _ | TError -> ()
      | TCon (_, ts) | TTuple ts -> List.iter go ts
      | TArrow (a, b) | TNatOp (_, a, b) -> go a; go b
      | TRecord flds -> List.iter (fun (_, t) -> go t) flds
      | TLin (_, t) | TRefine (t, _, _) -> go t in
    Hashtbl.iter (fun _ f ->
        List.iter (fun u -> if not u.eu_done then go u.eu_ty) f.ef_uses) !early.et_by_id;
    ids) in
  let free_outside ids t =
    let found = ref false and held = ref false in
    let rec go t = match repr t with
      | TVar { contents = Unbound (id, _) } ->
        if !early.et_unsettled > 0 && Hashtbl.mem (Lazy.force awaited) id then held := true
        else if not (List.mem id ids) then found := true
      | TVar _ -> ()
      | TCon (_, args) -> List.iter go args
      | TArrow (a, b) | TNatOp (_, a, b) -> go a; go b
      | TTuple ts -> List.iter go ts
      | TRecord flds -> List.iter (fun (_, t) -> go t) flds
      | TLin (_, t) -> go t
      | TRefine (b, _, _) -> go b
      | TChan _ | TNat _ | TError -> ()
    in
    go t; !found && not !held in
  (* The placeholder a key is still bound to, if any. *)
  let placeholder_of k t =
    List.find_opt (fun p -> p.ph_var == t)
      (Option.value ~default:[]
         (Hashtbl.find_opt order_ph_by_short (short_of_qname k))) in
  (* 2 and 3, over the keys each member owns. *)
  let vars = List.fold_left (fun vars m ->
      let pre = m ^ "." in
      let n = String.length pre in
      let keys =
        StrMap.to_seq_from pre vars
        |> Seq.take_while (fun (k, _) ->
            String.length k > n && String.sub k 0 n = pre)
        |> Seq.filter (fun (k, _) -> owner_of k = Some m)
        |> List.of_seq in
      List.fold_left (fun vars (k, sch) ->
          match sch with
          | Mono t when (match placeholder_of k t with
              | Some p -> p.ph_qname <> k | None -> false) ->
            order_trace [ "stale-placeholder"; k ];
            StrMap.remove k vars
          | Mono t when placeholder_of k t <> None ->
            (* A fn's own key: its type still rests on an early use. *)
            order_trace [ "unbound-placeholder"; k ];
            vars
          | Mono t when free_outside [] t ->
            order_trace [ "close"; k; pp_ty (repr t) ];
            StrMap.add k (generalize (-1) t) vars
          | Poly (ids, cs, t) when free_outside ids t ->
            order_trace [ (if cs = [] then "close-poly" else "close-poly-skipped"); k;
                          pp_ty (repr t) ];
            if cs = [] then StrMap.add k (generalize (-1) t) vars else vars
          | _ -> vars) vars keys)
      env.vars members in
  { env with vars }

(* =================================================================
   The module-level capability checkers and the panic-surface tables —
   now lib/typecheck/typecheck_modcaps.ml.  [include], not [open]: only
   [include] re-exports these names as part of [Typecheck]'s own surface,
   and it ALIASES [proof_based_panic_surface] rather than copying it, which
   is what keeps bin/main.ml's writes and check_no_panic_module's read
   pointing at one cell.
   ================================================================= *)
include Typecheck_modcaps

(* ── crash branches: well-formedness (2026-09-20) ──────────────────────────
   Design: specs/2026-09-19-choreography-access-points-and-crash-branches-design.md,
   Part B.  A protocol names the roles that `may crash`; a receive from one
   of them must carry a crash branch (`or crash do ... end`, or a `crash`
   branch of the `choose` it heads), which is what the receiver -- the
   DETECTOR -- does instead if that role crashes before sending.  Six rules,
   each with a corpus fixture (specs/lang/types/reject/t271-t276):

   1. every receive from a `may crash` role has a crash branch;
   2. a crash branch is only for a `may crash` sender;
   3. the crashed role does not appear in its own crash branch;
   4. a third party that takes part in the normal continuation or the crash
      branch is told which one it is in: its first interaction in each is a
      receive from the detector, with distinct labels (the generator's merge
      is an offer from the detector; this is what makes it exist);
   5. a `choose` with a `crash` branch has ONE detector: every other branch
      heads to the same receiver;
   6. `may crash` names roles of the protocol, once each, at the top.

   The generator (desugar) has already run when this is checked; it projects
   an ill-formed protocol into something, and this reports why the program is
   still refused. *)
(* `role R needs IO.X, ...` (distributed-deploys plan, section 2 and II.2):
   the role's capability GRANT.  Checked here for what the grammar leaves
   open, and recorded into [env.role_grants] for [check_role_grants] and the
   authority report:
   - it is a top-level step and comes BEFORE the first message step, which
     is what lets [Desugar_endpoints.fingerprint_of] leave it out: a grant is
     a claim about the role's code, not about the wire, and two nodes with
     different grants must still talk;
   - it names a role of the protocol, once;
   - every path is a known capability, with the same did-you-mean as a
     module's `needs` (Check 0, [Typecheck_caps.check_module_needs]): a typo
     here would otherwise surface as a body "reaching" a capability that its
     grant spells almost right. *)
let check_role_needs env ~proto (pdef : Ast.protocol_def) : unit =
  let err ~span msg = Err.error ~code:Err.Code.role_needs_invalid env.errors ~span (Printf.sprintf "Protocol `%s`: %s" proto msg) in
  let rec roles_in (steps : Ast.protocol_step list) : string list =
    List.concat_map
      (function
        | Ast.ProtoMsg (s, r, _, _) -> [ s.Ast.txt; r.Ast.txt ]
        | Ast.ProtoLoop (inner, _) -> roles_in inner
        | Ast.ProtoChoice (c, brs) -> c.Ast.txt :: List.concat_map (fun (_, arm) -> roles_in arm) brs
        | Ast.ProtoStop _ | Ast.ProtoMayCrash _ | Ast.ProtoRoleNeeds _ -> []
        | Ast.ProtoCrashOr (inner, crash, _) -> roles_in (inner :: crash))
      steps
  in
  let all_roles = List.sort_uniq String.compare (roles_in pdef.Ast.proto_steps) in
  let rec nested = function
    | [] -> ()
    | Ast.ProtoRoleNeeds (_, _, sp) :: rest ->
      err ~span:sp "`role ... needs` must be a top-level step of the protocol, before its first message.";
      nested rest
    | Ast.ProtoLoop (inner, _) :: rest -> nested inner; nested rest
    | Ast.ProtoChoice (_, brs) :: rest -> List.iter (fun (_, arm) -> nested arm) brs; nested rest
    | Ast.ProtoCrashOr (_, crash, _) :: rest -> nested crash; nested rest
    | _ :: rest -> nested rest
  in
  let seen = Hashtbl.create 4 in
  let rec top ~after_message = function
    | [] -> ()
    | Ast.ProtoRoleNeeds (r, caps, sp) :: rest ->
      let ok = ref true in
      if after_message then begin
        ok := false;
        err ~span:sp
          (Printf.sprintf
             "`role %s needs ...` must come before the protocol's first message step. \
              A grant is about the role's code, not the conversation, so it is not part \
              of the protocol's fingerprint; keeping it at the top keeps that visible."
             r.Ast.txt)
      end;
      if not (List.mem r.Ast.txt all_roles) then begin
        ok := false;
        err ~span:r.Ast.span (Printf.sprintf "`role %s needs ...` names a role that is not in the protocol." r.Ast.txt)
      end;
      if Hashtbl.mem seen r.Ast.txt then begin
        ok := false;
        err ~span:r.Ast.span
          (Printf.sprintf "`role %s needs ...` is declared twice. List every capability on one line." r.Ast.txt)
      end;
      Hashtbl.replace seen r.Ast.txt ();
      List.iter
        (fun (c : Ast.name) ->
           match March_caps.Cap_lattice.suggest_cap c.txt with
           | None ->
             (* A grant names capability kinds only: the IO kinds, which the
                runner's body runs under, and the actor kinds (`Actor.Introspect`, `Actor.Debug`), which
                the body's own checked call uses and the walk bounds.  A proof
                capability (`Session.Live`, `ClusterNode.Live`) or a foreign
                one (`LibC`) is no kind.  Refused HERE, at the grant line,
                and the generator leaves every non-IO path out of the body's
                parameters ([Desugar_endpoints.grants_of]), so the only
                diagnostic is this one, not a handful inside generated code
                with no excerpt. *)
             if not (March_caps.Cap_lattice.is_authority c.txt) then begin
               ok := false;
               err ~span:c.span
                 (Printf.sprintf
                    "`role %s needs %s` names a capability that is not a capability kind. A role's \
                     grant names the kinds its code may use: those under `IO`, and `Actor.Introspect` \
                     and `Actor.Debug`; `%s` is a proof or foreign capability.\n\
                     help: take `%s` out of the grant. The session capability is passed to every body \
                     already; a body that needs another proof capability takes it from whoever minted it."
                    r.Ast.txt c.txt c.txt c.txt)
             end
           | Some known ->
             ok := false;
             Err.error_with_fix ~code:Err.Code.unknown_capability env.errors ~span:c.span
               ~fix:(Err.FReplace { span = c.span; text = known })
               (Printf.sprintf "`%s` is not a known capability.\nhelp: did you mean `%s`?" c.txt known))
        caps;
      if !ok then
        Hashtbl.replace env.role_grants (proto, r.Ast.txt)
          (List.map (fun (c : Ast.name) -> c.txt) caps, sp);
      top ~after_message rest
    | Ast.ProtoMayCrash _ :: rest -> top ~after_message rest
    | Ast.ProtoLoop (inner, _) :: rest -> nested inner; top ~after_message:true rest
    | Ast.ProtoChoice (_, brs) :: rest -> List.iter (fun (_, arm) -> nested arm) brs; top ~after_message:true rest
    | Ast.ProtoCrashOr (_, crash, _) :: rest -> nested crash; top ~after_message:true rest
    | (Ast.ProtoMsg _ | Ast.ProtoStop _) :: rest -> top ~after_message:true rest
  in
  top ~after_message:false pdef.Ast.proto_steps

let check_crash_branches env ~proto (pdef : Ast.protocol_def) : unit =
  let err ~span msg = Err.error ~code:Err.Code.role_needs_invalid env.errors ~span (Printf.sprintf "Protocol `%s`: %s" proto msg) in
  let rec roles_in (steps : Ast.protocol_step list) : string list =
    List.concat_map
      (function
        | Ast.ProtoMsg (s, r, _, _) -> [ s.Ast.txt; r.Ast.txt ]
        | Ast.ProtoLoop (inner, _) -> roles_in inner
        | Ast.ProtoChoice (c, brs) -> c.Ast.txt :: List.concat_map (fun (_, arm) -> roles_in arm) brs
        | Ast.ProtoStop _ | Ast.ProtoMayCrash _ | Ast.ProtoRoleNeeds _ -> []
        | Ast.ProtoCrashOr (inner, crash, _) -> roles_in (inner :: crash))
      steps
  in
  let all_roles = List.sort_uniq String.compare (roles_in pdef.Ast.proto_steps) in
  (* rule 6: the declarations, at the top level only *)
  let crashers = ref [] in
  List.iter
    (function
      | Ast.ProtoMayCrash (roles, _) ->
        List.iter
          (fun (r : Ast.name) ->
             if not (List.mem r.txt all_roles) then
               err ~span:r.span
                 (Printf.sprintf
                    "`may crash %s` names a role that is not in the protocol; its roles are %s. \
                     Remove it unless one of them can crash: a role that may crash needs an \
                     `or crash do ... end` branch on each message it sends."
                    r.txt
                    (String.concat ", " (List.map (fun x -> "`" ^ x ^ "`") all_roles)))
             else if List.mem r.txt !crashers then
               err ~span:r.span (Printf.sprintf "`may crash` lists `%s` twice." r.txt)
             else crashers := r.txt :: !crashers)
          roles
      | _ -> ())
    pdef.Ast.proto_steps;
  let crashers = !crashers in
  let may_crash r = List.mem r crashers in
  let rec nested_may_crash = function
    | [] -> ()
    | Ast.ProtoMayCrash (_, msp) :: rest ->
      err ~span:msp "`may crash` must be a top-level step of the protocol, before the steps it applies to.";
      nested_may_crash rest
    | Ast.ProtoLoop (inner, _) :: rest -> nested_may_crash inner; nested_may_crash rest
    | Ast.ProtoChoice (_, brs) :: rest -> List.iter (fun (_, arm) -> nested_may_crash arm) brs; nested_may_crash rest
    | Ast.ProtoCrashOr (_, crash, _) :: rest -> nested_may_crash crash; nested_may_crash rest
    | _ :: rest -> nested_may_crash rest
  in
  let rec top_only = function
    | [] -> ()
    | Ast.ProtoLoop (inner, _) :: rest -> nested_may_crash inner; top_only rest
    | Ast.ProtoChoice (_, brs) :: rest -> List.iter (fun (_, arm) -> nested_may_crash arm) brs; top_only rest
    | Ast.ProtoCrashOr (_, crash, _) :: rest -> nested_may_crash crash; top_only rest
    | _ :: rest -> top_only rest
  in
  top_only pdef.Ast.proto_steps;
  let step_text (s : Ast.name) (r : Ast.name) = Printf.sprintf "`%s -> %s : ...`" s.txt r.txt in
  (* A role's FIRST interaction in a continuation, for rule 4: what it does,
     and the label it can tell the branch by (a `choose` head's label; a plain
     message step is its own label, distinct from every other step). *)
  let rec first_interaction (p : string) (steps : Ast.protocol_step list) =
    match steps with
    | [] -> None
    | Ast.ProtoMsg (s, r, _, _) :: rest ->
      if s.Ast.txt = p then Some (`Send r.Ast.txt, None)
      else if r.Ast.txt = p then Some (`Recv s.Ast.txt, None)
      else first_interaction p rest
    | Ast.ProtoCrashOr (inner, _, _) :: rest -> first_interaction p (inner :: rest)
    | Ast.ProtoLoop (inner, _) :: rest ->
      (match first_interaction p inner with Some x -> Some x | None -> first_interaction p rest)
    | Ast.ProtoStop _ :: _ -> None
    | Ast.ProtoMayCrash _ :: rest | Ast.ProtoRoleNeeds _ :: rest -> first_interaction p rest
    | Ast.ProtoChoice (c, brs) :: rest ->
      if c.Ast.txt = p then Some (`Choose, None)
      else
        let in_branches =
          List.find_map
            (fun ((lbl : Ast.name), arm) ->
               match arm with
               | Ast.ProtoMsg (s, r, _, _) :: _ when r.Ast.txt = p && s.Ast.txt = c.Ast.txt ->
                 Some (`Recv s.Ast.txt, Some lbl.txt)
               | _ -> first_interaction p arm)
            brs
        in
        (match in_branches with Some x -> Some x | None -> first_interaction p rest)
  in
  (* rule 4, for one crash branch: [normals] are the normal continuations
     (one per branch of a `choose`, else one), [crash] the crash branch. *)
  let check_third_parties ~span ~detector ~crashed ~(normals : Ast.protocol_step list list) ~crash =
    let parties = List.filter (fun p -> p <> detector && p <> crashed) all_roles in
    List.iter
      (fun p ->
         let in_crash = first_interaction p crash in
         let in_normals = List.map (first_interaction p) normals in
         if in_crash = None && List.for_all (fun x -> x = None) in_normals then ()
         else begin
           (match in_crash with
            | Some (`Recv from, _) when from = detector -> ()
            | _ ->
              err ~span
                (Printf.sprintf
                   "`%s` cannot tell whether `%s` crashed: the crash branch must begin, for `%s`, with a message from `%s` to `%s`."
                   p crashed p detector p));
           List.iter
             (function
               | Some (`Recv from, lbl) when from = detector ->
                 (match in_crash, lbl with
                  | Some (_, Some l1), Some l2 when l1 = l2 ->
                    err ~span
                      (Printf.sprintf
                         "`%s` cannot tell whether `%s` crashed: its first message from `%s` carries the label `%s` in both the crash branch and the normal continuation."
                         p crashed detector l1)
                  | _ -> ())
               | _ ->
                 err ~span
                   (Printf.sprintf
                      "`%s` cannot tell whether `%s` crashed: once `%s` has detected it, `%s`'s first interaction must be a message from `%s`, in the crash branch and in the normal continuation alike."
                      p crashed detector p detector))
             in_normals
         end)
      parties
  in
  (* [tail]: what follows at every enclosing level (a `choose` branch's
     continuation is its steps then the post-`choose` tail; a loop body's is
     the body again).  [dead]: roles that have crashed on this path. *)
  let rec walk ~tail ~(dead : string list) (steps : Ast.protocol_step list) =
    match steps with
    | [] -> ()
    | Ast.ProtoMayCrash _ :: rest | Ast.ProtoRoleNeeds _ :: rest -> walk ~tail ~dead rest
    | Ast.ProtoStop _ :: rest -> walk ~tail ~dead rest
    | Ast.ProtoLoop (inner, _) :: rest -> walk ~tail:inner ~dead inner; walk ~tail ~dead rest
    | Ast.ProtoMsg (s, r, _, _) :: rest ->
      List.iter
        (fun (x : Ast.name) ->
           if List.mem x.txt dead then
             err ~span:x.span (Printf.sprintf "`%s` has crashed, so it cannot take part in its own crash branch (%s)." x.txt (step_text s r)))
        [ s; r ];
      if may_crash s.txt && not (List.mem s.txt dead) then begin
        (* The fix: a crash branch that tells every role still in the
           conversation, first, from the detector, as the crash rule requires;
           each message carries the payload of that role's first message from
           the detector in the normal continuation, or a `String`. *)
        let rec msgs (steps : Ast.protocol_step list) = List.concat_map (function
            | Ast.ProtoMsg (a, b, t, _) -> [ (a.Ast.txt, b.Ast.txt, t) ]
            | Ast.ProtoLoop (inner, _) -> msgs inner
            | Ast.ProtoChoice (_, brs) -> List.concat_map (fun (_, arm) -> msgs arm) brs
            | Ast.ProtoCrashOr (inner, _, _) -> msgs [ inner ]
            | _ -> []) steps in
        let later = msgs (rest @ tail) in
        let others = List.fold_left (fun acc (a, b, _) ->
            List.fold_left (fun acc x ->
                if x = s.txt || x = r.txt || List.mem x acc || List.mem x dead then acc else acc @ [ x ])
              acc [ a; b ]) [] later in
        let payload x = match List.find_opt (fun (a, b, _) -> a = r.txt && b = x) later with
          | Some (_, _, t) -> Ast.show_ty t | None -> "String" in
        let ind = String.make s.span.start_col ' ' in
        let text = String.concat "\n"
            ([ ind ^ "  or crash do" ]
             @ List.map (fun x -> Printf.sprintf "%s    %s -> %s : %s" ind r.txt x (payload x)) others
             @ [ ind ^ "  end" ]) in
        Err.report env.errors
          { Err.severity = Error; span = s.span;
            message = Printf.sprintf
                "Protocol `%s`: `%s` may crash, so %s needs `or crash do ... end`: what does `%s` do if `%s` crashes before sending?"
                proto s.txt (step_text s r) r.txt s.txt;
            labels = []; notes =
              (if others = [] then []
               else [ Printf.sprintf
                        "The crash branch is the rest of the conversation when `%s` is gone. It must \
                         begin, for %s, with a message from `%s`; the fix sends one each, for you to \
                         change to what the conversation should do."
                        s.txt (String.concat ", " (List.map (fun x -> "`" ^ x ^ "`") others)) r.txt ]);
            code = Err.Code.role_needs_invalid;
            fix = Some (Err.fix (Err.FInsert { after_line = s.span.end_line; text })) }
      end;
      walk ~tail ~dead rest
    | Ast.ProtoCrashOr (inner, crash, csp) :: rest ->
      (match inner with
       | Ast.ProtoMsg (s, r, _, _) ->
         List.iter
           (fun (x : Ast.name) ->
              if List.mem x.txt dead then
                err ~span:x.span (Printf.sprintf "`%s` has crashed, so it cannot take part in its own crash branch (%s)." x.txt (step_text s r)))
           [ s; r ];
         if not (may_crash s.txt) then
           err ~span:csp
             (Printf.sprintf
                "`%s` is not declared `may crash`, so %s cannot have a crash branch. \
                 Remove the `or crash do ... end` after it. Declaring `may crash %s` instead \
                 asks for more: every other role must then be told about the crash."
                s.txt (step_text s r) s.txt)
         else begin
           if List.mem s.txt (roles_in crash) then
             err ~span:csp
               (Printf.sprintf "`%s` has crashed, so it cannot take part in the crash branch of %s." s.txt (step_text s r));
           check_third_parties ~span:csp ~detector:r.txt ~crashed:s.txt ~normals:[ rest @ tail ] ~crash
         end;
         walk ~tail:[] ~dead:(s.txt :: dead) crash
       | _ -> ());
      walk ~tail ~dead rest
    | Ast.ProtoChoice (chooser, branches) :: rest ->
      if List.mem chooser.txt dead then
        err ~span:chooser.span (Printf.sprintf "`%s` has crashed, so it cannot choose in its own crash branch." chooser.txt);
      let crash_arm = List.find_opt (fun ((l : Ast.name), _) -> l.txt = "crash") branches in
      let normals = List.filter (fun ((l : Ast.name), _) -> l.txt <> "crash") branches in
      (match crash_arm with
       | None ->
         if may_crash chooser.txt && not (List.mem chooser.txt dead) then
           err ~span:chooser.span
             (Printf.sprintf
                "`%s` may crash, so `choose by %s` needs a `crash` branch: what do the others do if `%s` crashes before choosing?"
                chooser.txt chooser.txt chooser.txt)
       | Some ((lbl : Ast.name), crash) ->
         if not (may_crash chooser.txt) then
           err ~span:lbl.span
             (Printf.sprintf "`%s` is not declared `may crash`, so `choose by %s` cannot have a `crash` branch." chooser.txt chooser.txt)
         else begin
           if List.mem chooser.txt (roles_in crash) then
             err ~span:lbl.span
               (Printf.sprintf "`%s` has crashed, so it cannot take part in the `crash` branch of `choose by %s`." chooser.txt chooser.txt);
           (* rule 5: one detector *)
           let heads =
             List.filter_map
               (fun ((l : Ast.name), arm) ->
                  match arm with
                  | Ast.ProtoMsg (s, r, _, _) :: _ when s.Ast.txt = chooser.txt -> Some (l.txt, r.Ast.txt)
                  | Ast.ProtoCrashOr (Ast.ProtoMsg (s, r, _, _), _, _) :: _ when s.Ast.txt = chooser.txt -> Some (l.txt, r.Ast.txt)
                  | _ -> None)
               normals
           in
           (match heads with
            | (l1, detector) :: more ->
              (match List.find_opt (fun (_, r) -> r <> detector) more with
               | Some (l2, r2) ->
                 err ~span:lbl.span
                   (Printf.sprintf
                      "`choose by %s` has a `crash` branch, so every other branch must begin with a message to the same role, the one that detects the crash; branch `%s` goes to `%s` but branch `%s` goes to `%s`."
                      chooser.txt l1 detector l2 r2)
               | None ->
                 check_third_parties ~span:lbl.span ~detector ~crashed:chooser.txt
                   ~normals:(List.map (fun (_, arm) -> arm @ rest @ tail) normals) ~crash)
            | [] -> ())
         end);
      List.iter (fun ((l : Ast.name), arm) ->
          if l.txt = "crash" then walk ~tail:[] ~dead:(chooser.txt :: dead) arm
          else
            (* A branch's head is the chooser's own message: whether the
               chooser may crash is judged at the `choose` (a `crash`
               branch), not at the head, so rule 1 skips it. *)
            match arm with
            | Ast.ProtoMsg (s, r, _, _) :: arm_rest when s.Ast.txt = chooser.txt ->
              List.iter
                (fun (x : Ast.name) ->
                   if List.mem x.txt dead then
                     err ~span:x.span (Printf.sprintf "`%s` has crashed, so it cannot take part in its own crash branch (%s)." x.txt (step_text s r)))
                [ s; r ];
              walk ~tail:(rest @ tail) ~dead arm_rest
            | _ -> walk ~tail:(rest @ tail) ~dead arm) branches;
      walk ~tail ~dead rest
  in
  walk ~tail:[] ~dead:[] pdef.Ast.proto_steps


(** A call handler written before calls were typed: its first parameter has
    no annotation, and replying with the now-typed [Actor.reply] made it a
    [Reply]. Report it once, at the parameter, as [reply_untyped_rename],
    with a machine fix renaming each reply on it to [Actor.reply_untyped]
    (so one [forge fix] run migrates the handler). It replaces any linearity
    diagnostic on the parameter raised while the handler was checked
    ([diags_before] is the diagnostic list before that), and is then an
    error; where the handler still checks it is a hint. *)
let check_untyped_reply_param env (h : Ast.actor_handler)
    ~(diags_before : Err.diagnostic list) =
  match h.ah_params with
  | (p : Ast.param) :: _ when p.param_ty = None ->
    let name = p.param_name.txt in
    (match lookup_var name env with
     | Some sch ->
       (match repr (scheme_body sch) with
        | TCon ("Actor.Reply", _) ->
          let errs = env.errors in
          let rec fresh acc = function
            | l when l == diags_before -> acc
            | [] -> acc
            | d :: rest -> fresh (d :: acc) rest in
          let fresh_diags = fresh [] errs.Err.diagnostics in
          let quoted = "`" ^ name ^ "`" in
          (* The handler's replies: each `Actor.reply` / `actor_reply` whose
             channel is a variable of type Reply -- the parameter itself, or
             an alias of it (`let r = actor_reply_retain(reply_to)`).  In an
             untyped handler every one of them is an untyped reply. *)
          let is_reply_var (v : Ast.name) =
            match Hashtbl.find_opt env.type_map v.Ast.span with
            | Some t -> (match repr t with TCon ("Actor.Reply", _) -> true | _ -> false)
            | None -> v.Ast.txt = name in
          let replies =
            List.filter (fun (callee, _, _, args) ->
                match callee, args with
                | ("Actor.reply" | "actor_reply"), Ast.EVar v :: _ -> is_reply_var v
                | _ -> false)
              (March_ast.Calls.calls_with_args [] h.ah_body) in
          let channel_names =
            List.sort_uniq compare
              (name :: List.filter_map (fun (_, _, _, args) ->
                   match args with Ast.EVar v :: _ -> Some v.Ast.txt | _ -> None) replies) in
          let contains m q =
            let lm = String.length m and lq = String.length q in
            let rec go i = i + lq <= lm && (String.sub m i lq = q || go (i + 1)) in
            go 0 in
          (* The linearity errors the untyped channel raised: those naming the
             channel or one of its aliases, and those about the Reply type. *)
          let mentions (d : Err.diagnostic) =
            contains d.message "`Reply("
            || List.exists (fun n -> contains d.message ("`" ^ n ^ "`")) channel_names in
          let is_lin (d : Err.diagnostic) =
            d.severity = Err.Error
            && String.length d.code >= 7 && String.sub d.code 0 7 = "linear_"
            && mentions d in
          let replaced = List.filter is_lin fresh_diags in
          errs.Err.diagnostics <-
            List.filter (fun d -> not (List.memq d replaced)) errs.Err.diagnostics;
          let edits =
            List.filter_map (fun (callee, (ns : Ast.span), _, args) ->
                match callee, args with
                | ("Actor.reply" | "actor_reply"), Ast.EVar _ :: _ ->
                  let whole = ns.Ast.start_line = ns.Ast.end_line
                              && ns.Ast.end_col - ns.Ast.start_col = String.length callee in
                  let text =
                    if callee = "actor_reply" then "actor_reply_untyped"
                    else if whole then "Actor.reply_untyped"
                    else "reply_untyped" in
                  Some (Err.FReplace { span = ns; text })
                | _ -> None)
              replies in
          let diag : Err.diagnostic =
            { severity = (if replaced = [] then Err.Hint else Err.Error);
              span = p.param_name.span;
              message = Printf.sprintf
                  "%s has no type, so `%s` is an untyped call handler: reply with \
                   `Actor.reply_untyped`, or annotate it `Reply(T)`."
                  quoted h.ah_msg.txt;
              labels = []; notes = [];
              code = Err.Code.reply_untyped_rename;
              fix = (match edits with
                  | [] -> None
                  | [e] -> Some (Err.fix e)
                  | es -> Some (Err.fix (Err.FMulti es))) } in
          Err.report errs diag;
          (match errs.Err.diagnostics with
           | d :: _ when d.Err.code = Err.Code.reply_untyped_rename ->
             untyped_reply_handlers :=
               (span_of_expr h.ah_body, d) :: !untyped_reply_handlers
           | _ -> ())
        | _ -> ())
     | None -> ())
  | _ -> ()

(** The untyped call form is deprecated
    (specs/progress/2026-12-18-actor-call-untyped-deprecation.md). Swept once
    the module is solved, so a reply's type and a pid's are known:

    - A call handler whose un-annotated first parameter is answered with
      `Actor.reply_untyped` (or kept with `actor_reply_retain`) gets
      [reply_param_unannotated] at the parameter.  Its fix annotates the
      parameter `Reply(T)`, renames the handler's replies to `Actor.reply`
      and rewrites the calls of that handler in the same file to the typed
      form, so the file checks after it.  It is machine-applicable only when
      every reply answers a value of one known type and the channel is
      answered exactly once on every path (a `Reply` is linear); otherwise
      the fix is a placeholder and the message says why.
    - `Actor.call_untyped(pid, Sentinel, t)` whose target handler is already
      typed gets, on its [deprecated] warning, the fix to
      `Actor.call(pid, Handler, t)`.  The sentinel type is then unused, which
      the unused-type warning reports. *)
let check_untyped_call_form env =
  let ty_at sp = Option.map repr (Hashtbl.find_opt env.type_map sp) in
  let actors =
    List.fold_left (fun acc a ->
        if List.exists (fun b -> b.ufa_name = a.ufa_name && b.ufa_module = a.ufa_module) acc
        then acc else a :: acc) [] !untyped_form_actors in
  let typed_handler (h : Ast.actor_handler) =
    match h.ah_params with
    | { Ast.param_ty = Some (Ast.TyCon (n, _)); _ } :: _ ->
      n.Ast.txt = "Reply" || n.Ast.txt = "Actor.Reply"
    | _ -> false in
  (* A callee respelled: the whole qualified name where the span covers it,
     only the member where it covers just that. *)
  let respell (n : Ast.name) ~qualified ~member ~bare =
    let ns = n.Ast.span in
    let whole = ns.Ast.start_line = ns.Ast.end_line
                && ns.Ast.end_col - ns.Ast.start_col = String.length n.Ast.txt in
    let text =
      if not (String.contains n.Ast.txt '.') then bare
      else if whole then qualified else member in
    Err.FReplace { span = ns; text } in
  let last_segment s = match split_qualified s with Some (_, m) -> m | None -> s in
  (* The actor a pid is of: the one whose state type is the pid's. *)
  let actor_of_pid pid =
    match ty_at (span_of_expr pid) with
    | Some (TCon ("Pid", [ st ])) ->
      let key = pp_ty (repr st) in
      (match List.filter (fun a -> pp_ty (repr a.ufa_state) = key) actors with
       | [ a ] -> Some a
       | _ -> None)
    | _ -> None in
  (* The handler a sentinel routes to, and the sentinel's qualifier as
     written: a sentinel of an ordinary variant picks the handler at its own
     index, one of the actor's own messages (`Bump(0)`) its namesake. *)
  let target a (sentinel : Ast.expr) =
    match sentinel with
    | Ast.ECon (n, _, _) | Ast.EVar n ->
      let qual, bare = match split_qualified n.Ast.txt with
        | Some (q, b) -> Some q, b
        | None -> None, n.Ast.txt in
      let own_msg tn =
        String.ends_with ~suffix:(actor_msg_type_name a.ufa_name) tn in
      let by_name () =
        List.find_opt (fun (h : Ast.actor_handler) -> h.ah_msg.Ast.txt = bare) a.ufa_handlers in
      let h, ty_name = match ty_at (span_of_expr sentinel) with
        | Some (TCon (tn, _)) when own_msg tn -> by_name (), Some tn
        | Some (TCon ("Actor.Request", TCon (tn, _) :: _)) when own_msg tn -> by_name (), Some tn
        | Some (TCon (tn, _)) ->
          (match Hashtbl.find_opt variant_ctor_order tn with
           | Some ctors ->
             let rec idx i = function
               | [] -> None
               | c :: rest -> if c = bare then Some i else idx (i + 1) rest in
             (match idx 0 ctors with
              | Some i -> List.nth_opt a.ufa_handlers i, Some tn
              | None -> None, None)
           | None -> None, None)
        | _ -> None, None in
      (* `Req.GetReq` names the sentinel's type, not a module: drop it. *)
      let qual = match qual, ty_name with
        | Some q, Some tn when last_segment q = last_segment tn ->
          Option.map fst (split_qualified q)
        | q, _ -> q in
      Option.map (fun h -> (h, qual)) h
    | _ -> None in
  (* The typed call a recorded untyped call becomes: its callee and its
     sentinel rewritten.  None when the handler takes a payload (an untyped
     sentinel carries none). *)
  let call_rewrite a (h : Ast.actor_handler) qual
      ((n : Ast.name), _, (sentinel : Ast.expr), cur_module) =
    if List.length h.ah_params <> 1 then None
    else
      let prefix = match qual with
        | Some q -> q ^ "."
        | None ->
          if a.ufa_module = "" || a.ufa_module = cur_module then ""
          else last_segment a.ufa_module ^ "." in
      Some [ respell n ~qualified:"Actor.call" ~member:"call" ~bare:"actor_call";
             Err.FReplace { span = span_of_expr sentinel; text = prefix ^ h.ah_msg.Ast.txt } ] in
  (* The actor whose own message a sentinel is (`Bump(0)`), for a pid
     whose type the call does not pin (an unannotated parameter). *)
  let actor_of_sentinel (sentinel : Ast.expr) =
    let own tn a = String.ends_with ~suffix:("." ^ actor_msg_type_name a.ufa_name) tn
                   || tn = actor_msg_type_name a.ufa_name in
    match ty_at (span_of_expr sentinel) with
    | Some (TCon ("Actor.Request", TCon (tn, _) :: _)) | Some (TCon (tn, _)) ->
      (match List.filter (own tn) actors with [ a ] -> Some a | _ -> None)
    | _ -> None in
  let resolved =
    List.filter_map (fun ((_, pid, sentinel, _) as c) ->
        match (match actor_of_pid pid with
            | Some a -> Some a
            | None -> actor_of_sentinel sentinel) with
        | Some a ->
          (match target a sentinel with
           | Some (h, qual) -> Some (c, a, h, qual)
           | None -> None)
        | None -> None)
      (List.rev !untyped_form_calls) in
  (* The handlers. *)
  List.iter (fun a ->
      List.iter (fun (h : Ast.actor_handler) ->
          match h.ah_params with
          | (p : Ast.param) :: _
            when p.param_ty = None
              && not (Typecheck_builtins.span_may_name_internal p.param_name.Ast.span) ->
            let name = p.param_name.Ast.txt in
            let calls = March_ast.Calls.calls_with_args [] h.ah_body in
            let on_param = function Ast.EVar v :: _ -> v.Ast.txt = name | _ -> false in
            let replies =
              List.filter (fun (c, _, _, args) -> List.mem c untyped_reply_callees && on_param args)
                calls in
            let retained =
              List.exists (fun (c, _, _, args) -> c = "actor_reply_retain" && on_param args) calls in
            let typed_replies =
              List.exists (fun (c, _, _, args) ->
                  List.mem c [ "Actor.reply"; "actor_reply"; "Actor.ack" ] && on_param args) calls in
            if (replies <> [] || retained) && not typed_replies then begin
              let mentions e = List.mem name (free_vars_expr [] e) in
              (* (fewest, most) answers on the channel over the paths through
                 [e]; None where the channel is used other than as a reply's
                 channel, or a reply sits where paths are not followed. *)
              let rec answers (e : Ast.expr) =
                let seq a b = match a, b with
                  | Some (l1, h1), Some (l2, h2) -> Some (l1 + l2, h1 + h2)
                  | _ -> None in
                let alt a b = match a, b with
                  | Some (l1, h1), Some (l2, h2) -> Some (min l1 l2, max h1 h2)
                  | _ -> None in
                let quiet e = if mentions e then None else Some (0, 0) in
                match e with
                | Ast.EApp (Ast.EVar f, [ Ast.EVar c; v ], _)
                  when List.mem f.Ast.txt untyped_reply_callees && c.Ast.txt = name ->
                  seq (Some (1, 1)) (quiet v)
                | Ast.EBlock (es, _) ->
                  List.fold_left (fun acc e -> seq acc (answers e)) (Some (0, 0)) es
                | Ast.ELet (b, _) -> answers b.Ast.bind_expr
                | Ast.EIf (c, t, f, _) -> seq (quiet c) (alt (answers t) (answers f))
                | Ast.EMatch (s, arms, _) ->
                  (match arms with
                   | [] -> quiet s
                   | first :: rest ->
                     let arm (br : Ast.branch) =
                       seq (match br.branch_guard with Some g -> quiet g | None -> Some (0, 0))
                         (answers br.branch_body) in
                     seq (quiet s) (List.fold_left (fun acc br -> alt acc (arm br)) (arm first) rest))
                | e -> quiet e in
              let value_tys =
                List.map (fun (_, _, _, args) ->
                    match args with
                    | [ _; v ] -> ty_at (span_of_expr v)
                    | _ -> None) replies in
              let known = function
                | Some t -> not (mentions_tvar t) && (match t with TError -> false | _ -> true)
                | None -> false in
              let shown = List.sort_uniq compare (List.filter_map (Option.map pp_ty) value_tys) in
              let reply_ty =
                if replies = [] then Error "the channel is kept with `actor_reply_retain` and answered elsewhere"
                else if List.length shown > 1 then
                  Error (Printf.sprintf "it answers with values of different types (%s)"
                           (String.concat ", " (List.map (fun t -> "`" ^ t ^ "`") shown)))
                else if not (List.for_all known value_tys) then
                  Error "the type of the value it answers with is not known here"
                else Ok (List.hd shown) in
              let why_not =
                match reply_ty with
                | Error why -> Some why
                | Ok _ ->
                  if retained then Some "the channel is kept with `actor_reply_retain`"
                  else match answers h.ah_body with
                    | Some (1, 1) -> None
                    | Some _ -> Some "it does not answer exactly once on every path, as a `Reply` must"
                    | None -> Some "the channel is used other than as a reply's" in
              let t_text = match reply_ty with Ok t -> t | Error _ -> "_" in
              let renames =
                List.map (fun (c, ns, _, _) ->
                    respell { Ast.txt = c; span = ns } ~qualified:"Actor.reply" ~member:"reply"
                      ~bare:"actor_reply") replies in
              let calls_here =
                if why_not <> None then []
                else
                  List.concat_map (fun (((n : Ast.name), _, _, _) as c, a', h', qual) ->
                      if a' == a && h' == h && n.Ast.span.Ast.file = p.param_name.Ast.span.Ast.file
                      then Option.value ~default:[] (call_rewrite a h qual c)
                      else []) resolved in
              let edits =
                Err.FReplace { span = p.param_name.Ast.span;
                               text = Printf.sprintf "%s : Reply(%s)" name t_text }
                :: renames @ calls_here in
              let quoted = "`" ^ name ^ "`" in
              let message = match why_not with
                | None ->
                  Printf.sprintf
                    "%s has no type, so `%s` is an untyped call handler, a deprecated form: \
                     annotate it `Reply(%s)` and answer with `Actor.reply`."
                    quoted h.ah_msg.Ast.txt t_text
                | Some why ->
                  Printf.sprintf
                    "%s has no type, so `%s` is an untyped call handler, a deprecated form: \
                     annotate it `Reply(T)` by hand, with `T` the type of its answer, and \
                     answer with `Actor.reply`. `forge fix` cannot, because %s."
                    quoted h.ah_msg.Ast.txt why in
              Err.report env.errors
                { severity = Err.Warning; span = p.param_name.Ast.span; message;
                  labels = []; notes = [];
                  code = Err.Code.reply_param_unannotated;
                  fix = Some (Err.fix ~tier:(if why_not = None then Err.Machine_applicable
                                             else Err.Has_placeholders)
                                (Err.FMulti edits)) }
            end
          | _ -> ()) a.ufa_handlers) actors;
  (* The calls of handlers already typed. *)
  List.iter (fun (((n : Ast.name), _, _, _) as c, a, h, qual) ->
      if typed_handler h then
        match call_rewrite a h qual c with
        | Some edits ->
          env.errors.Err.diagnostics <-
            List.map (fun (d : Err.diagnostic) ->
                if d.Err.code = Err.Code.deprecated && d.Err.span = n.Ast.span && d.Err.fix = None
                then { d with fix = Some (Err.fix (Err.FMulti edits)) }
                else d) env.errors.Err.diagnostics
        | None -> ())
    resolved

(** Register actor [name] as a zero-arg constructor (so `spawn(Name)`
    typechecks) and each `on Msg(...)` handler as a constructor of
    "<Name>_Msg", owned by module [ci_module], under every key
    [actor_msg_ctor_keys] lists.  ALL params are included,
    annotated or not, so constructor arity is always correct; an unannotated
    one gets a unique TyVar placeholder ("$p<i>_<Msg>") that instantiates to a
    fresh unification variable, so `send(pid, Msg(x))` typechecks even when
    the handler omits the annotation.  Shared by [check_decl]'s DActor arm and
    the nested-module forward pass in its DMod arm: the two must build
    IDENTICAL entries so [add_ctor] dedups the second registration instead of
    making every message constructor "defined by multiple types". *)
let register_actor_ctors ~ci_module env (name : Ast.name) (actor : Ast.actor_def) =
  Hashtbl.replace env.actor_names name.txt ();
  if ci_module <> "" then Hashtbl.replace env.actor_names (ci_module ^ "." ^ name.txt) ();
  let env = { env with ctors =
    add_ctor name.txt { ci_type = name.txt; ci_params = []; ci_arg_tys = []; ci_module; ci_vis = Ast.Public;
                        ci_is_actor_msg = false; ci_reply = None }
      env.ctors } in
  List.fold_left (fun acc_env (h : Ast.actor_handler) ->
      let arg_tys = List.mapi (fun i (p : Ast.param) ->
          match p.param_ty with
          | Some ty -> ty
          | None ->
            (* Unique name per (handler, position) so each instantiation
               gets an independent fresh variable. *)
            Ast.TyVar { txt = Printf.sprintf "$p%d_%s" i h.ah_msg.txt;
                        span = p.param_name.span }
        ) h.ah_params in
      (* A first parameter annotated `Reply(T)` makes this a call handler:
         the channel is the runtime's to supply, so the constructor takes the
         rest (placeholders keep their original indices). *)
      let reply, arg_tys = match h.ah_params, arg_tys with
        | p0 :: _, _ :: rest ->
          (match reply_annotation env p0.Ast.param_ty with
           | Some t -> Some t, rest
           | None -> None, arg_tys)
        | _ -> None, arg_tys in
      let ci = { ci_type = actor_msg_type_name name.txt; ci_params = [];
                 ci_arg_tys = arg_tys; ci_module; ci_vis = Ast.Public;
                 ci_is_actor_msg = true; ci_reply = reply } in
      { acc_env with ctors =
          List.fold_left (fun ctors k -> add_ctor k ci ctors) acc_env.ctors
            (actor_msg_ctor_keys ~ci_module name.txt h.ah_msg.txt) }
    ) env actor.actor_handlers

(** Warn on an [impl Eq] / [impl Ord] method whose whole body hands its own
    two parameters back to the same operation: [a == b], [a != b],
    [eq(a, b)] or [Eq.eq(a, b)] in an [eq]; [compare(a, b)] or
    [Ord.compare(a, b)] in a [compare] (either argument order).  `==` on a
    type with a hand-written [Eq] calls that impl on every backend, so such
    a body calls itself forever.  A program copying the old "coherence
    witness" idiom used to get a structural compare when compiled.
    specs/progress/2026-12-18-warn-self-recursive-eq-impl.md *)
let warn_self_recursive_impl env (idef : Ast.impl_def) =
  (* On a primitive, `==` and `compare` are the builtin comparison, so
     `impl Eq(Int) do fn eq(a, b) do a == b end end` is fine. *)
  let primitive = match idef.impl_ty with
    | Ast.TyCon ({ txt = ("Int" | "Float" | "String" | "Bool" | "Unit" | "Atom" | "Char"); _ }, []) -> true
    | _ -> false in
  let ops = match idef.impl_iface.txt with
    | _ when primitive -> None
    | "Eq" -> Some ("eq", [ "=="; "!="; "eq"; "Eq.eq" ])
    | "Ord" -> Some ("compare", [ "compare"; "Ord.compare" ])
    | _ -> None in
  match ops with
  | None -> ()
  | Some (meth, callees) ->
    List.iter (fun ((mname : Ast.name), (fd : Ast.fn_def)) ->
        if mname.txt = meth then
          match fd.fn_clauses with
          | [ { fc_params = [ p1; p2 ]; fc_guard = None; fc_body; _ } ] ->
            let pname = function
              | Ast.FPNamed { param_name; _ } -> Some param_name.txt
              | Ast.FPPat (Ast.PatVar n) -> Some n.txt
              | _ -> None in
            let rec strip = function
              | Ast.EBlock ([ e ], _) | Ast.EAnnot (e, _, _) -> strip e
              | e -> e in
            let var_name = function Ast.EVar n -> Some n.txt | _ -> None in
            (match pname p1, pname p2, strip fc_body with
             | Some a, Some b, Ast.EApp (f, [ x; y ], sp) when a <> b ->
               (match var_name (strip f), var_name (strip x), var_name (strip y) with
                | Some callee, Some x, Some y
                  when List.mem callee callees
                       && ((x = a && y = b) || (x = b && y = a)) ->
                  let call =
                    if callee = "==" || callee = "!=" then Printf.sprintf "%s %s %s" x callee y
                    else Printf.sprintf "%s(%s, %s)" callee x y in
                  Err.warning ~code:Err.Code.self_recursive_impl env.errors ~span:sp
                    (Printf.sprintf
                       "This `%s` calls itself and never returns: `%s` on this type \
                        runs this impl's `%s` again.\n\
                        Compare the fields instead, or use `derive %s`."
                       meth call meth idef.impl_iface.txt)
                | _ -> ())
             | _ -> ())
          | _ -> ())
      idef.impl_methods

(** Run [f], the check of the body of [owner], so that the early uses in it
    are recorded as that function's. *)
let with_early_owner (owner : early_fn option) f =
  let t = !early in
  let saved = t.et_owner in
  t.et_owner <- owner;
  Fun.protect ~finally:(fun () -> t.et_owner <- saved) f

(** [owner] has been checked with type [sch]: settle what waited for it
    ([early_define]) and return what its name is bound to from here on. *)
let define_early env owner sch =
  match owner with
  | None -> sch
  | Some f ->
    early_define env f sch;
    (match f.ef_state with Closed s -> s | _ -> Mono f.ef_ph)

(** Pre-binds a module's own functions to their [early_fn], one call per
    function.  The first of several functions with one name gets the binding,
    also over a builtin or a prelude function of that name: a use above the
    definition means the module's own function, in both backends.  Code of the
    standard library in the same unit keeps the covered binding
    ([with_stdlib_names]), so a program's function records what it covers. *)
let prebind_own_fn () =
  let seen = Hashtbl.create 16 in
  fun ~path (def : Ast.fn_def) env ->
    let name = def.fn_name.txt in
    if Hashtbl.mem seen name then env
    else begin
      Hashtbl.replace seen name ();
      let f = early_fn ~path ~name ~span:def.fn_name.span (Some def) in
      (match StrMap.find_opt name env.vars with
       | Some outer when env.cap_qual_prefix = ""
                      && not (span_is_stdlib def.fn_name.span) ->
         !early.et_covered <-
           (name, outer, StrMap.find_opt name env.fn_arities) :: !early.et_covered
       | _ -> ());
      bind_var name (Mono f.ef_ph) env
    end

(** Check the top-level declaration [d] with [check].  The driver puts the
    standard library's declarations and the program's into one unit, so a
    program's function named like an interface method (`show`) is in scope in
    the prelude's own bodies too.  They mean the method: `println` must not
    take the type of the program's `show`.  So a declaration from a standard
    library file is checked with what those functions cover. *)
let with_stdlib_names env d check =
  match !early.et_covered with
  | [] -> check env d
  | covered when Typecheck_builtins.file_is_stdlib (Typecheck_layer.decl_file d) ->
    let bind name var arity env =
      { env with
        vars = StrMap.update name (fun _ -> var) env.vars;
        fn_arities = StrMap.update name (fun _ -> arity) env.fn_arities } in
    let inner = List.fold_left (fun e (name, outer, arity) ->
        bind name (Some outer) arity e) env covered in
    List.fold_left (fun e (name, _, _) ->
        bind name (StrMap.find_opt name env.vars) (StrMap.find_opt name env.fn_arities) e)
      (check inner d) covered
  | _ -> check env d

let rec check_decl env (d : Ast.decl) : env =
  check_reply_placement_decl env d;
  match d with
  | Ast.DFn (def, sp) ->
    let early_f =
      match Hashtbl.find_opt !early.et_by_key
              (own_path env ^ "." ^ def.fn_name.txt, def.fn_name.span) with
      | Some { ef_state = Unchecked; _ } as f -> f
      | _ -> None in
    let sch = with_early_owner early_f (fun () -> check_fn ?early:early_f env def sp) in
    let sch = define_early env early_f sch in
    discharge_constraints env sp;
    let was_local_fn = StrMap.mem def.fn_name.txt env.local_fns in
    let env = bind_var def.fn_name.txt sch env in
    (* bind_var cleared this fn's own fn_arities/local_fns entries (shadow
       semantics); restore them so later same-module calls keep the
       direct-call arity check AND keep being recorded as genuine Call
       references (see [bind_var]'s [local_fns] shadowing-discipline
       comment — this is [check_fn]'s post-hoc mirror site: the module's
       pass-1 prebind put this fn's name in [local_fns] before [check_fn]
       ran; without restoring it here, EVERY same-module call to a fn
       checked later than its own definition would silently stop being
       recorded, since [bind_var]'s unconditional removal has nothing left
       to re-add it). *)
    let env =
      let arity = match def.fn_clauses with
        | c :: _ -> List.length c.Ast.fc_params | [] -> 0 in
      { env with fn_arities =
          StrMap.add def.fn_name.txt (arity, def.fn_name.span) env.fn_arities;
        local_fns =
          if was_local_fn then StrMap.add def.fn_name.txt () env.local_fns
          else env.local_fns } in
    (* Reconcile the QUALIFIED prebind (`Mod.fn`) with the fn's REAL body-checked
       scheme.  desugar's [qualify_module_refs] (lib/desugar/desugar.ml) rewrites
       every intra-nested-module reference to the qualified form (e.g. `App.id`),
       and [prebind_mod_members] seeds that name with either a fresh
       `Mono (fresh_var 0)` placeholder (UNANNOTATED fn — [prebind_fn_scheme]
       returned None) or a scheme built purely from annotation SYNTAX
       (ANNOTATED fn — never unified against the body, so `fn launder(x:a):b do x`
       keeps a decoupled `a -> b` that erases through every call).  Either way the
       prebind is NOT the validated scheme; a sibling fn resolving the qualified
       name gets a decoupled `?a -> ?b` that ERASES the type of anything laundered
       through it (a general type-soundness hole; the proof-cap forge was one
       exploitation).  Bind the qualified name to [sch] — the scheme [check_fn]
       actually validated against the body — UNCONDITIONALLY (both the placeholder
       and the un-body-validated-annotation cases).  This is codegen-safe: mono/TIR
       key on the per-span [type_map] types, not this env scheme, and the full
       [llvm_ir_validity_gate] (CRDT/distributed fixtures) is clean under it.
       Forward references — where a caller earlier in the module already pinned the
       placeholder to its own decoupled use — are handled UPSTREAM by
       [dependency_order_dfn_run]: its [deps_of]/[local_of] now sees the qualified
       reference (`App.id`) as a dependency on the local `id`, so `id` is checked
       (and this rebind runs) BEFORE any caller.  Across sibling modules the
       same job falls to [Typecheck_reorder.dependency_order_dmod_run]
       (callees' groups first).  A use that came before this definition all
       the same (another member of a recursive group, an actor above it, a
       module of the same cycle) is compared with it by [define_early].

       [prebind_mod_members] seeds a fn's qualified key under TWO prefixes,
       reconcile BOTH so no qualified key retains a decoupled scheme:
       - [cap_qual_prefix] — the accumulated dotted path of ENCLOSING nested
         modules ("" at the entry module, then the nested names, entry mod
         stripped): matches [prebind_mod_members]'s [prefix] recursion (:8626).
       - [current_module] — the CURRENT module's own name.  At the ENTRY module,
         [check_module_core] seeds the entry's own top-level fns under
         `EntryMod.fn` (`prebind_mod_members m.mod_name.txt`, :8732) while
         [cap_qual_prefix] is still "", so the entry-self-qualified key
         (`Main.id`, or a nested sibling's `T.id` reference to the entry `T`)
         would otherwise never be reconciled — a memory-unsafe erasure when the
         explicit `EntryMod.id` form is written.  (For a nested module both
         prefixes may coincide or nest; deduping by the [<>""] guards + a set
         avoids a redundant rebind, and rebinding the same real [sch] twice is
         harmless anyway.) *)
    let reconcile_qkey env prefix =
      if prefix = "" then env
      else
        let qname = prefix ^ "." ^ def.fn_name.txt in
        (match StrMap.find_opt qname env.vars with
         | Some _ -> bind_var qname sch env
         | None   -> env)
    in
    let env = reconcile_qkey env env.cap_qual_prefix in
    let env =
      if env.current_module <> env.cap_qual_prefix
      then reconcile_qkey env env.current_module else env
    in
    env

  | Ast.DLet (_vis, b, sp) ->
    (* Two levels up, and an [early_fn] of its own, as for a function: its
       type can rest on an early use too (`let r = h(1)` above `fn h`). *)
    let open_env = enter_level env in
    let env' = enter_level open_env in
    let early_f = match b.bind_pat with
      | Ast.PatVar n -> Some (early_fn ~path:(own_path env) ~name:n.txt ~span:n.span None)
      | _ -> None in
    (* A top-level `let` binding's RHS has no enclosing function — see
       [with_no_caller]. Without this, any Call/Ctor reference in the RHS
       gets misattributed to whatever [DFn] [check_decl] happened to check
       last in module order (or a stale caller from an earlier file in a
       multi-file compilation).
       A `let x : T = e` annotation is checked exactly as the block-[let]
       path checks it ([infer_let_annotated]); it used to be ignored here, so
       `let x : Int = "hello"` at module level was silently accepted.
       All of it under [with_deferred_pending], through the unification with
       the pattern, so a lambda argument in the RHS whose parameter type a
       later argument or the annotation fixes (`let r = ap2(fn s -> 0,
       S1(1))`) is judged once the binding is solved. *)
    let rhs_ty, bindings =
      with_early_owner early_f @@ fun () ->
      with_deferred_pending env' @@ fun () ->
      let rhs_ty = with_no_caller env' (fun () ->
        infer_let_annotated env' sp b.bind_ty b.bind_expr) in
      Hashtbl.replace env.type_map sp (repr rhs_ty);
      let bindings, pat_ty = infer_pattern ~expected:rhs_ty env' b.bind_pat in
      unify env' ~span:sp ~reason:(Some (RLetBind sp))
        ~provided:(provided_of_expr b.bind_expr rhs_ty) rhs_ty pat_ty;
      (rhs_ty, bindings) in
    discharge_constraints ~keep_fields:true env sp;
    ignore (leave_level env');
    (* Part C, Phase C2 (specs/2026-10-06-linear-ringbuf-and-sendable-arrays-
       design.md section 3.5): an always_linear type, or a type that holds
       one, cannot be a module-level `let`.  A module-level value is shared by
       every function and every actor, so it can never be consumed exactly
       once; before this rule `let rb = RingBuf.make(8)` at module level (hole
       H6) was a buffer every actor and thread shared, and a module-level
       Handle or LinearMap was silently accepted too.  Judged on the solved
       RHS type with [contains_linear], so a buffer inside a tuple, Option or
       record field is caught as well. *)
    (match repr rhs_ty with
     | TError -> ()
     | t when contains_linear env t ->
       let what = match b.bind_pat with
         | Ast.PatVar n -> Printf.sprintf "`%s`" n.Ast.txt
         | _ -> "This binding" in
       Err.error ~code:Err.Code.linear_module_let env.errors ~span:sp
         (Printf.sprintf
            "%s has the linear type `%s`, so it cannot be a module-level `let`: \
             a module-level value is shared by every function and every actor, \
             and a linear value must be consumed exactly once.\n\
             Create it where it is used, or keep it in an actor's state."
            what (pp_ty t))
     | _ -> ());
    (* Same Vault value restriction as the block-[let] path above. *)
    if b.bind_ty = None then demote_block_vault_handle_vars rhs_ty;
    (* Generalise simple variable bindings at module level *)
    let gen_bnd bnd = match bnd with
      | (name, Mono t) ->
        (name, define_early env early_f
           (lift_pending_constraints env open_env.level (generalize open_env.level t)))
      | other          -> other
    in
    let bindings' = match b.bind_pat with
      | Ast.PatVar _ -> List.map gen_bnd bindings
      | _            -> bindings
    in
    discharge_constraints env sp;
    (match b.bind_pat with
     | Ast.PatVar n -> Hashtbl.replace cap_module_let_names n.Ast.txt ()
     | _ -> ());
    bind_vars bindings' env

  | Ast.DType (_vis, name, params, typedef, _sp) ->
    Hashtbl.replace env.decl_sites ("type:" ^ name.txt) _sp;
    let is_canonical_dist_link_down_reason =
      let nullary name (v : Ast.variant) =
        v.var_name.txt = name && v.var_args = []
      in
      let crash_with_string (v : Ast.variant) =
        v.var_name.txt = "Crash"
        && match v.var_args with
           | [Ast.TyCon (arg, [])] -> arg.txt = "String"
           | _ -> false
      in
      env.current_module = "DistLink"
      && name.txt = "DownReason"
      && params = []
      && match typedef with
         | Ast.TDVariant [normal; killed; crash; node_down] ->
           nullary "Normal" normal
           && nullary "Killed" killed
           && crash_with_string crash
           && nullary "NodeDown" node_down
         | _ -> false
    in
    (* Only the entry module's own top-level types collide: TIR unwraps the
       entry module, so its `DownReason` reaches the backend under the bare
       name the monitor ABI reserves, while a nested or library module's type
       is qualified (`Sub.DownReason`) and shadows the built-in harmlessly.
       [cap_qual_prefix] is "" exactly at the entry module's top level.  (This
       used to test [current_module = enclosing_package], which never held for
       user code: the stdlib baseline env leaves [enclosing_package] set to
       "StdlibBaseline", so the redeclaration slipped through and crashed
       [Llvm_emit.emit_module].) *)
    if env.cap_qual_prefix = ""
       && (name.txt = "Down" || name.txt = "DownReason")
       && not is_canonical_dist_link_down_reason then begin
      Err.error ~code:Err.Code.reserved_type_name env.errors ~span:name.span
        (Printf.sprintf
           "Type `%s` is reserved by the local-monitor runtime ABI and cannot be redeclared here. Rename it, or declare it inside a nested module."
           name.txt);
      env
    end else
    let env1 = { env with types = add_decl_type name (List.length params) env.types } in
    (match typedef with
     | Ast.TDVariant variants ->
       let param_names = List.map (fun (p : Ast.name) -> p.txt) params in
       Hashtbl.replace variant_ctor_order (Typecheck_nominal.decl_identity name)
         (List.map (fun (v : Ast.variant) -> v.var_name.txt) variants);
       (* Check for duplicate constructor names within this type.
          Track (name, span) pairs so we can point at both occurrences. *)
       let _ = List.fold_left (fun seen (v : Ast.variant) ->
           match List.assoc_opt v.var_name.txt seen with
           | Some first_sp ->
             Err.error ~code:Err.Code.duplicate_constructor env.errors ~span:v.var_name.span
               (Printf.sprintf
                  "type `%s` defines constructor `%s` more than once\n\
                   Constructors are the named cases of a variant type — \
                   each must have a unique name within the type.\n\
                   First defined at %s:%d:%d"
                  name.txt v.var_name.txt
                  first_sp.Ast.file first_sp.Ast.start_line first_sp.Ast.start_col);
             seen
           | None -> (v.var_name.txt, v.var_name.span) :: seen
         ) [] variants in
       List.fold_left (fun e (v : Ast.variant) ->
           let ci = { ci_type    = Typecheck_nominal.decl_identity name
                    ; ci_params  = param_names
                    ; ci_arg_tys = v.var_args
                    ; ci_module  = env.current_module
                    ; ci_vis     = v.var_vis
                    ; ci_is_actor_msg = false; ci_reply = None } in
           (* Register both bare "CtorName" and qualified "TypeName.CtorName"
              so users can write either form for disambiguation. *)
           let qual_key = name.txt ^ "." ^ v.var_name.txt in
           { e with ctors = add_ctor qual_key ci (add_ctor v.var_name.txt ci e.ctors) }
         ) env1 variants
     | Ast.TDRecord fields ->
       let param_names = List.map (fun (p : Ast.name) -> p.txt) params in
       (* Check for duplicate field names within this record.
          Track (name, span) pairs so we can point at both occurrences. *)
       let _ = List.fold_left (fun seen (f : Ast.field) ->
           match List.assoc_opt f.fld_name.txt seen with
           | Some first_sp ->
             Err.error ~code:Err.Code.duplicate_field env.errors ~span:f.fld_name.span
               (Printf.sprintf
                  "record `%s` defines field `%s` more than once\n\
                   First defined at %s:%d:%d"
                  name.txt f.fld_name.txt
                  first_sp.Ast.file first_sp.Ast.start_line first_sp.Ast.start_col);
             seen
           | None -> (f.fld_name.txt, f.fld_name.span) :: seen
         ) [] fields in
       (* Propagate field-level linearity annotations into the surface type so
          that expand_record returns TLin wrappers for linear fields.  This
          enables both the EField check and let-binding linearity propagation
          (bind_vars_with_linearity) to see the linear field constraint. *)
       let field_pairs = List.map (fun (f : Ast.field) ->
           let fty = match f.fld_lin with
             | Ast.Unrestricted -> f.fld_ty
             | lin -> Ast.TyLinear (lin, f.fld_ty)
           in
           (f.fld_name.txt, fty)
         ) fields in
       register_record_name ~name:name.txt field_pairs;
       { env1 with records = StrMap.add name.txt (param_names, field_pairs) env1.records }
     | Ast.TDAlias (rhs, _) ->
       (* A transparent alias: record the right-hand side so [surface_ty]
          resolves a mention of this name to it.  Keyed by the QUALIFIED name
          inside a module — see [ty_aliases]'s comment for why the bare key is
          deliberately not registered there. *)
       let key =
         if env.current_module = "" then name.txt else env.current_module ^ "." ^ name.txt
       in
       let param_names = List.map (fun (p : Ast.name) -> p.txt) params in
       { env1 with ty_aliases = StrMap.add key (param_names, rhs) env1.ty_aliases })

  | Ast.DActor (_vis, name, actor, _sp) ->
    if actor.actor_internal && span_is_stdlib _sp then begin
      (* The name as a user would write it: desugar spells a stdlib actor
         `Mod__Actor`; the error says `Mod.Actor`. *)
      let shown =
        let b = Buffer.create (String.length name.txt) in
        let n = String.length name.txt in
        let i = ref 0 in
        while !i < n do
          if !i + 1 < n && name.txt.[!i] = '_' && name.txt.[!i + 1] = '_'
          then (Buffer.add_char b '.'; i := !i + 2)
          else (Buffer.add_char b name.txt.[!i]; incr i)
        done;
        Buffer.contents b in
      Hashtbl.replace env.stdlib_internal_actors name.txt shown;
      Hashtbl.replace env.stdlib_internal_actors (actor_msg_type_name name.txt) shown
    end;
    Hashtbl.replace env.decl_sites ("actor:" ^ name.txt) name.span;
    Hashtbl.replace env.decl_sites ("actorbody:" ^ name.txt) _sp;
    (* Each handler parameter, so a message built with a wrong payload can
       point at the parameter that fixes its type. *)
    List.iter (fun (h : Ast.actor_handler) ->
        List.iteri (fun i (p : Ast.param) ->
            Hashtbl.replace env.decl_sites
              (Printf.sprintf "msgparam:%s.%s|%d" name.txt h.ah_msg.txt i)
              p.param_name.span) h.ah_params) actor.actor_handlers;
    (* An `@[remote]` actor's routable handlers (one parameter annotated with
       a named type): their dispatch is generated, so a missing codec for the
       payload type is reported at the annotation the user wrote. *)
    if actor.actor_remote then
      List.iter (fun (h : Ast.actor_handler) ->
          match h.ah_params with
          | [ { param_ty = Some (Ast.TyCon (tn, [])); _ } ] ->
            Hashtbl.replace env.decl_sites
              (Printf.sprintf "remotepayload:%s.%s:%s" name.txt h.ah_msg.txt tn.txt) tn.span
          | _ -> ()) actor.actor_handlers;
    (* Build the state record type from field declarations *)
    let state_ty =
      let tvars = ref [] in
      let flds = List.map (fun (f : Ast.field) ->
          (* Honour a `linear`/`affine` field qualifier, as a record type
             declaration does; it used to be dropped here, so a qualified state
             field was an ordinary one. *)
          let fty = match f.fld_lin with
            | Ast.Unrestricted -> f.fld_ty
            | lin -> Ast.TyLinear (lin, f.fld_ty)
          in
          (f.fld_name.txt, surface_ty env ~tvars fty)) actor.actor_state in
      TRecord (List.sort (fun (a,_)(b,_) -> String.compare a b) flds)
    in
    (* Check for duplicate handler names — two `on Msg(...)` arms for the
       same message name is always a programmer error. *)
    let _ = List.fold_left (fun seen (h : Ast.actor_handler) ->
        (match List.assoc_opt h.ah_msg.txt seen with
         | Some (first : Ast.span) ->
           Err.report env.errors
             { Err.severity = Err.Error; span = h.ah_msg.span;
               message = Printf.sprintf
                   "Actor `%s` has a second handler for `%s`, and a message reaches only one.\n\
                    Remove one of the two, or rename one and send it under its new name."
                   name.txt h.ah_msg.txt;
               labels = [ { Err.lbl_span = first;
                            lbl_message = Printf.sprintf "the first `%s` handler is here" h.ah_msg.txt } ];
               notes = []; code = Err.Code.duplicate_handler; fix = None }
         | None -> ());
        (h.ah_msg.txt, h.ah_msg.span) :: seen
      ) [] actor.actor_handlers in
    (* Register actor name as a zero-arg constructor (so spawn(ActorName) typechecks)
       and message constructors so ECon lookups succeed.
       Include ALL params — annotated and unannotated — so constructor arity
       is always correct.  Unannotated params are given a unique TyVar placeholder
       (named "$p<i>_<Msg>") that resolves to a fresh unification variable during
       instantiation; this ensures `send(pid, Msg(x))` typechecks correctly even
       when the handler omits a type annotation. *)
    let env_with_ctors =
      register_actor_ctors ~ci_module:env.current_module env name actor in
    (* `init(env : T, …)` (D24): the parameters are in scope in the init
       expression (and in a supervise block's child `init` arguments, below),
       and their types are recorded for `spawn(A, …)` to check against.  They
       are bound exactly as a handler's parameters are ([bind_lam_param]), so
       a linear parameter is tracked the same way. *)
    let init_tvars = ref [] in
    let init_sig =
      List.map (fun (p : Ast.param) ->
          let t = match p.param_ty with
            | Some ann -> surface_ty env_with_ctors ~tvars:init_tvars ann
            | None -> fresh_var env.level   (* the grammar requires one *)
          in
          (p.param_name.txt, t)) actor.actor_init_params
    in
    Hashtbl.replace env.actor_init_sigs name.txt init_sig;
    (* Where `init` is declared, for the spawn-arity error's label: its
       parameter list (first name to the last type's name when that is a
       plain one), or the init expression for the bare form. *)
    Hashtbl.replace env.decl_sites ("actorinit:" ^ name.txt)
      (match actor.actor_init_params with
       | [] -> span_of_expr actor.actor_init
       | (first : Ast.param) :: _ ->
         let last = List.nth actor.actor_init_params (List.length actor.actor_init_params - 1) in
         let stop = match last.param_ty with
           | Some (Ast.TyCon (tn, [])) -> tn.span
           | _ -> last.param_name.span in
         { first.param_name.span with
           Ast.end_line = stop.end_line; end_col = stop.end_col });
    report_duplicate_params env actor.actor_init_params;
    let init_env =
      List.fold_left2
        (fun e (p : Ast.param) (_, t) -> bind_lam_param e p.param_name.span p (Some t))
        env_with_ctors actor.actor_init_params init_sig
    in
    (* Check init expression — must return the state record type.  Neither
       the init expr nor any handler body below is checked via [check_fn], so
       there is no enclosing function — see [with_no_caller]. *)
    with_no_caller init_env (fun () ->
      check_expr init_env actor.actor_init state_ty
        ~reason:(Some (RBuiltin "actor init must return the initial state record")));
    (* A supervise block's `Child name(args)` (D24): the args are the child's
       `init` arguments, evaluated in the supervisor's spawn glue where the
       supervisor's own `init` params are in scope.  Checked against the
       child's recorded signature exactly as `spawn(Child, args)` is. *)
    (match actor.actor_supervise with
     | None -> ()
     | Some sc ->
       let state_fields = List.map (fun (f : Ast.field) -> f.fld_name.txt) actor.actor_state in
       List.iter (fun (sf : Ast.supervise_field) ->
           (* The child's pid is kept in the supervisor's state field
              [sf_name]; both backends look it up by name. *)
           if not (List.mem sf.sf_name.txt state_fields) then begin
             let child = match sf.sf_ty with
               | Ast.TyCon (c, []) -> Printf.sprintf "the `%s` child's pid" c.txt
               | _ -> "this child's pid" in
             let guess = suggest_field sf.sf_name.txt
                 (List.map (fun f -> (f, t_unit)) state_fields) in
             Err.report env.errors
               { Err.severity = Err.Error; span = sf.sf_name.span;
                 message = Printf.sprintf
                     "`%s`'s state does not have a field called `%s` to hold %s.\n%s"
                     name.txt sf.sf_name.txt child
                     (match guess with
                      | Some g -> Printf.sprintf "Did you mean `%s`?" g
                      | None ->
                        Printf.sprintf "A supervisor keeps each child's pid in one of its \
                                        state fields; add `%s : Int` to its `state { … }`."
                          sf.sf_name.txt);
                 labels = []; notes = [];
                 code = Err.Code.supervise_field_missing;
                 fix = Err.fix_opt (Option.map (fun g -> Err.FReplace { span = sf.sf_name.span; text = g }) guess) }
           end;
           match sf.sf_ty with
           | Ast.TyCon (child, []) when report_not_actor env ~where:"this supervise block" child ->
             List.iter (fun a -> ignore (infer_expr init_env a)) sf.sf_init_args
           | Ast.TyCon (child, []) ->
             with_no_caller init_env (fun () ->
               check_spawn_args init_env ~site_span:sf.sf_name.span
                 ~spelling:(Printf.sprintf "`%s %s(…)`" child.txt sf.sf_name.txt)
                 child.txt sf.sf_init_args)
           | _ -> ()) sc.sc_fields);
    (* Check handlers with state and message params in scope *)
    List.iter (fun (h : Ast.actor_handler) ->
        let handler_env = bind_var "state" (Mono state_ty) env_with_ctors in
        (* The state's linear fields are owned by [state] for the turn: see the
           move-out rules at [record_whole_use]. *)
        let handler_env = bind_linear_field_sentinels "state" state_ty handler_env in
        (* Shadow the global `self` builtin (registered as plain Int — see
           its definition above) with this actor's own Pid[state_ty], the
           same type `spawn(name)` produces for this actor elsewhere.  Only
           valid inside a handler body, exactly like `state` above. *)
        let handler_env =
          bind_var "self" (Mono (TCon ("Pid", [state_ty]))) handler_env in
        (* [bind_lam_param], not a bare [bind_var]: it is what applies the
           `always_linear` / [TLin] promotion that a named function's
           parameters get.  Binding these plainly meant a handler's parameters
           were tracked for NEITHER must-use nor at-most-once — wider than the
           lambda hole, which at least catches duplication — so the one idiom
           the language documents for handing a resource between actors
           (finding L6: a linear value sent as a message is a zero-copy move)
           enforced the sender's half and dropped the receiver's.  See
           specs/todos/2026-09-11-linear-actor-handler-parameter-untracked.md. *)
        report_duplicate_params env h.ah_params;
        let diags_before = env.errors.Err.diagnostics in
        let handler_env =
          List.fold_left
            (fun e (p : Ast.param) -> bind_lam_param e p.Ast.param_name.Ast.span p None)
            handler_env h.ah_params
        in
        (* Handler body must return the state record type — emit rich
           diagnostic. No enclosing function — see [with_no_caller]. *)
        let inferred =
          with_deferred_pending handler_env (fun () ->
              with_no_caller handler_env (fun () -> infer_expr handler_env h.ah_body)) in
        (* A linear parameter must be consumed by the time the handler returns.
           Storing it into the returned state counts: `{ state with st: s }`
           references `s`, which marks it used. *)
        let handler_param_names =
          List.map (fun (p : Ast.param) -> p.Ast.param_name.Ast.txt) h.ah_params in
        let state_sentinels =
          List.filter_map (fun le ->
              if String.length le.le_name > 6 && String.sub le.le_name 0 6 = "state#"
              then Some le.le_name else None) handler_env.lin in
        check_linear_all_consumed handler_env ~scope_span:h.ah_msg.Ast.span
          (handler_param_names @ state_sentinels);
        judge_pending ~defer:false handler_env ~scope_span:h.ah_msg.Ast.span
          (List.filter (fun le -> List.mem le.le_name handler_param_names)
             handler_env.lin);
        let shadow_env = { handler_env with errors = Err.create () } in
        (* Note: pending_constraints and type_map are shared (shallow copy) —
           intentional; only error reporting is isolated. *)
        unify shadow_env ~span:h.ah_msg.span ~reason:None
          (repr inferred) (repr state_ty);
        if Err.has_errors shadow_env.errors then
          Err.report handler_env.errors
            { severity = Error;
              span = h.ah_msg.span;
              message = Printf.sprintf
                "The handler for `%s` must return `%s`'s new state, a `%s`, \
                 but it returns %s.\n\
                 A handler's result replaces the actor's state for the next message."
                h.ah_msg.txt name.txt
                (pp_ty (repr state_ty)) (article_ty (repr inferred));
              labels = [ { Err.lbl_span = span_of_expr h.ah_body;
                           lbl_message = "this is " ^ article_ty (repr inferred) } ];
              notes = actor_handler_hints (repr state_ty) (repr inferred);
              code = Err.Code.actor_handler_state_type; fix = None };
        check_untyped_reply_param handler_env h ~diags_before
      ) actor.actor_handlers;
    (* The `on_stop` terminate callback: `state` (the final state) and `self`
       in scope, exactly as in a handler, but no message params and no
       return-type obligation — its value is discarded, because a dying actor
       has no next state to install. It reads [state] rather than owning it
       for a turn, so the linear-field sentinels a handler binds do not
       apply. *)
    Option.iter (fun (h : Ast.actor_handler) ->
        let stop_env = bind_var "state" (Mono state_ty) env_with_ctors in
        let stop_env = bind_var "self" (Mono (TCon ("Pid", [state_ty]))) stop_env in
        ignore (with_deferred_pending stop_env (fun () ->
            with_no_caller stop_env (fun () -> infer_expr stop_env h.ah_body))))
      actor.actor_on_stop;
    untyped_form_actors :=
      { ufa_name = name.txt; ufa_module = env.current_module; ufa_state = state_ty;
        ufa_handlers = actor.actor_handlers } :: !untyped_form_actors;
    (* What the handlers ask of their types (`state.value + n`) is decided
       here, as a function's is at its end: left pending, it was decided at the
       end of whatever function came next, in the next module if need be. *)
    discharge_constraints env_with_ctors _sp;
    bind_var name.txt (Mono (TCon ("Pid", [state_ty]))) env_with_ctors

  | Ast.DMod (name, _vis, decls, sp) ->
    (* A module nested inside another may name an enclosing module's fn by
       its QUALIFIED path (`Outer.helper`) as well as bare, and that includes
       a `pfn`: the caller is lexically inside `Outer`, so the fn is in scope.
       [env] here is the enclosing module's own scope — [local_fns] its fns,
       [cap_qual_prefix] its full path — so bind "<path>.<fn>" to the same
       scheme the bare name has.  Only the nested module's env sees these keys;
       its export step below re-exports [pub_set] members only.  Before this a
       qualified call to an enclosing `pfn` of a REGISTRY module (every stdlib
       module) was "private to module" ([is_confirmed_private_qualified]); an
       in-file one only got through by the dot-suffix fallback, i.e. by
       whatever the BARE name meant at the call site, even a nearer shadowing
       fn.  specs/progress/2026-09-25-nested-module-parent-call.md *)
    let scope_env =
      if env.cap_qual_prefix = "" then env
      else StrMap.fold (fun f () e ->
          let q = env.cap_qual_prefix ^ "." ^ f in
          if StrMap.mem q e.vars then e
          else match lookup_var f env with
            | Some sch -> { e with vars = StrMap.add q sch e.vars }
            | None -> e) env.local_fns env in
    (* Reset local_fns for this module's scope: a nested module's locally
       defined fn names shadow bulk imports inside it (see env.local_fns). *)
    let prebind = prebind_own_fn () in
    let pre_env = List.fold_left (fun e d ->
        match d with
        | Ast.DFn (def, _) ->
          let arity = match def.fn_clauses with
            | c :: _ -> List.length c.Ast.fc_params | [] -> 0 in
          (* bind_var FIRST (it clears any shadowed fn_arities entry), then
             register this fn's own arity so the entry survives — see the
             fn_arities shadow-semantics comment on bind_var. *)
          let e = prebind ~path:(own_path e) def e in
          { e with local_fns = StrMap.add def.fn_name.txt () e.local_fns;
                   fn_arities = StrMap.add def.fn_name.txt (arity, def.fn_name.span) e.fn_arities }
        | Ast.DActor (_, aname, actor, _) ->
          (* An actor's message constructors are in scope for the WHOLE
             module, as they are for the entry module (its pass 1 registers
             every DActor up front).  Without this, a fn or actor declared
             ABOVE the actor in a nested module could not name them:
             `send(p.ep, PeerGone(...))` in SessionNode was "I don't know a
             constructor called `PeerGone`" (hidden, being stdlib) while
             codegen and the interpreter resolved it.  [ci_module] is this
             module's name, what [check_decl]'s DActor arm uses here, so its
             later registration dedups against this one. *)
          register_actor_ctors ~ci_module:name.txt e aname actor
        | _ -> e
      ) { scope_env with local_fns = StrMap.empty; current_module = name.txt;
          need_scope_stack = [] :: env.need_scope_stack;
          own_records = own_records_in ~outer:env.own_records decls;
          (* This module's own index: a name used here marks this module's
             imports and its enclosing modules', never a sibling's. *)
          import_idx = copy_import_index env.import_idx;
          cap_qual_prefix =
            (if env.cap_qual_prefix = "" then name.txt
             else env.cap_qual_prefix ^ "." ^ name.txt) } decls in
    let inner_env = check_decls_with_callarity pre_env decls in
    (* Collect the names that are explicitly public within this module. *)
    let pub_set =
      List.filter_map (function
        | Ast.DFn (def, _) when def.fn_vis = Ast.Public -> Some def.fn_name.txt
        | Ast.DFn _ -> None
        | Ast.DLet (Ast.Public, b, _) ->
          (match b.bind_pat with Ast.PatVar n -> Some n.txt | _ -> None)
        | Ast.DLet _ -> None
        | Ast.DType (Ast.Public, n, _, _, _) -> Some n.txt
        | Ast.DType _ -> None
        | Ast.DAlwaysLinearType (_, Ast.Public, n, _, _, _) -> Some n.txt
        | Ast.DAlwaysLinearType _ -> None
        | Ast.DActor (Ast.Public, n, _, _) -> Some n.txt
        | Ast.DActor _ -> None
        | Ast.DMod (n, Ast.Public, _, _) -> Some n.txt
        | Ast.DMod _ -> None
        (* Interface declarations are always public — export interface name so that
           its methods (bound as "IfaceName.method" in inner_env) get exported
           as "ModName.IfaceName.method" into the outer scope. *)
        | Ast.DInterface (idef, _) -> Some idef.iface_name.txt
        | _ -> None
      ) decls
    in
    (* Private value/function members of this module (declared but not exported).
       Recorded in [env.local_mods] under the module's name so a same-file
       qualified reference to one (e.g. `A.secret` where `secret` is a `pfn`)
       is diagnosed as "private to module `A`" instead of the misleading
       "Unknown module `A`" (see [qualified_error_msg]). *)
    let priv_members =
      List.filter_map (function
        | Ast.DFn (def, _) when def.fn_vis = Ast.Private -> Some def.fn_name.txt
        | Ast.DLet (Ast.Private, b, _) ->
          (match b.bind_pat with Ast.PatVar n -> Some n.txt | _ -> None)
        | _ -> None
      ) decls
    in
    (* Check conformance against any matching sig declaration (Phase 2) *)
    let opaque_types =
      match List.assoc_opt name.txt env.sigs with
      | None -> []
      | Some sdef ->
        (* Verify all sig_fns are present with matching types *)
        List.iter (fun ((fname : Ast.name), sig_ty) ->
            match StrMap.find_opt fname.txt inner_env.vars with
            | None ->
              Err.error ~code:Err.Code.sig_mismatch env.errors ~span:name.span
                (Printf.sprintf
                   "Module `%s` does not implement `%s` required by `sig %s`."
                   name.txt fname.txt name.txt)
            | Some sch ->
              (* Convert sig_ty to internal type and check unification via a
                 temporary error context so we can produce a clean error message. *)
              let tvars = ref [] in
              let expected = surface_ty inner_env ~tvars sig_ty in
              let actual = instantiate env.level inner_env sch in
              let tmp_errors = Err.create () in
              let tmp_env = { inner_env with errors = tmp_errors } in
              unify tmp_env ~span:fname.span expected actual;
              if Err.has_errors tmp_errors then
                Err.error ~code:Err.Code.sig_mismatch env.errors ~span:fname.span
                  (Printf.sprintf
                     "Module `%s` implements `%s` with wrong type.\n  \
                      Expected: %s  (from sig %s)\n  \
                      Got:      %s"
                     name.txt fname.txt
                     (pp_ty (repr expected)) name.txt
                     (pp_ty (repr actual)))
          ) sdef.sig_fns;
        (* Verify all sig_types are declared in the module *)
        List.iter (fun ((tname : Ast.name), _params) ->
            if not (StrMap.mem tname.txt inner_env.types) then
              Err.error ~code:Err.Code.sig_mismatch env.errors ~span:name.span
                (Printf.sprintf
                   "Module `%s` does not declare type `%s` required by `sig %s`."
                   name.txt tname.txt name.txt)
          ) sdef.sig_types;
        (* Return the list of opaque type names for constructor hiding below *)
        List.map (fun ((tname : Ast.name), _) -> tname.txt) sdef.sig_types
    in
    (* Validate capability declarations for this module.  [env] is the OUTER
       scope, which does not yet hold this module's own `proof cap`s -- they
       are registered into [inner_env] by the [DProofCap] arm above -- so
       Check 1's declaring-module exemption (`proof cap X` in `mod M` covers
       `Cap(M.X)` without `needs M.X`) would miss every one of them and report
       a false "not declared in `needs`".  The entry module never hit this: it
       is checked against its [final_env] (see [check_module_core]). *)
    check_module_needs { env with proof_caps = inner_env.proof_caps } name decls
      ~cap_qname_prefix:(if env.cap_qual_prefix = "" then name.txt
                         else env.cap_qual_prefix ^ "." ^ name.txt);
    (* Validate island module protocol if applicable *)
    validate_island_protocol env name decls;
    (* Expose only public names as "ModName.name" in the outer env.
       Also export sub-module keys: if "B" is in pub_set, export "B.f" as "A.B.f". *)
    (* [pub_set] can hold hundreds of names (an `@[endpoints]` role module),
       and the export filters below run over EVERY name in scope -- the whole
       stdlib included -- once per nested module, so membership is a hash
       lookup rather than a list walk
       (specs/progress/2026-09-28-endpoints-frontend-superlinear-in-protocol-count.md). *)
    let pub_tbl = Hashtbl.create (2 * List.length pub_set + 1) in
    List.iter (fun n -> Hashtbl.replace pub_tbl n ()) pub_set;
    let is_pub n = Hashtbl.mem pub_tbl n in
    (* [k] is [n] itself or [n ^ "." ^ rest] with a non-empty [rest], for some
       [n] in [pub_set]. *)
    let is_pub_key k =
      is_pub k ||
      (let len = String.length k in
       let rec go i =
         i < len - 1 && ((k.[i] = '.' && is_pub (String.sub k 0 i)) || go (i + 1))
       in
       go 1)
    in
    (* Collect exported names from inner_env.vars.
       StrMap guarantees one entry per key so deduplication is not needed. *)
    let new_names = StrMap.fold (fun k sch acc ->
        if is_pub_key k
        then (name.txt ^ "." ^ k, sch) :: acc
        else acc
      ) inner_env.vars [] in
    (* Of the newly-exported qualified names, which denote a genuine function
       (as opposed to a plain [DLet] value/constant)?  A key [k] is
       function-backed either because it's one of THIS module's own [DFn]s
       (tracked bare in [inner_env.local_fns]) or because it is itself an
       already-qualified key re-exported from a nested public [DMod] (tracked
       in [inner_env.qual_fn_names], populated by that nested module's own
       pass through this same branch) — see [qual_fn_names]'s doc comment. *)
    let new_fn_quals = StrMap.fold (fun k _sch acc ->
        if is_pub_key k &&
           (StrMap.mem k inner_env.local_fns || StrMap.mem k inner_env.qual_fn_names)
        then StrMap.add (name.txt ^ "." ^ k) () acc
        else acc
      ) inner_env.vars StrMap.empty in
    (* The arities of those functions, for the call-site arity check: this
       module's own fns from [fn_arities] (bare keys), nested modules' from
       their [qual_fn_arities]. *)
    let new_fn_arities = StrMap.fold (fun k _sch acc ->
        if not (StrMap.mem (name.txt ^ "." ^ k) new_fn_quals) then acc
        else
          let found =
            if StrMap.mem k inner_env.local_fns then StrMap.find_opt k inner_env.fn_arities
            else StrMap.find_opt k inner_env.qual_fn_arities in
          match found with
          | Some a -> StrMap.add (name.txt ^ "." ^ k) a acc
          | None -> acc
      ) inner_env.vars StrMap.empty in
    (* Their callback call-arities, re-keyed the same way (a nested module's
       entry is already qualified relative to this module). *)
    let new_param_call_arities = StrMap.fold (fun k _ acc ->
        match StrMap.find_opt k inner_env.param_call_arities with
        | Some e -> StrMap.add (name.txt ^ "." ^ k) e acc
        | None -> acc
      ) (StrMap.filter (fun k _ -> StrMap.mem (name.txt ^ "." ^ k) new_fn_arities)
           inner_env.vars) StrMap.empty in
    (* Also export type names and constructors from public DMod into outer scope.
       Types defined in a module (e.g. IOList, Option) are referred to by their
       bare name throughout user code, not prefixed.
       Opaque types listed in the sig have their constructors hidden: only the
       type name is exported, not the constructors (encapsulation). *)
    let proof_cap_type_keys = List.map fst inner_env.proof_caps in
    (* A public type this module declares under an identity of its own
       because its short name is a base type's (`type Result` in `mod Inner`)
       is not exported under the BARE name: in the enclosing module a bare
       `Result` still means the builtin (the lexical rule of
       [Typecheck_nominal]), and the bare key carried the user type's arity
       over the builtin's.  [inner_env] never registered it ([add_decl_type]);
       the bare key there is the base type's, inherited, and needs no export. *)
    let shadows_base_bare k =
      StrMap.mem k env.types
      && List.exists (function
          | Ast.DType (_, n, _, _, _) | Ast.DAlwaysLinearType (_, _, n, _, _, _) ->
            n.Ast.txt = k
            && Typecheck_nominal.shadows_base (Typecheck_nominal.decl_identity n)
          | _ -> false) decls in
    let new_types = StrMap.filter (fun k _ ->
        (is_pub k || List.mem k proof_cap_type_keys) && not (shadows_base_bare k)
      ) inner_env.types in
    (* A QUALIFIED key this module merely inherited from the enclosing scope
       (still the very list the outer env holds) is not this module's to
       export.  Re-exporting it under [name.txt ^ "."] made every sibling
       module that declares a public type of the same bare name (each
       `@[endpoints]` role module declares `Entry`, `Yield`, ...) copy all of
       the previous siblings' qualified keys again under its own prefix
       (`P1_A.P0_A.X`, `P1_B.P1_A.P0_A.X`, ...): the constructor table
       DOUBLED per role module, and `--check` of six protocols took minutes
       (specs/progress/2026-09-28-endpoints-frontend-superlinear-in-protocol-count.md).
       Bare keys are unaffected; so are qualified keys this module's own
       nested modules exported, which are not in the outer env. *)
    let inherited_qualified k cis =
      String.contains k '.'
      && (match StrMap.find_opt k env.ctors with
          | Some outer -> outer == cis
          | None -> false)
    in
    (* A type this module declares under a nominal identity of its own
       ([Typecheck_nominal]: `UserValues.Down`, not the bare `Down`) owns the
       constructors whose [ci_type] is that identity.  A constructor of the
       bare-named type it is merely named like (the built-in `Down`, inherited
       from the base env) is not this module's to export: exporting it put
       the built-in's `Down` under `UserValues.Down`. *)
    let own_identity : (string, string) Hashtbl.t = Hashtbl.create 8 in
    List.iter (function
        | Ast.DType (_, n, _, _, _) | Ast.DAlwaysLinearType (_, _, n, _, _, _) ->
          let id = Typecheck_nominal.decl_identity n in
          if id <> n.Ast.txt then Hashtbl.replace own_identity n.Ast.txt id
        | _ -> ()) decls;
    let ctor_type_short ty =
      if Hashtbl.length own_identity = 0 then Some ty
      else match Hashtbl.find_opt own_identity ty with
        | Some _ -> None                      (* the bare namesake *)
        | None ->
          let short = Typecheck_nominal.bare ty in
          if short <> ty && Hashtbl.find_opt own_identity short = Some ty
          then Some short else Some ty
    in
    let new_ctors = StrMap.filter_map (fun k cis ->
        if inherited_qualified k cis then None else
        let filtered = List.filter (fun ci ->
          match ctor_type_short ci.ci_type with
          | None -> false
          | Some ty ->
          (* Hide constructors for opaque types declared in the sig *)
          not (List.mem ty opaque_types) &&
          (* Export constructor only if its parent type is public AND
             the constructor itself is explicitly marked Public. *)
          is_pub ty && ci.ci_vis = Ast.Public
        ) cis in
        match filtered with [] -> None | _ -> Some filtered
      ) inner_env.ctors in
    (* A public actor's message constructors.  Their [ci_type] is
       "<Actor>_Msg", which is not a declared name, so the filter above never
       exported them and the parent could not `send(p, Inner.Set(1))` even
       though it can build `Inner.A(1)` and `spawn(Inner.Box)`.  They are
       exported QUALIFIED only (below): exporting the bare `Set` too would add
       a candidate to every bare `Set` the parent already writes for its own
       types, and an ambiguous bare constructor resolves to the most local
       one, so existing code could silently change meaning. *)
    let actor_msg_ctors = StrMap.filter_map (fun _k cis ->
        let filtered = List.filter (fun ci ->
          ci.ci_is_actor_msg
          && (let sfx = "_Msg" in
              let n = String.length ci.ci_type and k = String.length sfx in
              n > k && String.sub ci.ci_type (n - k) k = sfx
              && List.mem (String.sub ci.ci_type 0 (n - k)) pub_set)
        ) cis in
        match filtered with [] -> None | _ -> Some filtered
      ) inner_env.ctors in
    (* Also register qualified ctor keys "ModName.CtorName" so that the
       desugared form ECon("ModName.CtorName") can be resolved directly from
       env.ctors without going through Module_registry.  This is critical for
       REPL-defined modules which are never added to the global registry, and
       also makes qualified ctor lookup consistent for all modules. *)
    let qual_ctors = StrMap.fold (fun ctor_name cis acc ->
        StrMap.add (name.txt ^ "." ^ ctor_name) cis acc
      ) new_ctors StrMap.empty in
    let qual_ctors = StrMap.fold (fun ctor_name cis acc ->
        let key = name.txt ^ "." ^ ctor_name in
        let prev = Option.value ~default:[] (StrMap.find_opt key acc) in
        StrMap.add key (prev @ List.filter (fun ci ->
            not (List.exists (fun c -> c.ci_type = ci.ci_type) prev)) cis) acc
      ) actor_msg_ctors qual_ctors in
    (* And a public submodule's, which it exported to this module the same way:
       [D.Dp] here is [C.D.Dp] outside.  From the entry that name was there
       already, from the first pass over the program's modules; from a library
       it was unknown, because the first pass files it as [Lib.C.D.Dp]. *)
    let qual_ctors =
      let submodules = List.filter_map (function
          | Ast.DMod (n, Ast.Public, _, _) -> Some n.Ast.txt | _ -> None) decls in
      if submodules = [] then qual_ctors
      else StrMap.fold (fun key cis acc ->
          match String.index_opt key '.' with
          | Some i when List.mem (String.sub key 0 i) submodules
                        && not (inherited_qualified key cis) ->
            StrMap.add (name.txt ^ "." ^ key) cis acc
          | _ -> acc) inner_env.ctors qual_ctors in
    (* Collect this module's declared capabilities for transitive enforcement *)
    let inner_needs = List.concat_map (function
        | Ast.DNeeds (caps, _) -> List.map (fun (p, _) -> cap_path_of_names p) caps
        | _ -> []) decls in
    (* Key those needs by the FULLY-QUALIFIED module path, the same one
       [check_module_needs] is given as [~cap_qname_prefix] just above and the
       same convention TIR attribution uses (lower.ml's [mod_prefix]) — the
       --cap-strict ceiling in bin/main.ml matches [module_caps] against that
       attribution by owner name.  Keying by the BARE name made every module
       nested two or more deep read as "uses X but does not declare needs X"
       even when it declared exactly X, because attribution named it
       `Outer.Inner` while this list said `Inner`.  At depth 1 the two spellings
       coincide (the entry module is unwrapped, so [cap_qual_prefix] is "" in
       its body), which is why the bug only showed from depth 2.

       The bare key is kept alongside it: Check 4 and [module_wide_caps] look
       up `use` paths AS WRITTEN, so a sibling imported by its short name must
       still resolve.  And [inner_env.module_caps] — not the outer env's — is
       carried outward, or entries recorded by modules nested inside this one
       (which is exactly where the mis-keyed ones lived) are dropped at this
       boundary and never reach the ceiling check at all. *)
    let cap_qname =
      if env.cap_qual_prefix = "" then name.txt
      else env.cap_qual_prefix ^ "." ^ name.txt
    in
    let module_caps' =
      let with_qual = (cap_qname, inner_needs) :: inner_env.module_caps in
      if cap_qname = name.txt then with_qual
      else (name.txt, inner_needs) :: with_qual
    in
    let inner_need_scopes = List.concat_map (function
        | Ast.DNeeds (caps, _) ->
          List.map (fun (p, sc) -> (cap_path_of_names p, sc)) caps
        | _ -> []) decls in
    (* Keyed by the QUALIFIED name only.  [module_caps] above also files a
       short-name entry for its own lookups, but two modules sharing a short
       name (`P1.Inner`, a top-level `Inner`) would then collide there and
       whichever was declared later would judge both.  The host check resolves
       owners by qualified name. *)
    let module_need_scopes' =
      (cap_qname, inner_need_scopes) :: inner_env.module_need_scopes
    in
    (* Also export record field layouts for public record types so that
       cross-module field access (e.g. conn.fd) works correctly.
       Export both the local name ("JobRow") and the fully-qualified name
       ("Conduit.JobRow") so that type annotations written with the module
       prefix also resolve to a structural TRecord instead of opaque TCon. *)
    (* Field types naming one of this module's own types are qualified on
       the way out: they are surface syntax, expanded in whatever scope the
       record is used in, and a referrer's own same-named type was captured
       there (#1199). *)
    let new_records =
      let siblings = March_modules.Module_registry.declared_type_names decls in
      let qualify (params, flds) =
        (params, List.map (fun (f, t) ->
             (f, March_modules.Module_registry.qualify_sibling_types
                   ~mod_name:name.txt ~siblings t)) flds) in
      (* A record this module merely inherited from the enclosing scope (the
         very binding the outer env holds) is not its to export: re-exporting
         it as `Geo.Kind` made the importer's own `Kind` record answer to
         `Geo.Kind`, hiding Geo's variant of that name. *)
      let inherited k v =
        match StrMap.find_opt k env.records with
        | Some v' -> v' == v
        | None -> false in
      StrMap.fold (fun k v acc ->
        if is_pub k && not (inherited k v) then
          let v = if List.mem k siblings then qualify v else v in
          StrMap.add (name.txt ^ "." ^ k) v (StrMap.add k v acc)
        else acc
      ) inner_env.records StrMap.empty in
    (* Validate capability invariants for this nested module if declared *)
    if inner_env.no_panic_mod then
      check_no_panic_module env.errors inner_env decls;
    if inner_env.pure_mod then
      check_pure_module env.errors inner_env decls;
    if inner_env.no_extern_mod then
      check_no_extern_module env.errors inner_env decls;
    if inner_env.deterministic_mod then
      check_deterministic_module env.errors inner_env decls;
    (* [@[stdlib_internal]] functions of a stdlib module, filed under the
       qualified name a reference spells and, for a nested module, under each
       enclosing path too ([Outer.Inner.f] as well as [Inner.f]). *)
    (* [@[deprecated("message")]] functions this module exports: see
       [warn_if_deprecated]. *)
    List.iter (function
        | Ast.DFn (fd, _) ->
          (match Ast.deprecation_of_fn fd with
           | Some msg ->
             (match List.assoc_opt (name.txt ^ "." ^ fd.Ast.fn_name.txt) new_names with
              | Some sch -> env.deprecated_fns := (sch, sp, msg) :: !(env.deprecated_fns)
              | None -> ())
           | None -> ())
        | _ -> ()) decls;
    List.iter (function
        | Ast.DFn (fd, fsp)
          when List.mem "stdlib_internal" fd.Ast.fn_attrs && span_is_stdlib fsp ->
          let q = name.txt ^ "." ^ fd.Ast.fn_name.txt in
          (match List.assoc_opt q new_names with
           | Some sch ->
             let hint = match List.assoc_opt "stdlib_internal" fd.Ast.fn_attr_args with
               | Some [ Ast.ELit (Ast.LitString h, _) ] -> Some h
               | _ -> None in
             Hashtbl.replace env.stdlib_internal_fns q (name.txt, sch, hint)
           | None -> ())
        | _ -> ()) decls;
    List.iter (function
        | Ast.DMod (inner, _, _, _) ->
          let prefix = inner.txt ^ "." in
          let n = String.length prefix in
          Hashtbl.iter (fun k v ->
              if String.length k > n && String.sub k 0 n = prefix then
                Hashtbl.replace env.stdlib_internal_fns (name.txt ^ "." ^ k) v)
            (Hashtbl.copy env.stdlib_internal_fns)
        | _ -> ()) decls;
    let env' = bind_vars new_names env in
    let no_panic_modules' =
      if inner_env.no_panic_mod then name.txt :: env'.no_panic_modules
      else env'.no_panic_modules
    in
    { env' with
      types   = StrMap.union (fun _k v _ -> Some v) new_types env'.types;
      ctors   = (let all_new = StrMap.union (fun _k a _ -> Some a) qual_ctors new_ctors in
                  StrMap.union (fun _k new_cis old_cis ->
                    (* Merge lists; new_cis are more local, so prepend them *)
                    let merged = List.fold_right (fun ci acc ->
                      if List.exists (fun c -> c.ci_type = ci.ci_type) acc then acc
                      else ci :: acc) new_cis old_cis in
                    Some merged) all_new env'.ctors);
      (* A bare name this scope owns ([own_records]: a record it declares,
         or one an enclosing module declares and no nearer one redeclares)
         keeps meaning that record: a nested module's public record of the
         same name is reachable as `B.Info`, and used to replace the bare
         `Info` for the rest of the enclosing module
         (specs/progress/2026-11-30-nested-module-record-replaces-enclosing-record.md). *)
      records = StrMap.union (fun k v old ->
          if not (String.contains k '.') && List.mem k env.own_records then Some old
          else Some v) new_records env'.records;
      qual_fn_names = StrMap.union (fun _k a _ -> Some a) new_fn_quals env'.qual_fn_names;
      qual_fn_arities = StrMap.union (fun _k a _ -> Some a) new_fn_arities env'.qual_fn_arities;
      param_call_arities =
        StrMap.union (fun _k a _ -> Some a) new_param_call_arities env'.param_call_arities;
      module_caps = module_caps';
      module_need_scopes = module_need_scopes';
      proof_caps = inner_env.proof_caps;
      cap_dicts = inner_env.cap_dicts;
      always_linear_types = inner_env.always_linear_types;
      no_panic_modules = no_panic_modules';
      local_mods =
        (if priv_members = [] then env'.local_mods
         else StrMap.add name.txt priv_members env'.local_mods) }

  | Ast.DProtocol (name, pdef, sp) ->
    (* Register the protocol and validate structural well-formedness. *)
    if StrMap.mem name.txt env.protocols then
      Err.error ~code:Err.Code.duplicate_protocol env.errors ~span:sp
        (Printf.sprintf "Duplicate protocol definition `%s`." name.txt);
    if pdef.proto_steps = [] then
      Err.warning ~code:Err.Code.protocol_empty env.errors ~span:sp
        (Printf.sprintf "Protocol `%s` has no steps — it describes no communication."
           name.txt);
    (* Validate each step for structural correctness. [in_loop] tracks
       whether we're nested (directly, or via a `choose` branch) inside a
       `loop` block — `stop` is only meaningful there. *)
    let rec validate_step ~in_loop = function
      | Ast.ProtoMsg (sender, receiver, msg_ty, _) ->
        if sender.txt = receiver.txt then
          Err.error ~code:Err.Code.protocol_invalid env.errors ~span:sender.span
            (Printf.sprintf
               "Protocol `%s`: participant `%s` cannot send a message to itself."
               name.txt sender.txt);
        let tvars = ref [] in
        ignore (surface_ty env ~tvars msg_ty)
      | Ast.ProtoLoop (steps, _) ->
        if steps = [] then
          Err.error ~code:Err.Code.protocol_invalid env.errors ~span:sp
            (Printf.sprintf "Protocol `%s`: a `loop` block must contain at least one step."
               name.txt);
        List.iter (validate_step ~in_loop:true) steps
      | Ast.ProtoChoice (participant, branches) ->
        if List.length branches < 2 then
          Err.error ~code:Err.Code.protocol_invalid env.errors ~span:participant.span
            (Printf.sprintf
               "Protocol `%s`: `choice` by `%s` must have at least 2 branches."
               name.txt participant.txt);
        List.iter (fun (_, steps) -> List.iter (validate_step ~in_loop) steps) branches
      | Ast.ProtoStop stop_sp ->
        if not in_loop then
          Err.error ~code:Err.Code.protocol_invalid env.errors ~span:stop_sp
            (Printf.sprintf
               "Protocol `%s`: `stop` outside of a `loop` has no effect — the \
                protocol already ends here if you just write nothing."
               name.txt)
      | Ast.ProtoMayCrash _ | Ast.ProtoRoleNeeds _ -> ()
      | Ast.ProtoCrashOr (inner, crash, _) ->
        validate_step ~in_loop inner;
        List.iter (validate_step ~in_loop) crash
    in
    List.iter (validate_step ~in_loop:false) pdef.proto_steps;
    check_crash_branches env ~proto:name.txt pdef;
    check_role_needs env ~proto:name.txt pdef;
    (* A `loop` never exits (its projection is `Rec X. S[X]`), so any step that
       follows one at the same nesting level is unreachable. *)
    (* [tail] is what follows at every ENCLOSING level.  A `choose` branch's
       real continuation is its own steps FOLLOWED BY the post-`choose` tail
       (`project_steps`' `ProtoChoice` arm projects `rest_ty ()` into every
       branch), so a branch ending in a `loop` makes that projected tail
       unreachable just as surely as a written-out step would — walking each
       branch with `rest = []` and no tail missed exactly that case. *)
    (* Where a step is written: its first role name, or its own span. *)
    let rec step_span (st : Ast.protocol_step) = match st with
      | Ast.ProtoMsg (s, _, _, _) -> Some s.Ast.span
      | Ast.ProtoChoice (c, _) -> Some c.Ast.span
      | Ast.ProtoLoop (inner, _) -> (match inner with x :: _ -> step_span x | [] -> None)
      | Ast.ProtoStop sp | Ast.ProtoMayCrash (_, sp) | Ast.ProtoCrashOr (_, _, sp)
      | Ast.ProtoRoleNeeds (_, _, sp) -> Some sp in
    (* The caret on the first step that can never run, and a label on the
       loop that makes it so (§F3); the whole protocol when neither has a
       span. *)
    let report_dead_after ~inner ~dead msg =
      let first = match dead with x :: _ -> step_span x | [] -> None in
      let loop_lbl = match inner with
        | x :: _ -> (match step_span x with
            | Some lsp -> [ { Err.lbl_span = lsp; lbl_message = "this `loop` repeats forever" } ]
            | None -> [])
        | [] -> [] in
      Err.report env.errors
        { Err.severity = Error; span = Option.value first ~default:sp; message = msg;
          labels = loop_lbl; notes = []; code = Err.Code.protocol_invalid; fix = None } in
    (* Where the stranded steps can go: the sibling branches of the nearest
       enclosing `choose` that do not end in a `loop` or `stop`, and the
       layout a several-step branch takes.  "Move it inside the branches"
       alone left a one-turn answer guessing the syntax (`done -> do ... end`,
       which does not parse), so name the branches and show the shape. *)
    let move_advice ~live what =
      let where = match live with
        | [] -> "Move " ^ what ^ " into the branches that can reach " ^ what
        | [ l ] -> Printf.sprintf "Move %s into the `%s` branch, after its last step" what l
        | ls -> Printf.sprintf "Move %s into the %s branches, after each one's last step" what
                  (String.concat " and " (List.map (Printf.sprintf "`%s`") ls)) in
      Printf.sprintf
        "%s. A branch with several steps lists them on the lines after `%s ->`, \
         one per line, indented under the label (no `do`/`end`)."
        where (match live with l :: _ -> l | [] -> "label") in
    let ends_terminal (arm : Ast.protocol_step list) =
      match List.rev arm with
      | (Ast.ProtoLoop _ | Ast.ProtoStop _) :: _ -> true
      | _ -> false in
    let rec check_unreachable_after_loop ?(live = []) ~tail steps =
      match steps with
      | Ast.ProtoLoop (inner, _) :: rest ->
        check_unreachable_after_loop ~tail:[] inner;
        if rest <> [] then
          report_dead_after ~inner ~dead:rest
            (Printf.sprintf
               "Protocol `%s`: this step can never run — it comes after a `loop`, \
                and a `loop` block repeats forever, so it must be the last step."
               name.txt)
        else if tail <> [] then
          report_dead_after ~inner ~dead:tail
            (Printf.sprintf
               "Protocol `%s`: this step can never run in the `choose` branch that \
                ends in a `loop` — the steps after a `choose` are projected into \
                EVERY branch. %s"
               name.txt (move_advice ~live "it"))
      | Ast.ProtoStop stop_sp :: rest ->
        (* `stop` projects to `SEnd` unconditionally (see [project_steps_at]),
           discarding both [rest] here and the enclosing [tail] — same
           unreachability shape as `loop`, just via early exit instead of
           looping forever. *)
        if rest <> [] then
          Err.error ~code:Err.Code.protocol_invalid env.errors ~span:stop_sp
            (Printf.sprintf
               "Protocol `%s`: the steps after `stop` can never run — `stop` \
                exits the loop immediately, so it must be the last step."
               name.txt)
        else if tail <> [] then
          Err.error ~code:Err.Code.protocol_invalid env.errors ~span:stop_sp
            (Printf.sprintf
               "Protocol `%s`: this `choose` branch ends in `stop`, but the \
                protocol continues after the `choose` — those following steps \
                are projected into EVERY branch, so they can never run in this \
                one. %s"
               name.txt (move_advice ~live "them"))
      | Ast.ProtoChoice (_, branches) :: rest ->
        let live =
          List.filter_map
            (fun ((l : Ast.name), arm) -> if ends_terminal arm then None else Some l.txt)
            branches in
        List.iter (fun (_, arm) ->
            check_unreachable_after_loop ~live ~tail:(rest @ tail) arm) branches;
        check_unreachable_after_loop ~live ~tail rest
      | Ast.ProtoCrashOr (_, crash, _) :: rest ->
        (* A crash branch ENDS the protocol (or the loop it is in): it has no
           tail of its own to fall into. *)
        check_unreachable_after_loop ~tail:[] crash;
        check_unreachable_after_loop ~tail rest
      | _ :: rest -> check_unreachable_after_loop ~live ~tail rest
      | [] -> ()
    in
    check_unreachable_after_loop ~tail:[] pdef.proto_steps;
    (* Project the protocol onto each role and verify duality. *)
    let projections, positions = project_protocol env ~span:sp ~proto_name:name.txt pdef in
    theory_view env ~proto_name:name.txt pdef projections;
    March_ast.Protocol_states.record_protocol ~proto:name.txt pdef.proto_steps;
    let participants = List.map fst projections in
    if participants <> [] && List.length participants < 2 then
      Err.warning ~code:Err.Code.protocol_single_participant env.errors ~span:sp
        (Printf.sprintf
           "Protocol `%s` only names one participant (`%s`). \
            A protocol usually involves at least two parties."
           name.txt (List.hd participants));
    (* Protocol roles are their own namespace — they are NOT type or actor
       names, so no "unknown participant" hint is emitted (F8, removed
       2026-07-24: it fired on every ordinary protocol, including the
       reference chapter's own Echo example). *)
    (* Check against previously-declared protocols for cross-protocol conflicts. *)
    let pi = { pi_def = pdef; pi_projections = projections; pi_span = sp; pi_positions = positions } in
    let new_env = { env with protocols = StrMap.add name.txt pi env.protocols } in
    (if StrMap.cardinal new_env.protocols > 1 then
       StrMap.iter (fun other_name other_pi ->
           if other_name <> name.txt then begin
             let other_parts = List.map fst other_pi.pi_projections in
             if List.length participants >= 2 && List.length other_parts >= 2
             && List.sort compare participants = List.sort compare other_parts then
               Err.hint ~code:Err.Code.protocol_same_participants env.errors ~span:sp
                 (Printf.sprintf
                    "Protocol `%s` involves the same participants as `%s`. \
                     If these are dual protocols (one for each direction), \
                     this is expected. Otherwise, consider merging them."
                    name.txt other_name)
           end
         ) env.protocols);
    new_env

  | Ast.DSig (name, sdef, _sp) ->
    (* Store the signature so DMod can check conformance later. *)
    { env with sigs = (name.txt, sdef) :: env.sigs }

  | Ast.DInterface (idef, _sp) ->
    (* Register the interface definition for impl validation, and register
       each method as a polymorphic function binding in scope.
       Methods get CInterface constraints so call sites verify the type
       satisfies the interface (discharged in discharge_constraints). *)
    let env' = { env with interfaces = StrMap.add idef.iface_name.txt idef env.interfaces } in
    List.fold_left (fun env (m : Ast.method_decl) ->
        (* Use level+1 so the interface type parameter gets quantified by generalize. *)
        let a = fresh_var (env.level + 1) in
        let tvars = ref [(idef.iface_param.txt, a)] in
        (* An interface method signature has no enclosing function — see
           [with_no_caller]. *)
        let ty = with_no_caller env (fun () -> surface_ty env ~tvars m.md_ty) in
        let a_id = match a with
          | TVar r -> (match !r with Unbound (id, _) -> id | _ -> 0)
          | _ -> 0
        in
        (* Build scheme: ∀a. [CInterface(iface, a)] => method_ty *)
        let base_sch = generalize env.level ty in
        let sch = match base_sch with
          | Poly (ids, cs, t) ->
            Poly (ids, CInterface (idef.iface_name.txt, a) :: cs, t)
          | Mono t ->
            Poly ([a_id], [CInterface (idef.iface_name.txt, a)], t)
        in
        (* Register both unqualified (eq) and qualified (Eq.eq) names so
           that Eq.eq(x, y) resolves via the EField module-path lookup. *)
        let qualified = idef.iface_name.txt ^ "." ^ m.md_name.txt in
        let env1 = bind_var m.md_name.txt sch env in
        bind_var qualified sch env1
      ) env' idef.iface_methods

  | Ast.DImpl (idef, _sp) ->
    warn_self_recursive_impl env idef;
    (* `impl Sem(Int)` uses the interface `Sem`: a `use Alg.*` that brought
       it in is not unused. *)
    record_use idef.impl_iface.txt idef.impl_iface.span env;
    List.iter (fun ((n : Ast.name), _) -> record_use n.txt n.span env) idef.impl_constraints;
    (* Instantiate the impl type, sharing tvars so the 'when' constraints
       can reference the same type variables as the impl type itself. *)
    let tvars = ref [] in
    (* The impl header's own type (`impl Iface(T)`) has no enclosing
       function — see [with_no_caller]. *)
    let inst_ty = with_no_caller env (fun () -> surface_ty env ~tvars idef.impl_ty) in
    let bounds = with_no_caller env (fun () ->
        List.concat_map (fun ((name : Ast.name), ts) ->
            List.map (fun t -> name.txt, surface_ty env ~tvars t) ts)
          idef.impl_constraints) in
    (* Register this implementation so CInterface constraints can be discharged. *)
    let env_with_impl = { env with impls =
      (let key = idef.impl_iface.txt in
       let lst = Option.value ~default:[] (StrMap.find_opt key env.impls) in
       (* Pass-2 re-registration for constraint discharge; coherence is enforced
          in [register_impl_shape] (Pass 1). Carry the span for the new shape. *)
       StrMap.add key ((inst_ty, idef.impl_iface.span, None, bounds) :: lst) env.impls) } in
    (* A derived Json encoder is a module-wide fact (see [env.json_codecs]). *)
    if idef.impl_iface.txt = "JsonTo" then
      env.json_codecs := inst_ty :: !(env.json_codecs);
    (* Check 'when' constraints: each C(T) must already be implemented. *)
    List.iter (fun ((cname : Ast.name), ctys) ->
        (* A `when C(T)` constraint type is also part of the impl header,
           with no enclosing function — see [with_no_caller]. *)
        match with_no_caller env (fun () -> List.map (surface_ty env ~tvars) ctys) with
        | [cty] ->
          let cty = repr cty in
          (match cty with
           | TVar _ -> ()   (* Polymorphic param — checked at use sites *)
           | _ ->
             if not (interface_satisfied env cname.txt cty) then
               Err.error ~code:Err.Code.unsatisfied_constraint env.errors ~span:cname.span
                 (Printf.sprintf
                    "Constraint `%s(%s)` in `when` clause is not satisfied.\n\
                     No `impl %s(%s)` is in scope."
                    cname.txt (pp_ty cty) cname.txt (pp_ty cty)))
        | _ -> ()
      ) idef.impl_constraints;
    (* Validate each method against the interface declaration. *)
    (match StrMap.find_opt idef.impl_iface.txt env.interfaces with
     | None ->
       (* For derive-generated pseudo-interfaces (e.g. JsonTo, JsonFrom),
          skip interface validation but still type-check and bind each method
          as a standalone function in the environment. *)
       let is_json_derive =
         String.length idef.impl_iface.txt >= 4
         && String.sub idef.impl_iface.txt 0 4 = "Json"
       in
       if not is_json_derive then
         Err.error ~code:Err.Code.unknown_interface env.errors ~span:idef.impl_iface.span
           (Printf.sprintf "Unknown interface `%s` — is it declared above this impl?"
              idef.impl_iface.txt)
     | Some interface ->
       (* Check superclass constraints: each required superclass must already have an impl *)
       let sc_tvars = ref [(interface.iface_param.txt, inst_ty)] in
       List.iter (fun ((sc_name : Ast.name), sc_tys) ->
           let sc_inst_tys = List.map (surface_ty env ~tvars:sc_tvars) sc_tys in
           (match sc_inst_tys with
            | [sc_inst_ty] ->
              let sc_inst_ty = repr sc_inst_ty in
              (match sc_inst_ty with
               | TVar _ -> ()  (* polymorphic param — checked at use sites *)
               | _ ->
                 if not (interface_satisfied env sc_name.txt sc_inst_ty) then
                   Err.error ~code:Err.Code.missing_superclass_impl env.errors ~span:idef.impl_iface.span
                     (Printf.sprintf
                        "Cannot implement `%s(%s)`: required superclass `%s(%s)` is not \
                         satisfied.\n\
                         Add `impl %s(%s) do ... end` before this implementation."
                        idef.impl_iface.txt (pp_ty inst_ty)
                        sc_name.txt (pp_ty sc_inst_ty)
                        sc_name.txt (pp_ty sc_inst_ty)))
            | _ -> ()  (* multi-param superclasses not yet supported *)
           )
         ) interface.iface_superclasses;
       (* Check all required methods are provided (error for non-default missing) *)
       List.iter (fun (iface_m : Ast.method_decl) ->
           let provided = List.exists
             (fun ((mname : Ast.name), _) -> mname.txt = iface_m.md_name.txt)
             idef.impl_methods
           in
           if not provided && iface_m.md_default = None then
             Err.error ~code:Err.Code.missing_method env.errors ~span:idef.impl_iface.span
               (Printf.sprintf
                  "Missing method `%s` in `impl %s(%s)`.\n\
                   Interface `%s` requires this method to be implemented."
                  iface_m.md_name.txt idef.impl_iface.txt (pp_ty inst_ty)
                  idef.impl_iface.txt)
         ) interface.iface_methods;
       List.iter (fun ((mname : Ast.name), (def : Ast.fn_def)) ->
           match List.find_opt
                   (fun (m : Ast.method_decl) -> m.md_name.txt = mname.txt)
                   interface.iface_methods with
           | None ->
             Err.error ~code:Err.Code.unknown_method env.errors ~span:mname.span
               (Printf.sprintf "Interface `%s` does not declare a method `%s`."
                  idef.impl_iface.txt mname.txt)
           | Some iface_method ->
             (* Expected type: substitute interface param → concrete impl type *)
             let expected_ty =
               surface_ty env
                 ~tvars:(ref [(interface.iface_param.txt, inst_ty)])
                 iface_method.md_ty
             in
             (* Infer the method body's actual type.
                For injected default methods (zero params, body = default expr),
                use check_expr directly against the expected type. *)
             (match def.fn_clauses with
              | [{ fc_params = []; fc_body; _ }] when iface_method.md_default <> None ->
                (* Default method injected by desugar — just check the body
                   expr. This bypasses [check_fn], so there is no enclosing
                   function — see [with_no_caller]. *)
                with_no_caller env (fun () ->
                  check_expr env fc_body expected_ty
                    ~reason:(Some (RBuiltin
                      (Printf.sprintf "default `%s` in interface `%s`"
                         mname.txt idef.impl_iface.txt))))
              | _ ->
                let actual_sch = check_fn env def _sp in
                let actual_ty = instantiate env.level env actual_sch in
                unify env ~span:mname.span actual_ty expected_ty
                  ~reason:(Some (RBuiltin
                     (Printf.sprintf "`%s` in `impl %s` must match the interface signature"
                        mname.txt idef.impl_iface.txt))))
         ) idef.impl_methods);
    (* For Json derive pseudo-interfaces, to_json/from_json are already bound
       as polymorphic builtins in the base environment (∀a b. a -> b).
       We still type-check each method body for local correctness, but we do NOT
       re-bind the name — that would shadow the polymorphic builtin with a
       monomorphic version, breaking modules that derive Json for multiple types. *)
    let is_json_derive =
      String.length idef.impl_iface.txt >= 4
      && String.sub idef.impl_iface.txt 0 4 = "Json"
    in
    if is_json_derive then begin
      (* Type-check the method bodies for correctness, but discard the schemes *)
      List.iter (fun ((_mname : Ast.name), (def : Ast.fn_def)) ->
          ignore (check_fn env def _sp)
        ) idef.impl_methods;
      discharge_constraints env_with_impl _sp;
      env_with_impl
    end else begin
      discharge_constraints env_with_impl _sp;
      env_with_impl
    end

  | Ast.DExtern (edef, _sp) ->
    (* Register each foreign function as a monomorphic binding. An extern
       fn's own signature has no enclosing function — see [with_no_caller]. *)
    List.fold_left (fun env (ef : Ast.extern_fn) ->
        let tvars = ref [] in
        let param_tys, ret_ty = with_no_caller env (fun () ->
            let param_tys = List.map (fun (_, t) -> surface_ty env ~tvars t) ef.ef_params in
            let ret_ty = surface_ty env ~tvars ef.ef_ret_ty in
            (param_tys, ret_ty)) in
        let ty = List.fold_right (fun pt acc -> TArrow (pt, acc)) param_tys ret_ty in
        bind_var ef.ef_name.txt (Mono ty) env
      ) env edef.ext_fns

  | Ast.DUse (ud, sp) ->
    let mod_str = String.concat "." (List.map (fun n -> n.Ast.txt) ud.use_path) in
    let prefix = mod_str ^ "." in
    (match ud.use_sel with
     | Ast.UseSingle ->
       (* A single-segment `use Foo` needs no new bindings: bare references
          like `Foo.bar` already match the qualified key "Foo.bar" directly.
          A DOTTED `use A.B` is different — the module's members are bound
          under the FULL qualified key "A.B.bar", which a bare "B.bar"
          reference (the natural way to use the last, most-specific segment
          after importing it) does not match. Re-export every "A.B.name" as
          "B.name" — identical in spirit to how `alias A.B as C` re-exports
          under the chosen short name — so `use A.B` then `B.bar(...)` works
          the same way `alias A.B as B` would. A single-segment path makes
          [last_seg] equal [mod_str], so the rebind is a same-key no-op and
          this subsumes the old behavior exactly. *)
       let last_seg = match List.rev ud.use_path with
         | last :: _ -> last.Ast.txt
         | [] -> mod_str
       in
       let short_prefix = last_seg ^ "." in
       let new_bindings = StrMap.fold (fun k sch acc ->
           let plen = String.length prefix in
           if String.length k > plen && String.sub k 0 plen = prefix then
             let rest = String.sub k plen (String.length k - plen) in
             let short_key = short_prefix ^ rest in
             if StrMap.mem short_key env.vars then acc
             else if import_blocked env sp k sch then acc
             else (short_key, sch) :: acc
           else acc) env.vars [] in
       (* The entry is registered UNCONDITIONALLY, but pre-marked used when it
          rebound nothing.  A single-segment `use Foo` rebinds nothing (every
          "Foo.bar" short key is already the qualified key), so it used to file
          no entry at all and therefore tracked no references — which left
          demand-driven capability propagation (see [import_required_caps])
          with nothing to go on and forced it back to the module-granular
          answer for exactly the qualified-reference form `use` exists to
          serve.  Seeding [ie_used] with [new_bindings = []] keeps the
          unused-import warning byte-identical to before (a rebind-nothing
          `use` never warned, because it had no entry); the entry now exists
          purely so [record_use] can record WHICH members were referenced. *)
       let entry = { ie_span = sp
                   ; ie_desc = Printf.sprintf
                       "Unused import: nothing from `%s` is used.\n\
                        Remove this import or use something from it." mod_str
                   ; ie_matches = (fun name ->
                       name = mod_str
                       || (String.length name > String.length short_prefix
                           && String.sub name 0 (String.length short_prefix) = short_prefix)
                       || (String.length name > String.length prefix
                           && String.sub name 0 (String.length prefix) = prefix))
                   ; ie_used = ref (new_bindings = [])
                   ; ie_used_names = Hashtbl.create 8 } in
       env.import_tracker := entry :: !(env.import_tracker);
       import_index_add_exact env.import_idx mod_str entry;
       import_index_add_prefix env.import_idx last_seg entry;
       let prefix_root = match String.index_opt mod_str '.' with
         | Some i -> String.sub mod_str 0 i | None -> mod_str in
       import_index_add_prefix env.import_idx prefix_root entry;
       bind_vars new_bindings env
     | Ast.UseAll ->
       (* Find all vars with "Prefix.name" and rebind them as plain "name".
          Skip names the current module defines itself (env.local_fns):
          the local definition shadows the bulk import — rebinding would
          clobber the local fn's pass-1 placeholder and make check_fn unify
          the local definition against the imported fn's type. *)
       let matching = StrMap.fold (fun k sch acc ->
           let plen = String.length prefix in
           if String.length k > plen
              && String.sub k 0 plen = prefix
           then
             let short = String.sub k plen (String.length k - plen) in
             if StrMap.mem short env.local_fns then acc
             else if import_blocked env sp k sch then acc
             else (short, sch) :: acc
           else acc) env.vars [] in
       (* Import interfaces from the module prefix into scope as short names *)
       let env = StrMap.fold (fun k idef e ->
           let plen = String.length prefix in
           if String.length k > plen
              && String.sub k 0 plen = prefix
           then
             let short = String.sub k plen (String.length k - plen) in
             if StrMap.mem short e.interfaces then e
             else { e with interfaces = StrMap.add short idef e.interfaces }
           else e) env.interfaces env in
       (* Track for unused-import warning: warn if nothing from this module is
          used.  A QUALIFIED use (HttpServer.query_string) must count too —
          matching only the rebound short names produced false "unused import"
          warnings on modules that are used exclusively via qualified calls
          (common in wrapper modules whose own fns shadow the short names). *)
       (* The interfaces it brings in count as uses too (an `impl` of one
          records its name). *)
       let iface_shorts = StrMap.fold (fun k _ acc ->
           let plen = String.length prefix in
           if String.length k > plen && String.sub k 0 plen = prefix
           then String.sub k plen (String.length k - plen) :: acc else acc) env.interfaces [] in
       if matching <> [] || iface_shorts <> [] then begin
         let short_names = List.map fst matching @ iface_shorts in
         let entry = { ie_span = sp
                     ; ie_desc = Printf.sprintf
                         "Unused import: nothing from `%s` is used.\n\
                          Remove this import or use something from it." mod_str
                     ; ie_matches = (fun name ->
                         List.mem name short_names
                         || name = mod_str
                         || (String.length name > String.length prefix
                             && String.sub name 0 (String.length prefix) = prefix))
                     ; ie_used = ref false
                     ; ie_used_names = Hashtbl.create 8 } in
         env.import_tracker := entry :: !(env.import_tracker);
         (* Index for O(1) [record_use] lookup: every rebound short name is an
            exact-match key, as is the bare module name itself (ie_matches's
            "name = mod_str" clause -- an EVar referencing the module path
            literally); the module's first path segment is the prefix-index
            key a qualified reference (e.g. "Depot.Gate.foo") hashes to (see
            [record_use] -- it looks up by its own first-dot split, which is
            independent of [split_qualified]'s rindex/module-load convention
            elsewhere in this file: unused-import tracking only ever needs
            the declared import's own root segment, never a full module-load
            resolution). *)
         List.iter (fun n -> import_index_add_exact env.import_idx n entry) short_names;
         import_index_add_exact env.import_idx mod_str entry;
         let prefix_root = match String.index_opt mod_str '.' with
           | Some i -> String.sub mod_str 0 i | None -> mod_str in
         import_index_add_prefix env.import_idx prefix_root entry
       end;
       bind_vars matching env
     | Ast.UseNames names ->
       (* A fn with default arguments is its `foo$n`s: there is no `foo`. *)
       let variants (n : Ast.name) =
         StrMap.to_seq_from (prefix ^ n.txt ^ "$") env.vars
         |> Seq.take_while (fun (k, _) -> default_arg_base k = Some (prefix ^ n.Ast.txt))
         |> List.of_seq in
       List.fold_left (fun env n ->
           let found = match StrMap.find_opt (prefix ^ n.Ast.txt) env.vars, variants n with
             | Some sch, _ | None, (_, sch) :: _ -> Some sch
             | None, [] -> None in
           match found with
           | Some sch when import_blocked env sp (prefix ^ n.Ast.txt) sch ->
             Err.error ~code:Err.Code.stdlib_internal env.errors ~span:n.Ast.span
               (stdlib_internal_fn_msg (prefix ^ n.Ast.txt)
                  (match Hashtbl.find_opt env.stdlib_internal_fns (prefix ^ n.Ast.txt) with
                   | Some (_, _, hint) -> hint | None -> None));
             env
           | Some sch ->
             (* Track for unused-import warning: warn if this specific name is unused. *)
             let entry = { ie_span = n.Ast.span
                         ; ie_desc = Printf.sprintf
                             "Unused import `%s` from `%s`.\n\
                              Remove it from the import list or use it." n.Ast.txt mod_str
                         ; ie_matches = (fun name ->
                             name = n.Ast.txt || default_arg_base name = Some n.Ast.txt)
                         ; ie_used = ref false
                         ; ie_used_names = Hashtbl.create 8 } in
             env.import_tracker := entry :: !(env.import_tracker);
             let plen = String.length prefix in
             let bound = match variants n with
               | [] -> [ (n.Ast.txt, sch) ]
               | vs -> List.map (fun (k, sch) ->
                   (String.sub k plen (String.length k - plen), sch)) vs in
             List.iter (fun (k, _) -> import_index_add_exact env.import_idx k entry) bound;
             bind_vars bound env
           | None ->
             Err.error ~code:Err.Code.unknown_export env.errors ~span:n.Ast.span
               (Printf.sprintf "Module `%s` does not export `%s`."
                  mod_str n.Ast.txt);
             env) env names
     | Ast.UseExcept excluded ->
       let excl_set = List.map (fun n -> n.Ast.txt) excluded in
       let matching = StrMap.fold (fun k sch acc ->
           let plen = String.length prefix in
           if String.length k > plen
              && String.sub k 0 plen = prefix
           then
             let short = String.sub k plen (String.length k - plen) in
             if List.mem (Option.value ~default:short (default_arg_base short)) excl_set then acc
             (* Local definitions shadow bulk imports — see UseAll. *)
             else if StrMap.mem short env.local_fns then acc
             else if import_blocked env sp k sch then acc
             else (short, sch) :: acc
           else acc) env.vars [] in
       (* Track for unused-import warning: warn if nothing from this module is
          used.  A QUALIFIED use (HttpServer.query_string) must count too —
          matching only the rebound short names produced false "unused import"
          warnings on modules that are used exclusively via qualified calls
          (common in wrapper modules whose own fns shadow the short names). *)
       if matching <> [] then begin
         let short_names = List.map fst matching in
         let entry = { ie_span = sp
                     ; ie_desc = Printf.sprintf
                         "Unused import: nothing from `%s` is used.\n\
                          Remove this import or use something from it." mod_str
                     ; ie_matches = (fun name ->
                         List.mem name short_names
                         || name = mod_str
                         || (String.length name > String.length prefix
                             && String.sub name 0 (String.length prefix) = prefix))
                     ; ie_used = ref false
                     ; ie_used_names = Hashtbl.create 8 } in
         env.import_tracker := entry :: !(env.import_tracker);
         List.iter (fun n -> import_index_add_exact env.import_idx n entry) short_names;
         import_index_add_exact env.import_idx mod_str entry;
         let prefix_root = match String.index_opt mod_str '.' with
           | Some i -> String.sub mod_str 0 i | None -> mod_str in
         import_index_add_prefix env.import_idx prefix_root entry
       end;
       bind_vars matching env)

  | Ast.DAlias (ad, sp) ->
    let orig_prefix = String.concat "." (List.map (fun n -> n.Ast.txt) ad.alias_path) ^ "." in
    let short_name = ad.alias_name.Ast.txt in
    let short_prefix = short_name ^ "." in
    (* Re-export all "Orig.name" as "Short.name" *)
    let new_bindings = StrMap.fold (fun k sch acc ->
        let plen = String.length orig_prefix in
        if String.length k > plen && String.sub k 0 plen = orig_prefix then
          let rest = String.sub k plen (String.length k - plen) in
          if import_blocked env sp k sch then acc
          else (short_prefix ^ rest, sch) :: acc
        else acc) env.vars [] in
    (* Track for unused-alias warning: warn if no "Short.*" name is referenced. *)
    if new_bindings <> [] then begin
      let orig_str = String.concat "." (List.map (fun n -> n.Ast.txt) ad.alias_path) in
      let entry = { ie_span = sp
                  ; ie_desc = Printf.sprintf
                      "Unused alias `%s` for `%s`.\n\
                       Remove this alias or use it to qualify a name." short_name orig_str
                  ; ie_matches = (fun name ->
                      let plen = String.length short_prefix in
                      (String.length name >= plen && String.sub name 0 plen = short_prefix)
                      || name = short_name)
                  ; ie_used = ref false
                  ; ie_used_names = Hashtbl.create 8 } in
      env.import_tracker := entry :: !(env.import_tracker);
      (* [short_name] has no dots, so it is both the exact-match key (bare
         alias reference) and the prefix-index key (qualified reference
         "FB.baz" first-dot-splits to exactly "FB" = short_name). *)
      import_index_add_exact env.import_idx short_name entry;
      import_index_add_prefix env.import_idx short_name entry
    end;
    bind_vars new_bindings env

  | Ast.DNeeds (caps, sp) ->
    (* Record declared capability paths in env for DMod validation.
       Each path is a list of names e.g. ["IO"; "Network"] → "IO.Network" *)
    let scoped = List.map (fun (names, scope) ->
        (String.concat "." (List.map (fun (n : Ast.name) -> n.txt) names), scope)
      ) caps in
    validate_cap_scopes env.errors ~sp caps;
    let paths = List.map fst scoped in
    { env with mod_needs = paths @ env.mod_needs;
               mod_need_scopes = scoped @ env.mod_need_scopes;
               need_scope_stack =
                 (match env.need_scope_stack with
                  | own :: outer -> (scoped @ own) :: outer
                  | [] -> [ scoped ]) }

  | Ast.DProofCap (name, dict, sp) ->
    (* Register proof cap: full qualified path → declaring module name.
       Also register the cap name as a 0-arity type so Cap(Mod.Name) is
       valid in type annotations (just like Cap(IO.Network)). *)
    let full_path =
      if env.current_module = "" then name.txt
      else env.current_module ^ "." ^ name.txt
    in
    (* `with <DictType>`: the capability carries a runtime dictionary of this
       record type.  The type is NOT resolved here — a `proof cap` may name a
       record declared later in the same module — so the site is recorded and
       [check_cap_dict_decls] validates it after the module is checked. *)
    (match dict with
     | None -> ()
     | Some d ->
       env.cap_dict_decl_sites := (sp, full_path, d.Ast.txt) :: !(env.cap_dict_decl_sites));
    { env with
      proof_caps = (full_path, env.current_module) :: env.proof_caps;
      cap_dicts =
        (match dict with
         | None -> env.cap_dicts
         | Some d -> (full_path, d.Ast.txt) :: env.cap_dicts);
      types = StrMap.add full_path 0 env.types }

  | Ast.DAlwaysLinearType (lin, vis, name, params, typedef, sp) ->
    (* Process the type definition exactly like DType (registers constructors, records, etc.),
       then register both the bare name and the qualified name in always_linear_types.
       TCon internals use the bare name (e.g. "Handle"), while type annotations after module
       export may use the qualified name (e.g. "Handle.Handle") — store both so List.mem
       matches regardless of which form repr produces at a given call site. *)
    let bare_name = name.txt in
    let qual_name =
      if env.current_module = "" then name.txt
      else env.current_module ^ "." ^ name.txt
    in
    let env1 = check_decl env (Ast.DType (vis, name, params, typedef, sp)) in
    let names = if bare_name = qual_name then [bare_name]
                else [bare_name; qual_name] in
    (* `always_affine type`: the same registry, under [always_affine_key]. *)
    let names = match lin with
      | Ast.Affine -> List.map always_affine_key names
      | _ -> names in
    { env1 with always_linear_types = names @ env1.always_linear_types }

  | Ast.DApp _ ->
    (* DApp is desugared to DFn(__app_init__) before typecheck; reaching here is a bug. *)
    env

  | Ast.DDeriving _ ->
    (* DDeriving is expanded to DImpl blocks by the desugar pass; should not reach here. *)
    env

  | Ast.DTest (tdef, sp) ->
    (* Typecheck the test body; it must be Unit. No enclosing function — see
       [with_no_caller]. *)
    with_deferred_pending env (fun () -> with_no_caller env (fun () ->
      check_expr env tdef.test_body t_unit
        ~reason:(Some (RBuiltin (Printf.sprintf "test body of \"%s\" must produce Unit" tdef.test_name)))));
    (* A test body is a declaration boundary like [DFn]/[DLet]: discharge
       the Eq/Ord/Num/interface constraints its body raised HERE.  Left
       pending, they leaked into the next [DFn]/[DLet]'s discharge and were
       reported against that unrelated decl's span; with no later fn/let
       they were silently dropped, so `==` on a non-[Eq] type went
       unchecked in tests. *)
    discharge_constraints env sp;
    Hashtbl.replace env.type_map sp t_unit;
    env

  | Ast.DDescribe (_name, decls, sp) ->
    let env' = List.fold_left check_decl env decls in
    Hashtbl.replace env'.type_map sp t_unit;
    env'

  | Ast.DSetup (body, sp) ->
    (* No enclosing function — see [with_no_caller]. *)
    with_deferred_pending env (fun () -> with_no_caller env (fun () ->
      check_expr env body t_unit ~reason:(Some (RBuiltin "setup body must produce Unit"))));
    discharge_constraints env sp;  (* see [DTest] *)
    Hashtbl.replace env.type_map sp t_unit;
    env

  | Ast.DSetupAll (body, sp) ->
    (* No enclosing function — see [with_no_caller]. *)
    with_deferred_pending env (fun () -> with_no_caller env (fun () ->
      check_expr env body t_unit ~reason:(Some (RBuiltin "setup_all body must produce Unit"))));
    discharge_constraints env sp;  (* see [DTest] *)
    Hashtbl.replace env.type_map sp t_unit;
    env

  | Ast.DTransitions (handle_ty, arms, sp) ->
    let handle_name = handle_ty.txt in
    (* The handle type's identity: a variant named like a base type
       (`Handle`, the short name of `File.Handle`) is entry-qualified
       ([Typecheck_nominal]), so the via function's types carry that name. *)
    let handle_id = match Typecheck_nominal.ref_identity handle_ty with
      | Some id -> id
      | None -> Typecheck_nominal.identity_of_path_name handle_name in
    let is_handle hn = hn = handle_name || hn = handle_id in
    (* Extract the last (state) type argument from Handle(args).
       Handles both single-param Handle(s) and two-param Handle(r,s). *)
    let last_arg = function
      | [] -> None
      | args -> Some (repr (List.nth args (List.length args - 1)))
    in
    (* Validate each declared transition arm's via function. *)
    let declared_vias = List.filter_map (fun (a : Ast.transition) ->
        let via_name = a.tr_via.txt in
        let sch_opt =
          match lookup_var via_name env with
          | Some s -> Some s
          | None ->
            let qname = if env.current_module = "" then via_name
                        else env.current_module ^ "." ^ via_name in
            lookup_var qname env
        in
        match sch_opt with
        | None ->
          Err.error ~code:Err.Code.transition_via_mismatch env.errors ~span:a.tr_via.span
            (Printf.sprintf
               "Via function `%s` is not defined in this module. \
                Expected: fn %s(h : %s(%s)) : %s(%s) do ... end"
               via_name via_name handle_name a.tr_from.txt
               handle_name a.tr_to.txt);
          None
        | Some sch ->
          let ty = repr (instantiate env.level env sch) in
          (match ty with
           | TArrow (TCon (hn, param_args), ret_t) when is_handle hn ->
             (match last_arg param_args with
              | Some (TCon (s, []) as from_t) when s <> a.tr_from.txt ->
                Err.error ~code:Err.Code.transition_via_mismatch env.errors ~span:a.tr_span
                  (Printf.sprintf
                     "Via function `%s` takes state `%s` but transition declares from-state `%s`."
                     via_name (pp_ty from_t) a.tr_from.txt)
              | _ -> ());
             (match repr ret_t with
              | TCon (hn2, ret_args) when is_handle hn2 ->
                (match last_arg ret_args with
                 | Some (TCon (s, []) as to_t) when s <> a.tr_to.txt ->
                   Err.error ~code:Err.Code.transition_via_mismatch env.errors ~span:a.tr_span
                     (Printf.sprintf
                        "Via function `%s` returns state `%s` but transition declares to-state `%s`."
                        via_name (pp_ty to_t) a.tr_to.txt)
                 | _ -> ())
              | _ ->
                Err.error ~code:Err.Code.transition_via_mismatch env.errors ~span:a.tr_span
                  (Printf.sprintf
                     "Via function `%s` has return type `%s`, expected `%s(_, %s)`."
                     via_name (pp_ty ret_t) handle_name a.tr_to.txt))
           | TArrow (param_t, _) ->
             Err.error ~code:Err.Code.transition_via_mismatch env.errors ~span:a.tr_via.span
               (Printf.sprintf
                  "Via function `%s` takes `%s`, expected `%s(..., %s)`."
                  via_name (pp_ty param_t) handle_name a.tr_from.txt)
           | _ ->
             Err.error ~code:Err.Code.transition_via_mismatch env.errors ~span:a.tr_via.span
               (Printf.sprintf
                  "Via function `%s` has type `%s`, expected `%s(..., %s) -> %s(..., %s)`."
                  via_name (pp_ty ty) handle_name a.tr_from.txt handle_name a.tr_to.txt));
          Some via_name
      ) arms in
    (* Warn about local functions whose type looks like a transition but are
       not declared in this transitions block — suggest adding them. *)
    StrMap.iter (fun fn_name sch ->
        if not (StrMap.mem fn_name env.local_fns) then ()
        else if List.mem fn_name declared_vias then ()
        else begin
          let ty = repr (instantiate env.level env sch) in
          match ty with
          | TArrow (TCon (hn, param_args), TCon (hn2, ret_args))
            when is_handle hn && is_handle hn2 ->
            (match last_arg param_args, last_arg ret_args with
             | Some from_t, Some to_t ->
               let from_s = pp_ty from_t in
               let to_s   = pp_ty to_t in
               if from_s <> to_s then
                 Err.warning ~code:Err.Code.undeclared_transition env.errors ~span:sp
                   (Printf.sprintf
                      "`%s` looks like a transition function (`%s` -> `%s`) \
                       but is not declared in `transitions %s`. \
                       Consider adding:\n    %s: %s -> %s via %s"
                      fn_name from_s to_s handle_name
                      (String.capitalize_ascii from_s) from_s to_s fn_name)
             | _ -> ())
          | _ -> ()
        end
      ) env.vars;
    env

  | Ast.DOpts (opts, _sp) ->
    let env = if List.mem "no_panic"      opts then { env with no_panic_mod      = true } else env in
    let env = if List.mem "pure"          opts then { env with pure_mod          = true } else env in
    let env = if List.mem "no_extern"     opts then { env with no_extern_mod     = true } else env in
    let env = if List.mem "deterministic" opts then { env with deterministic_mod = true } else env in
    env

  | Ast.DSatisfy _ ->
    (* DSatisfy is expanded to DImpl blocks by the desugar pass; nothing to typecheck here. *)
    env

(** [List.fold_left check_decl env (reorder_decls decls)] for one module's
    declarations, keeping the module's callback call-arity table
    ([Typecheck_callarity], [env.param_call_arities]) current: computed up
    front, and recomputed after each nested/sibling [DMod] is checked, since a
    fn here may hand a parameter to that module's exported fns
    (`Map.insert(m, k, v, cmp)`) whose entries only exist once it is checked. *)
and check_decls_with_callarity ?plan ?(last = true) env decls =
  let defs = List.filter_map (function
      | Ast.DFn (def, _) -> Some def | _ -> None) decls in
  let refresh env =
    if defs = [] then env
    else
      let lookup n =
        if String.contains n '.' then StrMap.find_opt n env.param_call_arities
        else None in
      let entries = Typecheck_callarity.compute ~lookup defs in
      { env with param_call_arities =
          List.fold_left (fun m (n, e) -> StrMap.add n e m)
            env.param_call_arities entries } in
  (* [?plan]: the order, groups and sibling names are the caller's, a part of
     a larger run's ([check_module_core] with a dependency layer).
     [~last:false]: more of that run follows. *)
  let (ordered, groups, siblings) = match plan with
    | Some p -> p
    | None ->
      let ordered = reorder_decls decls in
      (* The strongly connected groups [reorder_decls] chose for the sibling
         modules ([Typecheck_reorder]); each is closed after its last member. *)
      let groups = !last_dep_groups in
      (ordered, groups,
       List.fold_left (fun s (m, _, _, _) -> StringSet.add m s) StringSet.empty groups) in
  let top_level = env.cap_qual_prefix = "" in
  let env = List.fold_left (fun env d ->
      let env =
        if Tc_prof.on && top_level then
          Tc_prof.decl
            (match d with Ast.DMod _ -> Typecheck_layer.decl_file d | _ -> "<entry>")
            (fun () -> with_stdlib_names env d check_decl)
        else if top_level then with_stdlib_names env d check_decl
        else check_decl env d in
      match d with
      | Ast.DMod (n, _, _, _) ->
        let env =
          if not top_level then env
          else match List.find_opt (fun (m, _, _, _) -> m = n.Ast.txt) groups with
            | Some (_, _, true, members) ->
              close_dep_group env ~siblings members
            | _ -> env in
        refresh env
      | _ -> env)
    (refresh env) ordered in
  if not top_level || not last then env
  else begin
    let env = finish_early env in
    if !(env.pending_constraints) <> [] || !(env.pending_fields) <> [] then
      discharge_constraints env Ast.dummy_span;
    env
  end

(** Emit warnings for any imports or aliases that were never referenced. *)
let warn_unused_imports env =
  List.iter (fun ie ->
    if not !(ie.ie_used)
       && not (Hashtbl.mem Typecheck_nominal.used_use_spans ie.ie_span) then
      Err.warning_with_code ~code:Err.Code.unused_import env.errors ~span:ie.ie_span ie.ie_desc
  ) !(env.import_tracker)

(* =================================================================
   Tail-call enforcement — now lib/typecheck/typecheck_tailcall.ml.
   [include], not [open]: only [include] re-exports these names as part of
   [Typecheck]'s own surface, and consumers reach this module through
   [let open] and through aliases (Tc., TC., T.) that no grep can see.
   ================================================================= *)
include Typecheck_tailcall

(* =================================================================
   §8  Module entry point
   ================================================================= *)

(** Build a function's declared type scheme from its annotations, for pass-1
    forward cross-module reference resolution.  Returns None when the signature
    cannot be built structurally (unannotated/pattern params, no return
    annotation, zero params, multiple clauses, or exotic annotation forms) — the
    caller then falls back to the [fresh_var] placeholder.

    The scheme carries NO class/bound constraints; this is sound because the
    prior placeholder ([Mono (fresh_var _)]) carried none either, and each
    function's own [check_fn] re-derives and enforces its full constrained type.
    The only gain is that a module checked BEFORE this function now sees its real
    argument and RESULT types instead of an unconstrained type variable — which
    is what lets niche-encoded [Option]/ADT results lower with the correct match
    strategy regardless of stdlib check order. *)
let prebind_fn_scheme (def : Ast.fn_def) : scheme option =
  let opt_all xs =
    List.fold_right (fun x acc -> match x, acc with
      | Some v, Some vs -> Some (v :: vs)
      | _ -> None) xs (Some []) in
  let tvars : (string * ty) list ref = ref [] in
  let rec conv (s : Ast.ty) : ty option =
    match s with
    | Ast.TyCon (name, []) when name.txt = "Unit" ->
      (* [surface_ty] reads the annotation `Unit` as the unit type [t_unit],
         not a nominal `TCon "Unit"`; do the same, or a call checked before
         the callee's own pass (an alias-qualified call into a module loaded
         from the library path, say) gets a `Unit` result that does not
         unify with `()`: "expected `()` but got `Unit`". *)
      Some t_unit
    | Ast.TyCon (name, args) ->
      (* Decline to build a scheme from a QUALIFIED type name.  This prebind
         pass has no env, so it cannot reproduce [surface_ty]'s type resolution:
         [surface_ty] canonicalizes a qualified variant to its bare nominal
         (`Conduit.ConduitError` -> `ConduitError`) AND expands a qualified
         record to a structural [TRecord].  Emitting a verbatim qualified nominal
         `TCon("Mod.T")` here made a prebind fn scheme — used at a call site
         checked BEFORE the callee's Pass-2 re-derivation — mismatch the bare
         (or structural) type the caller's argument carries, an order-dependent
         "expected Mod.T but got T".  Guessing bare unconditionally instead
         wrongly conflates two same-suffixed types (`Conduit.Config` vs stdlib
         `Config`).  Returning None falls back to the [fresh_var] placeholder,
         which unifies with anything and imposes no false constraint; the
         callee's own [check_fn] still derives and enforces its real type. *)
      (match Typecheck_nominal.ref_identity name with
       | Some id ->
         (match opt_all (List.map conv args) with
          | Some args' -> Some (TCon (id, args'))
          | None -> None)
       | None ->
      if List.mem name.txt [ "Actor.Reply"; "Actor.Request" ] then
        (* Builtin types under their qualified names (no declaration to
           canonicalize to): the identity [surface_ty] gives them too. *)
        (match opt_all (List.map conv args) with
         | Some args' -> Some (TCon (name.txt, args'))
         | None -> None)
      else if String.contains name.txt '.' then None
      else
        (match opt_all (List.map conv args) with
         | Some args' -> Some (TCon (name.txt, args'))
         | None -> None))
    | Ast.TyVar v ->
      (match List.assoc_opt v.txt !tvars with
       | Some t -> Some t
       | None -> let fv = fresh_var 1 in tvars := (v.txt, fv) :: !tvars; Some fv)
    | Ast.TyArrow (a, b) ->
      (match conv a, conv b with Some a', Some b' -> Some (TArrow (a', b')) | _ -> None)
    | Ast.TyTuple ts ->
      (match opt_all (List.map conv ts) with Some ts' -> Some (TTuple ts') | None -> None)
    | Ast.TyLinear (_, t) -> conv t
    | _ -> None
  in
  match def.fn_clauses with
  | [clause] when clause.fc_params <> [] ->
    let param_ty (fp : Ast.fn_param) : ty option =
      match fp with
      | Ast.FPNamed p | Ast.FPDefault (p, _) ->
        (match p.param_ty with Some t -> conv t | None -> None)
      | Ast.FPPat _ -> None
    in
    (match def.fn_ret_ty with
     | None -> None
     | Some ret ->
       (match conv ret, opt_all (List.map param_ty clause.fc_params) with
        | Some ret_ty, Some param_tys ->
          let arrow = List.fold_right (fun pt acc -> TArrow (pt, acc)) param_tys ret_ty in
          Some (generalize 0 arrow)
        | _ -> None))
  | _ -> None

let () = Typecheck_env.registry_fn_scheme := prebind_fn_scheme

(** Type-check a whole module.

    Pass 1: collect all top-level function names into the environment
            as monomorphic placeholders.  This allows forward references
            and simple mutual recursion (the placeholder is unified with
            the actual type as the body is inferred).

    Pass 2: check declarations in order, updating the environment.

    Returns the [Err.ctx] containing all diagnostics.

    [seed_env], when given, is used as pass 1's starting environment instead
    of [base_env errors type_map] — its [vars]/[types]/[ctors]/[interfaces]/etc.
    (e.g. an already-typechecked stdlib) are visible to [m]'s own forward-reference
    prebinding and [check_decl] pass with NO other change to pass 1/1b/2's
    structure, so passing [None] is exactly today's behavior. [seed_env]'s own
    [type_map] is reused (shared, mutated in place with [m]'s new span→type
    entries) instead of allocating a fresh one, so a caller who built [seed_env]
    from a separately-checked module can still recover types for BOTH that
    module's spans and [m]'s own via the single returned [type_map]. *)
(* ── R1 stages A+B: the grant check ──────────────────────────────────────
   specs/2026-08-08-r1-no-ambient-io-design.md.

   `main`'s capability parameter IS the program's grant, and the program's
   transitive capability closure from `main` must sit under it.  This is the
   first check in the capability system that says NO rather than "declare
   it": every earlier check (1b, the ceiling, R3, R2) verifies that the
   MANIFEST is truthful, and a hostile module with a truthful manifest passes
   them all.  Here, `fn main() needs IO.Console` makes "this program
   reaches nothing beyond the console" a compile-time property no `needs`
   line can override.

   Adoption contract (each clause pinned in test_compiler's cap_grant group):
   - no capability parameter → NO gate.  Ambient, exactly today's behavior;
     stage A/B breaks no existing program.
   - `Cap(IO)` → the full grant; every IO-lattice point sits under it.
   - `Cap(IO.X)` → narrow grant, enforced transitively through helpers and
     the stdlib alike.
   - `IO.Foreign` under a narrow grant is REFUSED with its own message: what
     linked C does is not modellable, so certifying a bound over it would be
     a lie (ladder doc, "interactions to design for").

   Design constraints inherited from a week of capability bugs:
   - Judged on the TYPECHECK-side closure ([fn_transitive_capability_
     closures_tbl]), which both the interpreter and compile paths share — the
     unused-warning contradiction came from gating one path on an analysis
     the other path does not run.
   - Reachability-based: caps(main), not the file's union.  Dead code costs
     nothing, matching the ceiling's post-#225 semantics.
   - Non-IO capability roots (FFI caps like `Ffi`/`LibC`) are OUTSIDE the IO
     lattice and outside this check — they are governed by the extern checks;
     holding them under an IO grant would reject every FFI program with a
     message about a lattice they are not in.  Their IO shadow (`IO.Foreign`)
     is what the Foreign clause above bounds.
   - The check runs at the end of [check_module_core] only — never on the
     REPL's [check_module_with_env] path, which has no entry point to be
     granted from (the same exemption R2 gives it). *)
(* The chain of references from [from] to a function that directly holds
   [cap]. Same BFS and same two-way name resolution as [check_main_grant]'s
   [reachable_from_main] below, but keeps the path rather than only the
   reachable set — "who reaches what through whom" is exactly the evidence
   the ceiling's attribution pass produces on the TIR side, and this is the
   typecheck-side equivalent, available on BOTH the interpreter and compile
   paths. Used by [check_main_grant] to attribute a grant violation to the
   user's own call chain instead of only the stdlib function that directly
   holds the capability. *)
(* The single shared rendering of a capability call chain, used by both
   diagnostics in the compiler that print one to a user: this module's own
   [check_main_grant] (a grant-violation attribution) and
   [March_refinecheck.Cap_infer.chain_note] (a missing-`needs` body-scan
   attribution). [chain] is the full path from the entry point, with `main`
   (or whichever entry) as its first element — callers that compute a path
   NOT including the entry (like [cap_reach_chain] below) must prepend it
   before calling this.

   Before this function existed the two call sites each built the string
   inline and happened to agree only by construction; they diverged once
   (one truncated past 4 frames with an ASCII `->` and dropped the entry
   frame, the other did not) before being brought back in sync by hand. This
   is the one place both now go through, so a future format change (e.g. a
   frame cap) is made once and both diagnostics move together. Deciding
   whether to add such a cap is intentionally NOT done here — see
   specs/progress/2026-08-17-capability-chain-rendering-unify-elision.md. *)
let render_cap_chain (chain : string list) : string =
  String.concat " \xe2\x86\x92 " chain

let cap_reach_chain ?own_caps ?fn_refs (env : env) ~(from : string) ~(cap : string)
  : string list option =
  (* [own_caps]/[fn_refs] let [check_role_grants] search a COPY of the tables
     that carries its synthetic per-callback roots; the default is the env's
     own tables, exactly as before. *)
  let own_caps = Option.value ~default:env.own_cap_closures own_caps in
  let fn_refs = Option.value ~default:env.fn_refs fn_refs in
  let holds k =
    match Hashtbl.find_opt own_caps k with
    | Some own -> List.mem cap own
    | None -> false
  in
  let visited = Hashtbl.create 64 in
  let queue = Queue.create () in
  Queue.push (from, []) queue;
  let result = ref None in
  while !result = None && not (Queue.is_empty queue) do
    let k, path = Queue.pop queue in
    if not (Hashtbl.mem visited k) then begin
      Hashtbl.replace visited k ();
      let path = if k = from then path else path @ [ k ] in
      if k <> from && holds k then result := Some path
      else
        let prefix = March_caps.Cap_rows.ref_prefix ~scopes:env.fn_scopes k in
        List.iter
          (fun r ->
             let known n =
               Hashtbl.mem own_caps n || Hashtbl.mem fn_refs n
             in
             if known r then Queue.push (r, path) queue;
             let q = prefix ^ r in
             if q <> r && known q then Queue.push (q, path) queue;
             (* A name spelled through an `import` or an `alias`, resolved as
                the rows resolve it ([Cap_rows.resolve_ref ~mods]). *)
             if not (known r || known q) then
               Option.iter (fun k -> Queue.push (k, path) queue)
                 (March_caps.Cap_rows.resolve_ref ~scopes:env.fn_scopes ~mods:env.module_scopes
                    fn_refs k r))
          (Option.value ~default:[] (Hashtbl.find_opt fn_refs k))
    end
  done;
  !result

(* Per-function bounds: hold each function that declares `needs ...` in its
   header to that bound (specs/plans/2026-11-01-per-function-needs-bounds.md).
   This is R1 stage C's [check_fn_grants] (removed 2026-08-13) re-attached to a
   DECLARATION: stage C made every `Cap(X)` parameter a ceiling, which forced
   callers to thread capabilities; a declared bound has no effect on callers.

   - [caps]: every IO-lattice capability the function reaches must be covered
     by the bound.  A non-IO root (an FFI capability) is governed by the extern
     checks, not this lattice.
   - [deps] (parameters the body invokes) are not charged here: the caller
     that supplies the callback is charged for it, as everywhere else.
   - [unknown]: the body invokes a function value of untraceable origin, so no
     caller can be charged for what it does; a bound short of all of `IO` is
     refused rather than certified. *)
(* A literal `restrict` block's static reach (ocap phase 5, decision 6):
   every IO-lattice capability its own operations, its direct callees' rows
   and the lambdas made in it reach must be covered by one of the block's
   kinds.  [rows] is the caps-only solve [check_fn_bounds] gets.  A call of a
   function value is left to the run-time frame (decision 7 keeps the frame of
   a block that makes one), so [unknown] is not judged here.  The module
   ceiling applies to the enclosing function unchanged, and a kind the module
   lacks is no widening (authority inside is the intersection). *)
let check_restrict_reach ~(rows : (string, March_caps.Cap_rows.row) Hashtbl.t) (env : env) : unit =
  let blocks =
    List.sort compare
      (Hashtbl.fold
         (fun key (fb : fn_bound) acc ->
            match fb.fb_origin, Hashtbl.find_opt env.restrict_owners key with
            | Restrict_block where, Some ro -> (key, where, fb, ro) :: acc
            | _ -> acc)
         env.fn_bound_points [])
  in
  List.iter
    (fun (_, where, (fb : fn_bound), ro) ->
       let covered c = List.exists (fun b -> cap_subsumes b c) fb.fb_caps in
       let outside c = March_caps.Cap_lattice.is_authority c && not (covered c) in
       let prefix = March_caps.Cap_rows.ref_prefix ~scopes:env.fn_scopes ro.ro_owner in
       let row_of r =
         match Hashtbl.find_opt rows (prefix ^ r) with
         | Some row -> Some row
         | None -> Hashtbl.find_opt rows r
       in
       let culprits =
         List.filter_map
           (fun (c, op, sp) -> if outside c then Some (op, c, sp, Ref_call) else None)
           ro.ro_ops
         @ List.concat_map
             (fun (r, sp, use) ->
                match row_of r with
                | Some row ->
                  List.filter_map
                    (fun c -> if outside c then Some (r, c, sp, use) else None)
                    (List.sort_uniq String.compare row.March_caps.Cap_rows.caps)
                | None -> [])
             ro.ro_refs
       in
       let seen = Hashtbl.create 4 in
       List.iter
         (fun (who, c, sp, use) ->
            if not (Hashtbl.mem seen (who, c)) then begin
              Hashtbl.replace seen (who, c) ();
              let span = if sp = Ast.dummy_span then fb.fb_span else sp in
              (* A function used as a value has no call to move (final
                 review F6): the value made in the block keeps its
                 authority, so it is the use that must leave. *)
              let move =
                match use with
                | Ref_call -> "move the call out of the block"
                | Ref_spawn -> Printf.sprintf "spawn `%s` outside the block" who
                | Ref_value -> Printf.sprintf "use `%s` as a value outside the block" who
              in
              Err.error ~code:Err.Code.cap_restrict env.errors ~span
                (Printf.sprintf
                   "`%s` needs `%s`, which the restrict at %s does not allow.\n\
                    help: add `%s` to the restrict, or %s."
                   who c where c move)
            end)
         culprits)
    blocks

(* Builtins that take a value of any type and never run a function in it: they
   compare, print or keep it.  Every other builtin with such a parameter is
   taken to run it ([invokes_only_own]). *)
let only_looks_at = [
  "+"; "-"; "*"; "/"; "negate"; "<"; ">"; "<="; ">="; "=="; "!="; "to_string"; "__show_elem";
  "record_keys"; "record_values"; "record_entries"; "record_get"; "record_put"; "record_has_key";
  "vault_set"; "vault_set_ttl"; "vault_get"; "vault_drop"; "vault_put_new"; "vault_ns_set";
  "vault_ns_get"; "vault_ns_drop"; "typed_array_create"; "typed_array_set"; "ring_buf_push";
  (* A socket, file or process handle. *)
  "handle_enter"; "handle_leave"; "handle_close"; "handle_detach"; "handle_is_closed"; "handle_aux" ]

(* Whether every function value that [root]'s reach invokes was made in that
   reach, so that its capabilities are in [root]'s row ([March_caps.Cap_flow]):
   the second look at a function [Cap_rows] calls [unknown]. *)
let invokes_only_own ~rows ~refs (env : env) (root : string) : bool =
  let resolve owner name =
    March_caps.Cap_rows.resolve_ref ~scopes:env.fn_scopes ~mods:env.module_scopes rows owner name in
  let rec no_fn t = match repr t with
    | TCon (("Int" | "Float" | "Bool" | "String" | "Unit" | "Atom"), []) -> true
    | TCon (("List" | "Option" | "Result"), ts) | TTuple ts -> List.for_all no_fn ts
    | TRecord fs -> List.for_all (fun (_, t) -> no_fn t) fs
    | TLin (_, t) | TRefine (t, _, _) -> no_fn t
    | _ -> false in
  let rec holds_arrow t = match repr t with
    | TArrow _ -> true
    | TCon (_, ts) | TTuple ts -> List.exists holds_arrow ts
    | TRecord fs -> List.exists (fun (_, t) -> holds_arrow t) fs
    | TLin (_, t) | TRefine (t, _, _) -> holds_arrow t
    | _ -> false in
  let rec nth_param i t = match repr t with
    | TArrow (a, b) -> if i = 0 then Some a else nth_param (i - 1) b
    | _ -> None in
  let fn_param i =
    match lookup_var root env with
    | Some (Mono t | Poly (_, _, t)) ->
      (match Option.map repr (nth_param i t) with Some (TArrow _) -> true | _ -> false)
    | None -> false in
  March_caps.Cap_flow.traced root ~resolve ~fn_param
    ~bodies:(fun k -> Option.value ~default:[] (Hashtbl.find_opt env.fn_row_bodies k))
    ~refs:(fun k -> List.filter_map (resolve k) (Option.value ~default:[] (Hashtbl.find_opt refs k)))
    ~is_builtin:(fun n -> List.mem_assoc n Typecheck_builtins.builtin_bindings)
    ~builtin_runs:(fun n i ->
        match List.assoc_opt n Typecheck_builtins.builtin_bindings with
        | Some (Mono t | Poly (_, _, t)) ->
          (match Option.map repr (nth_param i t) with
           (* Of any type: `logger_register_appender` runs what it is given. *)
           | Some (TVar _) | None -> not (List.mem n only_looks_at)
           | Some a -> holds_arrow a)
        | None -> true)
    ~no_fn:(fun e ->
        match Hashtbl.find_opt env.type_map (span_of_expr e) with
        | Some t -> no_fn t
        | None -> false)

let check_fn_bounds ~(rows : (string, March_caps.Cap_rows.row) Hashtbl.t) (env : env) : unit =
  (* [rows] is the caps-only solve.  A bound point's [unknown] flag is
     computed by walking only what that point reaches, classifying only the
     bodies on the way: every program has bound points (the stdlib's impls of
     the built-in Show/Eq/Ord/Hash), and solving rows for the whole program
     made every typecheck ~3x slower. *)
  let seed_unknown =
    let memo = Hashtbl.create 64 in
    fun k ->
      match Hashtbl.find_opt memo k with
      | Some b -> b
      | None ->
        let b =
          match Hashtbl.find_opt env.fn_row_bodies k with
          | Some bodies -> (March_caps.Cap_rows.seed_of_bodies bodies).March_caps.Cap_rows.sd_unknown
          | None -> false
        in
        Hashtbl.replace memo k b;
        b
  in
  let with_unknown ~rows ~refs =
    let out = Hashtbl.create (Hashtbl.length env.fn_bound_points) in
    Hashtbl.iter
      (fun qname _ ->
         let row =
           Option.value ~default:March_caps.Cap_rows.empty_row (Hashtbl.find_opt rows qname)
         in
         let unknown =
           March_caps.Cap_rows.reaches_unknown ~scopes:env.fn_scopes ~mods:env.module_scopes ~known:rows ~refs
             ~seed_unknown qname
         in
          let unknown = unknown && not (invokes_only_own ~rows ~refs env qname) in
         Hashtbl.replace out qname { row with March_caps.Cap_rows.unknown })
      env.fn_bound_points;
    out
  in
  let violates bound (row : March_caps.Cap_rows.row) =
    (row.March_caps.Cap_rows.unknown && not (List.mem "IO" bound))
    || List.exists
         (fun c -> March_caps.Cap_lattice.is_authority c && not (List.exists (fun b -> cap_subsumes b c) bound))
         row.March_caps.Cap_rows.caps
  in
  (* A generic impl reaches every impl of its method through the dispatch
     node, so one impl over its interface's bound would be reported again at
     each generic impl.  Judge every bound against rows solved WITHOUT edges
     into a violating impl or default body: a violation reached only through
     another one is that one's, and is reported there, once.  Callers' rows
     (the module ceiling, [main]'s grant) are untouched. *)
  let bound_rows = with_unknown ~rows ~refs:env.fn_refs in
  let violators = Hashtbl.create 8 in
  Hashtbl.iter
    (fun qname { fb_caps; fb_origin; _ } ->
       match fb_origin with
       | Iface_method _ | Impl_method _ ->
         let row =
           Option.value ~default:March_caps.Cap_rows.empty_row (Hashtbl.find_opt bound_rows qname)
         in
         if violates fb_caps row then Hashtbl.replace violators qname ()
       | Fn_decl | Restrict_block _ | Dep_grant _ -> ())
    env.fn_bound_points;
  let rows, chain_refs =
    if Hashtbl.length violators = 0 then (bound_rows, env.fn_refs)
    else begin
      let refs = Hashtbl.create (Hashtbl.length env.fn_refs) in
      Hashtbl.iter
        (fun k rs -> Hashtbl.replace refs k (List.filter (fun r -> not (Hashtbl.mem violators r)) rs))
        env.fn_refs;
      let rows = fn_capability_rows_tbl ~with_rows:false { env with fn_refs = refs } in
      (with_unknown ~rows ~refs, refs)
    end
  in
  Hashtbl.iter
    (fun qname { fb_caps = bound; fb_span; fb_site; fb_origin } ->
       match fb_origin with
       | Restrict_block _ | Dep_grant _ -> ()  (* [check_restrict_reach], [check_dep_grants] *)
       | Fn_decl | Iface_method _ | Impl_method _ ->
       let row =
         Option.value ~default:March_caps.Cap_rows.empty_row (Hashtbl.find_opt rows qname)
       in
       (* A built-in interface's bound has no source: report at the impl. *)
       let builtin = fb_span = Ast.dummy_span in
       let span = if builtin then fb_site else fb_span in
       let leaf =
         match String.rindex_opt qname '.' with
         | Some i -> String.sub qname (i + 1) (String.length qname - i - 1)
         | None -> qname
       in
       let shown = if bound = [] then "()" else String.concat ", " bound in
       (* Who is bounded, and by what: a function by its own clause, an impl
          method or default body by its interface's.  The [Fn_decl] wording is
          phase 1's, unchanged. *)
       let who, by =
         match fb_origin with
         | Fn_decl | Restrict_block _ | Dep_grant _ -> (Printf.sprintf "`%s`" leaf, Printf.sprintf "`needs %s`" shown)
         | Iface_method { iface; impl_ty = Some ty } ->
           ( Printf.sprintf "`%s` in `impl %s(%s)`" leaf iface ty,
             Printf.sprintf "%sinterface `%s`'s `needs %s`"
               (if builtin then "built-in " else "") iface shown )
         | Iface_method { iface; impl_ty = None } ->
           ( Printf.sprintf "the default `%s` of interface `%s`" leaf iface,
             Printf.sprintf "`needs %s`" shown )
         | Impl_method { iface; impl_ty } ->
           ( Printf.sprintf "`%s` in `impl %s(%s)`" leaf iface impl_ty,
             Printf.sprintf "its own `needs %s`" shown )
       in
       let covered c = List.exists (fun b -> cap_subsumes b c) bound in
       (* `fn main() needs ()` that performs IO: [check_main_grant] (run just
          before this) already reported it as [cap_grant], naming the same
          capabilities with a fix that replaces this very clause, so a second
          [cap_bound] at the clause would only repeat it. *)
       let reported_as_grant =
         bound = [] && fb_origin = Fn_decl
         && List.exists (fun (d : Err.diagnostic) ->
                d.Err.severity = Err.Error
                && Err.Code.slug_of d.Err.code = Err.Code.cap_grant
                && span_within fb_span d.Err.span) env.errors.Err.diagnostics
       in
       if not reported_as_grant then begin
       if row.March_caps.Cap_rows.unknown && not (List.mem "IO" bound) then
         Err.error ~code:Err.Code.cap_bound env.errors ~span
           (Printf.sprintf
              "%s is bounded by %s, but its body invokes a function \
               value whose origin the capability analysis cannot trace (one taken \
               from a record field, a list or a ref), so nothing can be charged \
               for what that call does and the bound cannot be certified.\n%s"
              who by
              (match fb_origin with
               | Fn_decl | Restrict_block _ | Dep_grant _ ->
                 Printf.sprintf
                   "help: pass the function in as a parameter or call it by name, or \
                    bound `%s` by `needs IO`." leaf
               | Iface_method _ | Impl_method _ ->
                 "help: pass the function in as a parameter or call it by name."));
       List.iter
         (fun c ->
            if not (March_caps.Cap_lattice.is_authority c) || covered c then ()
            else
              let via =
                match cap_reach_chain ~fn_refs:chain_refs env ~from:qname ~cap:c with
                | Some (_ :: _ as chain) ->
                  Printf.sprintf " (via %s)" (render_cap_chain chain)
                | _ -> ""
              in
              let help =
                match fb_origin with
                | Fn_decl | Restrict_block _ | Dep_grant _ -> Printf.sprintf "help: add `%s` to the bound, or remove the use." c
                | Iface_method _ ->
                  "help: remove the use; widening the interface's bound changes it \
                   for every impl and every caller."
                | Impl_method { iface; _ } ->
                  Printf.sprintf
                    "help: remove the use, or widen the impl's bound (it must stay \
                     within interface `%s`'s)." iface
              in
              Err.error ~code:Err.Code.cap_bound env.errors ~span
                (Printf.sprintf "%s is bounded by %s, but reaches `%s`%s.\n%s"
                   who by c via help))
         (List.sort_uniq String.compare row.March_caps.Cap_rows.caps)
       end)
    env.fn_bound_points

(** A capability reach chain as source spans (specs/plans/
    2026-11-02-diagnostics-depth-plan.md §X7): for [from :: chain], each hop
    `k → r` becomes a label on the call to `r` inside `k`, and the last
    function's call to a builtin needing [cap] is returned as the USE, the
    span a reader should look at first.  Every span must sit in [file] (the
    root's file): a span in a stdlib file is hidden by the driver, and a
    primary span there would hide the whole error.  [None] when any hop or
    the use can't be found, so the caller keeps its prose chain. *)
let cap_chain_trace ?root (decls : Ast.decl list) ~(file : string) ~(from : string)
    ~(chain : string list) ~(cap : string) : (Ast.span * Err.label list) option =
  let bare n = match String.rindex_opt n '.' with
    | Some i -> String.sub n (i + 1) (String.length n - i - 1) | None -> n in
  let rec fns acc = function
    | [] -> acc
    | Ast.DFn (def, _) :: rest -> fns ((def.Ast.fn_name.txt, def) :: acc) rest
    | Ast.DMod (_, _, inner, _) :: rest -> fns (fns acc inner) rest
    | _ :: rest -> fns acc rest in
  let table = List.rev (fns [] decls) in
  (* [root] = (how to name it, its expression): a chain that starts at a
     callback (a role's `body`) rather than at a named function. *)
  let calls_of k =
    match root with
    | Some (_, e) when k = from -> List.rev (March_ast.Calls.calls_in_expr [] e)
    | _ ->
    match List.assoc_opt (bare k) table with
    | None -> []
    | Some def ->
      List.concat_map (fun c -> List.rev (March_ast.Calls.calls_in_expr [] c.Ast.fc_body))
        def.Ast.fn_clauses in
  let who k = match root with
    | Some (what, _) when k = from -> what
    | _ -> Printf.sprintf "`%s`" (bare k) in
  let in_file (sp : Ast.span) = sp.Ast.file = file in
  let rec hops acc = function
    | k :: (r :: _ as rest) ->
      (match List.find_opt (fun (n, sp, _) -> bare n = bare r && in_file sp) (calls_of k) with
       | Some (_, sp, _) ->
         hops ({ Err.lbl_span = sp;
                 lbl_message = Printf.sprintf "%s calls `%s` here" (who k) (bare r) } :: acc)
           rest
       | None -> None)
    | [ last ] ->
      (match List.find_opt (fun (n, sp, _) ->
           in_file sp
           && (match List.assoc_opt n builtin_cap_table with
               | Some c -> cap_subsumes cap c || cap_subsumes c cap
               | None -> false))
           (calls_of last) with
       | Some (_, sp, _) -> Some (sp, List.rev acc)
       | None -> None)
    | [] -> None in
  hops [] (from :: chain)

(* ── One report per missing authority (specs/plans/2026-11-02-
   diagnostics-depth-plan.md §X3 "Merging", §F1) ──────────────────────────

   The capability checks run one after another and each reports what it
   finds: the `needs` scan ([Typecheck_caps.check_module_needs]), the grant
   walk ([check_main_grant]).  When two of them are about the same missing authority, the later one folds itself
   into the earlier report — a label at its span, a sentence, and its edit
   as a second hunk of the same fix — instead of reporting again.  These
   helpers edit the accumulated diagnostics in place. *)

let cap_diag_find (ctx : Err.ctx) (p : Err.diagnostic -> bool) : Err.diagnostic option =
  List.find_opt (fun (d : Err.diagnostic) -> d.Err.severity = Err.Error && p d)
    (List.rev ctx.Err.diagnostics)

let cap_diag_replace (ctx : Err.ctx) (old_d : Err.diagnostic) (new_d : Err.diagnostic) =
  ctx.Err.diagnostics <-
    List.map (fun d -> if d == old_d then new_d else d) ctx.Err.diagnostics

(* The capabilities a [cap_needs:A,B] code names. *)
let cap_code_caps (code : string) : string list =
  match String.index_opt code ':' with
  | Some i -> String.split_on_char ',' (String.sub code (i + 1) (String.length code - i - 1))
  | None -> []

(* A missing-`needs` error that points at a use ("… prints, but module `M`
   declares no `needs X`."), the form a grant finding can fold into. *)
let is_use_needs_diag (d : Err.diagnostic) =
  Err.Code.slug_of d.Err.code = Err.Code.cap_needs
  && Err.contains_sub d.Err.message ", but module `"

(* [message]'s first line without its final period, and the rest. *)
let split_headline (message : string) : string * string =
  let head, rest =
    match String.index_opt message '\n' with
    | Some i -> String.sub message 0 i, String.sub message i (String.length message - i)
    | None -> message, "" in
  let n = String.length head in
  ((if n > 0 && head.[n - 1] = '.' then String.sub head 0 (n - 1) else head), rest)

(* The edit adding [cap] to `main`'s request (ocap phase 7b): into `main`'s
   own `needs` clause when it has one; else, when the request is the
   module's `needs` line, a new line `needs cap` after the first one. *)
let main_request_fix (decls : Ast.decl list) (cap : string) : Err.fix_kind option =
  let main_needs =
    List.find_map
      (function
        | Ast.DFn (def, _) when def.Ast.fn_name.txt = "main" -> Some def.Ast.fn_needs
        | _ -> None)
      decls
  in
  match main_needs with
  | None -> None
  | Some (Some (_, nsp)) ->
    Some (Err.FReplace { span = { nsp with Ast.start_line = nsp.Ast.end_line; start_col = nsp.Ast.end_col };
                         text = ", " ^ cap })
  | Some None ->
    List.find_map
      (function
        | Ast.DNeeds (_, sp) ->
          Some (Err.FInsert { after_line = sp.Ast.end_line;
                              text = String.make sp.Ast.start_col ' ' ^ "needs " ^ cap })
        | _ -> None)
      decls

(* `main`'s request (ocap phase 4, decision 3), statically: the paths of
   its `needs` clause; without one, the paths of the module's `needs` line.
   Scopes play no part here (they are run-time limits); [launch_request]
   gives the text the program entry hands to [Authority.launch_init]. *)
let main_request_caps (decls : Ast.decl list) (def : Ast.fn_def) : string list =
  (* A clause, even `needs ()`, is the request. *)
  match def.Ast.fn_needs with
  | None ->
    List.sort_uniq String.compare
      (List.concat_map
         (function
           | Ast.DNeeds (caps, _) -> List.map (fun (p, _) -> March_ast.Cap_request.path_text p) caps
           | _ -> [])
         decls)
  | Some (caps, _) ->
    List.sort_uniq String.compare (List.map (fun (p, _) -> March_ast.Cap_request.path_text p) caps)

(* `main`'s launch request as source text and whether it carries a scope
   (decision 3); see [March_ast.Cap_request.launch_request]. *)
let launch_request : Ast.module_ -> string * bool =
  March_ast.Cap_request.launch_request

let check_main_grant ?rows ?mod_name (env : env) (decls : Ast.decl list) : unit =
  (* [rows] lets the caller hand in an already-solved row table. Stage C made
     the flat closure a projection of that solve, and stage D added a second
     end-of-module consumer ([check_fn_grants]) — so without sharing, every
     `--check` ran the fixpoint twice over the whole stdlib-prepended program.
     That cost ~10% of wall-clock per file and pushed CI's @types-check step
     (288 files, a 10-minute budget it was already using 9 of) over the limit.
     [check_fn_grants] was REMOVED 2026-08-13 (see [fn_grant_points]'s doc
     comment), so [check_module_core] is [rows]'s only caller now — but the
     parameter stays, both as the cheapest way to keep this signature stable
     for any future second consumer, and because [rows] is still how the
     caller controls [~with_rows] (see its own call site: this function never
     reads [deps]/[unknown], so it is solved caps-only there). *)
  (* R1 stage D: `main`'s grant is the UNION over ALL of its capability
     parameters, not the head of the first one's caps.  Same rule as
     [check_fn_grants]; [Desugar.check_main_signature] guarantees every
     parameter is a `Cap(P)`.

     [main_site] is found whether or not a grant is present, because stage D
     needs the span to report a MISSING grant — the case where [grants] is
     empty and the program is nonetheless not pure. *)
  let main_site : (string list * Ast.span * Ast.span) option =
    List.find_map
      (function
        | Ast.DFn (def, _) when def.Ast.fn_name.txt = "main" ->
          (match def.Ast.fn_clauses with
           | clause :: _ ->
             (* Decision 3: the grant is `main`'s request. *)
             Some (main_request_caps decls def, clause.Ast.fc_span, clause.Ast.fc_params_span)
           | [] -> None)
        | _ -> None)
      decls
  in
  let main_grant : (string list * Ast.span * Ast.span) option =
    match main_site with
    | Some ((_ :: _ as grants), span, params_span) -> Some (grants, span, params_span)
    | _ -> None
  in
  let solved = lazy (match rows with
    | Some r -> r
    | None -> fn_capability_rows_tbl env)
  in
  let closures_tbl () =
    let tbl : (string, string list) Hashtbl.t = Hashtbl.create 64 in
    Hashtbl.iter
      (fun k (r : March_caps.Cap_rows.row) -> Hashtbl.replace tbl k r.caps)
      (Lazy.force solved);
    tbl
  in
  let main_closure () =
    match Hashtbl.find_opt (closures_tbl ()) "main" with
    | Some caps -> caps
    | None -> []
  in
  (* R1 stage D: a program that performs IO must SAY what it performs it
     under.  This arm is the whole of R1's opt-in gap — before stage D it was
     `| None -> ()`, and that single line is why "March programs cannot
     perform undeclared IO" was false while stages A–C were shipped.

     An empty closure still passes: a `main` that touches nothing satisfies a
     grant of nothing, which is why the majority of existing programs (212 of
     330 measured) are untouched by the flip.

     The row's [unknown] flag is deliberately NOT consulted here — see the
     design's §D3.  [unknown] exists because a FUNCTION can receive a closure
     from outside itself, so no caller can be charged for what it does.  At
     `main` the program is closed: every closure it invokes was created
     somewhere inside it and charged at its creation site.  The two genuine
     "outside" routes are handled elsewhere — FFI surfaces as `IO.Foreign`,
     and hot code reload is outside the claim entirely. *)
  (match main_site with
   | Some ([], span, params_span) -> (
     match List.sort_uniq String.compare (main_closure ()) with
     | [] -> ()
     | caps ->
       let named = List.filter (fun c -> March_caps.Cap_lattice.is_authority c) caps in
       if named <> [] then
         let show_caps =
           String.concat ", " (List.map (fun c -> Printf.sprintf "`%s`" c) named)
         in
         let suggested = String.concat ", " named in
         (* The fix is MECHANICAL, not a suggestion: the grant a program must
            declare IS `caps(main)`, which this check already computed in
            order to report the error at all. Emitting it as a `FReplace` over
            the parameter list lets `forge fix` apply it, which under a hard
            flip is the only migration help code outside this repo gets.

            Since ocap phase 7b the grant is a `needs` clause: the fix writes
            one before the `do` that opens `main`'s body, so after any return
            type ([Typecheck_retire.needs_insert_point]).  Without the source
            text it falls back to right after the parameter list, which is
            valid only without a return type. *)
         let main_def =
           List.find_map
             (function Ast.DFn (def, _) when def.Ast.fn_name.txt = "main" -> Some def | _ -> None)
             decls
         in
         let has_module_needs = List.exists (function Ast.DNeeds _ -> true | _ -> false) decls in
         (* Another diagnostic (a missing `needs` for an import, say) may
            already add a line after the module header; two such lines would
            both be applied, so then the clause on `main` is the fix, which
            verifies once that line is in. *)
         let header_taken (mn : Ast.name) =
           List.exists (fun (d : Err.diagnostic) ->
               (match d.Err.fix with
                | Some { Err.edit = Err.FInsert { after_line; _ }; _ } -> after_line = mn.Ast.span.Ast.start_line
                | _ -> false)
               (* their fix, a module `needs` line, may be attached later *)
               || List.mem (Err.Code.slug_of d.Err.code)
                    [ "import_cap_missing"; "cap_needs"; "cap_ceiling"; "extern_needs_foreign" ])
             env.errors.Err.diagnostics
         in
         let grant_fix =
           match mod_name, Option.bind main_def Typecheck_retire.needs_insert_point with
           | Some (mn : Ast.name), _ when not has_module_needs && mn.Ast.span.Ast.file <> "" && not (header_taken mn) ->
             (* No module `needs` line at all: a clause on `main` would lie
               outside the module's `needs` (`cap_bound_needs`).  The
               module's line is `main`'s request when `main` has no clause,
               so writing it is the whole fix. *)
             Err.FInsert { after_line = mn.Ast.span.Ast.start_line;
                           text = String.concat "\n" (List.map (fun c -> "  needs " ^ c) named) }
           | _, Some at -> Err.FReplace { span = at; text = Printf.sprintf "needs %s " suggested }
           | _, None ->
             Err.FReplace { span = { params_span with Ast.start_line = params_span.Ast.end_line;
                                                       start_col = params_span.Ast.end_col };
                            text = Printf.sprintf " needs %s" suggested } in
         (* `main`'s own `needs` clause, when it has one: with an empty
            request that can only be `needs ()`. *)
         let main_needs_span =
           List.find_map
             (function
               | Ast.DFn (def, _) when def.Ast.fn_name.txt = "main" ->
                 Option.map snd def.Ast.fn_needs
               | _ -> None)
             decls
         in
         match main_needs_span with
         | Some needs_span ->
           (* `fn main() needs ()`: the clause is the request (decision 3),
              and it requests nothing.  The narrowest fix rewrites the clause
              to name what the program reaches. *)
           let needs_text = String.concat ", " named in
           Err.error_with_fix ~code:Err.Code.cap_grant env.errors ~span
             ~fix:(Err.FReplace { span = needs_span;
                                  text = Printf.sprintf "needs %s" needs_text })
             (Printf.sprintf
                "`main` performs IO but its grant is empty. The program reaches \
                 %s; `main` is bounded by `needs ()`, which grants nothing.\n\
                 help: name what `main` needs —\n\
                \        fn main() needs %s\n\
                 `forge fix` can apply this."
                show_caps needs_text)
         | None ->
         (* §X3: a module missing `needs X` for code `main` reaches, with
            `main` declaring no grant of its own, is one missing authority.
            The module's `needs` line is then `main`'s request (decision 3),
            so adding it, as that error's hint and fix already do, is the
            whole remedy: only say that `main` is granted nothing. *)
         match cap_diag_find env.errors (fun d ->
             is_use_needs_diag d
             && List.exists (fun c -> List.mem c named) (cap_code_caps d.Err.code)) with
         | Some d ->
           let head, rest = split_headline d.Err.message in
           cap_diag_replace env.errors d
             { d with
               Err.message =
                 Printf.sprintf "%s, and `main` is granted nothing.%s\n\
                                 `main` declares no grant of its own, so the \
                                 module's `needs` line is its grant."
                   head rest;
               labels = d.Err.labels
                        @ [ { Err.lbl_span = params_span;
                              lbl_message = "`main` is granted nothing here" } ] }
         | None ->
         Err.error_with_fix ~code:Err.Code.cap_grant env.errors ~span
           ~fix:grant_fix
           (Printf.sprintf
              "`main` performs IO but declares no grant. The program reaches \
               %s; a `main` with no `needs` clause and no module `needs` line \
               is granted nothing.\n\
               help: request what `main` actually needs —\n\
              \        fn main() needs %s\n\
               or everything with `needs IO`.\n\
               `forge fix` can apply this."
              show_caps suggested))
   | _ -> ());
  match main_grant with
  | None -> ()
  | Some (grants, span, params_span) ->
    let closure =
      match Hashtbl.find_opt (closures_tbl ()) "main" with
      | Some caps -> caps
      | None -> []
    in
    let covered c = List.exists (fun g -> cap_subsumes g c) grants in
    let show_grant = Printf.sprintf "`needs %s`" (String.concat ", " grants) in
    List.iter
      (fun c ->
         if not (March_caps.Cap_lattice.is_authority c) then ()  (* FFI root; not this lattice *)
         else if covered c then ()
         (* R1 stage D moved this behind [covered], matching
            [check_fn_grants].  While `main` could hold exactly ONE
            capability, refusing `IO.Foreign` under anything but `Cap(IO)` was
            right: certifying a console bound over an extern block would be a
            lie, and there was no way to say "console AND foreign".  Now that
            the grant is a SET, a `Cap(IO.Foreign)` parameter IS an explicit
            grant of the unbounded thing, written by someone who knows what
            they authorized.  So the refusal applies only where the grant does
            not cover it — where it would otherwise be an ordinary violation,
            and this is the more informative message to give. *)
         else if cap_subsumes "IO.Foreign" c then
           Err.error ~code:Err.Code.cap_grant_exceeded env.errors ~span
             (Printf.sprintf
                "`main` is granted %s, but the program reaches `%s` — \
                 linked C code, whose behavior the capability lattice cannot \
                 bound. A narrow grant cannot be certified over an `extern` \
                 block.\n\
                 help: request `IO`, or add `IO.Foreign` to `main`'s request \
                 to accept that bound explicitly, or remove the extern \
                 dependency from everything `main` reaches."
                show_grant c)
         else
           (* Suggest the PRECISE least-privilege fix — add a parameter for
              exactly the reached capability — before the broad `Cap(IO)`
              escape hatch.  The whole system promotes least privilege, so the
              help must not steer the user to the widest grant.  Parameter name
              mirrors the no-grant path's `_cap_<leaf>` spelling (a fixed
              prefix, never a bare leaf like `spawn`, which is a reserved
              keyword and would not parse). *)
           let chain = cap_reach_chain env ~from:"main" ~cap:c in
           (* §X7: with a trace, the error points at the use and labels each
              call on the way and `main`'s grant; without one (a hop through
              a function value, or a use in another file), it stays on
              `main` with the prose chain. *)
           let trace =
             match chain with
             | Some (_ :: _ as ch) ->
               cap_chain_trace decls ~file:span.Ast.file ~from:"main" ~chain:ch ~cap:c
             | _ -> None in
           let primary, labels =
             match trace with
             | Some (use_sp, hop_labels) ->
               use_sp,
               hop_labels
               @ [ { Err.lbl_span = span;
                     lbl_message = Printf.sprintf "`main` is granted only %s here" show_grant } ]
             | None -> span, [] in
           let grant_label =
             { Err.lbl_span = params_span;
               lbl_message = Printf.sprintf "`main` is granted only %s here" show_grant } in
           (* The edit that grants it: [c] added to `main`'s request
              (ocap phase 7b: a `needs` clause, never a `Cap` parameter). *)
           let param_fix = main_request_fix decls c in
           (* §X3: the same missing authority already reported — a use in a
              module missing `needs c` — takes this as a label, a sentence
              and a hunk, instead of a second error. *)
           match
             cap_diag_find env.errors (fun d ->
                 is_use_needs_diag d && List.mem c (cap_code_caps d.Err.code))
           with
           | Some d when param_fix <> None ->
             let head, rest = split_headline d.Err.message in
             let hops = match trace with
               | Some (use_sp, hop_labels) when use_sp = d.Err.span -> hop_labels
               | _ -> [] in
             cap_diag_replace env.errors d
               { d with
                 Err.message =
                   Printf.sprintf "%s, and `main` is granted only %s.%s\n\
                                   and add `%s` to `main`'s request."
                     head show_grant rest c;
                 labels = d.Err.labels @ hops @ [ grant_label ];
                 fix = Err.merge_fixes [ d.Err.fix; Err.fix_opt param_fix ] }
           | _ ->
           Err.report env.errors
             { Err.severity = Err.Error; span = primary; labels; notes = [];
               code = Err.Code.cap_grant_exceeded; fix = Err.fix_opt param_fix;
               message =
             Printf.sprintf
                "`main` is granted %s, but the program reaches `%s`%s. \
                 The grant is a ceiling on the WHOLE program — declaring \
                 `needs %s` does not raise it.\n\
                 help: add `%s` to `main`'s request (its `needs` clause, or the \
                 module's `needs` line when `main` has no clause)%s, or remove the use."
                show_grant c
                (* Renders exactly like the sibling missing-`needs`
                   diagnostic's [Cap_infer.chain_note]
                   (lib/refinecheck/cap_infer.ml) through the shared
                   [render_cap_chain] above: the FULL chain (no elision —
                   neither diagnostic elides today), `main` included as the
                   first frame, joined with `→`. Both read as a matched
                   pair, so they must render the same way. *)
                (match trace, chain with
                 | Some _, _ -> " here"
                 | None, Some (_ :: _ as chain) ->
                   Printf.sprintf " (reached from `main`: %s)"
                     (render_cap_chain ("main" :: chain))
                 | _ -> "")
                c c
                (* Widening to the IO root covers only a kind under IO. *)
                (if March_caps.Cap_lattice.cap_subsumes "IO" c
                 then ", or request all of `IO`" else "") })
      (List.sort_uniq String.compare closure)

(* ── Per-role grants: the same walk from more roots (distributed-deploys
   plan, section 2 and II.2; build step 4) ─────────────────────────────────

   `role R needs IO.X` (`env.role_grants`) bounds the role's CODE the way
   `main`'s parameters bound the program: every capability the role's body
   reaches must sit under the grant.  Two lines of defence, of which this is
   the second:

   1. The TYPE.  The generator makes the grant the body's own signature
      (D34): a granted body takes `Cap(IO.X)`, not `Cap(IO)`, and `Cap` is an
      ordinary type constructor, so handing that value to anything typed
      `Cap(IO)` is a type error before this check runs.  G2 measured this
      (specs/progress/2026-09-22-cap-narrowed-signature-grant-test.md):
      amplifying a narrowed capability is refused by the checker, and the
      plan's assumption that `Cap` types unify across the lattice is wrong.
   2. The WALK, here.  A body that never touches its `Cap` parameter can
      still reach `file_write` ambiently through any helper, because
      builtins take no capability value; the reach of the body's code is
      what this bounds.

   Roots (II.2, "find the roots"): every call to a runner front of a role
   with a grant -- `<P>_Run.run_R`, `cluster_R`, `offer_R`, `initiate_R`
   (the `body` argument), `host_R`, `host_R_or`, `offer_hosted_R`,
   `cluster_hosted_R` (the `start`, `deliver` and `cancel` callbacks, and the
   actor behind `host` when it is `spawn(A)` or a variable bound to one in
   the same function).  The root is the VALUE that flows into the callback
   parameter, resolved through the calling function's bindings
   ([resolve_root_value]): a lambda literal; a `let`-bound name's right-hand
   side, repeatedly; a parameter, through every call of the function in its
   module; an alias of a named function; a value built by a call, charged
   the callee and its arguments.  Each root gets a SYNTHETIC row key whose
   own caps are the builtins its body calls and whose refs are its free
   variables, with the locals among them expanded against the scope at the
   lambda's definition (a captured local closure gets its own synthetic row
   and is charged: a captured function is part of the body's code), solved
   by the same [Cap_rows.solve] over a copy of the tables; a named function
   passed as the body is one free variable, so its whole row flows in.  A
   value with no static origin (a record field, a match binder, a message)
   is REPORTED as unverifiable (a warning at the call), not passed: under
   D14 a received closure is its creator's authority.  The key
   carries the calling function's module prefix so the solver's
   owner-prefix-first resolution reads bare references the way the
   calling code did, and it uses characters no identifier can
   (`role@Stream_Run/run_Cons:12:5`) so it cannot shadow a real function.

   Charged the way `main` charges: spawned actors through their name node
   (so a hosted actor's handlers count), non-IO roots skipped, `unknown`
   ignored (the program is closed; see [check_main_grant]).  Delegation
   (D1/D14) is not a violation: messaging a pid the body was handed, or
   calling a closure it received, is charged to whoever created it.  That is
   what the effective-authority REPORT (`--dump-role-authority`) exists to
   show, and it is a report, not a check.

   Not run by the REPL path, like [check_main_grant]. *)

let dump_role_authority : bool ref = ref false

(* `main`'s declared grant (its request, decision 3), as [check_main_grant]
   reads it: [Some (caps, span)] when there is a `main`, its caps possibly
   empty. *)
let main_grant_of_decls (decls : Ast.decl list) : (string list * Ast.span) option =
  List.find_map
    (function
      | Ast.DFn (def, _) when def.Ast.fn_name.txt = "main" -> (
        match def.Ast.fn_clauses with
        | clause :: _ -> Some (main_request_caps decls def, clause.Ast.fc_params_span)
        | [] -> None)
      | _ -> None)
    decls

(* Visit every sub-expression.  Exhaustive on purpose (no wildcard): a new
   expression form must be placed here, not silently skipped. *)
let rec iter_expr (f : Ast.expr -> unit) (e : Ast.expr) : unit =
  f e;
  let go = iter_expr f in
  match e with
  | Ast.ELit _ | Ast.EVar _ | Ast.EHole _ | Ast.EResultRef _ | Ast.EDbg (None, _) -> ()
  | Ast.EDbg (Some inner, _) -> go inner
  | Ast.EApp (h, args, _) -> go h; List.iter go args
  | Ast.EPipe (l, r, _) -> go l; go r
  | Ast.ECon (_, args, _) | Ast.EAtom (_, args, _) | Ast.ETuple (args, _) -> List.iter go args
  | Ast.ELam (_, body, _) -> go body
  | Ast.EBlock (es, _) -> List.iter go es
  | Ast.ELet (b, _) -> go b.Ast.bind_expr
  | Ast.EMatch (scrut, branches, _) ->
    go scrut;
    List.iter (fun (br : Ast.branch) -> Option.iter go br.Ast.branch_guard; go br.Ast.branch_body) branches
  | Ast.ERecord (fields, _) -> List.iter (fun (_, ex) -> go ex) fields
  | Ast.ERecordUpdate (base, fields, _) -> go base; List.iter (fun (_, ex) -> go ex) fields
  | Ast.EField (ex, _, _) -> go ex
  | Ast.EIf (c, t, e, _) -> go c; go t; go e
  | Ast.ERestrict (es, b, _) -> List.iter go es; go b
  | Ast.EMock (es, h, b, _) -> List.iter go (es @ [ h ]); go b
  | Ast.ECond (arms, _) -> List.iter (fun (c, b) -> go c; go b) arms
  | Ast.EAnnot (ex, _, _) | Ast.ESpawn (ex, _) | Ast.EAssert (ex, _) | Ast.ESigil (_, ex, _) | Ast.ERefineMsg (ex, _, _) -> go ex
  | Ast.EProof (pr, _) -> List.iter go (Ast.proof_children pr)
  | Ast.ESend (a, b, _) -> go a; go b
  | Ast.ELetFn (_, _, _, body, _) -> go body
  | Ast.ELetQ (_, r, k, _) | Ast.ELetStar (_, r, k, _) -> go r; go k

(* ── Dependency grants: the static check (ocap phase 6, decision 10) ───────

   A grant limits every function of a dependency's package to the kinds it
   names.  One bound point per granted package, keyed [<pkg>$grant] with
   origin [Dep_grant], is judged as a literal `restrict` is: its reach is
   every package function referenced from code outside the package (a call,
   a value use, a dispatch-node edge into one of its impls), plus the
   package's module-level bindings, and every IO capability that reach needs
   must be covered by one of the grant's kinds.  A callback the outside code
   passes in is charged to that code (it is its lambda), never to the
   package.  An [extern] already counts as [IO.Foreign].

   Reported as [dep_grant_exceeded], once per (package, capability), at the
   first outside use in source order (the entry file first), naming the
   package, the grant, the function that needs the capability and the chain
   from the outside caller; the note gives the forge.toml line.  Under a
   scoped grant the reached code's literal targets are judged as well
   ([Scoped_literal_check], [dep_grant_scope]).  The grant entries themselves
   are validated here too ([dep_grant_invalid], at the manifest line).  And
   [March_caps.Dep_grants.proven] gets every package function whose row is
   within the grant and reaches no untraceable call (decision 7).

   Without a grants file this returns at once. *)

(* `march caps --reach` counts what the project's tests make a package do; the
   check itself does not see test bodies, which have no key of their own
   (specs/todos/2026-12-27-dep-grant-check-skips-test-bodies.md).  Each test,
   `setup` and `setup_all` of the project's own files becomes a key of its
   module, with no capability row: only its references are read. *)
let add_test_keys (env : env) (decls : Ast.decl list) : unit =
  let add prefix label (sp : Ast.span) e =
    if March_caps.Dep_grants.package_of_file sp.Ast.file = None
       && not (Typecheck_builtins.span_is_stdlib sp) then begin
      let key =
        Printf.sprintf "%s%s (line %d)" (if prefix = "" then "" else prefix ^ ".") label
          sp.Ast.start_line in
      Hashtbl.replace env.fn_scopes key prefix;
      Hashtbl.replace env.fn_refs key
        (List.sort_uniq compare (free_vars_expr [] e @ March_ast.Calls.spawned_actor_names [] e));
      Hashtbl.replace env.fn_row_bodies key [ ([], e) ]
    end
  in
  let rec go prefix = function
    | Ast.DMod (n, _, inner, _) ->
      List.iter (go (if prefix = "" then n.Ast.txt else prefix ^ "." ^ n.Ast.txt)) inner
    | Ast.DDescribe (_, inner, _) -> List.iter (go prefix) inner
    | Ast.DTest (t, sp) -> add prefix (Printf.sprintf "test %S" t.Ast.test_name) sp t.Ast.test_body
    | Ast.DSetup (e, sp) -> add prefix "setup" sp e
    | Ast.DSetupAll (e, sp) -> add prefix "setup_all" sp e
    | _ -> ()
  in
  List.iter (go "") decls

let check_dep_grants ~(rows : (string, March_caps.Cap_rows.row) Hashtbl.t)
    ~(entry_mod : Ast.name) (env : env) : unit =
  let module G = March_caps.Dep_grants in
  match G.active (), G.edges () with
  | [], [] -> ()
  | grants, edge_list ->
    let entry_file = entry_mod.Ast.span.Ast.file in
    let at (g : G.grant) = Printf.sprintf "%s:%d" g.G.g_manifest g.G.g_line in
    (* The manifest line when the manifest can be shown, else the entry
       module (as the resolver's own grant errors do); the note names the
       manifest position either way. *)
    let manifest_span (g : G.grant) =
      if Sys.file_exists g.G.g_manifest then
        { Ast.file = g.G.g_manifest; start_line = g.G.g_line; start_col = 0;
          end_line = g.G.g_line; end_col = 0 }
      else entry_mod.Ast.span
    in
    let report ~code ~span ~notes msg =
      Err.report env.errors
        { Err.severity = Err.Error; span; message = msg; labels = []; notes; code; fix = None }
    in
    (* ── The entries ── *)
    let kinds = Hashtbl.create 4 in
    List.iter (fun (g : G.grant) ->
        let span = manifest_span g in
        let invalid why =
          report ~code:Err.Code.dep_grant_invalid ~span
            ~notes:[ "granted at " ^ at g;
                     "hint: write the grant as you would write the package's `needs` \
                      clause; `grant = []` grants nothing" ]
            (Printf.sprintf "The grant to `%s` (`%s`) is not valid: %s." g.G.g_pkg g.G.g_text why)
        in
        (match G.root_problem g with Some why -> invalid why | None -> ());
        let ks =
          List.filter_map (fun (p, _) ->
              let c = cap_path_of_names p in
              match March_caps.Cap_lattice.suggest_cap c with
              | Some known ->
                invalid (Printf.sprintf "`%s` is not a known capability (did you mean `%s`?)" c known);
                None
              | None -> Some c)
            g.G.g_entries
        in
        let ctx = Err.create () in
        validate_cap_scopes ctx ~sp:span g.G.g_entries;
        List.iter (fun (d : Err.diagnostic) ->
            let first = List.hd (String.split_on_char '\n' d.Err.message) in
            let first =
              let n = String.length first in
              if n > 0 && first.[n - 1] = '.' then String.sub first 0 (n - 1) else first
            in
            (* "The scope ..." reads on after "is not valid: ". *)
            invalid (String.uncapitalize_ascii first))
          (Err.sorted ctx);
        Hashtbl.replace kinds g.G.g_pkg (List.sort_uniq String.compare ks))
      grants;
    (* ── Files on both sides of a granted root ([G.package_of_file] decides
       membership by the spelled location and the real path; a symlink
       under a root that leads out of it, or into it, is refused rather than
       letting the package's code run ungranted). *)
    List.iter (fun (c : G.conflict) ->
        let describe = function
          | Some (g : G.grant) -> Printf.sprintf "in package `%s`" g.G.g_pkg
          | None -> "outside every granted package"
        in
        let g, msg =
          match c.G.c_logical, c.G.c_resolved with
          | Some g, other ->
            ( g,
              Printf.sprintf
                "`%s` lies under the granted root of package `%s` but resolves to `%s`, %s."
                c.G.c_file g.G.g_pkg c.G.c_real
                (match other with None -> "outside it" | o -> describe o) )
          | None, Some g ->
            ( g,
              Printf.sprintf
                "`%s` resolves to `%s`, under the granted root of package `%s`, but is \
                 loaded from outside it."
                c.G.c_file c.G.c_real g.G.g_pkg )
          | None, None -> assert false
        in
        report ~code:Err.Code.dep_grant_invalid ~span:(manifest_span g)
          ~notes:[ "granted at " ^ at g;
                   "hint: a granted package's files must lie under its library root, \
                    not be symlinks to code elsewhere" ]
          msg)
      (G.conflicts ());
    (* ── Which keys are whose ── *)
    let pkg_of_key (k : string) : string option =
      let pre = March_caps.Cap_rows.ref_prefix ~scopes:env.fn_scopes k in
      let rec up p =
        if p = "" then None
        else
          match Hashtbl.find_opt env.grant_module_pkgs p with
          | Some pkg -> Some pkg
          | None -> (
            match String.rindex_opt p '.' with
            | Some i -> up (String.sub p 0 i)
            | None -> None)
      in
      up (if pre = "" then "" else String.sub pre 0 (String.length pre - 1))
    in
    (* An impl method's code belongs to the package of the file it is
       written in, as [Dep_grants.impl_method_file] decides it for the
       lowering and the interpreter: an interface default body that an impl
       outside the package inherits (keyed under the impl's module, with the
       interface's body) is the interface's package's code. *)
    let prefix_pkg_of_key = pkg_of_key in
    let body_pkg k =
      if not (String.contains k '$') then None
      else
        match Hashtbl.find_opt env.fn_row_bodies k with
        | None | Some [] -> None
        | Some bodies -> (
          match
            List.sort_uniq String.compare
              (List.map (fun (_, e) -> (span_of_expr e).Ast.file) bodies)
          with
          | [ f ] when f <> "" && f <> Ast.dummy_span.Ast.file ->
            Option.map (fun (g : G.grant) -> g.G.g_pkg) (G.package_of_file f)
          | _ -> None)
    in
    let pkg_of_key k =
      match body_pkg k with Some p -> Some p | None -> prefix_pkg_of_key k
    in
    (* An impl method keyed outside the package whose code it is: an
       inherited interface default. *)
    let inherited_default k =
      match body_pkg k with Some p -> prefix_pkg_of_key k <> Some p | None -> false
    in
    (* A reference as the owner's module spells it: the owner's prefix and
       the raw name first ([Cap_rows.resolve_ref], as the rows resolve it),
       then through the `import`s and `alias`es of the owner's module and its
       enclosing modules (`import Shout` then `log(..)`; `alias Shout, as: S`
       then `S.log(..)`; `use A.B` then `B.f(..)`), the candidates Check 4
       tries for an import. *)
    let resolve owner w =
      March_caps.Cap_rows.resolve_ref ~scopes:env.fn_scopes ~mods:env.module_scopes rows owner w
    in
    let refs_of k = Option.value ~default:[] (Hashtbl.find_opt env.fn_refs k) in
    let bodies_of k = Option.value ~default:[] (Hashtbl.find_opt env.fn_row_bodies k) in
    (* A key as a reader knows it: the entry module's functions are keyed
       bare (it is unwrapped), so they get its name back. *)
    (* A body-less node whose every edge leads into one package (an actor's
       bare-name node, whose edges are its handlers) is that package's, not
       code outside it: a spawn of the actor by its bare name is the use. *)
    let node_pkg : (string, string) Hashtbl.t = Hashtbl.create 8 in
    List.iter (fun k ->
        if pkg_of_key k = None && not (Hashtbl.mem env.fn_row_bodies k) then
          match List.filter_map (resolve k) (refs_of k) with
          | [] -> ()
          | t :: ts -> (
            match pkg_of_key t with
            | Some p when List.for_all (fun t' -> pkg_of_key t' = Some p) ts ->
              Hashtbl.replace node_pkg k p
            | _ -> ()))
      (Hashtbl.fold (fun k _ acc -> k :: acc) env.fn_refs []);
    let pkg_of_key k =
      match Hashtbl.find_opt node_pkg k with Some p -> Some p | None -> pkg_of_key k
    in
    let shown_plain k =
      if String.contains k '.' || Hashtbl.mem env.stdlib_fns k
         || Hashtbl.mem node_pkg k then k
      else entry_mod.Ast.txt ^ "." ^ k
    in
    (* An impl method or interface default body is keyed by its mangled name
       ([<Mod>.<Iface>$<Ty>.<m>]); a reader knows it as [check_fn_bounds]
       words it.  [Some (m, Some (iface, ty))] for an impl, [Some (m, None)]
       with the interface for a default body. *)
    let impl_of k : (string * string * string option) option =
      match String.index_opt k '$' with
      | None -> None
      | Some d -> (
        match String.index_from_opt k d '.' with
        | None -> None (* an arity-mangled [f$1] *)
        | Some dot ->
          let before = String.sub k 0 d in
          let iface = match String.rindex_opt before '.' with
            | Some i -> String.sub before (i + 1) (String.length before - i - 1) | None -> before in
          let ty = String.sub k (d + 1) (dot - d - 1) in
          let m = String.sub k (dot + 1) (String.length k - dot - 1) in
          if String.contains m '.' then None
          else Some (m, iface, if ty = "default" then None else Some ty))
    in
    (* In a chain (inside one pair of backticks). *)
    let shown k =
      match impl_of k with
      | Some (m, iface, Some ty) when inherited_default k ->
        Printf.sprintf "the default %s of interface %s in impl %s(%s)" m iface iface ty
      | Some (m, iface, Some ty) -> Printf.sprintf "%s in impl %s(%s)" m iface ty
      | Some (m, iface, None) -> Printf.sprintf "the default %s of interface %s" m iface
      | None -> shown_plain k
    in
    (* As the subject of a sentence, with its own backticks. *)
    let subject k =
      match impl_of k with
      | Some (m, iface, Some ty) when inherited_default k ->
        Printf.sprintf "the default `%s` of interface `%s`, inherited by `impl %s(%s)`,"
          m iface iface ty
      | Some (m, iface, Some ty) -> Printf.sprintf "`%s` in `impl %s(%s)`" m iface ty
      | Some (m, iface, None) -> Printf.sprintf "the default `%s` of interface `%s`" m iface
      | None -> Printf.sprintf "`%s`" (shown_plain k)
    in
    (* Where [owner]'s body uses the name [w]: its first call, else its first
       value use (a spawn is a value use of the actor's name). *)
    let use_span owner w : (Ast.span * ref_use) option =
      let bodies = bodies_of owner in
      match
        List.find_map (fun (_, e) ->
            List.find_map (fun (n, nsp, _) -> if n = w then Some nsp else None)
              (List.rev (March_ast.Calls.calls_in_expr [] e)))
          bodies
      with
      | Some sp -> Some (sp, Ref_call)
      | None ->
        let found = ref None in
        List.iter (fun (_, e) ->
            iter_expr (fun (x : Ast.expr) ->
                if !found = None then
                  match x with
                  | Ast.EVar n when n.Ast.txt = w -> found := Some (n.Ast.span, Ref_value)
                  | Ast.EField (Ast.EVar m, f, _) | Ast.EField (Ast.ECon (m, [], _), f, _)
                    when m.Ast.txt ^ "." ^ f.Ast.txt = w -> found := Some (f.Ast.span, Ref_value)
                  | Ast.ECon (n, _, _) when n.Ast.txt = w -> found := Some (n.Ast.span, Ref_spawn)
                  | _ -> ())
              e)
          bodies;
        !found
    in
    (* A key's own site, for a use with no source of its own (a dispatch
       node's edge). *)
    let site_of k =
      match Hashtbl.find_opt env.fn_bound_points k with
      | Some fb when fb.fb_site <> Ast.dummy_span -> Some fb.fb_site
      | _ -> (
        match bodies_of k with
        | (_, e) :: _ -> Some (span_of_expr e)
        | [] -> None)
    in
    (* ── Each grant's reach: outside references into the package ── *)
    let owner_of (g : G.grant) =
      let key = g.G.g_pkg ^ "$grant" in
      match Hashtbl.find_opt env.grant_owners key with
      | Some go -> go
      | None ->
        let go = { go_pkg = g.G.g_pkg; go_refs = []; go_ops = [] } in
        Hashtbl.replace env.grant_owners key go;
        go
    in
    List.iter (fun (g : G.grant) ->
        let go = owner_of g in
        go.go_refs <- [];
        Hashtbl.replace env.fn_bound_points (g.G.g_pkg ^ "$grant")
          { fb_caps = Option.value ~default:[] (Hashtbl.find_opt kinds g.G.g_pkg);
            fb_span = manifest_span g; fb_site = manifest_span g;
            fb_origin = Dep_grant { pkg = g.G.g_pkg; manifest = at g; text = g.G.g_text } })
      grants;
    let owners = List.map (fun g -> (g.G.g_pkg, owner_of g)) grants in
    let outside_keys =
      List.sort compare (Hashtbl.fold (fun k _ acc -> k :: acc) env.fn_refs [])
    in
    (* A package's dispatch nodes (an interface method's name in the module
       that holds the impls: no body, every edge into an impl), by method
       name.  The node is no use by itself.  A call of the method from
       outside the package is a use of ONE impl: the one for the type of the
       interface's type variable, as the type checker solved it.  When that
       type is not known here (generic code) every impl counts.  An outside
       call of a same-named method of another interface, or on another type,
       costs the package nothing. *)
    let dispatch_nodes : (string, string * string) Hashtbl.t = Hashtbl.create 8 in
    let dispatch_keys : (string, unit) Hashtbl.t = Hashtbl.create 8 in
    List.iter (fun k ->
        match pkg_of_key k with
        | Some p when not (Hashtbl.mem env.fn_row_bodies k) ->
          let targets = List.filter_map (resolve k) (refs_of k) in
          if targets <> [] && List.for_all (fun t -> impl_of t <> None) targets then begin
            let leaf = match String.rindex_opt k '.' with
              | Some i -> String.sub k (i + 1) (String.length k - i - 1) | None -> k in
            Hashtbl.add dispatch_nodes leaf (k, p);
            Hashtbl.replace dispatch_keys k ()
          end
        | _ -> ())
      outside_keys;
    (* What the outside code wrote for a root, for the hint. *)
    let written : (string * Ast.span, string) Hashtbl.t = Hashtbl.create 8 in
    (* The roots counted only because the use's type is not known. *)
    let unknown_dispatch : (string * Ast.span, unit) Hashtbl.t = Hashtbl.create 8 in
    let short c = match String.rindex_opt c '.' with
      | Some i -> String.sub c (i + 1) (String.length c - i - 1) | None -> c in
    (* Each use of [w] in [owner]'s bodies, called or used as a value: the
       name's span. *)
    let uses_of owner w : Ast.span list =
      let out = ref [] in
      List.iter (fun (_, e) ->
          iter_expr (fun (x : Ast.expr) ->
              match x with
              | Ast.EVar n when n.Ast.txt = w -> out := n.Ast.span :: !out
              | Ast.EField (Ast.EVar m, fn, _) | Ast.EField (Ast.ECon (m, [], _), fn, _)
                when m.Ast.txt ^ "." ^ fn.Ast.txt = w -> out := fn.Ast.span :: !out
              | _ -> ())
            e)
        (bodies_of owner);
      List.sort_uniq compare !out
    in
    (* The type a use of interface [iface]'s method dispatches on: the
       solved type of the interface's type variable in the instantiation the
       type checker recorded at the use, whatever parameter it sits in, and
       for a value use too.  [`Other] when the use instantiated another
       interface's method of the same name (the app's own [Speak.announce]);
       [`Any heads] when it instantiated no interface at all; [`Unknown] when
       the type is not a constructor (generic code) or nothing was recorded. *)
    let dispatch_head (sp : Ast.span) (iface : string) =
      match Hashtbl.find_opt env.inst_witnesses sp with
      | None -> `Unknown
      | Some (ids, tys) -> (
        match Hashtbl.find_opt env.scheme_witnesses ids with
        | None -> `Unknown
        | Some (cs, _) ->
          let var_id =
            List.find_map (function
                | CInterface (n, t) when short n = iface -> (
                  match repr t with
                  | TVar { contents = Unbound (id, _) } -> Some (Some id)
                  | _ -> Some None)
                | _ -> None)
              cs
          in
          let rec strip t = match repr t with TLin (_, t) -> strip t | t -> t in
          (* An impl is for a type with a name, so a function or tuple type
             is no impl's; a type variable may be any of them. *)
          let heads () =
            let ts = List.map strip tys in
            if List.exists (function TVar _ -> true | _ -> false) ts then `Unknown
            else `Any (List.filter_map (function TCon (c, _) -> Some c | _ -> None) ts)
          in
          match var_id with
          | None when List.exists (function CInterface _ -> true | _ -> false) cs -> `Other
          (* No interface at all: the type checker typed the name as
             something else (a builtin of the same name), which the run
             time may still dispatch to the interface.  Any of the
             instantiation's types may be the dispatch type. *)
          | None -> heads ()
          | Some None -> `Unknown
          | Some (Some id) ->
            let rec index i = function
              | [] -> None
              | x :: rest -> if x = id then Some i else index (i + 1) rest
            in
            match Option.bind (index 0 ids) (List.nth_opt tys) with
            | None -> `Unknown
            | Some t ->
              match strip t with
              | TCon (c, _) -> `Known c
              | _ -> `Unknown)
    in
    (* Whether impl [t] (for short type name [ty]) is the impl for the
       solved type [c].  A type the impl's own module declares is matched by
       its full path, so an outside type of the same short name is told
       apart; an impl for a type declared elsewhere is matched by short name
       (it may be the one, so it is counted: sound). *)
    let impl_is_for (t : string) (ty : string) (c : string) =
      let m = match String.index_opt t '$' with
        | Some d -> (
          let before = String.sub t 0 d in
          match String.rindex_opt before '.' with Some i -> String.sub before 0 i | None -> "")
        | None -> "" in
      if m <> "" && String.contains c '.' && StrMap.mem (m ^ "." ^ ty) env.types
      then c = m ^ "." ^ ty
      else short c = ty
    in
    List.iter (fun k ->
        let pk = pkg_of_key k in
        let push p r sp use w =
          match List.assoc_opt p owners with
          | None -> ()
          | Some go ->
            Hashtbl.replace written (r, sp) w;
            go.go_refs <- (r, sp, k, use) :: go.go_refs
        in
        let add p r w =
          let sp, use =
            match use_span k w with
            | Some x -> x
            | None -> (Option.value ~default:Ast.dummy_span (site_of r), Ref_value)
          in
          push p r sp use w
        in
        List.iter (fun w ->
            let resolved = resolve k w in
            (* The dispatch nodes this name may call: the one it resolves to,
               or, for a bare name that resolves to nothing here, every
               package's node of that method name. *)
            let nodes =
              match resolved with
              | Some r when Hashtbl.mem dispatch_keys r ->
                List.filter (fun (d, _) -> d = r) (Hashtbl.find_all dispatch_nodes (short r))
              (* Only a name that resolves to nothing here: one that names
                 the outside code's own function or method (its own
                 dispatch node) calls that, whatever the argument type. *)
              | None when not (String.contains w '.') ->
                Hashtbl.find_all dispatch_nodes w
              | _ -> []
            in
            (match resolved with
             | Some r when not (Hashtbl.mem dispatch_keys r) -> (
               match pkg_of_key r with
               | Some p when pk <> Some p -> add p r w
               | _ -> ())
             | _ -> ());
            let nodes = List.filter (fun (_, p) -> pk <> Some p) nodes in
            (* Each use reaches the impl for its dispatch type.  When that
               type is not known (generic code), every package impl of the
               method counts.  That is sound, and it refuses a generic
               function only ever called on other types, which would have run:
               the hint says to annotate it. *)
            if nodes <> [] then
              List.iter (fun sp ->
                  List.iter (fun (d, p) ->
                      List.iter (fun t ->
                          match impl_of t with
                          | Some (_, iface, Some ty) -> (
                            match dispatch_head sp iface with
                            | `Other -> ()
                            | `Unknown ->
                              Hashtbl.replace unknown_dispatch (t, sp) ();
                              push p t sp Ref_call w
                            | `Known c -> if impl_is_for t ty c then push p t sp Ref_call w
                            | `Any cs ->
                              if List.exists (impl_is_for t ty) cs then push p t sp Ref_call w)
                          | _ -> ())
                        (List.filter_map (resolve d) (refs_of d)))
                    nodes)
                (uses_of k w))
          (refs_of k))
      outside_keys;
    let seed_unknown =
      let memo = Hashtbl.create 64 in
      fun k ->
        match Hashtbl.find_opt memo k with
        | Some b -> b
        | None ->
          let b =
            match Hashtbl.find_opt env.fn_row_bodies k with
            | Some bodies -> (March_caps.Cap_rows.seed_of_bodies bodies).March_caps.Cap_rows.sd_unknown
            | None -> false
          in
          Hashtbl.replace memo k b;
          b
    in
    (* A key's whole reach, resolved as [resolve] resolves (imports and
       aliases too), not as the shared rows do: the rows miss a call a
       package makes through its own `import` (`import Shout` then
       `log(..)`), and a package function proven on a truncated row would
       lose its run-time frame (decision 7).  Non-stdlib keys are walked; a
       stdlib key contributes its solved row (the stdlib calls into no
       package).  A reference that resolves to nothing and is no builtin is
       an unknown target: such a function is never proven.  Returns each
       reached capability with the path to the key that holds it (the
       start excluded), and, when the reach is unknown, the path to the first
       place that makes it so. *)
    let builtin_names = Hashtbl.create 512 in
    List.iter (fun (n, _) -> Hashtbl.replace builtin_names n ())
      (Typecheck_builtins.builtin_bindings @ Typecheck_builtins.builtin_interface_bindings
       @ Typecheck_builtins.unshadowable_builtin_bindings);
    let stdlib_unknown =
      let memo = Hashtbl.create 64 in
      fun q ->
        match Hashtbl.find_opt memo q with
        | Some b -> b
        | None ->
          let b =
            March_caps.Cap_rows.reaches_unknown ~scopes:env.fn_scopes ~mods:env.module_scopes ~known:rows
              ~refs:env.fn_refs ~seed_unknown q
          in
          Hashtbl.replace memo q b;
          b
    in
    (* A package's own call (or value use) of `Authority.check` asks about
       a kind its row cannot name (the kind is a run-time String, and the
       function has no capability row of its own), so a function reaching
       one is not proven by kind: natively its grant frame must stay, or
       the check would see the caller's whole authority (the interpreter
       always frames). The stdlib's own checks are behind rows.
       The match is on this exact resolved name, which is complete because
       every route to a check from package code goes through it: a direct
       call, a value use (`let f = Authority.check`), a lambda; `import` /
       `alias` of Authority do not resolve, and the raw builtins
       (`cap_check_raw`, `cap_layers`) are stdlib-only.  A stdlib key only
       contributes its row, so this stays sound only while every stdlib
       call of `Authority.check` names a literal kind (its row then holds
       it): test_dep_grants "every stdlib Authority.check names a literal
       kind" guards that.  A stdlib function forwarding a caller's kind
       String would need adding here. *)
    let authority_check_key = "Authority.check" in
    let full_reach (start : string) : (string * string list) list * string list option =
      let caps = Hashtbl.create 8 in
      let order = ref [] in
      let note c path =
        if not (Hashtbl.mem caps c) then begin
          Hashtbl.replace caps c path;
          order := c :: !order
        end
      in
      let unknown = ref None in
      let lost path = if !unknown = None then unknown := Some path in
      let visited = Hashtbl.create 32 in
      let queue = Queue.create () in
      Queue.push (start, []) queue;
      while not (Queue.is_empty queue) do
        let v, path = Queue.pop queue in
        if not (Hashtbl.mem visited v) then begin
          Hashtbl.replace visited v ();
          List.iter (fun c -> note c path)
            (Option.value ~default:[] (Hashtbl.find_opt env.own_cap_closures v));
          if seed_unknown v then lost path;
          List.iter (fun w ->
              match resolve v w with
              | Some q when Hashtbl.mem env.stdlib_fns q ->
                (match Hashtbl.find_opt rows q with
                 | Some row ->
                   List.iter (fun c -> note c (path @ [ q ])) row.March_caps.Cap_rows.caps
                 | None -> ());
                if stdlib_unknown q || q = authority_check_key then lost (path @ [ q ])
              | Some q -> if not (Hashtbl.mem visited q) then Queue.push (q, path @ [ q ]) queue
              | None -> if not (Hashtbl.mem builtin_names w) then lost (path @ [ w ]))
            (refs_of v)
        end
      done;
      (List.rev_map (fun c -> (c, Hashtbl.find caps c)) !order, !unknown)
    in
    let full_reach =
      let memo = Hashtbl.create 32 in
      fun k ->
        match Hashtbl.find_opt memo k with
        | Some r -> r
        | None -> let r = full_reach k in Hashtbl.replace memo k r; r
    in
    (* ── Judge each grant ── *)
    let covered ks c = List.exists (fun b -> cap_subsumes b c) ks in
    let outside ks c = March_caps.Cap_lattice.is_authority c && not (covered ks c) in
    let source_order (a : Ast.span) (b : Ast.span) =
      compare
        (a.Ast.file <> entry_file, a.Ast.file, a.Ast.start_line, a.Ast.start_col)
        (b.Ast.file <> entry_file, b.Ast.file, b.Ast.start_line, b.Ast.start_col)
    in
    (* `march caps --reach`: say what the package needs instead of judging it.
       The same reach and the same package-wide rule for C code as below, so
       a grant naming exactly these kinds is one the check accepts. *)
    G.reached := [];
    let record_reach pkg ~roots ~chain_head =
      let caps = Hashtbl.create 8 and unknown = ref None in
      let note chain (c, path) =
        if March_caps.Cap_lattice.is_authority c && not (Hashtbl.mem caps c) then
          Hashtbl.replace caps c (render_cap_chain (chain @ List.map shown path)) in
      List.iter (fun (r, _, caller) ->
          let reached, lost = full_reach r in
          let head = chain_head r caller in
          List.iter (note head) reached;
          match lost with
          | Some path when !unknown = None ->
            unknown := Some (render_cap_chain (head @ List.map shown path))
          | _ -> ())
        roots;
      Hashtbl.fold (fun k _ acc -> if pkg_of_key k = Some pkg then k :: acc else acc) rows []
      |> List.sort String.compare
      |> List.iter (fun k ->
          List.iter (fun (c, path) ->
              if cap_subsumes "IO.Foreign" c then note [ shown k ] (c, path))
            (fst (full_reach k)));
      G.reached :=
        { G.r_pkg = pkg; r_used = roots <> []; r_unknown = !unknown;
          r_caps =
            List.sort compare (Hashtbl.fold (fun c chain acc -> (c, chain) :: acc) caps []) }
        :: !G.reached
    in
    List.iter (fun (g : G.grant) ->
        let pkg = g.G.g_pkg in
        let ks = Option.value ~default:[] (Hashtbl.find_opt kinds pkg) in
        let go = owner_of g in
        (* (package key, span, outside caller or None for a module-level
           binding), in source order. *)
        let roots =
          List.stable_sort (fun (_, a, _) (_, b, _) -> source_order a b)
            (List.map (fun (r, sp, caller, _) -> (r, sp, Some caller)) go.go_refs
             @ List.map (fun (q, sp) -> (q, sp, None)) go.go_ops)
        in
        let notes entry =
          [ "granted at " ^ at g;
            (match entry with
             | `Call (r, sp) ->
               let w =
                 match Hashtbl.find_opt written (r, sp) with Some w -> w | None -> shown r in
               if Hashtbl.mem unknown_dispatch (r, sp) then
                 Printf.sprintf
                   "hint: the type `%s` is called on is not known here, so every impl of \
                    `%s` counts; annotate it if it is never one of `%s`'s types, or widen \
                    the grant in forge.toml" w w pkg
               else
                 Printf.sprintf "hint: widen the grant in forge.toml, or stop calling `%s`" w
             | `Binding q ->
               Printf.sprintf
                 "hint: widen the grant in forge.toml; `%s` is a module-level binding of \
                  the package, evaluated whenever the program runs" (shown q)) ]
        in
        let entry_of r sp caller = match caller with Some _ -> `Call (r, sp) | None -> `Binding r in
        let chain_head r caller =
          match caller with Some c -> [ shown c; shown r ] | None -> [ shown r ]
        in
        if !G.reach_only then record_reach pkg ~roots ~chain_head
        else begin
        let seen = Hashtbl.create 4 in
        List.iter (fun (r, sp, caller) ->
              let reached, _ = full_reach r in
              List.iter (fun (c, path) ->
                  if outside ks c && not (Hashtbl.mem seen c) then begin
                    Hashtbl.replace seen c ();
                    let chain = chain_head r caller @ List.map shown path in
                    let holder =
                      subject (match List.rev path with h :: _ -> h | [] -> r) in
                    let span = if sp = Ast.dummy_span then manifest_span g else sp in
                    report ~code:Err.Code.dep_grant_exceeded ~span ~notes:(notes (entry_of r sp caller))
                      (Printf.sprintf "`%s` is granted `%s`, but %s needs `%s` (`%s`)."
                         pkg g.G.g_text holder c (render_cap_chain chain))
                  end)
                (List.sort (fun (a, _) (b, _) -> String.compare a b) reached))
          roots;
        (* C code, package-wide (final review C1): every function of the
           package that reaches an `extern` (its own, or another package's
           or the stdlib's) needs `IO.Foreign` in the grant whether or not
           the reach above sees it.  The reach counts every impl a use can
           dispatch to (specs/progress/2026-11-23-grant-dispatch-type-first-
           arg-only.md) but not C reached through another, ungranted
           package's code, and an extern refused at run time
           ([Authority.foreign_guard]) is a panic, not a value, so what the
           package itself can reach is settled here; the run-time guard is
           the backstop for C reached through other code (an ungranted
           package's impl) that no static route shows.  Once per (package,
           capability), unless the reach already reported it; at the
           reaching function, first in source order. *)
        let foreign_outside c = cap_subsumes "IO.Foreign" c && outside ks c in
        if not (List.exists (fun c -> foreign_outside c && Hashtbl.mem seen c)
                  [ "IO.Foreign"; "IO.Foreign.Blocking" ]) then begin
          let pkg_keys =
            Hashtbl.fold (fun k _ acc -> if pkg_of_key k = Some pkg then k :: acc else acc) rows []
            |> List.filter_map (fun k -> Option.map (fun sp -> (k, sp)) (site_of k))
            |> List.sort (fun (a, sa) (b, sb) ->
                match source_order sa sb with 0 -> String.compare a b | c -> c)
          in
          List.iter (fun (k, sp) ->
              let reached, _ = full_reach k in
              List.iter (fun (c, path) ->
                  if foreign_outside c && not (Hashtbl.mem seen c) then begin
                    Hashtbl.replace seen c ();
                    let holder = subject (match List.rev path with h :: _ -> h | [] -> k) in
                    report ~code:Err.Code.dep_grant_exceeded ~span:sp
                      ~notes:[ "granted at " ^ at g;
                               "hint: widen the grant in forge.toml to name `IO.Foreign`: an \
                                `extern` that a granted package can reach needs it even where \
                                the program does not call it" ]
                      (Printf.sprintf
                         "`%s` is granted `%s`, but %s needs `%s` (`%s`), and a granted \
                          package reaches C code only under a grant that names it."
                         pkg g.G.g_text holder c (render_cap_chain (shown k :: List.map shown path)))
                  end)
                (List.sort (fun (a, _) (b, _) -> String.compare a b) reached))
            pkg_keys
        end;
        (* Literal targets under a scoped grant (Q3): every non-stdlib
           function the reach gets to, scanned once, charged to the first
           root (in source order) that reaches it. *)
        if g.G.g_scoped then begin
          let entries =
            List.map (fun (p, sc) -> (cap_path_of_names p, sc)) g.G.g_entries
          in
          let scanned = Hashtbl.create 32 in
          let reported = Hashtbl.create 4 in
          List.iter (fun (r, sp, caller) ->
              (* Breadth first from [r], keeping each key's path. *)
              let queue = Queue.create () in
              Queue.push (r, []) queue;
              while not (Queue.is_empty queue) do
                let k, path = Queue.pop queue in
                if not (Hashtbl.mem scanned k) && not (Hashtbl.mem env.stdlib_fns k) then begin
                  Hashtbl.replace scanned k ();
                  let path = if k = r then [] else path @ [ k ] in
                  Scoped_literal_check.check ~url_arg:(Scoped_literal_check.url_arg env) ~entries
                    ~report:(fun (f : Scoped_literal_check.finding) ->
                        if not (Hashtbl.mem reported (f.fn, f.target)) then begin
                          Hashtbl.replace reported (f.fn, f.target) ();
                          let chain = chain_head r caller @ List.map shown path in
                          let span = if sp = Ast.dummy_span then manifest_span g else sp in
                          report ~code:Err.Code.dep_grant_scope ~span
                            ~notes:(notes (entry_of r sp caller))
                            (Printf.sprintf "`%s` is granted `%s`, but %s %s (`%s`)."
                               pkg g.G.g_text (subject f.fn) (Scoped_literal_check.describe f)
                               (render_cap_chain chain))
                        end)
                    [ (k, List.map snd (bodies_of k)) ];
                  List.iter (fun w ->
                      match resolve k w with
                      | Some q when not (Hashtbl.mem scanned q) -> Queue.push (q, path) queue
                      | _ -> ())
                    (refs_of k)
                end
              done)
            roots
        end
        end)
      grants;
    (* ── What the frame-drop rule may rely on (decision 7) ── *)
    Hashtbl.iter (fun k (row : March_caps.Cap_rows.row) ->
        match pkg_of_key k with
        | None -> ()
        | Some p ->
          let ks = Option.value ~default:[] (Hashtbl.find_opt kinds p) in
          let reached, unknown = full_reach k in
          if not (List.exists (outside ks) row.March_caps.Cap_rows.caps)
             && not (List.exists (fun (c, _) -> outside ks c) reached)
             && unknown = None
          then Hashtbl.replace G.proven k ())
      rows;
    (* ── Nested grants: one check per edge A -> B ──
       A grant written in package A's own forge.toml for its dependency B
       limits what A's calls into B (and B values taken in A) can reach.
       The same reach as above, from the references whose owner is A's
       code to keys that are B's; the app's own calls into B are no root. *)
    if edge_list <> [] then begin
      let edge_at (e : G.edge) = Printf.sprintf "%s:%d" e.G.e_manifest e.G.e_line in
      let edge_span (e : G.edge) =
        if Sys.file_exists e.G.e_manifest then
          { Ast.file = e.G.e_manifest; start_line = e.G.e_line; start_col = 0;
            end_line = e.G.e_line; end_col = 0 }
        else entry_mod.Ast.span
      in
      let granted_by (e : G.edge) =
        Printf.sprintf "granted at %s (`%s`'s forge.toml)" (edge_at e) e.G.e_granter
      in
      (* Files on both sides of a root a nested grant names. *)
      let grant_conflict_files = List.map (fun (c : G.conflict) -> c.G.c_file) (G.conflicts ()) in
      List.iter (fun (c : G.owner_conflict) ->
          let roots = List.filter_map Fun.id [ c.G.o_logical; c.G.o_resolved ] in
          if not (List.mem c.G.o_file grant_conflict_files) then
            match
              List.find_opt (fun (e : G.edge) ->
                  List.mem e.G.e_root roots || List.mem e.G.e_granter_root roots)
                edge_list
            with
            | None -> ()
            | Some e ->
              report ~code:Err.Code.dep_grant_invalid ~span:(edge_span e)
                ~notes:[ granted_by e;
                         "hint: a package's files must lie under its library root, not be \
                          symlinks to code elsewhere" ]
                (Printf.sprintf
                   "`%s` is loaded from one package's library root but resolves to `%s`, \
                    in another, so the nested grant to `%s` by `%s` cannot tell whose \
                    code it is."
                   c.G.o_file c.G.o_real e.G.e_pkg e.G.e_granter))
        (G.owner_conflicts ());
      (* Whose code a key is: the package root of its body's file (an impl
         method, an inherited default), else of its module. *)
      let root_of_prefix k =
        let pre = March_caps.Cap_rows.ref_prefix ~scopes:env.fn_scopes k in
        let rec up p =
          if p = "" then None
          else
            match Hashtbl.find_opt env.edge_module_roots p with
            | Some r -> Some r
            | None -> (
              match String.rindex_opt p '.' with
              | Some i -> up (String.sub p 0 i)
              | None -> None)
        in
        up (if pre = "" then "" else String.sub pre 0 (String.length pre - 1))
      in
      let body_root k =
        if not (String.contains k '$') then None
        else
          match
            List.sort_uniq String.compare
              (List.map (fun (_, e) -> (span_of_expr e).Ast.file) (bodies_of k))
          with
          | [ f ] when f <> "" && f <> Ast.dummy_span.Ast.file -> G.owner_of_file f
          | _ -> None
      in
      let root_of_key k =
        match body_root k with Some r -> Some r | None -> root_of_prefix k
      in
      (* A body-less node whose every edge leads into one package is that
         package's (as [node_pkg] above). *)
      let node_root : (string, string) Hashtbl.t = Hashtbl.create 8 in
      List.iter (fun k ->
          if root_of_key k = None && not (Hashtbl.mem env.fn_row_bodies k) then
            match List.filter_map (resolve k) (refs_of k) with
            | [] -> ()
            | t :: ts -> (
              match root_of_key t with
              | Some r when List.for_all (fun t' -> root_of_key t' = Some r) ts ->
                Hashtbl.replace node_root k r
              | _ -> ()))
        outside_keys;
      let root_of_key k =
        match Hashtbl.find_opt node_root k with Some r -> Some r | None -> root_of_key k
      in
      let edge_kinds =
        List.map (fun (e : G.edge) ->
            let ks =
              List.filter_map (fun (p, _) ->
                  let c = cap_path_of_names p in
                  match March_caps.Cap_lattice.suggest_cap c with
                  | Some known ->
                    report ~code:Err.Code.dep_grant_invalid ~span:(edge_span e)
                      ~notes:[ granted_by e ]
                      (Printf.sprintf
                         "The grant to `%s` by `%s` (`%s`) is not valid: `%s` is not a known \
                          capability (did you mean `%s`?)."
                         e.G.e_pkg e.G.e_granter e.G.e_text c known);
                    None
                  | None -> Some c)
                e.G.e_entries
            in
            (e.G.e_index, List.sort_uniq String.compare ks))
          edge_list
      in
      (* B's dispatch nodes, by method name (as [dispatch_nodes] above). *)
      let e_nodes : (string, string * string) Hashtbl.t = Hashtbl.create 8 in
      let e_node_keys : (string, unit) Hashtbl.t = Hashtbl.create 8 in
      List.iter (fun k ->
          match root_of_key k with
          | Some r when not (Hashtbl.mem env.fn_row_bodies k) ->
            let targets = List.filter_map (resolve k) (refs_of k) in
            if targets <> [] && List.for_all (fun t -> impl_of t <> None) targets then begin
              Hashtbl.add e_nodes (short k) (k, r);
              Hashtbl.replace e_node_keys k ()
            end
          | _ -> ())
        outside_keys;
      (* Each edge's roots: (B key, span, A caller). *)
      let e_roots : (int, string * Ast.span * string) Hashtbl.t = Hashtbl.create 8 in
      let e_written : (int * string * Ast.span, string) Hashtbl.t = Hashtbl.create 8 in
      let e_unknown : (int * string * Ast.span, unit) Hashtbl.t = Hashtbl.create 8 in
      (* Roots A reaches only through interface dispatch: no edge wrapper is
         on that path at run time, so a scoped grant cannot be held there. *)
      let e_dispatched : (int * string * Ast.span, unit) Hashtbl.t = Hashtbl.create 8 in
      List.iter (fun k ->
          match root_of_key k with
          | None -> ()
          | Some ka ->
            let es = List.filter (fun (e : G.edge) -> e.G.e_granter_root = ka) edge_list in
            let edge_to rb = List.find_opt (fun (e : G.edge) -> e.G.e_root = rb) es in
            let push (e : G.edge) r sp w =
              Hashtbl.replace e_written (e.G.e_index, r, sp) w;
              Hashtbl.add e_roots e.G.e_index (r, sp, k)
            in
            if es <> [] then
              List.iter (fun w ->
                  let resolved = resolve k w in
                  (match resolved with
                   | Some r when not (Hashtbl.mem e_node_keys r) -> (
                     match Option.bind (root_of_key r) edge_to with
                     | Some e ->
                       let sp =
                         match use_span k w with
                         | Some (sp, _) -> sp
                         | None -> Option.value ~default:Ast.dummy_span (site_of r)
                       in
                       push e r sp w
                     | None -> ())
                   | _ -> ());
                  let nodes =
                    match resolved with
                    | Some r when Hashtbl.mem e_node_keys r ->
                      List.filter (fun (d, _) -> d = r) (Hashtbl.find_all e_nodes (short r))
                    | None when not (String.contains w '.') -> Hashtbl.find_all e_nodes w
                    | _ -> []
                  in
                  let nodes =
                    List.filter_map (fun (d, rb) -> Option.map (fun e -> (d, e)) (edge_to rb)) nodes
                  in
                  if nodes <> [] then
                    List.iter (fun sp ->
                        List.iter (fun (d, (e : G.edge)) ->
                            List.iter (fun t ->
                                match impl_of t with
                                | Some (_, iface, Some ty) -> (
                                  match dispatch_head sp iface with
                                  | `Other -> ()
                                  | `Unknown ->
                                    Hashtbl.replace e_unknown (e.G.e_index, t, sp) ();
                                    Hashtbl.replace e_dispatched (e.G.e_index, t, sp) ();
                                    push e t sp w
                                  | `Known c ->
                                    if impl_is_for t ty c then begin
                                      Hashtbl.replace e_dispatched (e.G.e_index, t, sp) ();
                                      push e t sp w
                                    end
                                  | `Any cs ->
                                    if List.exists (impl_is_for t ty) cs then begin
                                      Hashtbl.replace e_dispatched (e.G.e_index, t, sp) ();
                                      push e t sp w
                                    end)
                                | _ -> ())
                              (List.filter_map (resolve d) (refs_of d)))
                          nodes)
                      (uses_of k w))
                (refs_of k))
        outside_keys;
      List.iter (fun (e : G.edge) ->
          let ks = List.assoc e.G.e_index edge_kinds in
          let roots =
            List.stable_sort (fun (_, a, _) (_, b, _) -> source_order a b)
              (List.rev (Hashtbl.find_all e_roots e.G.e_index))
          in
          let seen = Hashtbl.create 4 in
          (* The grant's kinds that carry a scope. *)
          let scoped_ks =
            List.filter_map (fun (p, sc) ->
                match sc with Some _ -> Some (cap_path_of_names p) | None -> None)
              e.G.e_entries
          in
          List.iter (fun (r, sp, caller) ->
              let reached, _ = full_reach r in
              if Hashtbl.mem e_dispatched (e.G.e_index, r, sp) then
                List.iter (fun (c, path) ->
                    if (not (outside ks c))
                       && March_caps.Cap_lattice.is_authority c
                       && List.exists (fun s -> cap_subsumes s c) scoped_ks
                       && not (Hashtbl.mem seen ("scope:" ^ c)) then begin
                      Hashtbl.replace seen ("scope:" ^ c) ();
                      let chain = [ shown caller; shown r ] @ List.map shown path in
                      let holder = subject (match List.rev path with h :: _ -> h | [] -> r) in
                      let w =
                        match Hashtbl.find_opt e_written (e.G.e_index, r, sp) with
                        | Some w -> w | None -> shown r
                      in
                      report ~code:Err.Code.dep_grant_exceeded ~span:(edge_span e)
                        ~notes:(granted_by e
                                :: (if sp = Ast.dummy_span then []
                                    else [ Printf.sprintf "`%s` calls `%s` at %s:%d"
                                             (shown caller) w sp.Ast.file sp.Ast.start_line ])
                                @ [ Printf.sprintf
                                      "an interface method call is not wrapped in `%s`'s grant \
                                       at run time, so its scope cannot be held there"
                                      e.G.e_granter;
                                    Printf.sprintf
                                      "hint: the grant is in `%s`'s forge.toml: a version of \
                                       `%s` that grants `%s` without a scope, or that calls \
                                       `%s` directly, builds"
                                      e.G.e_granter e.G.e_granter c e.G.e_pkg ])
                        (Printf.sprintf
                           "`%s` is granted `%s` by `%s`, but %s needs `%s` (`%s`), reached \
                            through an interface method, where the scope cannot be enforced."
                           e.G.e_pkg e.G.e_text e.G.e_granter holder c (render_cap_chain chain))
                    end)
                  (List.sort (fun (a, _) (b, _) -> String.compare a b) reached);
              List.iter (fun (c, path) ->
                  if outside ks c && not (Hashtbl.mem seen c) then begin
                    Hashtbl.replace seen c ();
                    let chain = [ shown caller; shown r ] @ List.map shown path in
                    let holder = subject (match List.rev path with h :: _ -> h | [] -> r) in
                    let w =
                      match Hashtbl.find_opt e_written (e.G.e_index, r, sp) with
                      | Some w -> w | None -> shown r
                    in
                    let where =
                      if sp = Ast.dummy_span then []
                      else [ Printf.sprintf "`%s` calls `%s` at %s:%d" (shown caller) w
                               sp.Ast.file sp.Ast.start_line ]
                    in
                    let unknown_note =
                      if Hashtbl.mem e_unknown (e.G.e_index, r, sp) then
                        [ Printf.sprintf
                            "the type `%s` is called on is not known there, so every impl \
                             of `%s` in `%s` counts" w w e.G.e_pkg ]
                      else []
                    in
                    report ~code:Err.Code.dep_grant_exceeded ~span:(edge_span e)
                      ~notes:(granted_by e :: where @ unknown_note
                              @ [ Printf.sprintf
                                    "hint: the grant is in `%s`'s forge.toml, which this \
                                     project does not edit: use a version of `%s` that \
                                     needs no more, or a version of `%s` that grants it"
                                    e.G.e_granter e.G.e_pkg e.G.e_granter ])
                      (Printf.sprintf "`%s` is granted `%s` by `%s`, but %s needs `%s` (`%s`)."
                         e.G.e_pkg e.G.e_text e.G.e_granter holder c (render_cap_chain chain))
                  end)
                (List.sort (fun (a, _) (b, _) -> String.compare a b) reached))
            roots)
        edge_list;
      (* What an edge wrapper may be dropped for: B's keys proven within the
         edge's grant, by the same rule as [G.proven]. *)
      Hashtbl.iter (fun k (row : March_caps.Cap_rows.row) ->
          match root_of_key k with
          | None -> ()
          | Some rb ->
            List.iter (fun (e : G.edge) ->
                if e.G.e_root = rb then begin
                  let ks = List.assoc e.G.e_index edge_kinds in
                  let reached, unknown = full_reach k in
                  if not (List.exists (outside ks) row.March_caps.Cap_rows.caps)
                     && not (List.exists (fun (c, _) -> outside ks c) reached)
                     && unknown = None
                  then Hashtbl.replace G.edge_proven (e.G.e_index, k) ()
                end)
              edge_list)
        rows
    end;
    (* For the tests (and Task 4's reader): the proven keys, one per line. *)
    if Sys.getenv_opt "MARCH_DUMP_DEP_PROVEN" = Some "1" then begin
      List.iter (fun k -> Printf.eprintf "dep-proven %s\n" k)
        (List.sort compare (Hashtbl.fold (fun k () acc -> k :: acc) G.proven []));
      List.iter (fun (i, k) -> Printf.eprintf "edge-proven %d %s\n" i k)
        (List.sort compare (Hashtbl.fold (fun ik () acc -> ik :: acc) G.edge_proven []))
    end

(* ── How a local name was bound, and the scope in effect where it was ────
   The runner's body argument is whatever VALUE flows into it, not the
   expression at the call: `let body = fn ...` then `run_R(..., body)`, a
   parameter of the calling function whose call sites pass a lambda, or an
   alias of a named function.  [free_vars_expr] alone sees only a NAME there,
   and a name that is not a function key is dropped by the solver, which
   is the fail-open direction (review finding
   2026-09-24-dd-review-role-grants-miss-let-bound-body).  So the owner's
   body is walked with the lexical scope that the typechecker itself bound
   it under, and each local is classified by its right-hand side. *)
type local_binding =
  | LLam of string list * Ast.expr * Ast.span * local_scope
      (** `let x = fn ps -> body` or a local `fn x(ps) do body end`; the scope
          is the one at the definition (a local `fn` sees itself) *)
  | LAlias of Ast.expr * local_scope  (** `let x = <any other expression>` *)
  | LParam of int  (** the i-th parameter of the owning function *)
  | LOpaque  (** a pattern binder, a lambda parameter, a `let?` binder *)

and local_scope = (string * local_binding) list

(* Visit every sub-expression with the scope in effect there.  Block-level
   `let`/`let fn` extend the scope for the rest of the block; binders of a
   lambda, match arm or `let?` shadow as opaque. *)
let rec iter_expr_scoped (f : local_scope -> Ast.expr -> unit) (scope : local_scope) (e : Ast.expr) : unit =
  f scope e;
  let go = iter_expr_scoped f scope in
  let opaque names = List.map (fun n -> (n, LOpaque)) names @ scope in
  match e with
  | Ast.ELit _ | Ast.EVar _ | Ast.EHole _ | Ast.EResultRef _ | Ast.EDbg (None, _) -> ()
  | Ast.EDbg (Some inner, _) -> go inner
  | Ast.EApp (h, args, _) -> go h; List.iter go args
  | Ast.EPipe (l, r, _) -> go l; go r
  | Ast.ECon (_, args, _) | Ast.EAtom (_, args, _) | Ast.ETuple (args, _) -> List.iter go args
  | Ast.ELam (ps, body, _) ->
    iter_expr_scoped f (opaque (List.map (fun (p : Ast.param) -> p.Ast.param_name.Ast.txt) ps)) body
  | Ast.EBlock (es, _) ->
    let rec block scope = function
      | [] -> ()
      | (Ast.ELet ({ bind_pat; bind_expr; _ }, _) as le) :: rest ->
        iter_expr_scoped f scope le;
        let bound =
          match bind_pat with
          | Ast.PatVar v -> (
            match bind_expr with
            | Ast.ELam (ps, b, sp) -> [ (v.Ast.txt, LLam (List.map (fun (p : Ast.param) -> p.Ast.param_name.Ast.txt) ps, b, sp, scope)) ]
            | rhs -> [ (v.Ast.txt, LAlias (rhs, scope)) ])
          | p -> List.map (fun n -> (n, LOpaque)) (free_vars_pattern p)
        in
        block (bound @ scope) rest
      | (Ast.ELetFn (name, ps, _, body, sp) as lf) :: rest ->
        let rec self = (name.Ast.txt, LLam (List.map (fun (p : Ast.param) -> p.Ast.param_name.Ast.txt) ps, body, sp, inner))
        and inner = self :: scope in
        iter_expr_scoped f inner lf;
        block inner rest
      | e :: rest -> iter_expr_scoped f scope e; block scope rest
    in
    block scope es
  | Ast.ELet (b, _) -> go b.Ast.bind_expr
  | Ast.EMatch (scrut, branches, _) ->
    go scrut;
    List.iter
      (fun (br : Ast.branch) ->
         let inner = opaque (free_vars_pattern br.Ast.branch_pat) in
         Option.iter (iter_expr_scoped f inner) br.Ast.branch_guard;
         iter_expr_scoped f inner br.Ast.branch_body)
      branches
  | Ast.ERecord (fields, _) -> List.iter (fun (_, ex) -> go ex) fields
  | Ast.ERecordUpdate (base, fields, _) -> go base; List.iter (fun (_, ex) -> go ex) fields
  | Ast.EField (ex, _, _) -> go ex
  | Ast.EIf (c, t, e, _) -> go c; go t; go e
  | Ast.ERestrict (es, b, _) -> List.iter go es; go b
  | Ast.EMock (es, h, b, _) -> List.iter go (es @ [ h ]); go b
  | Ast.ECond (arms, _) -> List.iter (fun (c, b) -> go c; go b) arms
  | Ast.EAnnot (ex, _, _) | Ast.ESpawn (ex, _) | Ast.EAssert (ex, _) | Ast.ESigil (_, ex, _) | Ast.ERefineMsg (ex, _, _) -> go ex
  | Ast.EProof (pr, _) -> List.iter go (Ast.proof_children pr)
  | Ast.ESend (a, b, _) -> go a; go b
  | Ast.ELetFn (name, ps, _, body, _) ->
    (* outside a block: only its own body sees it *)
    iter_expr_scoped f (opaque (name.Ast.txt :: List.map (fun (p : Ast.param) -> p.Ast.param_name.Ast.txt) ps)) body
  | Ast.ELetQ (p, r, k, _) | Ast.ELetStar (p, r, k, _) ->
    go r;
    iter_expr_scoped f (opaque (free_vars_pattern p)) k

(* The scope a function's clause binds: its parameters, by position. *)
let param_scope (params : string list) : local_scope = List.mapi (fun i p -> (p, LParam i)) params

type role_root = {
  rr_proto : string;
  rr_role : string;
  rr_grant : string list;
  rr_front : string;  (** the runner front as the call spells it, `Stream_Run.run_Cons` *)
  rr_what : string;  (** `body`, `start`, `deliver`, `cancel` *)
  rr_owner : string;  (** the function whose body makes the call *)
  rr_expr : Ast.expr;  (** the callback expression, as written at the call *)
  rr_scope : local_scope;  (** the locals in scope at the call *)
  rr_span : Ast.span;
  rr_host : string option;  (** the actor behind a hosted front's `host`, when resolvable *)
}

(* The runner front a called name is, if any: (protocol, role, callback
   positions).  A hosted front's callbacks start at [start]; a body front's
   is the last argument ([-1]).  (Before ocap phase 7b a cluster hosted
   front took the role's grant after the node, which moved its callbacks.) *)
let role_front_of (name : string)
  : (string * string * [ `Body | `Hosted of int ]) option =
  match String.rindex_opt name '.' with
  | None -> None
  | Some i ->
    let modpath = String.sub name 0 i and fn = String.sub name (i + 1) (String.length name - i - 1) in
    let modname =
      match String.rindex_opt modpath '.' with
      | Some j -> String.sub modpath (j + 1) (String.length modpath - j - 1)
      | None -> modpath
    in
    let ml = String.length modname in
    if ml <= 4 || String.sub modname (ml - 4) 4 <> "_Run" then None
    else
      let proto = String.sub modname 0 (ml - 4) in
      let strip prefix =
        let pl = String.length prefix in
        if String.length fn > pl && String.sub fn 0 pl = prefix then Some (String.sub fn pl (String.length fn - pl))
        else None
      in
      let strip_or r =
        let rl = String.length r in
        if rl > 3 && String.sub r (rl - 3) 3 = "_or" then String.sub r 0 (rl - 3) else r
      in
      (* longer prefixes first *)
      match List.find_map strip [ "offer_work_hosted_"; "offer_hosted_" ] with
      | Some r -> Some (proto, r, `Hosted 3)
      | None -> (
        match strip "cluster_hosted_" with
        | Some r -> Some (proto, r, `Hosted 3)
        | None -> (
          match strip "host_" with
          | Some r -> Some (proto, strip_or r, `Hosted 4)
          | None -> (
            match List.find_map strip [ "run_"; "cluster_"; "offer_work_"; "offer_"; "initiate_" ] with
            | Some r -> Some (proto, r, `Body)
            | None -> None)))

let find_role_roots (env : env) : role_root list =
  let roots = ref [] in
  Hashtbl.iter
    (fun owner bodies ->
       List.iter
         (fun (params, body) ->
            (* `let h = spawn(A)` in this body, for a hosted front's `host`. *)
            let spawned_by_var : (string, string) Hashtbl.t = Hashtbl.create 4 in
            iter_expr
              (function
                | Ast.ELet ({ bind_pat = Ast.PatVar v; bind_expr; _ }, _) -> (
                  match March_ast.Calls.spawned_actor_names [] bind_expr with
                  | a :: _ -> Hashtbl.replace spawned_by_var v.Ast.txt a
                  | [] -> ())
                | _ -> ())
              body;
            let host_of (e : Ast.expr) =
              match March_ast.Calls.spawned_actor_names [] e with
              | a :: _ -> Some a
              | [] -> (match e with Ast.EVar v -> Hashtbl.find_opt spawned_by_var v.Ast.txt | _ -> None)
            in
            iter_expr_scoped
              (fun scope -> function
                | Ast.EApp (Ast.EVar f, args, _) -> (
                  match role_front_of f.Ast.txt with
                  | None -> ()
                  | Some (proto, role, kind) -> (
                    match Hashtbl.find_opt env.role_grants (proto, role) with
                    | None -> ()
                    | Some (grant, _) ->
                      let root what host e =
                        roots :=
                          { rr_proto = proto; rr_role = role; rr_grant = grant; rr_front = f.Ast.txt;
                            rr_what = what; rr_owner = owner; rr_expr = e; rr_scope = scope;
                            rr_span = span_of_expr e; rr_host = host }
                          :: !roots
                      in
                      let nth i = List.nth_opt args i in
                      (match kind with
                       | `Body -> (
                         match List.rev args with
                         | e :: _ -> root "body" None e
                         | [] -> ())
                       | `Hosted start ->
                         let host = Option.bind (nth (start - 1)) host_of in
                         List.iteri
                           (fun j what -> Option.iter (root what host) (nth (start + j)))
                           [ "start"; "deliver"; "cancel" ])))
                | _ -> ())
              (param_scope params) body)
         bodies)
    env.fn_row_bodies;
  List.rev !roots

(* What a callback expression resolves to, following the bindings above. *)
type root_value =
  | RVLam of string * local_scope * string list * Ast.expr * Ast.span
      (** a lambda: its owning function, the scope at its definition, its
          parameters, its body, its span *)
  | RVName of string  (** a top-level (or imported) function, referenced by name *)
  | RVUnknown of string  (** why the value is not statically known *)

let short_name (q : string) : string =
  match String.rindex_opt q '.' with Some i -> String.sub q (i + 1) (String.length q - i - 1) | None -> q

(* Every argument in position [i] of a call to [callee] anywhere in the
   program, with the caller and the scope at the call. *)
let call_site_args (env : env) ~(callee : string) (i : int) : (string * local_scope * Ast.expr) list =
  let found = ref [] in
  let bare = short_name callee in
  Hashtbl.iter
    (fun caller bodies ->
       (* A bare call resolves to [callee] only from the same module (the
          entry module's functions are bare keys, a nested module's are
          `M.f`); the stdlib is not searched, so its many local `go`s never
          match a user function of that name. *)
       let same_module =
         match String.rindex_opt callee '.' with
         | None -> not (String.contains caller '.')
         | Some j -> String.length caller > j && String.sub caller 0 (j + 1) = String.sub callee 0 (j + 1)
       in
       if not (Hashtbl.mem env.stdlib_fns caller) then
         List.iter
           (fun (params, body) ->
              iter_expr_scoped
                (fun scope -> function
                  | Ast.EApp (Ast.EVar f, args, _)
                    when f.Ast.txt = callee || (f.Ast.txt = bare && same_module && not (List.mem_assoc bare scope)) -> (
                    match List.nth_opt args i with
                    | Some a -> found := (caller, scope, a) :: !found
                    | None -> ())
                  | _ -> ())
                (param_scope params) body)
           bodies)
    env.fn_row_bodies;
  List.rev !found

(* The adapters [Desugar_topology] generates for a role bound in a topology
   file (`__topology_entry_<hex>_open`, `_body`, ...).  Parameter 0 is the
   pool's environment, what its start hook returned: the hook's authority is
   the pool's, judged against the pool's caps, so a role's grant is not
   charged with it.  A closure stored IN the environment is therefore not
   held to the role's line either; its module's `needs` and the pool are its
   bounds. *)
let topology_adapter_prefix = "__topology_entry_"

let is_topology_adapter (env : env) (key : string) : bool =
  String.starts_with ~prefix:topology_adapter_prefix key
  && List.exists (fun (_, b) -> (span_of_expr b).Ast.file = "<topology>")
       (Option.value ~default:[] (Hashtbl.find_opt env.fn_row_bodies key))

(* Resolve [e], as written in [owner] under [scope], to the values that can
   flow through it.  [depth] bounds the chase through parameters (a
   recursive function passing its own parameter along would otherwise loop). *)
let rec resolve_root_value (env : env) ~(depth : int) ~(owner : string) (scope : local_scope) (e : Ast.expr)
  : root_value list =
  let known_fn n =
    let prefix = March_caps.Cap_rows.ref_prefix ~scopes:env.fn_scopes owner in
    Hashtbl.mem env.own_cap_closures (prefix ^ n) || Hashtbl.mem env.own_cap_closures n
  in
  match e with
  | Ast.ELam (ps, b, sp) -> [ RVLam (owner, scope, List.map (fun (p : Ast.param) -> p.Ast.param_name.Ast.txt) ps, b, sp) ]
  | Ast.EAnnot (inner, _, _) | Ast.EDbg (Some inner, _) -> resolve_root_value env ~depth ~owner scope inner
  | Ast.EVar v -> (
    match List.assoc_opt v.Ast.txt scope with
    | Some (LLam (ps, b, sp, sc)) -> [ RVLam (owner, sc, ps, b, sp) ]
    | Some (LAlias (rhs, sc)) -> resolve_root_value env ~depth ~owner sc rhs
    | Some LOpaque ->
      [ RVUnknown (Printf.sprintf "`%s` is bound by a pattern or received as a lambda argument" v.Ast.txt) ]
    | Some (LParam 0) when is_topology_adapter env owner -> []
    | Some (LParam i) ->
      if depth = 0 then [ RVUnknown (Printf.sprintf "`%s` is passed through too many parameters to follow" v.Ast.txt) ]
      else (
        match call_site_args env ~callee:owner i with
        | [] ->
          [ RVUnknown
              (Printf.sprintf "`%s` is a parameter of `%s`, and no call of `%s` this check can see supplies it"
                 v.Ast.txt (short_name owner) (short_name owner)) ]
        | sites ->
          List.concat_map
            (fun (caller, sc, a) -> resolve_root_value env ~depth:(depth - 1) ~owner:caller sc a)
            sites)
    | None ->
      if known_fn v.Ast.txt then [ RVName v.Ast.txt ]
      else [ RVUnknown (Printf.sprintf "`%s` is a builtin or not a function this check knows" v.Ast.txt) ])
  | Ast.EApp (h, args, _) ->
    (* A value BUILT by a call: whatever the callee returns can reach only
       what the callee and its arguments reach, so charging both bounds it
       (the row solver's [CCharged]).  A literal argument carries nothing;
       any other unresolvable argument makes the result unknown, since the
       callee may invoke or return it. *)
    let head =
      match h with
      | Ast.EVar f when not (List.mem_assoc f.Ast.txt scope) ->
        if known_fn f.Ast.txt then [ RVName f.Ast.txt ]
        else [ RVUnknown (Printf.sprintf "it is built by `%s`, a builtin or a function this check does not know" f.Ast.txt) ]
      | _ -> resolve_root_value env ~depth ~owner scope h
    in
    head
    @ List.concat_map
        (function Ast.ELit _ -> [] | a -> resolve_root_value env ~depth ~owner scope a)
        args
  | _ -> [ RVUnknown "it is read from a data structure, a record field or a message, not bound in this function" ]

(* ── the shared solve ────────────────────────────────────────────────────
   Run by [check_role_grants] and, for the hot-deploy manifest's `ROLE` lines
   (build step 10), by [role_capability_closures]: one synthetic row key per
   root (see the comment above [dump_role_authority] for why the key looks
   the way it does), the root's value resolved and charged as described
   there, solved by [Cap_rows.solve] over COPIES of the tables.  [None] when
   there is no root. *)
type role_solve = {
  rs_keyed : (string * role_root) list;
  rs_own : (string, string list) Hashtbl.t;
  rs_refs : (string, string list) Hashtbl.t;
  rs_rows : (string, March_caps.Cap_rows.row) Hashtbl.t;
  rs_synthetic : (string, string * string list * Ast.expr) Hashtbl.t;
      (** every lambda charged under a synthetic key: owner, params, body *)
  rs_local_closures : (string, (string * string * Ast.span) list) Hashtbl.t;
      (** per root: the captured local closures (key, local name, span) *)
  rs_held_pids : (string, (string * string) list) Hashtbl.t;
      (** per root: pids captured but not spawned by the body (var, actor) *)
  rs_unresolved : (string, string list) Hashtbl.t;  (** per root: why a value could not be resolved *)
}

let solve_role_roots_full (env : env) : role_solve option =
  let roots = find_role_roots env in
  if roots = [] then None
  else begin
      let own = Hashtbl.copy env.own_cap_closures in
      let refs = Hashtbl.copy env.fn_refs in
      (* Seeds for the row solver's `unknown`: every user function's bodies
         (the stdlib is transparent here, as it is for the ceiling -- its
         dictionary dispatch through `cap_dict` invokes record fields by
         design) plus each synthetic key below. *)
      let seeds : (string, March_caps.Cap_rows.seed) Hashtbl.t = Hashtbl.create 64 in
      Hashtbl.iter
        (fun k bodies ->
           if not (Hashtbl.mem env.stdlib_fns k) then
             Hashtbl.replace seeds k (March_caps.Cap_rows.seed_of_bodies bodies))
        env.fn_row_bodies;
      (* A builtin called directly in a callback body, unless a user
         function of that name shadows it (recorded under its bare key). *)
      let cap_of_call name =
        if Hashtbl.mem env.own_cap_closures name then None
        else List.assoc_opt name builtin_cap_table
      in
      let key_of (r : role_root) =
        let prefix =
          match String.rindex_opt r.rr_owner '.' with
          | Some i -> String.sub r.rr_owner 0 (i + 1)
          | None -> ""
        in
        Printf.sprintf "%srole@%s/%s:%d:%d" prefix
          (String.map (fun ch -> if ch = '.' then '/' else ch) r.rr_front)
          r.rr_what r.rr_span.Ast.start_line r.rr_span.Ast.start_col
      in
      let keyed = List.map (fun r -> (key_of r, r)) roots in
      (* Per root: the lambdas charged to it (the root's own and every local
         closure it captures, transitively), keyed by synthetic name; the
         pids it holds without spawning them; and what could not be
         resolved. *)
      let synthetic : (string, string * string list * Ast.expr) Hashtbl.t = Hashtbl.create 16 in
      let local_closures : (string, (string * string * Ast.span) list) Hashtbl.t = Hashtbl.create 8 in
      let held_pids : (string, (string * string) list) Hashtbl.t = Hashtbl.create 8 in
      let unresolved : (string, string list) Hashtbl.t = Hashtbl.create 8 in
      let push tbl k v =
        let prior = Option.value ~default:[] (Hashtbl.find_opt tbl k) in
        if not (List.mem v prior) then Hashtbl.replace tbl k (prior @ [ v ])
      in
      let add_own k caps =
        let prior = Option.value ~default:[] (Hashtbl.find_opt own k) in
        Hashtbl.replace own k (March_caps.Cap_lattice.normalize (List.sort_uniq compare (caps @ prior)))
      in
      let add_refs k rs =
        let prior = Option.value ~default:[] (Hashtbl.find_opt refs k) in
        Hashtbl.replace refs k (List.sort_uniq compare (rs @ prior))
      in
      (* Charge a lambda's reach to key [k]: its direct builtins, its free
         variables (locals expanded against [scope]), the actors it spawns. *)
      let rec charge_lambda ~root_key k ~owner scope bound body =
        Hashtbl.replace synthetic k (owner, bound, body);
        let called = March_ast.Calls.names_and_name_spans body in
        (* Scope-aware for the builtin charge: a call through the lambda's own
           parameter or a local it binds is not the builtin of that name. *)
        add_own k
          (List.filter_map (fun (call_name, _) -> cap_of_call call_name)
             (March_ast.Calls.builtin_candidate_calls ~bound body));
        add_refs k (March_ast.Calls.spawned_actor_names [] body);
        if not (Hashtbl.mem seeds k) then Hashtbl.replace seeds k (March_caps.Cap_rows.seed_of_bodies [ (bound, body) ]);
        let invoked v = List.exists (fun (n, _) -> n = v) called in
        List.iter
          (fun v ->
             match List.assoc_opt v scope with
             | None -> add_refs k [ v ]
             | Some binding -> charge_local ~root_key k ~owner scope v binding ~invoked:(invoked v) 8)
          (List.sort_uniq compare (free_vars_expr bound body))
      (* A captured local: a closure is charged (a captured function is part
         of the body's code, plan section 2); a pid the enclosing function
         spawned is HELD, not charged (D1: delegation), and reported; a value
         with no traceable origin is reported when the body invokes it. *)
      and charge_local ~root_key k ~owner scope v binding ~invoked depth =
        match binding with
        | LLam (ps, b, sp, sc) ->
          let lk = Printf.sprintf "%s/%s:%d" root_key v sp.Ast.start_line in
          add_refs k [ lk ];
          if not (Hashtbl.mem synthetic lk) then begin
            push local_closures root_key (lk, v, sp);
            charge_lambda ~root_key lk ~owner sc ps b
          end
        | LAlias (rhs, sc) -> (
          match March_ast.Calls.spawned_actor_names [] rhs with
          | a :: _ -> push held_pids root_key (v, a)
          | [] -> (
            match rhs with
            | Ast.ELit _ -> ()
            | Ast.EVar _ | Ast.EAnnot _ | Ast.EDbg _ | Ast.ELam _ | Ast.EApp _ ->
              List.iter
                (function
                  | RVName n -> add_refs k [ n ]
                  | RVLam (o, sc2, ps, b, sp) ->
                    charge_local ~root_key k ~owner:o sc2 v (LLam (ps, b, sp, sc2)) ~invoked depth
                  | RVUnknown why -> if invoked then push unresolved root_key (Printf.sprintf "`%s` is invoked, and %s" v why))
                (resolve_root_value env ~depth ~owner sc rhs)
            | _ -> if invoked then push unresolved root_key (Printf.sprintf "`%s` is invoked, and its value is not statically known" v)))
        | LParam _ ->
          List.iter
            (function
              | RVName n -> add_refs k [ n ]
              | RVLam (o, sc2, ps, b, sp) -> charge_local ~root_key k ~owner:o sc2 v (LLam (ps, b, sp, sc2)) ~invoked depth
              | RVUnknown why -> if invoked then push unresolved root_key (Printf.sprintf "`%s` is invoked, and %s" v why))
            (resolve_root_value env ~depth ~owner scope (Ast.EVar { Ast.txt = v; span = Ast.dummy_span }))
        | LOpaque ->
          if invoked then
            push unresolved root_key
              (Printf.sprintf "`%s` is invoked, and it is bound by a pattern or received as a lambda argument" v)
      in
      List.iter
        (fun (k, r) ->
           Hashtbl.replace own k [];
           add_refs k (Option.to_list r.rr_host);
           List.iter
             (function
               | RVLam (owner, scope, bound, body, _) -> charge_lambda ~root_key:k k ~owner scope bound body
               | RVName n -> add_refs k [ n ]
               | RVUnknown why -> push unresolved k why)
             (resolve_root_value env ~depth:8 ~owner:r.rr_owner r.rr_scope r.rr_expr))
        keyed;
      let rows =
        March_caps.Cap_rows.solve ~with_rows:true ~scopes:env.fn_scopes ~mods:env.module_scopes ~own_caps:own ~refs
          ~seeds ()
      in
      Some
        { rs_keyed = keyed; rs_own = own; rs_refs = refs; rs_rows = rows; rs_synthetic = synthetic;
          rs_local_closures = local_closures; rs_held_pids = held_pids; rs_unresolved = unresolved }
  end

(* The tuple view [role_capability_closures] reads. *)
(* [check_role_grants]'s solve.  A hot-reload build asks again for the
   manifest's ROLE lines ([role_capability_closures]), after typecheck has
   finished with the env; the keyed roots and the own/refs/rows tables that
   reads are the same both times, so the
   second solve, ~3.5 s for a control-plane app, would repeat the first.
   Keyed on the tables the solve reads, which every copy of an env shares
   (the driver holds a copy of [final_env], not [final_env] itself). *)
let role_solve_key (env : env) =
  Obj.repr env.own_cap_closures, Obj.repr env.fn_refs, Obj.repr env.fn_row_bodies,
  Obj.repr env.role_grants, Obj.repr env.stdlib_fns

let last_role_solve : (Obj.t * Obj.t * Obj.t * Obj.t * Obj.t * role_solve option) option ref = ref None

let solve_role_roots (env : env)
  : ((string * role_root) list
     * (string, string list) Hashtbl.t
     * (string, string list) Hashtbl.t
     * (string, March_caps.Cap_rows.row) Hashtbl.t) option =
  let (k1, k2, k3, k4, k5) = role_solve_key env in
  let solved = match !last_role_solve with
    | Some (a, b, c, d, e, s) when a == k1 && b == k2 && c == k3 && d == k4 && e == k5 -> s
    | _ -> solve_role_roots_full env in
  Option.map (fun s -> (s.rs_keyed, s.rs_own, s.rs_refs, s.rs_rows)) solved

(* The `help:` of a [role_grant_exceeded] error.  Since ocap phase 7b a grant
   adds no parameters to the body or the fronts, so widening the grant line is
   the whole edit. *)
let role_grant_help ~role ~proto ~(grant : string list) ~cap ~front:_ : string =
  Printf.sprintf
    "help: add `%s` to the grant in protocol `%s`: `role %s needs %s`. Or remove the use."
    cap proto role (String.concat ", " (grant @ [ cap ]))

(* The function a topology file binds as a role's body, for a root in the
   generated `main`: its name as written there, and its name's span in the
   author's source.  The root is `fn (s, st) -> <adapter>_body(env, s, st)`,
   and the adapter calls the function. *)
let topology_body_of (env : env) (decls : Ast.decl list) (r : role_root) : (string * Ast.span) option =
  let calls e = List.map fst (March_ast.Calls.names_and_name_spans e) in
  let rec find path = function
    | [] -> None
    | Ast.DFn (def, _) :: _ when path = [ def.Ast.fn_name.Ast.txt ] -> Some def.Ast.fn_name.Ast.span
    | Ast.DMod (m, _, ds, _) :: rest -> (
      match path with
      | h :: (_ :: _ as tl) when h = m.Ast.txt -> (
        match find tl ds with Some sp -> Some sp | None -> find path rest)
      | _ -> find path rest)
    | _ :: rest -> find path rest
  in
  match r.rr_expr with
  | Ast.ELam (_, b, _) when r.rr_what = "body" && is_topology_adapter env r.rr_owner ->
    List.find_opt (is_topology_adapter env) (calls b)
    |> Fun.flip Option.bind (fun adapter ->
        Option.value ~default:[] (Hashtbl.find_opt env.fn_row_bodies adapter)
        |> List.concat_map (fun (_, body) -> calls body)
        |> List.find_map (fun n ->
            Option.map (fun sp -> (n, sp)) (find (String.split_on_char '.' n) decls)))
  | _ -> None

let check_role_grants (env : env) (decls : Ast.decl list) : unit =
  if Hashtbl.length env.role_grants = 0 then ()
  else begin
    (* 4. Every role's grant fits within `main`'s (section 2, "Relation to
       `main`").  Only IO-lattice caps are compared, as [check_main_grant]
       compares; a module without a `main` (a library) is bounded by whoever
       links it. *)
    (match main_grant_of_decls decls with
     | None -> ()
     | Some (main_grants, _) ->
       Hashtbl.iter
         (fun (proto, role) (caps, sp) ->
            List.iter
              (fun c ->
                 if not (March_caps.Cap_lattice.is_authority c) then ()
                 else if List.exists (fun g -> cap_subsumes g c) main_grants then ()
                 else
                   let show_main =
                     match main_grants with
                     | [] -> "nothing (`main` requests no capability)"
                     | gs -> "`needs " ^ String.concat ", " gs ^ "`"
                   in
                   Err.error ~code:Err.Code.role_grant_too_wide env.errors ~span:sp
                     (Printf.sprintf
                        "Protocol `%s`: `role %s needs %s` is wider than `main`'s grant, which is %s. \
                         A role's grant must fit within the program's: everything the role's code \
                         reaches is part of the program.\n\
                         help: add `%s` to `main`'s `needs` clause, or take `%s` out of the role's grant."
                        proto role c show_main c c))
              caps)
         env.role_grants);
    let solved = solve_role_roots_full env in
    (let (k1, k2, k3, k4, k5) = role_solve_key env in
     last_role_solve := Some (k1, k2, k3, k4, k5, solved));
    match solved with
    | None -> ()
    | Some { rs_keyed = keyed; rs_own = own; rs_refs = refs; rs_rows = rows; rs_synthetic = synthetic;
             rs_local_closures = local_closures; rs_held_pids = held_pids; rs_unresolved = unresolved } ->
    begin
      let row_of k = Option.value ~default:March_caps.Cap_rows.empty_row (Hashtbl.find_opt rows k) in
      let caps_of k = (row_of k).caps in
      let label (r : role_root) =
        match topology_body_of env decls r with
        | Some (fn, _) -> Printf.sprintf "its body `%s`" fn
        | None -> Printf.sprintf "the %s passed to `%s`" r.rr_what r.rr_front in
      (* A chain element: a synthetic local-closure key reads as the local's
         name, a root key as the callback's role. *)
      let show_key k =
        match Hashtbl.find_opt synthetic k with
        | Some _ when List.mem_assoc k keyed -> (List.assoc k keyed).rr_what
        | Some _ -> (
          match String.rindex_opt k '/' with
          | Some i -> (
            let tail = String.sub k (i + 1) (String.length k - i - 1) in
            match String.index_opt tail ':' with Some j -> String.sub tail 0 j | None -> tail)
          | None -> k)
        | None -> k
      in
      List.iter
        (fun (k, r) ->
           let covered c = List.exists (fun g -> cap_subsumes g c) r.rr_grant in
           let show_grant = String.concat ", " (List.map (fun g -> Printf.sprintf "`%s`" g) r.rr_grant) in
           List.iter
             (fun c ->
                if not (March_caps.Cap_lattice.is_authority c) || covered c then ()
                else
                  let raw_chain = cap_reach_chain ~own_caps:own ~fn_refs:refs env ~from:k ~cap:c in
                  (* As a trace (plan §X7): the use is the primary span, the
                     callback and each call on the way are labels.  A hop
                     through a local closure or out of this file keeps the
                     prose chain. *)
                  let trace =
                    match raw_chain with
                    | Some (_ :: _ as chain)
                      when not (List.exists (fun h -> Hashtbl.mem synthetic h) chain) ->
                      cap_chain_trace ~root:("the " ^ r.rr_what, r.rr_expr) decls
                        ~file:r.rr_span.Ast.file ~from:k ~chain ~cap:c
                    | _ -> None
                  in
                  let chain =
                    match raw_chain, trace with
                    | _, Some _ -> ""
                    | Some (_ :: _ as chain), None ->
                      Printf.sprintf " (reached from the %s: %s)" r.rr_what
                        (render_cap_chain
                           (r.rr_what
                            :: List.filter_map
                                 (fun h -> if is_topology_adapter env h then None else Some (show_key h))
                                 chain))
                    | _ -> ""
                  in
                  (* §X7/§F1: with a trace inside the callback the error points
                     at the call that needs the authority, says what the code
                     is ("the body of role `Cons`") and does ("writes a
                     file"), and labels each hop, the callback and the
                     grant; without one it keeps the prose chain. *)
                  let grant_sp =
                    match Hashtbl.find_opt env.role_grants (r.rr_proto, r.rr_role) with
                    | Some (_, sp) -> Some sp | None -> None in
                  match trace with
                  | Some (use_sp, hops) ->
                    let fix = None in
                    Err.report env.errors
                      { Err.severity = Err.Error; span = use_sp; code = Err.Code.role_grant_exceeded;
                        notes = []; fix;
                        labels =
                          hops
                          @ [ { Err.lbl_span = r.rr_span;
                                lbl_message = Printf.sprintf "the %s of role `%s`, passed to `%s`"
                                    r.rr_what r.rr_role r.rr_front } ]
                          @ (match grant_sp with
                             | Some sp ->
                               [ { Err.lbl_span = sp;
                                   lbl_message = Printf.sprintf "role `%s` is granted only %s here"
                                       r.rr_role show_grant } ]
                             | None -> []);
                        message =
                          Printf.sprintf
                            "The %s of role `%s` %s, but the role is granted only %s \
                             (`role %s needs %s`). A role's grant bounds everything its code \
                             reaches, as `main`'s grant bounds the program.\n%s"
                            r.rr_what r.rr_role (March_caps.Cap_lattice.action c) show_grant
                            r.rr_role (String.concat ", " r.rr_grant)
                            (role_grant_help ~role:r.rr_role ~proto:r.rr_proto ~grant:r.rr_grant ~cap:c ~front:r.rr_front) }
                  | None ->
                  let span =
                    match topology_body_of env decls r with Some (_, sp) -> sp | None -> r.rr_span in
                  Err.error ~code:Err.Code.role_grant_exceeded env.errors ~span
                    (Printf.sprintf
                       "Role `%s.%s` is granted %s (`role %s needs %s`), but %s reaches `%s`%s. \
                        A role's grant bounds everything its code reaches, as `main`'s grant bounds \
                        the program.\n%s"
                       r.rr_proto r.rr_role show_grant r.rr_role (String.concat ", " r.rr_grant)
                       (label r) c chain
                       (role_grant_help ~role:r.rr_role ~proto:r.rr_proto ~grant:r.rr_grant ~cap:c ~front:r.rr_front)))
             (List.sort_uniq String.compare (caps_of k));
           (* Not statically known: the callback itself, a local it invokes,
              or (the solver's `unknown`) a value of untraceable origin that
              something in its reach invokes.  Under D14 such a value is its
              creator's authority, so this is a diagnostic, not an error:
              the grant is not refused, it is reported as unverifiable. *)
           let whys =
             Option.value ~default:[] (Hashtbl.find_opt unresolved k)
             @ (if (row_of k).unknown then
                  [ "its code invokes a value of untraceable origin (a closure received in a message, or read from a data structure)" ]
                else [])
           in
           if whys <> [] then
             Err.warning ~code:Err.Code.role_grant_unverified env.errors ~span:r.rr_span
               (Printf.sprintf
                  "cannot verify role grant for %s at %s:%d: value not statically known (%s). \
                   A closure received as a value is its creator's authority, so `role %s needs %s` \
                   is not checked against what it reaches.\n\
                   help: pass a lambda or a named function here, or bind the body with `let` in \
                   this function, to have it checked."
                  (label r) r.rr_span.Ast.file r.rr_span.Ast.start_line (String.concat "; " whys)
                  r.rr_role (String.concat ", " r.rr_grant)))
        keyed;
      (* ── the effective-authority report ─────────────────────────────────
         What the grant does NOT bound, made visible: for each root, the
         functions its reachable code references as VALUES (closures it may
         hand on or receive back), the local closures it captures, the pids
         it holds, and the actors it spawns or hosts, each with the
         capabilities behind it.  Under D1/D14 those are delegated
         authority, charged to their creator; a reader of `role Cons needs
         IO.Console` would otherwise take the narrow grant for narrow
         authority. *)
      if !dump_role_authority then begin
        let resolve owner r =
          let qualified = March_caps.Cap_rows.ref_prefix ~scopes:env.fn_scopes owner ^ r in
          if Hashtbl.mem rows qualified then Some qualified
          else if Hashtbl.mem rows r then Some r
          else None
        in
        let show_caps = function [] -> "nothing" | cs -> String.concat ", " cs in
        List.iter
          (fun (k, r) ->
             (* reachable keys, BFS over the solved refs *)
             let seen = Hashtbl.create 32 in
             let queue = Queue.create () in
             Queue.push k queue;
             while not (Queue.is_empty queue) do
               let x = Queue.pop queue in
               if not (Hashtbl.mem seen x) then begin
                 Hashtbl.replace seen x ();
                 List.iter
                   (fun d -> match resolve x d with Some key -> Queue.push key queue | None -> ())
                   (Option.value ~default:[] (Hashtbl.find_opt refs x))
               end
             done;
             let values = ref [] and actors = ref [] in
             let note_body owner bound body =
               let called = List.map fst (March_ast.Calls.names_and_name_spans body) in
               List.iter
                 (fun v ->
                    if not (List.mem v called) then
                      match resolve owner v with
                      | Some key when key <> k && not (Hashtbl.mem synthetic key) && not (List.mem_assoc key !values) ->
                        values := (key, caps_of key) :: !values
                      | _ -> ())
                 (free_vars_expr bound body);
               List.iter
                 (fun a ->
                    match resolve owner a with
                    | Some key when not (List.mem_assoc key !actors) -> actors := (key, caps_of key) :: !actors
                    | _ -> ())
                 (March_ast.Calls.spawned_actor_names [] body)
             in
             Hashtbl.iter
               (fun x () ->
                  match Hashtbl.find_opt synthetic x with
                  | Some (owner, bound, body) -> note_body owner bound body
                  | None ->
                    List.iter
                      (fun (bound, body) -> note_body x bound body)
                      (Option.value ~default:[] (Hashtbl.find_opt env.fn_row_bodies x)))
               seen;
             Option.iter
               (fun a ->
                  match resolve r.rr_owner a with
                  | Some key when not (List.mem_assoc key !actors) -> actors := (key, caps_of key) :: !actors
                  | _ -> ())
               r.rr_host;
             let sorted xs = List.sort (fun (a, _) (b, _) -> String.compare a b) xs in
             let row = row_of k in
             Printf.printf "role authority: %s.%s\n" r.rr_proto r.rr_role;
             Printf.printf "  grant: %s\n" (show_caps r.rr_grant);
             Printf.printf "  root: %s, in `%s` (%s:%d)\n" (label r) r.rr_owner r.rr_span.Ast.file
               r.rr_span.Ast.start_line;
             (* the lattice only (IO and the actor kinds), as the check itself judges: proof caps
                such as `Session.Live` are not authority the grant bounds *)
             Printf.printf "  reaches: %s\n"
               (show_caps (List.filter March_caps.Cap_lattice.is_authority (List.sort_uniq String.compare (caps_of k))));
             Printf.printf "  values: %s\n"
               (match sorted !values with
                | [] -> "none"
                | vs -> String.concat ", " (List.map (fun (v, cs) -> Printf.sprintf "%s -> %s" v (show_caps cs)) vs));
             (* the local closures the body captures (charged), with the
                function that made them and the line *)
             Printf.printf "  closures: %s\n"
               (match Option.value ~default:[] (Hashtbl.find_opt local_closures k) with
                | [] -> "none"
                | cs ->
                  String.concat ", "
                    (List.map
                       (fun (lk, v, (sp : Ast.span)) ->
                          let owner = match Hashtbl.find_opt synthetic lk with Some (o, _, _) -> o | None -> "?" in
                          Printf.sprintf "%s (closure in `%s`, line %d) -> %s" v owner sp.Ast.start_line
                            (show_caps (List.filter March_caps.Cap_lattice.is_authority (caps_of lk))))
                       cs));
             (* the pids it holds without having spawned them (delegated) *)
             Printf.printf "  holds: %s\n"
               (match Option.value ~default:[] (Hashtbl.find_opt held_pids k) with
                | [] -> "none"
                | ps ->
                  String.concat ", "
                    (List.map
                       (fun (v, a) ->
                          let cs = match resolve r.rr_owner a with Some key -> caps_of key | None -> [] in
                          Printf.sprintf "%s -> %s -> %s" v a (show_caps cs))
                       ps));
             Printf.printf "  actors: %s\n"
               (match sorted !actors with
                | [] -> "none"
                | xs -> String.concat ", " (List.map (fun (a, cs) -> Printf.sprintf "%s -> %s" a (show_caps cs)) xs));
             if row.deps <> [] then Printf.printf "  invokes parameters: %s\n" (String.concat ", " row.deps);
             if row.unknown || Hashtbl.mem unresolved k then
               Printf.printf "  unverified: %s\n"
                 (String.concat "; "
                    (Option.value ~default:[] (Hashtbl.find_opt unresolved k)
                     @ if row.unknown then [ "invokes a value of untraceable origin" ] else [])))
          keyed
      end
    end
  end

(* ── Per-role capability closures for the hot-deploy manifest ─────────────
   (build step 10, plan II.2 "Hot deploys" and section 5 "Admission").  For
   every role with a grant (`role R needs ...`), its FULL capability closure:
   the union, over every root of that role, of the IO caps [solve_role_roots]
   solves, i.e. everything the role's code reaches, not a changed function's
   own caps.  Normalized with [Cap_lattice.normalize] and sorted, so the
   writer and the reload server's root recompute agree byte for byte.  Only
   the IO lattice, as [check_role_grants] judges: proof caps such as
   `Session.Live` are not authority a node policy grants.

   Each entry is [(proto ^ "." ^ role, closure, chains)], where [chains]
   gives, per cap of the closure, the first root's reach chain as
   [check_role_grants] prints it (the callback position first, then the
   frames down to the holder), so a deploy that widens the closure can name
   the path.  A role granted but never run (no root) has an empty closure.
   Sorted by role. *)
let role_capability_closures (env : env)
  : (string * string list * (string * string list) list) list =
  if Hashtbl.length env.role_grants = 0 then []
  else begin
    let solved = solve_role_roots env in
    let per_role : (string, (string * role_root) list) Hashtbl.t = Hashtbl.create 8 in
    (match solved with
     | None -> ()
     | Some (keyed, _, _, _) ->
       List.iter
         (fun ((_, r) as kr) ->
            let k = r.rr_proto ^ "." ^ r.rr_role in
            Hashtbl.replace per_role k
              (Option.value ~default:[] (Hashtbl.find_opt per_role k) @ [ kr ]))
         keyed);
    let names =
      Hashtbl.fold (fun (proto, role) _ acc -> (proto ^ "." ^ role) :: acc) env.role_grants []
      |> List.sort_uniq String.compare
    in
    List.map
      (fun name ->
         match solved with
         | None -> (name, [], [])
         | Some (_, own, refs, rows) ->
           let roots = Option.value ~default:[] (Hashtbl.find_opt per_role name) in
           let caps_of k =
             match Hashtbl.find_opt rows k with
             | Some (row : March_caps.Cap_rows.row) -> row.caps
             | None -> []
           in
           let io = List.concat_map (fun (k, _) -> List.filter (cap_subsumes "IO") (caps_of k)) roots in
           let closure =
             List.sort String.compare (March_caps.Cap_lattice.normalize (List.sort_uniq String.compare io))
           in
           let chains =
             List.filter_map
               (fun c ->
                  List.find_map
                    (fun (k, r) ->
                       (* the root's row may hold [c] itself or a narrower cap
                          that [normalize] folded into it *)
                       let held =
                         List.find_opt (fun x -> cap_subsumes c x) (caps_of k)
                       in
                       match held with
                       | None -> None
                       | Some x -> (
                         match cap_reach_chain ~own_caps:own ~fn_refs:refs env ~from:k ~cap:x with
                         | Some (_ :: _ as chain) -> Some (c, r.rr_what :: chain)
                         | _ -> None))
                    roots)
               closure
           in
           (name, closure, chains))
      names
  end

(* ── R1 stage C: per-function grants — REMOVED 2026-08-13 ──────────────────
   Formerly specs/2026-08-10-r1-stage-c-effect-rows-design.md; the removal is
   specs/progress/2026-08-13-remove-per-function-grant-ceiling.md.

   Stage C used to make every function that took a concrete `Cap(P)`
   parameter its own grant discharge point: its static reach had to fit under
   its parameters' capabilities (checked here, by the now-deleted
   [check_fn_grants]).  That made a capability PARAMETER a per-function
   ceiling over everything the function transitively reached, so taking one
   forced a function to enumerate every other capability it touched or add a
   parameter for it — capability threading, which contradicts capabilities
   being module-scoped.  It is gone.  What remains: `needs` (Check 1), the
   per-module ceiling, and [check_main_grant] — none of them require passing
   a capability value to satisfy a check.

   [cap_reach_chain], which outlived the check that was its only caller, is
   now defined above [check_main_grant] (it moved from here in Task 8) and
   used by it to attribute a whole-program grant violation to the user's call
   chain — the same "who reaches what through whom" evidence this used to
   produce for a per-function violation, now serving the program-level one
   instead. *)

(* [MARCH_DUMP_CAP_ROWS=1] prints the solved row table to stderr, one function
   per line, sorted.  This exists to make the `unknown` REFUSAL's blast radius
   measurable rather than assumed: the design gate for stage C was "count how
   many functions carry a transitive unknown across the real stdlib before
   deciding the refusal's severity", and a claim like that needs a way to
   re-run it after any change to the seed walk. *)
let dump_cap_rows (env : env) : unit =
  match Sys.getenv_opt "MARCH_DUMP_CAP_ROWS" with
  | None | Some "" | Some "0" -> ()
  | Some _ ->
    let rows =
      Hashtbl.fold (fun k v acc -> (k, v) :: acc) (fn_capability_rows_tbl env) []
    in
    let rows = List.sort (fun (a, _) (b, _) -> String.compare a b) rows in
    let unknown_count =
      List.length
        (List.filter (fun (_, (r : March_caps.Cap_rows.row)) -> r.unknown) rows)
    in
    List.iter
      (fun (k, (r : March_caps.Cap_rows.row)) ->
         Printf.eprintf "cap-row %s caps=[%s] deps=[%s]%s\n" k
           (String.concat "," r.caps) (String.concat "," r.deps)
           (if r.unknown then " UNKNOWN" else ""))
      rows;
    Printf.eprintf "cap-row-summary total=%d unknown=%d\n" (List.length rows)
      unknown_count

(* The `--check`-side capability ceiling.  Closes the one route the four
   source-level checks miss: a stdlib-MEDIATED call (`File.read` rather than
   the builtin `file_read`), which Check 1b's direct-builtin scan does not see
   and Check 4's `use`-walk does not either (stdlib is ambient).  `--compile`
   already catches it via [March_tir.Cap_attrib] over emitted TIR; this brings
   the same rule to `--check`/`--check-json` without lowering.

   Sound-by-construction as a strict SUBSET of the `--compile` ceiling: it
   attributes a capability to a user module ONLY when a clear forward chain
   `M.f -> stdlib... -> builtin` exists, mirroring Cap_attrib's roll-up of
   transparent (stdlib) callees to the nearest user caller.  Anything it cannot
   see this way it leaves alone — under-reporting, never breaking a build
   `--compile` accepts.  It deliberately does NOT reproduce Cap_attrib's
   fail-closed [Unattributed] arm (indirect-call caps), which over-reports on
   closure-heavy code; `--compile` remains the complete check. *)
(* [stdlib_reach_fns env] = [(is_stdlib, refs, stdlib_reach)] for one env.
   [stdlib_reach q] is the caps reachable from a STDLIB function [q] through
   stdlib-only edges — its own body builtins plus those of the stdlib helpers
   it calls.  It stops at the first non-stdlib name (a user callee owns its
   own caps; an indirect callback is not a static edge).  Memoized;
   cycle-guarded.  Shared by the `--check` ceiling below and `march caps`
   ([fn_stdlib_mediated_caps]), so the two cannot disagree on what a call
   into the stdlib reaches. *)
let stdlib_reach_fns (env : env) =
  let is_stdlib q = Hashtbl.mem env.stdlib_fns q in
  let body_caps q = Option.value ~default:[] (Hashtbl.find_opt env.body_cap_closures q) in
  let refs q =
    Option.value ~default:[] (Hashtbl.find_opt env.fn_refs q)
    |> List.filter_map (March_caps.Cap_rows.resolve_ref ~scopes:env.fn_scopes ~mods:env.module_scopes env.fn_refs q)
  in
  let reach_memo : (string, string list) Hashtbl.t = Hashtbl.create 64 in
  let in_progress : (string, unit) Hashtbl.t = Hashtbl.create 16 in
  let rec stdlib_reach q =
    match Hashtbl.find_opt reach_memo q with
    | Some r -> r
    | None ->
      if Hashtbl.mem in_progress q then []  (* cycle: contribute nothing yet *)
      else begin
        Hashtbl.replace in_progress q ();
        let acc =
          List.fold_left
            (fun acc r -> if is_stdlib r then stdlib_reach r @ acc else acc)
            (body_caps q) (refs q)
        in
        Hashtbl.remove in_progress q;
        let r = March_caps.Cap_lattice.normalize acc in
        Hashtbl.replace reach_memo q r;
        r
      end
  in
  (is_stdlib, refs, stdlib_reach)

(* [fn_stdlib_mediated_caps env] maps a (user) function's capability key to
   the caps it reaches through the stdlib functions it references: a call of
   `Socket.connect` charges `IO.NetConnect` though the function calls no
   capability builtin itself.  The function's OWN body caps are not included
   (they are in [fn_own_capability_closures]).  `march caps` unions both. *)
let fn_stdlib_mediated_caps (env : env) : string -> string list =
  let (is_stdlib, refs, stdlib_reach) = stdlib_reach_fns env in
  fun q ->
    List.fold_left
      (fun acc r -> if is_stdlib r then stdlib_reach r @ acc else acc)
      [] (refs q)
    |> March_caps.Cap_lattice.normalize

let program_facts ~(entry_module : string) ?sites ?modules ?actors ?extra (env : env) : string list =
  Typecheck_facts.lines ~entry_module ?sites ?modules ?actors ?extra env

let check_stdlib_mediated_ceiling (env : env) (errors : Err.ctx)
    ~(entry_name : string) ~(entry_needs : string list)
    ~(module_spans : (string * Ast.span) list) : unit =
  (* [IO.Foreign]/[.Blocking] are emitted from the PRESENCE of an extern
     block, not an attributed call site — Check 5 already errors on an
     undeclared extern cap, and the `--compile` ceiling excludes them too. *)
  let is_foreign_cap c = c = "IO.Foreign" || c = "IO.Foreign.Blocking" in
  let (is_stdlib, refs, stdlib_reach) = stdlib_reach_fns env in
  (* Owner module of a qualified function name: its last-dot prefix, or the
     entry module for a bare name (the entry module's own functions are
     unprefixed, matching TIR's entry unwrap). *)
  let owner_of q =
    (* Mirror [Cap_attrib.owner_of] exactly, including the interface-impl case:
       an impl/interface-default method keys as `[Prefix.]Iface$Ty.method`, and
       the naive last-dot prefix would yield the SYNTHETIC module `Iface$Ty` —
       which no `needs` line can declare, so a correctly-declared program would
       get a spurious violation (masked today only by a downstream dummy-span
       filter — do not rely on that). The real owner is what precedes the
       mangled segment: the declaring module, or the entry module when nothing
       does. A user qname never contains `$`. *)
    if String.contains q '$' then
      let n =
        match String.index_opt q '$' with
        | Some j -> (
          match String.rindex_from_opt q j '.' with
          | Some i -> String.sub q 0 i
          | None -> "")
        | None -> q
      in
      if n = "" then entry_name else n
    else
      match String.rindex_opt q '.' with
      | Some i -> String.sub q 0 i
      | None -> entry_name
  in
  let declared m =
    if m = entry_name then entry_needs
    else Option.value ~default:[] (List.assoc_opt m env.module_caps)
  in
  let covered m c = List.exists (fun need -> cap_subsumes need c) (declared m) in
  let span_of m =
    Option.value ~default:Ast.dummy_span (List.assoc_opt m module_spans)
  in
  (* One (module, cap) per report.  A user function's OWN direct builtins are
     deliberately excluded (Check 1b already reports those); only the
     stdlib-mediated additions are attributed here, so the two checks never
     double-report the same cap. *)
  let reported : (string * string, unit) Hashtbl.t = Hashtbl.create 16 in
  (* Match `--compile`'s reachability exactly, or this over-reports on dead
     code.  [March_tir.Dce] roots reachability at `main` WHEN A `main` EXISTS
     (a function `main` never calls is genuinely dead and its stdlib-mediated
     use is pruned before [Cap_attrib] ever sees it); only a module WITHOUT a
     `main` falls back to treating every user function as a root (a library
     checked on its own — its public functions are its callable surface).  We
     mirror both: reachable-from-`main` when present, else all user functions.
     Getting this wrong is the difference between a strict subset and a false
     positive on a half-wired helper. *)
  let has_main =
    Hashtbl.fold
      (fun k _ found ->
         found || k = "main"
         || (String.length k > 5 && String.sub k (String.length k - 5) 5 = ".main"))
      env.fn_refs false
  in
  let reachable : (string, unit) Hashtbl.t = Hashtbl.create 64 in
  if has_main then begin
    let q = Queue.create () in
    let seed k =
      if not (Hashtbl.mem reachable k) then
        (Hashtbl.replace reachable k (); Queue.push k q)
    in
    (* Seed with the SAME unconditional roots [March_tir.Dce.root_names] keeps
       alongside `main`: the entry itself, module-level `let`s and
       `_migrate_state` functions (always-run setup effects). Missing any of
       these would silently drop a violation `--compile` still reports. *)
    Hashtbl.iter
      (fun k _ ->
         if k = "main"
            || (String.length k > 5 && String.sub k (String.length k - 5) 5 = ".main")
            || is_migrate_fn_name k
            || Hashtbl.mem env.ceiling_extra_roots k
         then seed k)
      env.fn_refs;
    while not (Queue.is_empty q) do
      let n = Queue.pop q in
      List.iter
        (fun r ->
           if not (Hashtbl.mem reachable r) then begin
             Hashtbl.replace reachable r ();
             Queue.push r q
           end)
        (refs n)
    done
  end;
  let is_reachable k = (not has_main) || Hashtbl.mem reachable k in
  let user_fns =
    Hashtbl.fold
      (fun k _ acc -> if is_stdlib k || not (is_reachable k) then acc else k :: acc)
      env.fn_refs []
  in
  List.iter
    (fun f ->
       let owner = owner_of f in
       let attributed =
         List.fold_left
           (fun acc r -> if is_stdlib r then stdlib_reach r @ acc else acc)
           [] (refs f)
       in
       List.iter
         (fun c ->
            if (not (is_foreign_cap c)) && not (covered owner c)
               && not (Hashtbl.mem reported (owner, c))
            then begin
              Hashtbl.replace reported (owner, c) ();
              let sp = span_of owner in
              let msg =
                Printf.sprintf
                  "Module `%s` uses `%s` but does not declare `needs %s`.\n\
                   help: add `needs %s` to the module body."
                  owner c c c
              in
              (* Only attach the machine-applicable fix when the owner's span is
                 real and in this file. A module absent from [module_spans] (a
                 cross-file dependency) falls back to [dummy_span]
                 (start_line = 0); inserting `needs` at line 0 of the ENTRY file
                 would write it into the wrong module — see the latent-trap note
                 in specs/todos/2026-08-14-cap-ceiling-under-check-needs-body-only-closure.md.
                 Under-deliver the fix there rather than mis-place it. *)
              if sp == Ast.dummy_span || sp.Ast.start_line <= 0 then
                Err.error ~code:Err.Code.cap_ceiling errors ~span:sp msg
              else
                (* Indent the inserted line to the owner's own declaration
                   column (the span points at its first `needs`/header), so a
                   nested module's fix lands at the right depth rather than a
                   hardcoded two spaces. *)
                let indent = String.make (max 0 (sp.Ast.start_col)) ' ' in
                Err.error_with_fix errors ~span:sp
                  ~code:(Err.Code.with_arg Err.Code.cap_ceiling c)
                  ~fix:(Err.FInsert { after_line = sp.Ast.start_line;
                                      text = indent ^ "needs " ^ c })
                  msg
            end)
         (March_caps.Cap_lattice.normalize attributed))
    user_fns

(** Reject a non-regular ("nested") datatype: one whose recursive mention
    of itself, directly or through other types of the same module, applies it
    to a GROWING argument, as in [type Nest(a) = Z(a) | S(Nest(List(a)))].
    Expanding such a type never reaches a fixed point — [Nest(Int)] needs
    [Nest(List(Int))], which needs [Nest(List(List(Int)))], … — and every
    compiled pass that synthesises per-instance code (deep drop, printing,
    equality) walked that chain forever: the compiler hung instead of
    reporting anything. Functions over such a type need polymorphic recursion,
    which HM already rejects (specs/lang/core-march-types.md), so the type
    could only be built, never traversed.

    The test expands each variant/record type of one module scope from its
    own parameters, substituting through constructor fields, and collects the
    instances of same-scope types it reaches. A regular type reaches finitely
    many instances whose nesting stays bounded; a non-regular one keeps
    producing deeper ones, and is reported once it passes [depth_limit] (far
    beyond anything a regular declaration reaches: an instance is at most
    as deep as the deepest field type plus the starting parameters).
    specs/progress/2026-10-12-nonregular-type-compiler-hang.md *)
let check_nonregular_types (errors : Err.ctx) (decls : Ast.decl list) : unit =
  let rec depth (t : Ast.ty) : int =
    match t with
    | Ast.TyCon (_, args) | Ast.TyTuple args ->
      1 + List.fold_left (fun m a -> max m (depth a)) 0 args
    | Ast.TyArrow (a, b) | Ast.TyNatOp (_, a, b) -> 1 + max (depth a) (depth b)
    | Ast.TyRecord fs -> 1 + List.fold_left (fun m (_, a) -> max m (depth a)) 0 fs
    | Ast.TyLinear (_, a) | Ast.TyScoped a | Ast.TyNeeds (a, _) | Ast.TyRefine (a, _, _) -> depth a
    | Ast.TyVar _ | Ast.TyNat _ | Ast.TyChan _ -> 1
  in
  let rec subst (s : (string * Ast.ty) list) (t : Ast.ty) : Ast.ty =
    match t with
    | Ast.TyVar n -> (match List.assoc_opt n.Ast.txt s with Some r -> r | None -> t)
    | Ast.TyCon (n, args) -> Ast.TyCon (n, List.map (subst s) args)
    | Ast.TyTuple args -> Ast.TyTuple (List.map (subst s) args)
    | Ast.TyArrow (a, b) -> Ast.TyArrow (subst s a, subst s b)
    | Ast.TyRecord fs -> Ast.TyRecord (List.map (fun (n, a) -> (n, subst s a)) fs)
    | Ast.TyLinear (l, a) -> Ast.TyLinear (l, subst s a)
    | Ast.TyScoped a -> Ast.TyScoped (subst s a)

    | Ast.TyNeeds (a, es) -> Ast.TyNeeds (subst s a, es)
    | Ast.TyRefine (a, b, p) -> Ast.TyRefine (subst s a, b, p)
    | Ast.TyNatOp (o, a, b) -> Ast.TyNatOp (o, subst s a, subst s b)
    | Ast.TyNat _ | Ast.TyChan _ -> t
  in
  let rec check_scope (decls : Ast.decl list) =
    let types : (string, string list * Ast.ty list) Hashtbl.t = Hashtbl.create 8 in
    let order = ref [] in
    List.iter (fun (d : Ast.decl) ->
        match d with
        | Ast.DType (_, name, params, td, _)
        | Ast.DAlwaysLinearType (_, _, name, params, td, _) ->
          let fields = match td with
            | Ast.TDVariant vs -> List.concat_map (fun (v : Ast.variant) -> v.var_args) vs
            | Ast.TDRecord fs -> List.map (fun (f : Ast.field) -> f.fld_ty) fs
            | Ast.TDAlias _ -> []
          in
          (match td with
           | Ast.TDAlias _ -> ()
           | _ ->
             Hashtbl.replace types name.Ast.txt
               (List.map (fun (p : Ast.name) -> p.Ast.txt) params, fields);
             order := (name, params) :: !order)
        | Ast.DMod (_, _, inner, _) -> check_scope inner
        | _ -> ()) decls;
    let depth_limit = 32 and instance_limit = 512 in
    List.iter (fun ((name : Ast.name), (params : Ast.name list)) ->
        (* The instances of same-scope types reachable from [name(params)]. *)
        let seen = Hashtbl.create 16 in
        let grows = ref None in
        let rec visit (t : Ast.ty) =
          if !grows = None then
            match t with
            | Ast.TyCon (n, args) when Hashtbl.mem types n.Ast.txt ->
              List.iter visit args;
              let key = Ast.show_ty t in
              if !grows = None && not (Hashtbl.mem seen key) then begin
                if depth t > depth_limit || Hashtbl.length seen > instance_limit then
                  grows := Some t
                else begin
                  Hashtbl.add seen key ();
                  let (ps, fields) = Hashtbl.find types n.Ast.txt in
                  if List.length ps = List.length args then
                    List.iter (fun f -> visit (subst (List.combine ps args) f)) fields
                end
              end
            | Ast.TyCon (_, args) | Ast.TyTuple args -> List.iter visit args
            | Ast.TyArrow (a, b) | Ast.TyNatOp (_, a, b) -> visit a; visit b
            | Ast.TyRecord fs -> List.iter (fun (_, a) -> visit a) fs
            | Ast.TyLinear (_, a) | Ast.TyScoped a | Ast.TyNeeds (a, _) | Ast.TyRefine (a, _, _) -> visit a
            | Ast.TyVar _ | Ast.TyNat _ | Ast.TyChan _ -> ()
        in
        visit (Ast.TyCon (name, List.map (fun p -> Ast.TyVar p) params));
        match !grows with
        | None -> ()
        | Some _ ->
          Err.error ~code:Err.Code.nonregular_type errors ~span:name.Ast.span
            (Printf.sprintf
               "type `%s` refers to itself at a growing type argument, which \
                is not supported\n\
                Polymorphic recursion through a type (a nested datatype such \
                as `type Nest(a) = Z(a) | S(Nest(List(a)))`) has no finite \
                set of instances to compile, and no function could walk it: \
                a recursive call at a different type is rejected. Make the \
                recursive mention use `%s`'s own parameters, e.g. \
                `%s`."
               name.Ast.txt name.Ast.txt
               (Ast.show_ty (Ast.TyCon (name, List.map (fun p -> Ast.TyVar p) params)))))
      (List.rev !order)
  in
  check_scope decls

(** Every `always_linear type` declared anywhere in [decls], as the bare name
    plus the module-qualified name, spelled exactly as [check_decl]'s
    [DAlwaysLinearType] arm spells them — a nested module qualifies with its
    OWN bare name, because that is what [check_decl] sets [current_module] to.

    Pass 1 seeds these so linearity does not depend on declaration order.
    [env.always_linear_types] was written only by [check_decl], mid-fold, so a
    function checked BEFORE the declaration saw an ordinary type and lost both
    halves of the guarantee — reuse and must-use — with the program silently
    accepted, top-level as much as nested. The pass-1 type prebind could not
    cover it: its arm matches [DType] and [DAlwaysLinearType] together and
    registers arity, names and constructors, never the linearity. See
    specs/todos/2026-09-11-always-linear-registry-is-declaration-ordered.md. *)
let rec always_linear_names ~(modname : string) (decls : Ast.decl list) : string list =
  List.concat_map
    (fun (d : Ast.decl) ->
       match d with
       | Ast.DAlwaysLinearType (lin, _, name, _, _, _) ->
         let bare = name.Ast.txt in
         let qual = if modname = "" then bare else modname ^ "." ^ bare in
         let names = if bare = qual then [ bare ] else [ bare; qual ] in
         (match lin with
          | Ast.Affine -> List.map always_affine_key names
          | _ -> names)
       | Ast.DMod (mname, _, inner, _) ->
         always_linear_names ~modname:mname.Ast.txt inner
       | _ -> [])
    decls

(** Every derived Json decoder in [decls] (the [JsonFrom] impl [derive Json]
    expands to), as (declaring-module-qualified type name, derive site).
    The qualified name resolves the derive's bare type name the way the
    desugarer's derive expansion does: the innermost enclosing level that
    declares it.  The entry module's own top level is the empty path, so its
    types keep their bare name. *)
let collect_json_derive_sites (decls : Ast.decl list) : (string * Ast.span) list =
  let acc = ref [] in
  let rec walk path scopes decls =
    let here = List.filter_map (function
        | Ast.DType (_, n, _, _, _) -> Some n.Ast.txt
        | _ -> None) decls in
    let scopes = (path, here) :: scopes in
    List.iter (function
        | Ast.DImpl (idef, sp) when idef.Ast.impl_iface.txt = "JsonFrom" ->
          (match idef.Ast.impl_ty with
           | Ast.TyCon (n, _) ->
             let name = n.Ast.txt in
             let qual =
               if String.contains name '.' then name
               else match List.find_opt (fun (_, ts) -> List.mem name ts) scopes with
                 | Some (p, _) when p <> "" -> p ^ "." ^ name
                 | _ -> name
             in
             acc := (qual, sp) :: !acc
           | _ -> ())
        | Ast.DMod (n, _, inner, _) ->
          walk (if path = "" then n.Ast.txt else path ^ "." ^ n.Ast.txt) scopes inner
        | _ -> ()) decls
  in
  walk "" [] decls;
  List.rev !acc

(** Reject two DIFFERENT types with the same short name that both
    [derive Json] (owner decision 2026-10-11,
    specs/todos/2026-10-03-derive-json-same-short-name-two-modules.md).

    The typechecker canonicalizes a nested-module type to its bare name, so
    [from_json]'s result-type dispatch cannot tell [A.Note] from [B.Note]: the
    interpreter decoded with the wrong codec and the compiled backend failed as
    an ambiguous interface call.  Until nested-module types get their own
    identity, the program is a compile error naming both types and both
    derive sites.  Only one of the two deriving Json is fine: there is then
    only one codec to find.

    [seed] holds the sites a seeding env (the stdlib) already saw; a collision
    entirely inside the seed was that check's to report, so only a pair with
    at least one [own] site is reported here, at the [own] site. *)
let check_json_derive_collisions errors ~(seed : (string * Ast.span) list)
    ~(own : (string * Ast.span) list) : unit =
  let short q =
    match String.rindex_opt q '.' with
    | Some i -> String.sub q (i + 1) (String.length q - i - 1)
    | None -> q
  in
  let seen = ref seed in
  List.iter (fun ((q, sp) as site) ->
      (* Two colliding VARIANT types have their own identities
         ([Typecheck_nominal]), so [from_json]'s dispatch names the right
         codec: only a pair involving a type without one (a record) is
         still ambiguous. *)
      let distinct q q' =
        (* [q] is entry-relative; a reserved name's top-level identity is
           entry-qualified ([Typecheck_nominal.identity_of_path_name]). *)
        let id = Typecheck_nominal.identity_of_path_name in
        Typecheck_nominal.is_identity (id q) && Typecheck_nominal.is_identity (id q') in
      (match List.find_opt (fun (q', _) ->
           q' <> q && short q' = short q && not (distinct q q')) !seen with
       | Some (q', sp') ->
         (* A type inside a generated `<Name>_Msg` module (the message type an
            `@[endpoints] protocol` or actor declares) is named by what
            generated it, not by the generated module's name. *)
         let describe q =
           match String.rindex_opt q '.' with
           | Some i ->
             let m = String.sub q 0 i in
             let m = match String.rindex_opt m '.' with
               | Some j -> String.sub m (j + 1) (String.length m - j - 1)
               | None -> m in
             let k = String.length m in
             if k > 4 && String.sub m (k - 4) 4 = "_Msg" then
               Printf.sprintf "the message type `%s` generated for `%s`" (short q)
                 (String.sub m 0 (k - 4))
             else "`" ^ q ^ "`"
           | None -> "`" ^ q ^ "`"
         in
         Err.report errors
           { Err.severity = Err.Error; span = sp;
             message = Printf.sprintf
                 "Two different types named `%s` both derive Json: %s (here) \
                  and %s (at %s:%d:%d).\n\
                  `from_json` picks its decoder by the result type's short name, \
                  so it cannot tell these two apart and would decode with the \
                  wrong one. Rename one of the types, or derive Json for only \
                  one of them."
                 (short q) (describe q) (describe q')
                 sp'.Ast.file sp'.Ast.start_line sp'.Ast.start_col;
             labels = [{ Err.lbl_span = sp';
                         Err.lbl_message =
                           Printf.sprintf "%s derives Json here"
                             (String.capitalize_ascii (describe q')) }];
             notes = [];
             code = Err.Code.json_derive_name_collision; fix = None }
       | None -> ());
      seen := !seen @ [site]) own

(** Reject an `alias Path, as: B` whose name [B] is also a module declared in
    the same scope (`mod B do ... end`).  The interpreter resolved `B.g` to
    the declared module and the compiled build to the alias target, so one
    program printed two answers
    (specs/progress/2026-10-30-interpreter-compiler-name-resolution-diverge.md).
    Stdlib declarations are not checked. *)
let check_alias_shadows_module errors (decls : Ast.decl list) : unit =
  let rec walk decls =
    let mods = List.filter_map (function
        | Ast.DMod (n, _, _, sp) -> Some (n.Ast.txt, sp)
        | _ -> None) decls in
    List.iter (function
        | Ast.DAlias (ad, sp) when not (Typecheck_builtins.span_is_stdlib sp) ->
          let short = ad.Ast.alias_name.Ast.txt in
          (match List.assoc_opt short mods with
           | Some msp ->
             let target = String.concat "." (List.map (fun (n : Ast.name) -> n.Ast.txt) ad.Ast.alias_path) in
             if target <> short then
               Err.report errors
                 { Err.severity = Err.Error; span = ad.Ast.alias_name.Ast.span;
                   message = Printf.sprintf
                       "This alias names `%s` as `%s`, but this module also declares a module `%s`.\n\
                        A reference like `%s.f` could mean either one. Pick a different alias \
                        name, or rename the module."
                       target short short short;
                   labels = [{ Err.lbl_span = msp;
                               Err.lbl_message = Printf.sprintf "module `%s` is declared here" short }];
                   notes = [];
                   code = Err.Code.alias_shadows_module; fix = None }
           | None -> ())
        | Ast.DMod (_, _, inner, sp) when not (Typecheck_builtins.span_is_stdlib sp) -> walk inner
        | _ -> ()) decls
  in
  walk decls

(** The [nonexhaustive_match_spans] of the last [check_module_core] run,
    guarded matches included (see [check_exhaustiveness]).  Read only by
    [--reflect-report]'s R5 (lib/refinecheck/refine_reflect.ml): the driver's
    [--check] path keeps no env to read them from. *)
let last_nonexhaustive_match_spans : Ast.span list ref = ref []

(* Filled in below, where the capture pass is in scope ([check_capture_escapes]). *)
let capture_escape_hook : (raise_on_failure:bool -> env -> Err.ctx -> Ast.decl list -> unit) ref =
  ref (fun ~raise_on_failure:_ _ _ _ -> ())

(** Report each function stored in a record field (see [field_fn_values])
    whose parameter count differs from the one argument count every call of
    that field applies it with.  Fields called with mixed counts, or never
    called, are not checked. *)
let check_field_call_arities (errors : Err.ctx) =
  let plural k = if k = 1 then "" else "s" in
  List.iter (fun (key, fname, what, n, span) ->
      match List.sort_uniq compare (Hashtbl.find_all field_call_arities (key, fname)) with
      | [ m ] when m <> n ->
        let vars = List.init m (fun i -> String.make 1 (Char.chr (97 + i mod 26))) in
        let hint =
          if m >= 2 then
            Printf.sprintf
              "March functions are not curried: `%s -> …` in the field's \
               type is called as one function of %d arguments, not one \
               argument at a time.\nPass a function of %d parameters:\n    \
               fn (%s) -> …" (String.concat " -> " vars) m m
              (String.concat ", " vars)
          else if n >= 2 then
            Printf.sprintf
              "Every call applies `%s` to one argument at a time (a curried \
               function), and March has no partial application.\nPass a \
               curried function instead:\n    fn %s -> …" fname
              (String.concat " -> fn "
                 (List.init n (fun i -> String.make 1 (Char.chr (97 + i mod 26)))))
          else
            Printf.sprintf
              "March functions are not curried: a function is always called \
               with exactly its own number of arguments.\nPass a function \
               of %d parameter%s." m (plural m) in
        Err.report errors
          { Err.severity = Err.Error; span;
            message = Printf.sprintf
                "%s takes %d argument%s, but the record field `%s` is called \
                 with %d argument%s.\n%s"
                what n (plural n) fname m (plural m) hint;
            labels = []; notes = [];
            code = Err.Code.callback_arity_mismatch; fix = None }
      | _ -> ())
    (List.rev !field_fn_values)

(** The identities a stdlib env gave its colliding variants: every
    module-qualified [ci_type] whose short name two or more such types share
    ([Typecheck_nominal.compute] gives a type an identity only then), with
    its arity. *)
let stdlib_identities_of_ctors (ctors : ctor_info list StrMap.t) : (string * int) list =
  let by_short : (string, (string * int) list) Hashtbl.t = Hashtbl.create 16 in
  StrMap.iter (fun _ cis ->
      List.iter (fun (ci : ctor_info) ->
          if String.contains ci.ci_type '.' && not ci.ci_is_actor_msg then begin
            let short = Typecheck_nominal.short_of ci.ci_type in
            let l = Option.value ~default:[] (Hashtbl.find_opt by_short short) in
            if not (List.mem_assoc ci.ci_type l) then
              Hashtbl.replace by_short short ((ci.ci_type, List.length ci.ci_params) :: l)
          end) cis) ctors;
  Hashtbl.fold (fun _ l acc -> if List.length l >= 2 then l @ acc else acc) by_short []
  |> List.sort compare

(** The stdlib's own type identities and the answers for type names written
    in stdlib files ([Typecheck_nominal.stdlib_identities], [stdlib_refs]),
    as the last check WITHOUT a seed env left them.  A seeded check never
    walks the stdlib, so it takes them from here.  Every check of the stdlib
    sets this; a loader of a Marshal-cached stdlib env sets it from the
    cache, stored beside the env. *)
type stdlib_seed = {
  seed_ids : (string * int) list;
  seed_refs : (Ast.span * string) list;
}
let stdlib_seed : stdlib_seed ref = ref { seed_ids = []; seed_refs = [] }

(** What [check_module_core] reads of its seed before it needs the seed's
    whole environment.  With a dependency layer the environment comes out of
    the layer, and a caller that hands the seed over lazily ([?seed]) never
    loads the stdlib's own; these few fields are all the check still needs
    from it.  [seed_summary_of] is the only producer. *)
type seed_summary = {
  ss_variant_types : string list;
  (** The bare type names the seed's constructors belong to. *)
  ss_identities : (string * int) list;       (** [stdlib_identities_of_ctors] *)
  ss_record_names : (string * Typecheck_types.record_name option) list;
  ss_json_derive_sites : (string * Ast.span) list;
  ss_current_module : string;
  ss_enclosing_package : string;
  ss_own_records : string list;
}

let seed_summary_of (se : env) : seed_summary =
  let seen : (string, unit) Hashtbl.t = Hashtbl.create 64 in
  StrMap.iter (fun _ cis ->
      List.iter (fun (ci : ctor_info) ->
          if not (String.contains ci.ci_type '.') then
            Hashtbl.replace seen ci.ci_type ()) cis) se.ctors;
  { ss_variant_types = List.sort compare (Hashtbl.fold (fun t () acc -> t :: acc) seen []);
    ss_identities = stdlib_identities_of_ctors se.ctors;
    ss_record_names = se.record_names_snapshot;
    ss_json_derive_sites = se.json_derive_sites;
    ss_current_module = se.current_module;
    ss_enclosing_package = se.enclosing_package;
    ss_own_records = se.own_records }

(* ── The dependency typecheck layer ───────────────────────────────────────
   specs/features/typecheck-layer.md.  A project's dependencies do not change
   between edits of its own modules, so [check_module_core] can check them
   once, on the stdlib seed, and store the state that check ended in.  The
   functions here say what that state is ([layer_capture], [layer_install]),
   what it depends on ([layer_key]) and when a program cannot be split
   ([layer_ineligible]).  test/test_typecheck_layer.ml pins that every
   module-level table pass 2 fills is in the state. *)

(** Why this program's dependency modules [l] cannot be checked ahead of the
    rest [r], or [None].  A layer is checked with only the stdlib and [l] in
    scope, so nothing in it may name a project module. *)
let layer_ineligible ~(entry : string) ~(groups : (string * int * bool * string list) list)
    (l : Ast.decl list) (r : Ast.decl list) : string option =
  let mod_name = function Ast.DMod (n, _, _, _) -> Some n.Ast.txt | _ -> None in
  let l_names = List.filter_map mod_name l and r_names = List.filter_map mod_name r in
  let set ns = List.fold_left (fun s n -> StringSet.add n s) StringSet.empty ns in
  let dup =
    let rec go seen = function
      | [] -> None
      | n :: rest -> if StringSet.mem n seen then Some n else go (StringSet.add n seen) rest in
    go StringSet.empty (l_names @ r_names) in
  let l_set = set l_names in
  let mixed =
    List.find_map (fun (_, _, _, members) ->
        match List.partition (fun n -> StringSet.mem n l_set) members with
        | dep :: _, other :: _ -> Some (dep, other)
        | _ -> None) groups in
  match dup, mixed with
  | Some n, _ -> Some (Printf.sprintf "two modules are named `%s`" n)
  | None, Some (dep, other) ->
    Some (Printf.sprintf
            "dependency module `%s` and `%s`, which is not a dependency, depend on each other"
            dep other)
  | None, None ->
    let outside = set (entry :: r_names) in
    let within = StringSet.union outside (set l_names) in
    let found = ref None in
    List.iter (function
        | Ast.DMod (n, _, decls, _) when !found = None ->
          let refs = module_refs_in_decls ~within ~deep:true decls in
          (match StringSet.choose_opt (StringSet.inter refs outside) with
           | Some target ->
             found := Some (Printf.sprintf
               "dependency module `%s` refers to `%s`, which is not a dependency"
               n.Ast.txt target)
           | None -> ())
        | _ -> ()) l;
    !found

(** The check's half of the layer key: everything the check of the
    dependency modules [l] reads that is not fixed by the driver's half (the
    compiler, the stdlib seed, the command line and environment, the files'
    identities).  That is [l] itself with its spans, and what the whole
    program contributes before pass 1: the order the whole program's
    dependency ordering puts [l] in ([l_order]), the entry module's name and the
    context fields derived from it, the next type-variable id, the nominal
    identities ([Typecheck_nominal.layer_key_view]), the private
    constructors, and the driver-set cells pass 2 reads. *)
let layer_key ~(m : Ast.module_) ~(l : Ast.decl list) ~(l_order : string list)
    ~(r : Ast.decl list) ~(seed : seed_summary) : string =
  let project_files : (string, unit) Hashtbl.t = Hashtbl.create 64 in
  List.iter (fun d ->
      let f = Typecheck_layer.decl_file d in
      if f <> "" then Hashtbl.replace project_files f ()) r;
  let d x = Digest.to_hex (Digest.string (Marshal.to_string x [])) in
  String.concat "\n"
    [ "entry " ^ m.Ast.mod_name.txt;
      "ctx " ^ d ( own_records_in ~outer:[] m.Ast.mod_decls,
                   always_linear_names ~modname:m.Ast.mod_name.txt m.Ast.mod_decls,
                   seed.ss_current_module, seed.ss_enclosing_package, seed.ss_own_records );
      "counter " ^ string_of_int !Typecheck_types._counter;
      "decls " ^ (if Sys.getenv_opt "MARCH_TYPECHECK_LAYERS_TEST_WEAK_KEY" = Some "decls"
                  then "-"   (* test/test_typecheck_layer.ml: a key that misses an input *)
                  else d l);
      "order " ^ String.concat "," l_order;
      "nominal " ^ Typecheck_nominal.layer_key_view ~project_file:(Hashtbl.mem project_files);
      "private-ctors " ^ d (Typecheck_layer.tbl_sorted program_private_ctors);
      (* Tables the check reads that no check resets: what desugaring every
         module of the program put there, and whatever an earlier check in
         this process left. *)
      "history " ^ d ( Typecheck_layer.tbl_sorted variant_ctor_order,
                       Typecheck_layer.tbl_sorted Typecheck_unify.cap_result_rhs,
                       Typecheck_layer.tbl_sorted March_ast.Session_term.typecheck_views,
                       Typecheck_layer.tbl_sorted March_ast.Protocol_states.table,
                       Typecheck_layer.tbl_sorted March_ast.Protocol_states.calls,
                       Typecheck_layer.tbl_sorted March_ast.Protocol_states.protocols,
                       Typecheck_layer.tbl_sorted March_desugar.Desugar_endpoints.step_spans,
                       Typecheck_layer.tbl_sorted March_desugar.Desugar_endpoints.emitted );
      "config " ^ d ( !Typecheck_builtins.stdlib_source_files, !Typecheck_builtins.stdlib_roots,
                      !cap_strict_ceiling, !proof_based_panic_surface, !test_build,
                      !dump_role_authority, !Capture.lint_bare_callbacks <> None ) ]

(** The state the check of the dependency modules ended in, as one value:
    [Marshal] keeps the sharing between the environment, the type map and the
    side tables (a type variable in a scheme is the same cell as in the type
    map entries that mention it), which the rest of the check relies on.
    Every module-level table pass 1 or pass 2 writes and a later step reads
    is here.  A table that only an end-of-check sweep fills (the JSON and
    Vault dispatch tables, the dependency-grant proofs, the capability rows)
    is not: the sweeps run after [layer_install], over the installed state. *)
let layer_capture ~(seed_vars : scheme StrMap.t) (e : env) =
  let open Typecheck_layer in
  ( ( e, seed_vars, !Typecheck_types._counter,
      tbl_dump Typecheck_types._tvar_names, !Typecheck_types._tvar_ctr,
      tbl_dump Typecheck_types._record_names ),
    ( !untyped_reply_handlers, !untyped_form_actors, !untyped_form_calls,
      tbl_dump variant_ctor_order ),
    ( tbl_dump cap_module_let_names, tbl_dump cap_fn_leaves, !cap_discard_sites,
      tbl_dump cap_block_tail_leaves ),
    ( tbl_dump stdlib_only_call_spans, tbl_dump field_access_keys,
      tbl_dump field_call_arities, !field_fn_values ),
    ( tbl_dump record_home_defs, tbl_dump Typecheck_unify.cap_result_rhs,
      tbl_dump Typecheck_nominal.used_use_spans ),
    ( !order_placeholders, tbl_dump order_ph_by_short, !order_prebound ),
    ( tbl_dump March_ast.Session_term.typecheck_views,
      tbl_dump March_ast.Protocol_states.protocols ) )

(** Put a stored layer's state in place and return the environment to go on
    from, with the layer's own diagnostic list (see the end of
    [check_module_core]) and the seed's own bindings, which the layer was
    built on.  [errors] takes the layer's diagnostics. *)
let layer_install ~(errors : Err.ctx) (blob : string) : env * Err.ctx * scheme StrMap.t =
  let open Typecheck_layer in
  let ( ( e, seed_vars, counter, tvar_names, tvar_ctr, record_names ),
        ( reply_handlers, form_actors, form_calls, ctor_order ),
        ( let_names, fn_leaves, discard_sites, tail_leaves ),
        ( only_call_spans, access_keys, call_arities, fn_values ),
        ( home_defs, result_rhs, use_spans ),
        ( placeholders, ph_by_short, prebound ),
        ( session_views, protocols ) ) = Marshal.from_string blob 0 in
  if counter > !Typecheck_types._counter then Typecheck_types._counter := counter;
  tbl_load Typecheck_types._tvar_names tvar_names;
  Typecheck_types._tvar_ctr := tvar_ctr;
  tbl_load Typecheck_types._record_names record_names;
  untyped_reply_handlers := reply_handlers;
  untyped_form_actors := form_actors;
  untyped_form_calls := form_calls;
  tbl_load variant_ctor_order ctor_order;
  tbl_load cap_module_let_names let_names;
  tbl_load cap_fn_leaves fn_leaves;
  cap_discard_sites := discard_sites;
  tbl_load cap_block_tail_leaves tail_leaves;
  tbl_load stdlib_only_call_spans only_call_spans;
  tbl_load field_access_keys access_keys;
  tbl_load field_call_arities call_arities;
  field_fn_values := fn_values;
  tbl_load record_home_defs home_defs;
  tbl_load Typecheck_unify.cap_result_rhs result_rhs;
  tbl_load Typecheck_nominal.used_use_spans use_spans;
  order_placeholders := placeholders;
  tbl_load order_ph_by_short ph_by_short;
  order_prebound := prebound;
  tbl_load March_ast.Session_term.typecheck_views session_views;
  tbl_load March_ast.Protocol_states.protocols protocols;
  (* The capability tables came in as new objects: no solve of the closure
     memoised before this point describes them. *)
  incr cap_solve_generation;
  let (layer_ctx : Err.ctx) = e.errors in
  errors.Err.diagnostics <- layer_ctx.Err.diagnostics;
  ({ e with errors }, layer_ctx, seed_vars)


(* ── The module store ─────────────────────────────────────────────────────
   specs/features/typecheck-module-store.md.  On top of an installed layer, the
   result of checking each group of project modules is kept too, and a group is
   checked again only if its source changed or something its check can read did.

   What a group's check can read is
   - its own source, with positions;
   - everything the layer's key names (the dependencies, flags, environment);
   - the flat namespace of types, constructors, interfaces and impls
     ([module_world]): one change there and every group is checked again;
   - the interface of the modules it mentions ([module_interface]);
   - what the modules before it left for everyone ([module_global]), and
     whether any of them declares a capability it `needs` (Check 2 of
     [check_module_needs] asks that of every module, imported or not).

   What it leaves behind is the change to the environment
   ([Typecheck_modstore.env_delta]), its writes to the shared tables
   ([Typecheck_journal]), and what it added to the shared lists.  Both lists
   are spelled out here; test/test_typecheck_layer.ml fails on a cell of the
   typechecker that neither the layer nor this section accounts for. *)

module MS = Typecheck_modstore

(* How a table takes part.  [Merging]: see [Typecheck_journal.merging].
   [Never]: a group that writes to it is not stored. *)
type store_table_kind = Plain | Merging | Never

type store_table = {
  st_name : string;
  st_kind : store_table_kind;
  st_tbl : (Obj.t, Obj.t) Stdlib.Hashtbl.t;
  st_visit : MS.coder -> Typecheck_journal.op -> unit;  (** its type variables *)
}

(* MARCH_TYPECHECK_MODULES_TEST_OMIT=<part>[,<part>]: leave a part out of the
   keys and hashes below.  test/test_typecheck_modules.ml shows with it that each part is
   needed: without it a stale result is used, and the verify mode sees it. *)
let store_omits (part : string) : bool =
  match Sys.getenv_opt "MARCH_TYPECHECK_MODULES_TEST_OMIT" with
  | None -> false
  | Some parts -> List.mem part (String.split_on_char ',' parts)

let store_tables (e : env) : store_table list =
  let open Typecheck_journal in
  let t ?(kind = Plain) name ?(visit = fun _ _ -> ()) (h : (_, _) Stdlib.Hashtbl.t) =
    { st_name = name; st_kind = kind; st_tbl = Obj.magic h; st_visit = visit } in
  let value f c = function
    | Replace (_, v) | Add (_, v) -> f c (Obj.obj v) | Remove _ -> () in
  let key_is_id c op = MS.code_field c (Obj.repr op) in
  [ t "type_map" e.type_map ~visit:(value MS.visit_ty);
    t "inst_witnesses" e.inst_witnesses
      ~visit:(value (fun c ((ids, ts) : int list * ty list) ->
          MS.visit_ids c ids; List.iter (MS.visit_ty c) ts));
    t "scheme_witnesses" e.scheme_witnesses
      ~visit:(fun c op ->
          (match op with
           | Replace (k, _) | Add (k, _) | Remove k -> MS.visit_ids c (Obj.obj k));
          value (fun c ((cs, t) : constraint_ list * ty) ->
              List.iter (MS.visit_constraint c) cs; MS.visit_ty c t) c op);
    t "linear_generic_uses" e.linear_generic_uses
      ~visit:(value (fun c ((_, ids, ts, t, _) : string * int list * ty list * ty * bool) ->
          MS.visit_ids c ids; List.iter (MS.visit_ty c) ts; MS.visit_ty c t));
    t "linear_ok_ids" e.linear_ok_ids ~visit:key_is_id;
    t "_tvar_names" Typecheck_types._tvar_names ~visit:key_is_id;
    t "actor_init_sigs" e.actor_init_sigs
      ~visit:(value (fun c (l : (string * ty) list) -> List.iter (fun (_, t) -> MS.visit_ty c t) l));
    t "decl_sites" e.decl_sites; t "vault_calls" e.vault_calls; t "pat_spans" e.pat_spans;
    t "actor_names" e.actor_names;
    t "cap_closures" e.cap_closures ~kind:Merging;
    t "own_cap_closures" e.own_cap_closures ~kind:Merging;
    t "body_cap_closures" e.body_cap_closures ~kind:Merging;
    t "fn_refs" e.fn_refs ~kind:Merging;
    t "fn_row_bodies" e.fn_row_bodies ~kind:Merging;
    t "module_scopes" e.module_scopes ~kind:Merging;
    t "stdlib_fns" e.stdlib_fns; t "net_dest_params" e.net_dest_params;
    t "ceiling_extra_roots" e.ceiling_extra_roots; t "fn_scopes" e.fn_scopes;
    t "fn_grant_points" e.fn_grant_points; t "scoped_params" e.scoped_params;
    t "fn_bound_points" e.fn_bound_points; t "restrict_owners" e.restrict_owners;
    t "edge_module_roots" e.edge_module_roots;
    t "variant_ctor_order" variant_ctor_order; t "cap_module_let_names" cap_module_let_names;
    t "cap_fn_leaves" cap_fn_leaves; t "cap_block_tail_leaves" cap_block_tail_leaves;
    t "stdlib_only_call_spans" stdlib_only_call_spans; t "field_access_keys" field_access_keys;
    t "field_call_arities" field_call_arities;
    t "cap_result_rhs" Typecheck_unify.cap_result_rhs;
    t "used_use_spans" Typecheck_nominal.used_use_spans;
    (* A granted package's code, the stdlib's own declarations and protocols:
       not what an ordinary project module writes. *)
    t "grant_owners" e.grant_owners ~kind:Never; t "grant_module_pkgs" e.grant_module_pkgs ~kind:Never;
    t "role_grants" e.role_grants ~kind:Never;
    t "stdlib_internal_actors" e.stdlib_internal_actors ~kind:Never;
    t "stdlib_internal_fns" e.stdlib_internal_fns ~kind:Never;
    t "typecheck_views" March_ast.Session_term.typecheck_views ~kind:Never;
    t "order_ph_by_short" order_ph_by_short ~kind:Never;
    t "record_home_defs" record_home_defs ~kind:Never;
    t "program_private_ctors" program_private_ctors ~kind:Never ]

(* A shared list that a check only adds to. *)
type store_list = {
  sl_name : string;
  sl_get : unit -> Obj.t list;
  sl_set : Obj.t list -> unit;
  sl_visit : MS.coder -> Obj.t -> unit;
}

let store_lists (e : env) : store_list list =
  let l name ?(visit = fun _ _ -> ()) (r : _ list ref) =
    let r : Obj.t list ref = Obj.magic r in
    { sl_name = name; sl_get = (fun () -> !r); sl_set = (fun v -> r := v);
      sl_visit = (fun c o -> visit c (Obj.obj o)) } in
  [ l "refs" e.refs; l "nonexhaustive_match_spans" e.nonexhaustive_match_spans;
    l "cap_dict_decl_sites" e.cap_dict_decl_sites; l "cap_dict_sites" e.cap_dict_sites;
    l "cap_impl_sites" e.cap_impl_sites
      ~visit:(fun c ((_, a, b, _, _) : Ast.span * ty * ty * bool * string) ->
          MS.visit_ty c a; MS.visit_ty c b);
    l "mint_cap_sites" e.mint_cap_sites
      ~visit:(fun c ((_, t, _, _) : Ast.span * ty * bool * string) -> MS.visit_ty c t);
    l "node_send_sites" e.node_send_sites
      ~visit:(fun c ((_, _, t) : Ast.span * string * ty) -> MS.visit_ty c t);
    l "json_codecs" e.json_codecs ~visit:MS.visit_ty;
    l "json_cap_sites" e.json_cap_sites
      ~visit:(fun c ((_, t, _) : Ast.span * ty * string) -> MS.visit_ty c t);
    l "deferred_check4" e.deferred_check4; l "deferred_unused_needs" e.deferred_unused_needs;
    l "deprecated_fns" e.deprecated_fns
      ~visit:(fun c ((s, _, _) : scheme * Ast.span * string) -> MS.visit_scheme c s);
    l "untyped_reply_handlers" untyped_reply_handlers;
    l "untyped_form_actors" untyped_form_actors
      ~visit:(fun c (a : untyped_form_actor) -> MS.visit_ty c a.ufa_state);
    l "untyped_form_calls" untyped_form_calls;
    l "field_fn_values" field_fn_values ]

(* The declarations that live in the flat namespace, without the bodies of an
   actor's handlers and an impl's methods: what a module sees of another it may
   not even mention.  Positions are left out. *)
let module_world ~(siblings : StringSet.t) (decls : Ast.decl list) : string =
  let b = Buffer.create 65536 in
  let add v = MS.add_raw b (Obj.repr v); Buffer.add_char b '\n' in
  let fn_head (d : Ast.fn_def) =
    (d.Ast.fn_name, d.Ast.fn_vis, d.Ast.fn_attrs, d.Ast.fn_ret_ty, d.Ast.fn_bounds, d.Ast.fn_needs,
     List.map (fun (c : Ast.fn_clause) -> c.Ast.fc_params) d.Ast.fn_clauses) in
  let rec go (d : Ast.decl) = match d with
    | Ast.DFn _ | Ast.DLet _ | Ast.DUse _ | Ast.DAlias _ | Ast.DNeeds _ | Ast.DTest _
    | Ast.DDescribe _ | Ast.DSetup _ | Ast.DSetupAll _ | Ast.DApp _ -> ()
    | Ast.DMod (n, v, inner, _) ->
      add ("mod", n, v); List.iter go inner; add "end"
    | Ast.DActor (v, n, a, _) ->
      add ("actor", v, n, a.Ast.actor_state, a.Ast.actor_init_params,
           List.map (fun (h : Ast.actor_handler) -> (h.Ast.ah_msg, h.Ast.ah_params))
             (a.Ast.actor_handlers @ Option.to_list a.Ast.actor_on_stop),
           a.Ast.actor_compat, a.Ast.actor_mailbox, a.Ast.actor_remote)
    | Ast.DImpl (i, _) ->
      add ("impl", i.Ast.impl_iface, i.Ast.impl_ty, i.Ast.impl_constraints, i.Ast.impl_assoc_types,
           List.map (fun (n, d) -> (n, fn_head d)) i.Ast.impl_methods)
    | Ast.DType _ | Ast.DAlwaysLinearType _ | Ast.DProtocol _ | Ast.DSig _ | Ast.DInterface _
    | Ast.DExtern _ | Ast.DProofCap _ | Ast.DOpts _ | Ast.DTransitions _ | Ast.DDeriving _
    | Ast.DSatisfy _ -> add d in
  List.iter go decls;
  add (StringSet.elements siblings);
  MS.digest (Buffer.contents b)

(* The entries of [m] whose keys are module [name]'s: under `name.`, and not
   under a longer sibling name (`A.B.f` is `A.B`'s, not `A`'s). *)
let own_entries ~(siblings : StringSet.t) (name : string) (m : 'v StrMap.t) : (string * 'v) list =
  let pre = name ^ "." in
  let n = String.length pre in
  let owned k =
    let rec go i = match String.index_from_opt k i '.' with
      | None -> true
      | Some j -> not (StringSet.mem (String.sub k 0 j) siblings) && go (j + 1) in
    go n in
  StrMap.to_seq_from pre m
  |> Seq.take_while (fun (k, _) -> String.starts_with ~prefix:pre k)
  |> Seq.filter (fun (k, _) -> String.length k > n && owned k)
  |> List.of_seq

(* What a module that mentions one of [members] can read of them.  Positions,
   variable numbers and the names of private functions are left out: only error
   messages have them, and a module with an error is not stored. *)
let module_interface ~siblings ~(members : string list) ~(deprecated : (scheme * Ast.span * string) list)
    ~(caps : (string * string list) list) ~(scopes : (string * (string * string option) list) list)
    ~(view : closure_view) (e : env) : string =
  let b = Buffer.create 4096 in
  let add v = MS.add_raw b (Obj.repr v) in
  let lin_ok id = Hashtbl.mem e.linear_ok_ids id in
  let part name f = if not (store_omits name) then f () in
  List.iter (fun m ->
      add ("module", m);
      List.iter (fun (k, sch) ->
          part "names" (fun () -> add k);
          (* A name can still be bound to its placeholder: its type is then the
             one found for the placeholder ([early_resolve]). *)
          part "schemes" (fun () -> Buffer.add_string b (MS.scheme_text ~lin_ok (early_resolve sch)));
          if StrMap.mem k e.qual_fn_names then begin
            part "fn_names" (fun () -> add "fn");
            part "caps" (fun () ->
                add (List.sort_uniq compare
                       (Option.value ~default:[] (closure_find view k))))
          end;
          part "arities" (fun () -> add (Option.map fst (StrMap.find_opt k e.qual_fn_arities)));
          part "callback_arities" (fun () ->
              add (Option.map snd (StrMap.find_opt k e.param_call_arities)));
          part "net_dest" (fun () -> add (Hashtbl.find_opt e.net_dest_params k));
          Buffer.add_char b '\n')
        (own_entries ~siblings m e.vars);
      part "has_private" (fun () ->
          add (StrMap.mem m e.local_mods, List.map fst (own_entries ~siblings m e.local_mods))))
    members;
  part "needs" (fun () -> add (caps, scopes));
  part "deprecated" (fun () ->
      List.iter (fun (s, _, msg) ->
          Buffer.add_string b (MS.scheme_text ~lin_ok (early_resolve s)); add msg) deprecated);
  MS.digest (Buffer.contents b)

(* The declarations of [decls] and of the modules nested in them. *)
let rec all_decls (decls : Ast.decl list) : Ast.decl list =
  List.concat_map (fun (d : Ast.decl) -> match d with
      | Ast.DMod (_, _, inner, _) -> d :: all_decls inner
      | d -> [ d ]) decls

(* Every string in a piece of syntax, cut at its dots: each segment, and each
   run of segments that does not start at the first. *)
type written_words = { w_segments : StringSet.t; w_paths : StringSet.t }

let written_words (o : Obj.t) : written_words =
  let seen : (string, unit) Hashtbl.t = Hashtbl.create 256 in
  let rec strings o =
    if Obj.is_block o && not (MS.is_span o) then
      let tag = Obj.tag o in
      if tag = Obj.string_tag then Hashtbl.replace seen (Obj.obj o) ()
      else if tag < Obj.no_scan_tag && tag <> Obj.closure_tag then
        for i = 0 to Obj.size o - 1 do strings (Obj.field o i) done in
  strings o;
  Hashtbl.fold (fun s () w ->
      (* A long literal is not a name. *)
      if String.length s > 200 then w
      else
        let segments = String.split_on_char '.' s in
        let w = { w with w_segments =
                           List.fold_left (fun a x -> StringSet.add x a) w.w_segments segments } in
        let rec runs w = function
          | [] | [ _ ] -> w
          | _ :: rest ->
            let (_, paths) =
              List.fold_left (fun (pre, acc) x ->
                  let p = if pre = "" then x else pre ^ "." ^ x in
                  (p, StringSet.add p acc)) ("", w.w_paths) rest in
            runs { w with w_paths = paths } rest in
        runs w segments)
    seen { w_segments = StringSet.empty; w_paths = StringSet.empty }

let declared_caps (decls : Ast.decl list) : string list =
  List.concat_map (function
      | Ast.DNeeds (caps, _) -> List.map (fun (p, _) -> cap_path_of_names p) caps
      | _ -> []) decls
  |> List.sort_uniq String.compare

(* What a group leaves in tables that every later module reads by a bare name
   or by a walk over all of them, imported or not: "" for the common module
   that leaves nothing. *)
let module_global ~(decls : Ast.decl list) ~(journal : (store_table * Typecheck_journal.op array) list)
    ~(caps_lists : string list * (string * string) list * (string * string) list * string list)
    ~(view : closure_view) (e : env) : string =
  let lets =
    if store_omits "let_names" then []
    else List.concat_map (function
        | Ast.DLet (_, b, _) -> free_vars_pattern b.Ast.bind_pat | _ -> []) decls in
  let dispatches = List.exists (function
      | Ast.DImpl _ | Ast.DActor _ | Ast.DInterface _ -> true | _ -> false) decls in
  let actors = List.filter_map (function
      | Ast.DActor (_, n, _, _) -> Some n.Ast.txt | _ -> None) decls in
  if lets = [] && not dispatches && caps_lists = ([], [], [], []) then ""
  else begin
    let b = Buffer.create 1024 in
    let add v = MS.add_raw b (Obj.repr v) in
    let part name f = if not (store_omits name) then f () in
    add (List.sort_uniq compare lets);
    part "cap_lists" (fun () -> add caps_lists);
    if dispatches then begin
      (* An interface method reaches every impl of it, and a spawn its actor's
         handlers: what these functions reach is part of what a caller does. *)
      let lin_ok id = Hashtbl.mem e.linear_ok_ids id in
      part "dispatch" (fun () ->
          List.iter (fun (t, ops) ->
              if t.st_name = "own_cap_closures" || t.st_name = "fn_refs" then
                Array.iter (function
                    | Typecheck_journal.(Replace (k, _) | Add (k, _) | Remove k) ->
                      let k : string = Obj.obj k in
                      add (k, List.sort_uniq compare (Option.value ~default:[] (closure_find view k))))
                  ops) journal);
      part "actors" (fun () ->
          List.iter (fun a ->
              add a;
              List.iter (fun (n, t) ->
                  add n;
                  Buffer.add_string b (MS.scheme_text ~lin_ok (Mono t)))
                (Option.value ~default:[] (Hashtbl.find_opt e.actor_init_sigs a))) actors)
    end;
    MS.digest (Buffer.contents b)
  end

(* A callee's position in another project file, as its name, for a stored
   [cap_leaf]; and back. *)
let leaf_mark = "\000fn "

let store_leaf ~(name_of : Ast.span -> string option) = function
  | CapLeafFn sp ->
    (match name_of sp with
     | Some n -> CapLeafFn { Ast.dummy_span with Ast.file = leaf_mark ^ n }
     | None -> CapLeafFn sp)
  | l -> l

let load_leaf (e : env) = function
  | CapLeafFn sp when String.starts_with ~prefix:leaf_mark sp.Ast.file ->
    let n = String.length leaf_mark in
    let name = String.sub sp.Ast.file n (String.length sp.Ast.file - n) in
    (match StrMap.find_opt name e.qual_fn_arities with
     | Some (_, sp) -> CapLeafFn sp
     | None -> MS.stale "`%s` is gone" name)
  | l -> l

let map_leaves (f : cap_leaf -> cap_leaf) (name : string) (ops : Typecheck_journal.op array) =
  let open Typecheck_journal in
  let on_value g = Array.map (function
      | Replace (k, v) -> Replace (k, g v) | Add (k, v) -> Add (k, g v) | Remove k -> Remove k) ops in
  match name with
  | "cap_fn_leaves" ->
    on_value (fun v -> Obj.repr (Option.map (List.map f) (Obj.obj v : cap_leaf list option)))
  | "cap_block_tail_leaves" ->
    on_value (fun v -> Obj.repr (List.map f (Obj.obj v : cap_leaf list)))
  | _ -> ops

(* A group that declares one of these asks about the bodies of what it calls
   ([check_no_panic_module] and the like), which no interface holds. *)
let asks_about_bodies (decls : Ast.decl list) =
  List.find_map (function
      | Ast.DOpts (os, _) ->
        List.find_opt (fun o -> List.mem o [ "no_panic"; "pure"; "no_extern"; "deterministic" ]) os
      | _ -> None) decls

(** [check_decls_with_callarity] over the project's declarations, taking each
    group's result from the store when it has one that still holds and storing
    the ones it had to make.  [base_id]: the last type-variable number of the
    installed layer, and [base_vars] the names it binds.  [prebound]: the
    numbers pass 1 made for each module. *)
let check_decls_stored ~(store : Typecheck_layer.module_store) ~(base_id : int)
    ~(base_vars : scheme StrMap.t)
    ~(prebound : (string, int * int) Hashtbl.t) (env : env)
    ((ordered, groups, siblings) : Ast.decl list * (string * int * bool * string list) list * StringSet.t)
    (decls : Ast.decl list) : env =
  let counter = Typecheck_types._counter in
  let note = store.Typecheck_layer.ms_note in
  let rest ?(last = false) env run =
    check_decls_with_callarity ~plan:(run, groups, siblings) ~last env decls in
  let world = if store_omits "world" then "" else module_world ~siblings decls in
  let tables = Array.of_list (store_tables env) in
  let raw_tables = Array.map (fun t -> t.st_tbl) tables in
  let merging = Array.map (fun t -> t.st_kind = Merging) tables in
  let table_named n = List.find (fun t -> t.st_name = n) (Array.to_list tables) in
  let lists = store_lists env in
  (* Every project file, and the group it belongs to ("" for the entry's own
     declarations and for a file with more than one group's modules). *)
  let files : (string, unit) Hashtbl.t = Hashtbl.create 128 in
  let file_group : (string, string) Hashtbl.t = Hashtbl.create 128 in
  let group_of d = match d with
    | Ast.DMod (n, _, _, _) ->
      (match List.find_opt (fun (m, _, _, _) -> m = n.Ast.txt) groups with
       | Some (_, _, _, first :: _) -> first | _ -> "")
    | _ -> "" in
  List.iter (fun d ->
      let f = Typecheck_layer.decl_file d and g = group_of d in
      if f <> "" then begin
        Hashtbl.replace files f ();
        match Hashtbl.find_opt file_group f with
        | Some g' when g' <> g -> Hashtbl.replace file_group f ""
        | _ -> Hashtbl.replace file_group f g
      end) decls;
  (* What is known of the groups done so far. *)
  let interfaces : (string, string) Hashtbl.t = Hashtbl.create 128 in
  let globals = ref "" in
  let caps_so_far : (string, unit) Hashtbl.t = Hashtbl.create 32 in
  (* A quantified variable of a project module's export, by number. *)
  let quantified : (int, string * int) Hashtbl.t = Hashtbl.create 1024 in
  (* What a capability question resolves names against ([live_closure_view]). *)
  let known : (string, unit) Hashtbl.t = Hashtbl.create (1 lsl 15) in
  Hashtbl.iter (fun k _ -> Hashtbl.replace known k ()) env.own_cap_closures;
  Hashtbl.iter (fun k _ -> Hashtbl.replace known k ()) env.fn_refs;
  let learn_keys ops =
    List.iter (fun (t, ops) ->
        if t.st_name = "own_cap_closures" || t.st_name = "fn_refs" then
          Array.iter (function
              | Typecheck_journal.(Replace (k, _) | Add (k, _)) -> Hashtbl.replace known (Obj.obj k) ()
              | Typecheck_journal.Remove _ -> ()) ops) ops in
  (* A project function's position, and its qualified name. *)
  let fn_at : (Ast.span, string) Hashtbl.t = Hashtbl.create 1024 in
  let learn env members =
    List.iter (fun m ->
        List.iter (fun (k, s) -> match early_resolve s with
            | Poly (ids, _, _) ->
              List.iteri (fun i id ->
                  if not (Hashtbl.mem quantified id) then Hashtbl.replace quantified id (k, i)) ids
            | Mono _ -> ()) (own_entries ~siblings m env.vars);
        List.iter (fun (k, (_, sp)) ->
            if not (Hashtbl.mem fn_at sp) then Hashtbl.replace fn_at sp k)
          (own_entries ~siblings m env.qual_fn_arities)) members in
  (* The sibling a dotted path belongs to: the longest one it is, or is in. *)
  let owner path =
    if StringSet.mem path siblings then path
    else
      let best = ref "" in
      String.iteri (fun i c ->
          if c = '.' then
            let pre = String.sub path 0 i in
            if StringSet.mem pre siblings then best := pre) path;
      !best in
  (* An interface's methods are bound under their bare names in pass 1, for
     every module, and stay as they are. *)
  List.iter (fun (k, s) -> match s with
      | Some (Poly (ids, _, _) as s) when owner k = "" && early_fn_of_scheme s = None ->
        List.iteri (fun i id -> Hashtbl.replace quantified id (k, i)) ids
      | _ -> ()) (MS.map_diff base_vars env.vars);
  (* Nothing of an earlier module waits for a later one: a use of a function
     before its definition, a constraint not yet decided. *)
  let settled env =
    !early.et_unsettled = 0 && !early.et_open = [] && !early.et_later = []
    && !(env.pending_constraints) = [] && !(env.pending_fields) = [] in
  let ranges members =
    List.map (fun m -> Option.value ~default:(0, 0) (Hashtbl.find_opt prebound m)) members in
  let prebound_size members = List.fold_left (fun n (a, b) -> n + b - a) 0 (ranges members) in
  (* The names of the modules nested in each sibling. *)
  let nested : (string, string list) Hashtbl.t = Hashtbl.create 64 in
  List.iter (function
      | Ast.DMod (n, _, inner, _) ->
        Hashtbl.replace nested n.Ast.txt
          (List.filter_map (function Ast.DMod (n, _, _, _) -> Some n.Ast.txt | _ -> None)
             (all_decls inner))
      | _ -> ()) decls;
  (* The siblings that checking [run] can read, by the names it writes.  A
     public type named like a sibling re-exports that sibling's functions
     (specs/todos/2026-12-26-phantom-sibling-reexport-is-order-dependent.md),
     so the names it declares count too. *)
  let deps_of run members =
    let within = List.fold_left (fun s m -> StringSet.remove m s) siblings members in
    let inner = List.concat_map (function Ast.DMod (_, _, ds, _) -> ds | _ -> []) run in
    let written = module_refs_in_decls ~within ~deep:true inner in
    List.fold_left (fun s d -> match d with
        | Ast.DType (_, n, _, _, _) | Ast.DAlwaysLinearType (_, _, n, _, _, _)
        | Ast.DActor (_, n, _, _) | Ast.DMod (n, _, _, _) ->
          if StringSet.mem n.Ast.txt within then StringSet.add n.Ast.txt s else s
        | Ast.DInterface (i, _) ->
          let n = i.Ast.iface_name.Ast.txt in
          if StringSet.mem n within then StringSet.add n s else s
        | _ -> s) written (all_decls inner)
    |> fun refs ->
    (* Three more ways to reach a sibling, which [module_refs_in_decls] does not
       follow: a path found by dropping its first segments (`App.Storage.f` is
       `Storage.f` when nothing nearer is), the short name of a module nested
       in the sibling (`import Inner`), and a sibling in a module around this
       one (`Storage.f` in `App.Repo` is `App.Storage.f`: [lexical_lookup]).
       Any segment of any name written here that could be one of them counts,
       so this can only say too much. *)
    let words = written_words (Obj.repr run) in
    let root m = List.hd (String.split_on_char '.' m) in
    let roots = List.map root members in
    let beside m = match String.rindex_opt m '.' with
      | Some i ->
        List.mem (root m) roots
        && StringSet.mem (String.sub m (i + 1) (String.length m - i - 1)) words.w_segments
      | None -> false in
    StringSet.fold (fun m refs ->
        if StringSet.mem m refs then refs
        else if StringSet.mem m words.w_paths || beside m
             || List.exists (fun n -> StringSet.mem n words.w_segments)
                  (Option.value ~default:[] (Hashtbl.find_opt nested m))
        then StringSet.add m refs else refs) within refs
    |> StringSet.elements in
  let input_key ~needs deps =
    let b = Buffer.create 256 in
    List.iter (fun d ->
        Buffer.add_string b d;
        Buffer.add_char b '=';
        Buffer.add_string b (Option.value ~default:"not checked yet" (Hashtbl.find_opt interfaces d));
        Buffer.add_char b '\n') deps;
    Buffer.add_string b !globals;
    if not (store_omits "needs_elsewhere") then
      List.iter (fun need ->
          Buffer.add_string b
            (if Hashtbl.fold (fun c () found -> found || cap_subsumes need c) caps_so_far false
             then "+" else "-")) needs;
    MS.digest (Buffer.contents b) in
  (* ── Taking a stored result ── *)
  let install env members (body : string) : env =
    let (s : MS.stored) = Marshal.from_string body 0 in
    if s.MS.s_prebound <> prebound_size members then MS.stale "pass 1 made other names";
    let start = !counter in
    let prebound_id k =
      let rec go k = function
        | (a, b) :: rest -> if k < b - a then a + 1 + k else go (k - (b - a)) rest
        | [] -> MS.stale "a number of pass 1 is out of range" in
      go k (ranges members) in
    let foreign = Array.map (fun (name, i) ->
        match Option.map early_resolve (StrMap.find_opt name env.vars) with
        | Some (Poly (ids, _, _)) ->
          (match List.nth_opt ids i with Some id -> id | None -> MS.stale "`%s` changed" name)
        | _ -> MS.stale "`%s` changed" name) s.MS.s_foreign in
    Array.iter (fun block ->
        let c = - ((Obj.obj (Obj.field block 0) : int) + 1) in
        let k = c lsr 2 in
        let id = match c land 3 with
          | 0 -> start + 1 + k
          | 1 -> prebound_id k
          | _ -> foreign.(k) in
        Obj.set_field block 0 (Obj.repr id)) s.MS.s_patch;
    (match s.MS.s_letters with
     | Some (before, _) when before <> !Typecheck_types._tvar_ctr ->
       MS.stale "an earlier module's messages use other letters"
     | _ -> ());
    let ops = List.map (fun (n, ops) ->
        (table_named n, map_leaves (load_leaf env) n ops)) s.MS.s_ops in
    List.iter (fun (t, ops) ->
        if t.st_kind = Merging then
          Array.iter (function
              | Typecheck_journal.(Replace (k, _) | Add (k, _) | Remove k) ->
                if Stdlib.Hashtbl.mem t.st_tbl k then
                  MS.stale "another module made an entry it adds to (%s)" t.st_name) ops) ops;
    let discards : cap_discard_site list =
      match List.assoc_opt "cap_discard_sites" s.MS.s_lists with
      | None -> []
      | Some l ->
        List.map (fun o ->
            let d : cap_discard_site = Obj.obj o in
            { d with cd_errors = env.errors; cd_leaves = List.map (load_leaf env) d.cd_leaves }) l in
    (* A name still bound to its placeholder is bound to this check's own cell:
       [close_dep_group] tells placeholders apart by identity.  In place,
       because [deprecated_fns] holds the same scheme. *)
    List.iter (fun (k, sch) -> match sch with
        | Some (Mono (TVar { contents = Unbound (id, _) }) as sch) ->
          (match Hashtbl.find_opt !early.et_by_id id with
           | Some f -> Obj.set_field (Obj.repr sch) 0 (Obj.repr f.ef_ph)
           | None -> if id > base_id then MS.stale "`%s` has no placeholder" k)
        | _ -> ()) s.MS.s_delta.MS.d_vars;
    (* From here on nothing fails. *)
    counter := start + s.MS.s_ids;
    List.iter (fun (t, ops) -> Typecheck_journal.replay t.st_tbl ops) ops;
    learn_keys ops;
    (match s.MS.s_letters with
     | Some (_, after) -> Typecheck_types._tvar_ctr := after | None -> ());
    List.iter (fun (name, fields) -> register_record_name ~name fields) s.MS.s_record_names;
    List.iter (fun (n, added) ->
        match List.find_opt (fun l -> l.sl_name = n) lists with
        | Some l -> l.sl_set (added @ l.sl_get ())
        | None -> ()) s.MS.s_lists;
    cap_discard_sites := discards @ !cap_discard_sites;
    env.import_tracker :=
      List.map (fun (i : MS.stored_import) ->
          let names = Hashtbl.create (List.length i.MS.si_names + 1) in
          List.iter (fun n -> Hashtbl.replace names n ()) i.MS.si_names;
          { ie_span = i.MS.si_span; ie_desc = i.MS.si_desc; ie_matches = (fun _ -> false);
            ie_used = ref i.MS.si_used; ie_used_names = names }) s.MS.s_imports
      @ !(env.import_tracker);
    env.errors.Err.diagnostics <- s.MS.s_diagnostics @ env.errors.Err.diagnostics;
    List.iter (fun (key, sch) ->
        match Hashtbl.find_opt !early.et_by_key key with
        | Some f -> f.ef_state <- Closed sch
        | None -> ()) s.MS.s_early;
    incr cap_solve_generation;
    MS.env_apply env s.MS.s_delta in
  (* ── Making one ── *)
  let check_group env run members ~own_files ~deps ~needs ~inner =
    let start = !counter and letters = !Typecheck_types._tvar_ctr in
    let clean = settled env in
    let diagnostics = env.errors.Err.diagnostics in
    let lists0 = List.map (fun l -> (l, l.sl_get ())) lists in
    let imports0 = !(env.import_tracker) and discards0 = !cap_discard_sites in
    let offers0 = !(env.offer_conts) and decl0 = !(env.current_decl) in
    let module_caps0 = env.module_caps and scopes0 = env.module_need_scopes in
    let deprecated0 = !(env.deprecated_fns) in
    let early0 =
      if not clean then []
      else
        Hashtbl.fold (fun ((path, _) as key) f acc ->
            if List.mem (owner path) members
            then (fst key, snd key, f) :: acc else acc) !early.et_by_key [] in
    let env', journal =
      Typecheck_journal.record ~tables:raw_tables ~merging (fun () ->
          check_decls_with_callarity ~plan:(run, groups, siblings) ~last:false env []) in
    let displayed = !Typecheck_journal.displayed in
    let record_names = List.rev !Typecheck_journal.record_names in
    let attempt f = match f () with v -> Ok v | exception MS.Refused why -> Error why in
    let journal = Result.map (List.map (fun (i, ops) -> (tables.(i), ops))) journal in
    let added what a b = MS.list_diff ~what a b in
    (match journal with
     | Ok ops -> learn_keys ops
     | Error _ ->
       (* Its writes are not known: ask the tables. *)
       Hashtbl.iter (fun k _ -> Hashtbl.replace known k ()) env'.own_cap_closures;
       Hashtbl.iter (fun k _ -> Hashtbl.replace known k ()) env'.fn_refs);
    let view = live_closure_view ~known env' in
    let src_only () = "opaque " ^ MS.digest (Marshal.to_string run [] ^ input_key ~needs deps) in
    let interface =
      match attempt (fun () ->
          module_interface ~siblings ~members ~deprecated:(added "deprecated_fns" deprecated0 !(env.deprecated_fns))
            ~caps:(added "module_caps" module_caps0 env'.module_caps)
            ~scopes:(added "module_need_scopes" scopes0 env'.module_need_scopes) ~view env') with
      | Ok h -> h | Error _ -> src_only () in
    let global =
      match attempt (fun () ->
          module_global ~decls:inner ~journal:(match journal with Ok j -> j | Error why -> MS.refuse "%s" why)
            ~caps_lists:(added "always_linear_types" env.always_linear_types env'.always_linear_types,
                         added "proof_caps" env.proof_caps env'.proof_caps,
                         added "cap_dicts" env.cap_dicts env'.cap_dicts,
                         added "no_panic_modules" env.no_panic_modules env'.no_panic_modules)
            ~view env') with
      | Ok g -> g | Error _ -> src_only () in
    let made () : string =
      let ops = match journal with Ok j -> j | Error why -> MS.refuse "%s" why in
      if not clean then MS.refuse "an earlier module waits for a later one";
      if not (settled env') then MS.refuse "it uses a function that is checked later";
      (match asks_about_bodies inner with
       | Some o -> MS.refuse "`cap %s` reads the bodies of what it calls" o | None -> ());
      if List.exists (function Ast.DProtocol _ -> true | _ -> false) inner then
        MS.refuse "it declares a protocol";
      if List.exists (fun f -> Hashtbl.find_opt file_group f <> Some (List.hd members)) own_files
      || own_files = [] then
        MS.refuse "its file holds another module too";
      let diags = added "diagnostics" diagnostics env.errors.Err.diagnostics in
      if List.exists (fun (d : Err.diagnostic) -> d.Err.severity = Err.Error) diags then
        MS.refuse "it has an error";
      if displayed && diags <> [] then MS.refuse "a message may name a record of another module";
      if !(env.offer_conts) != offers0 then MS.refuse "it uses session channels";
      if !(env.current_decl) <> decl0 then MS.refuse "it leaves a declaration open";
      (match List.find_opt (fun (t, _) -> t.st_kind = Never) ops with
       | Some (t, _) -> MS.refuse "it writes to %s" t.st_name | None -> ());
      let name_of (sp : Ast.span) =
        if List.mem sp.Ast.file own_files || not (Hashtbl.mem files sp.Ast.file) then None
        else match Hashtbl.find_opt fn_at sp with
          | Some n -> Some n
          | None -> MS.refuse "it calls a function with no exported name" in
      let discards =
        List.map (fun d ->
            if d.cd_errors != env.errors then MS.refuse "a discarded result is reported elsewhere";
            Obj.repr { d with cd_errors = Err.create ();
                              cd_leaves = List.map (store_leaf ~name_of) d.cd_leaves })
          (added "cap_discard_sites" discards0 !cap_discard_sites) in
      (* A name still bound to what pass 1 gave it, by way of which its final
         type is found, is kept as it is ([s_early] has the type).  One bound to
         a placeholder made in pass 2 gets its final type now, which
         [finish_early] would give it: the same value each time it is asked, so
         [deprecated_fns] still holds the scheme the name is bound to. *)
      let final what s =
        match early_fn_of_scheme s with
        | Some f when List.exists (fun (_, _, g) -> g == f) early0 -> s
        | Some { ef_state = Closed s; _ } -> s
        | Some _ -> MS.refuse "`%s` has no final type" what
        | None -> s in
      let delta = MS.env_delta env env' in
      let delta = { delta with MS.d_vars =
                                 List.map (fun (k, s) -> (k, Option.map (final k) s)) delta.MS.d_vars } in
      let s_lists =
        List.filter_map (fun (l, old) ->
            match added l.sl_name old (l.sl_get ()) with
            | [] -> None
            | a when l.sl_name = "deprecated_fns" ->
              Some (l.sl_name, List.map (fun o ->
                  let (s, sp, msg) : scheme * Ast.span * string = Obj.obj o in
                  Obj.repr (final msg s, sp, msg)) a)
            | a -> Some (l.sl_name, a)) lists0
        @ (if discards = [] then [] else [ ("cap_discard_sites", discards) ]) in
      let result = {
        MS.s_ids = !counter - start; s_prebound = prebound_size members;
        s_foreign = [||]; s_patch = [||]; s_delta = delta;
        s_ops = List.map (fun (t, o) -> (t.st_name, map_leaves (store_leaf ~name_of) t.st_name o)) ops;
        s_record_names = List.map (fun (n, f) -> (n, (Obj.obj f : (string * Ast.ty) list))) record_names;
        s_lists;
        s_imports =
          List.map (fun ie ->
              { MS.si_span = ie.ie_span; si_desc = ie.ie_desc; si_used = !(ie.ie_used);
                si_names = Hashtbl.fold (fun k () acc -> k :: acc) ie.ie_used_names [] })
            (added "import_tracker" imports0 !(env.import_tracker));
        s_diagnostics = diags;
        s_early = List.filter_map (fun (path, span, f) -> match f.ef_state with
            | Closed s -> Some ((path, span), s)
            (* A nested module's function is checked under another path: its
               pass-1 entry is never used, here or in a full check. *)
            | Unchecked | Checking _ | Open _ -> None) early0;
        s_letters = (let now = !Typecheck_types._tvar_ctr in
                     if now = letters then None else Some (letters, now)) } in
      (* The numbers are replaced in a copy: the values themselves are in use.
         No closure is stored: one here would be something this section does
         not know about, and [Marshal] refuses it. *)
      let copy : MS.stored =
        match Marshal.to_string result [] with
        | s -> Marshal.from_string s 0
        | exception (Failure why | Invalid_argument why) -> MS.refuse "%s" why in
      let foreign = ref [] and n_foreign = ref 0 in
      let foreign_index : (string * int, int) Hashtbl.t = Hashtbl.create 16 in
      let coded k tag = - ((k lsl 2) lor tag) - 1 in
      let code id =
        if id <= base_id then id
        else if id > start && id <= start + result.MS.s_ids then coded (id - start - 1) 0
        else
          let rec own skipped = function
            | (a, b) :: _ when id > a && id <= b -> Some (skipped + id - a - 1)
            | (a, b) :: rest -> own (skipped + b - a) rest
            | [] -> None in
          match own 0 (ranges members) with
          | Some k -> coded k 1
          | None ->
            match Hashtbl.find_opt quantified id with
            | None -> MS.refuse "it holds type variable %d, which is not its own" id
            | Some key ->
              let i = match Hashtbl.find_opt foreign_index key with
                | Some i -> i
                | None ->
                  let i = !n_foreign in
                  incr n_foreign; foreign := key :: !foreign;
                  Hashtbl.replace foreign_index key i; i in
              coded i 2 in
      let c = { MS.code; patch = []; steps = 0 } in
      List.iter (fun (_, s) -> Option.iter (MS.visit_scheme c) s) copy.MS.s_delta.MS.d_vars;
      List.iter (fun (n, ops) -> Array.iter ((table_named n).st_visit c) ops) copy.MS.s_ops;
      List.iter (fun (n, l) ->
          match List.find_opt (fun l -> l.sl_name = n) lists with
          | Some sl -> List.iter (sl.sl_visit c) l | None -> ()) copy.MS.s_lists;
      List.iter (fun (_, s) -> MS.visit_scheme c s) copy.MS.s_early;
      let body =
        Marshal.to_string { copy with MS.s_patch = Array.of_list c.MS.patch;
                                      s_foreign = Array.of_list (List.rev !foreign) } [] in
      (match MS.foreign_file ~own:own_files ~files body with
       | Some f ->
         (* Name the part that has it: this is what MARCH_TYPECHECK_MODULES_DEBUG
            shows. *)
         let holds v = MS.foreign_file ~own:own_files ~files (Marshal.to_string v []) <> None in
         let where =
           if holds copy.MS.s_delta then "environment"
           else match List.find_opt (fun (_, ops) -> holds ops) copy.MS.s_ops with
             | Some (n, _) -> n
             | None ->
               match List.find_opt (fun (_, l) -> holds l) copy.MS.s_lists with
               | Some (n, _) -> n
               | None ->
                 if holds copy.MS.s_diagnostics then "diagnostics"
                 else if holds copy.MS.s_imports then "imports"
                 else if holds copy.MS.s_early then "early"
                 else if holds copy.MS.s_record_names then "record names" else "rest" in
         MS.refuse "it holds a position in %s (%s)" f where
       | None -> ());
      body in
    (env', interface, global, attempt made) in
  let step env (run : Ast.decl list) (members : string list) : env =
    let name = String.concat "," members in
    let source = match Marshal.to_string run [] with
      | _ when store_omits "source" -> Some ""
      | s -> Some (MS.digest s) | exception (Failure _ | Invalid_argument _) -> None in
    let key = Option.map (fun src ->
        MS.digest (String.concat "\n" (world :: src :: members))) source in
    let found = Option.bind key store.Typecheck_layer.ms_find in
    let inner = all_decls (List.concat_map (function Ast.DMod (_, _, ds, _) -> ds | d -> [ d ]) run) in
    let finish env ~interface ~global ~caps =
      List.iter (fun m -> Hashtbl.replace interfaces m interface) members;
      if global <> "" then globals := MS.digest (!globals ^ global);
      List.iter (fun c -> Hashtbl.replace caps_so_far c ()) caps;
      learn env members;
      rest env [] in
    let taken =
      match Option.bind found MS.of_file with
      | None -> Error (if found = None then "no stored result" else "the stored result is damaged")
      | Some (h, _) when not (settled env) -> ignore h; Error "an earlier module waits for a later one"
      | Some (h, _) when h.MS.h_key <> input_key ~needs:h.MS.h_caps h.MS.h_deps ->
        Error "something it uses changed"
      | Some (h, at) ->
        let file = Option.get found in
        (match install env members (String.sub file at (String.length file - at)) with
         | env -> Ok (env, h)
         | exception MS.Stale why -> Error why) in
    match taken with
    | Ok (env, h) ->
      note ("reused " ^ name);
      finish env ~interface:h.MS.h_interface ~global:h.MS.h_global ~caps:h.MS.h_caps
    | Error why ->
      note (Printf.sprintf "checked %s: %s" name why);
      let own_files =
        List.sort_uniq compare (List.filter (( <> ) "") (List.map Typecheck_layer.decl_file run)) in
      let deps = deps_of run members and needs = declared_caps inner in
      let h_key = input_key ~needs deps in
      let env', interface, global, made = check_group env run members ~own_files ~deps ~needs ~inner in
      (match key, made with
       | Some key, Ok body ->
         store.Typecheck_layer.ms_put key
           (MS.to_file { MS.h_deps = deps; h_key; h_interface = interface; h_global = global;
                         h_caps = needs } body)
       | _, Error why -> note (Printf.sprintf "not stored %s: %s" name why)
       | None, _ -> note (Printf.sprintf "not stored %s: its source cannot be digested" name));
      finish env' ~interface ~global ~caps:needs in
  (* A declaration that is in no group (the entry module's own) is checked
     every time.  The modules after it see what it binds, so its source counts
     for them. *)
  let alone env d =
    (match Marshal.to_string d [] with
     | s -> globals := MS.digest (!globals ^ s)
     | exception (Failure _ | Invalid_argument _) -> globals := MS.digest (!globals ^ "?"));
    let env = rest env [ d ] in
    env in
  let rec go env run = function
    | [] -> rest env (List.rev run)
    | (Ast.DMod (n, _, _, _) as d) :: more ->
      (match List.find_opt (fun (m, _, _, _) -> m = n.Ast.txt) groups with
       | Some (_, _, true, members) -> go (step env (List.rev (d :: run)) members) [] more
       | Some (_, _, false, _) -> go env (d :: run) more
       | None -> go (alone env d) run more)
    | d :: more -> go (alone env d) run more in
  rest ~last:true (go (rest env []) [] ordered) []

(** Everything a check leaves in the shared tables and lists, as lines, with
    type variables by number and solved ones replaced by their solution: what the
    verify mode of the module store compares.
    Lists are in order; table entries are sorted. *)
let store_state_lines (e : env) : string list =
  (* [TVar { contents = Link t }] is [t] to every reader ([repr]), and which of
     the two a type is depends on how it was inferred: a parameter annotated
     with the type it already had leaves the same interface and one link less. *)
  let block tag o = Obj.is_block o && Obj.tag o = tag && Obj.size o = 1 in
  let rec solved o =
    if block 1 o && block 0 (Obj.field o 0) && block 1 (Obj.field (Obj.field o 0) 0) then
      solved (Obj.field (Obj.field (Obj.field o 0) 0) 0)
    else o in
  let rec add b (o : Obj.t) =
    let o = solved o in
    if Obj.is_int o then Buffer.add_string b (string_of_int (Obj.obj o))
    else if MS.is_span o then
      let sp : Ast.span = Obj.obj o in
      Buffer.add_string b (Printf.sprintf "@%s:%d:%d-%d:%d" sp.Ast.file sp.Ast.start_line
                             sp.Ast.start_col sp.Ast.end_line sp.Ast.end_col)
    else
      let tag = Obj.tag o in
      if tag = Obj.string_tag then Buffer.add_string b (Printf.sprintf "%S" (Obj.obj o : string))
      else if tag = Obj.double_tag then Buffer.add_string b (Printf.sprintf "%h" (Obj.obj o : float))
      else if tag >= Obj.no_scan_tag || tag = Obj.closure_tag || tag = Obj.infix_tag then
        Buffer.add_string b "<opaque>"
      else begin
        Buffer.add_string b (Printf.sprintf "(%d" tag);
        for i = 0 to Obj.size o - 1 do Buffer.add_char b ' '; add b (Obj.field o i) done;
        Buffer.add_char b ')'
      end in
  let text o = let b = Buffer.create 256 in add b o; Buffer.contents b in
  let short s = if String.length s <= 200 then s else String.sub s 0 120 ^ "... " ^ MS.digest s in
  let table_lines =
    List.concat_map (fun t ->
        Stdlib.Hashtbl.fold (fun k v acc ->
            (* A record's home definition holds a whole environment. *)
            let v = if t.st_name = "record_home_defs" then Obj.repr 0 else v in
            Printf.sprintf "H %s %s = %s" t.st_name (short (text k)) (short (text v)) :: acc)
          t.st_tbl []) (store_tables e) in
  let list_lines =
    List.concat_map (fun l ->
        List.mapi (fun i o -> Printf.sprintf "L %s %06d %s" l.sl_name i (short (text o))) (l.sl_get ()))
      (store_lists e) in
  let imports =
    List.mapi (fun i ie ->
        Printf.sprintf "I %06d %s %s %b %s" i (text (Obj.repr ie.ie_span)) ie.ie_desc !(ie.ie_used)
          (String.concat "," (List.sort compare
                                (Hashtbl.fold (fun k () acc -> k :: acc) ie.ie_used_names []))))
      !(e.import_tracker) in
  let map name m = StrMap.fold (fun k v acc ->
      Printf.sprintf "E %s %s = %s" name k (short (text (Obj.repr v))) :: acc) m [] in
  let env_lines =
    List.concat [ map "vars" e.vars; map "types" e.types; map "ctors" e.ctors;
                  map "records" e.records; map "qual_fn_names" e.qual_fn_names;
                  map "qual_fn_arities" e.qual_fn_arities;
                  map "param_call_arities" e.param_call_arities; map "local_mods" e.local_mods ]
    @ List.map (fun (n, o) -> Printf.sprintf "E %s %s" n (short (text o)))
      [ "module_caps", Obj.repr e.module_caps; "module_need_scopes", Obj.repr e.module_need_scopes;
        "proof_caps", Obj.repr e.proof_caps; "cap_dicts", Obj.repr e.cap_dicts;
        "always_linear_types", Obj.repr e.always_linear_types;
        "no_panic_modules", Obj.repr e.no_panic_modules ] in
  let counters =
    [ Printf.sprintf "N type variables %d" !Typecheck_types._counter;
      Printf.sprintf "N letters %d" !Typecheck_types._tvar_ctr ] in
  counters @ env_lines @ table_lines @ list_lines @ imports

(** The references from [m]'s library modules to [m] itself, its entry module
    ([Typecheck_entry]).  [stdlib] has the builtins and the standard library
    in scope; it is forced only when a name might be theirs. *)
let entry_references ~(stdlib : env Lazy.t) (m : Ast.module_) : Typecheck_entry.reference list =
  let seeded (kind : Typecheck_entry.kind) name =
    let env = Lazy.force stdlib in
    match kind with
    | Typecheck_entry.Value -> StrMap.mem name env.vars
    | Typecheck_entry.Constructor -> StrMap.mem name env.ctors
    | Typecheck_entry.Type -> StrMap.mem name env.types || StrMap.mem name env.interfaces
    | Typecheck_entry.Module ->
      let prefix = name ^ "." in
      (match StrMap.find_first_opt (fun k -> String.compare k prefix >= 0) env.vars with
       | Some (k, _) -> String.starts_with ~prefix k
       | None -> false) in
  Typecheck_entry.find m ~seeded
    ~iter_scoped:(fun f locals e ->
        iter_expr_scoped (fun scope e -> f (fun n -> List.mem_assoc n scope) e)
          (List.map (fun n -> (n, LOpaque)) locals) e)
    ~refs:(fun ~within ds ->
        let refs = module_refs_in_decls ~within:(StringSet.of_list within) ~deep:true ds in
        fun n -> StringSet.mem n refs)

let check_module_core ?(errors = Err.create ()) ?seed_env ?seed ?layer (m : Ast.module_)
    : Err.ctx * (Ast.span, ty) Hashtbl.t * env =
  (* The seed, as its summary and the environment itself, forced only where
     the check needs more than the summary.  [?seed_env] is the eager form. *)
  let seed : (seed_summary * env Lazy.t) option = match seed, seed_env with
    | Some s, _ -> Some s
    | None, Some se -> Some (seed_summary_of se, Lazy.from_val se)
    | None, None -> None in
  Tc_prof.start ();
  untyped_reply_handlers := [];
  (* This check's own untyped-form records ([check_untyped_call_form]); a
     check nested in another's gets them back on the way out. *)
  let outer_form_actors = !untyped_form_actors
  and outer_form_calls = !untyped_form_calls in
  untyped_form_actors := [];
  untyped_form_calls := [];
  (* `from_json` return-type dispatch is recorded per call-site span by
     [check_json_cap_sites] at the end of this pass.  The table is
     process-global, so clear it here: a REPL fragment, an LSP re-check and a
     multi-file build are each their own check, and answers from a previous
     one describe call sites that are no longer in scope.  Cleared even when
     seeding from an existing env — a seeded check re-walks the bodies it
     cares about and re-records what it finds. *)
  March_ast.Json_dispatch.reset ();
  (* Likewise the callee -> call span map behind the [stdlib_internal] fix:
     a span from an earlier check (an LSP re-check, a REPL fragment) must not
     feed a replacement for this one. *)
  Hashtbl.reset stdlib_only_call_spans;
  Hashtbl.reset program_private_ctors;
  note_private_ctors m.Ast.mod_decls;
  Hashtbl.reset field_access_keys;
  Hashtbl.reset field_call_arities;
  field_fn_values := [];
  Hashtbl.reset cap_fn_leaves;
  Hashtbl.reset cap_module_let_names;
  Hashtbl.reset cap_block_tail_leaves;
  cap_discard_sites := [];
  (* Colliding variant types' identities (`A.Note` / `B.Note`).  Recomputed
     per check, so per REPL fragment too: a fragment sees only its own
     declarations, and a user type with a reserved handle name (`Process`)
     declared in an EARLIER fragment has no identity in a later one (known
     edge, ocap phase 2 Task 2 review item 8). *)
  (let base =
     (* Variant types the seed (the cached stdlib env) already declares, by
        the bare name its signatures spell them with. *)
     let seeded : (string, unit) Hashtbl.t = Hashtbl.create 64 in
     (match seed with
      | Some (ss, _) -> List.iter (fun t -> Hashtbl.replace seeded t ()) ss.ss_variant_types
      | None -> ());
     (* The seed's own identities: a variant two stdlib modules declare has
        its module-qualified name as [ci_type] (`Config.Error`).  Its short
        name is still a base name for a user declaration. *)
     let stdlib_identities = match seed with
       | Some (ss, _) ->
         let from_ctors = ss.ss_identities in
         let seeded_ids = !stdlib_seed.seed_ids in
         List.sort_uniq compare
           (seeded_ids
            @ List.filter (fun (id, _) ->
                not (List.mem_assoc id seeded_ids)) from_ctors)
       | None -> [] in
     List.iter (fun (id, _) ->
         Hashtbl.replace seeded (Typecheck_nominal.short_of id) ()) stdlib_identities;
     (fun short ->
        Typecheck_builtins.is_base_type_short_name short || Hashtbl.mem seeded short),
     stdlib_identities in
   let (base, stdlib_identities) = base in
   Hashtbl.reset record_home_defs;
   let stdlib_refs = if seed = None then [] else !stdlib_seed.seed_refs in
   Typecheck_nominal.compute ~is_stdlib:Typecheck_builtins.span_is_stdlib ~base
     ~user_only:(seed <> None) ~stdlib_identities ~stdlib_refs m;
   if seed = None then
     stdlib_seed := { seed_ids = Typecheck_nominal.stdlib_identities ();
                      seed_refs = Typecheck_nominal.stdlib_refs () });
  (* Type-variable letters in messages are assigned on first print from a
     process-wide table.  A cold run typechecks the stdlib first and can
     print one of its variables, so the user's first variable came out `b`
     where a warm run (stdlib from the cache) said `a`.  Each check starts
     lettering afresh; messages already rendered keep their text. *)
  Tc_prof.stamp "nominal";
  reset_tvar_display_names ();
  (* Same discipline for the display-only record-name index: start from the
     seed's snapshot (stdlib's names when seeded from the stdlib env; nothing
     for a from-scratch check), never from whatever the previous check in this
     process left behind. See [record_names_dump]. *)
  record_names_load (match seed with
    | Some (ss, _) -> ss.ss_record_names
    | None -> []);
  let json_derive_sites =
    let seed_sites = match seed with
      | Some (ss, _) -> ss.ss_json_derive_sites
      | None -> [] in
    let own = collect_json_derive_sites m.Ast.mod_decls in
    check_json_derive_collisions errors ~seed:seed_sites ~own;
    check_alias_shadows_module errors m.Ast.mod_decls;
    seed_sites @ own
  in
  (* The seed's environment for this check: its own type map (the check
     adds to it) and a copy of [fn_row_bodies].  Not built when a dependency
     layer supplies the environment. *)
  let pass1_init = lazy (match seed with
      | Some (_, se) ->
        let se = Lazy.force se in
        (* [fn_row_bodies] APPENDS a function's bodies to what the table
           already holds, so a seed shared by many checks (the LSP's cached
           stdlib env, `march test`'s files, a test harness) would collect
           every earlier check's bodies under the same name, and the capture
           pass walks them all: each check slower than the one before.  Each
           check gets its own copy; the seed keeps only its own bodies. *)
        { se with errors; fn_row_bodies = Hashtbl.copy se.fn_row_bodies; json_derive_sites }
      | None -> { (base_env errors (Hashtbl.create 256)) with json_derive_sites }) in
  (* Refused references to the entry module: reported at the end of the check. *)
  let entry_references = entry_references ~stdlib:pass1_init m in
  (* A fresh placeholder registry per check ([close_dep_group] reads it). *)
  reset_order_audit ~unit_name:m.Ast.mod_name.Ast.txt;
  March_ast.Entry_module.name := m.Ast.mod_name.Ast.txt;
  let outer_early = !early in
  early := new_early_table ();
  (* Helper: recursively collect qualified "Mod.fn" names from nested DMod
     declarations so that cross-module forward references are pre-bound in
     pass 1. This mirrors the eval.ml global module_registry approach.
     Only pre-binds public functions to preserve private-access restrictions. *)
  let rec prebind_mod_members ?(opaque = StringSet.empty) prefix env decls =
    (* Opaque type names per submodule, taken from a sibling `sig <Mod>`
       declaration.  A type a signature exports opaquely (`type Stack a`, no
       constructors) must keep its constructors HIDDEN outside the module — so
       the bare-constructor seeding below is suppressed for them, matching the
       Pass-2 export filter (:7467) and preserving order-independence (hidden
       ctors stay unreferenceable cross-module by design). *)
    let sub_opaque =
      List.fold_left (fun m d -> match d with
        | Ast.DSig (sname, sdef, _) ->
          let ts = List.fold_left (fun s ((tn : Ast.name), _) -> StringSet.add tn.Ast.txt s)
                     StringSet.empty sdef.Ast.sig_types in
          StrMap.add sname.Ast.txt ts m
        | _ -> m) StrMap.empty decls in
    List.fold_left (fun e d ->
        match d with
        | Ast.DFn (def, _) when def.fn_vis = Ast.Public ->
          let qname = prefix ^ "." ^ def.fn_name.txt in
          if StrMap.mem qname e.vars then e
          else
            let sch = match prebind_fn_scheme def with
              | Some s ->
                (* Trace only; a no-op unless MARCH_TC_ORDER_TRACE. *)
                if order_trace_file () <> None then begin
                  order_prebound := qname :: !order_prebound;
                  order_trace [ "prebind"; qname; prefix; "annotated" ]
                end;
                (* What the annotation leaves out (a constraint) is checked
                   once the definition has been. *)
                let f = early_fn ~path:prefix ~name:def.fn_name.txt
                    ~span:def.fn_name.span (Some def) in
                if f.ef_state = Unchecked then begin
                  f.ef_prebound <- Some s;
                  early_register_scheme f s
                end;
                s
              | None ->
                (* A caller checked before the definition gets an instance
                   of its own, compared with the definition later
                   ([Typecheck_env.use_early]). *)
                let tv = (early_fn ~path:prefix ~name:def.fn_name.txt
                            ~span:def.fn_name.span (Some def)).ef_ph in
                register_order_placeholder ~qname ~owner:prefix tv;
                Mono tv
            in
            bind_var qname sch e
        | Ast.DType (vis, name, params, typedef, _)
        | Ast.DAlwaysLinearType (_, vis, name, params, typedef, _) when vis = Ast.Public ->
          let qname = prefix ^ "." ^ name.txt in
          let e1 =
            let e = if StrMap.mem qname e.types then e
              else { e with types = StrMap.add qname (List.length params) e.types } in
            (* Register the BARE type name too, not just the module-qualified
               one.  A submodule of a cyclically-dependent module set (e.g.
               `Conduit.WorkflowContext` referencing `WorkflowError`, defined in
               parent `Conduit`) has no `use`/`import` and resolves the parent's
               types by bare name.  With only the qualified key seeded in Pass 1,
               the bare form was registered lazily during the definer's Pass-2
               check — so a referrer checked BEFORE the definer failed, making
               resolution depend on check order (which a cyclic module graph
               cannot make deterministic).  Top-level types (:8929) and records
               (below) already seed the bare name here; this closes the gap for
               nested-module types.  Don't clobber a bare name already bound by a
               top-level/entry definition. *)
            if StrMap.mem name.txt e.types then e
            else { e with types = StrMap.add name.txt (List.length params) e.types } in
          (match typedef with
           | Ast.TDVariant variants ->
             let param_names = List.map (fun (p : Ast.name) -> p.txt) params in
             List.fold_left (fun acc (v : Ast.variant) ->
                 let qctor = prefix ^ "." ^ v.var_name.txt in
                 (* [ci_type] is the BARE type name, matching check_decl (:7217)
                    and the top-level Pass-1 path (:8929).  Using the qualified
                    [qname] here was the sole site producing a qualified nominal
                    type for a constructor: a cross-module fully-qualified
                    reference (`Conduit.Telemetry.JobEnqueued`) resolved through
                    this prebind entry BEFORE the definer's Pass-2 check yielded
                    `TCon("Conduit.Telemetry.ConduitTelemetryEvent")`, which does
                    not unify with the bare `ConduitTelemetryEvent` that every
                    signature uses ("expected X but got Mod.X").  The type side
                    already canonicalizes qualified->bare (see [canon_name]); the
                    constructor side must agree by carrying the bare type. *)
                 let ci = { ci_type = Typecheck_nominal.decl_identity name; ci_params = param_names;
                            ci_arg_tys = v.var_args; ci_module = prefix; ci_vis = v.var_vis;
                            ci_is_actor_msg = false; ci_reply = None } in
                 (* Only seed the bare module-qualified ctor key (`Mod.Ctor`)
                    for PUBLIC constructors.  A private constructor — notably an
                    `opaque type`'s, whose variants the parser marks Private
                    while keeping the type Public — must stay unreferenceable
                    from a sibling module, or `Mod.Ctor(...)` from outside would
                    typecheck clean and bypass the opacity boundary.  The
                    disambiguated `Mod.Type.Ctor` key below is already gated the
                    same way; the Pass-2 DMod export step also keeps only public
                    ctors, but it StrMap.unions over this Pass-1 entry, so an
                    ungated bare key here would survive and defeat that filter. *)
                 let acc =
                   if v.var_vis = Ast.Public
                   then { acc with ctors = add_ctor qctor ci acc.ctors }
                   else acc in
                 (* Also register the disambiguated module.type.ctor form
                    ("Md.Inline.Text").  A wrapped sibling gets this key from the
                    DMod export step, but the ENTRY module is unwrapped (top
                    level) so Pass 1b is the only place it is registered — a
                    sibling that writes `Md.Inline.Text` to disambiguate a shared
                    constructor name would otherwise fail to resolve it.  The
                    ci_type is the BARE type name, matching the constructor's
                    lowering key, so it cannot perturb codegen. *)
                 if v.var_vis <> Ast.Public then acc
                 else
                   let type_qctor = qname ^ "." ^ v.var_name.txt in
                   let type_ci = { ci_type = Typecheck_nominal.decl_identity name; ci_params = param_names;
                                   ci_arg_tys = v.var_args; ci_module = prefix; ci_vis = v.var_vis;
                                   ci_is_actor_msg = false; ci_reply = None } in
                   let acc = { acc with ctors = add_ctor type_qctor type_ci acc.ctors } in
                   (* A type exported opaquely by a sibling `sig` keeps its
                      constructors hidden: don't seed the short (bare / bare-type)
                      forms that would let a cross-module reference reach them. *)
                   if StringSet.mem name.txt opaque then acc
                   else
                     (* The disambiguation form written in code uses the BARE type
                        name (`WorkflowError.Failed`), not the module-qualified
                        type (`Conduit.WorkflowError.Failed`).  The top-level path
                        (:8929 `qual_key`) seeds this bare-type key; nested-module
                        types need it too, else a cross-module `Type.Ctor`
                        reference stays order-dependent even after the bare-ctor
                        key is seeded. *)
                     let bare_type_qctor = name.txt ^ "." ^ v.var_name.txt in
                     let acc = { acc with ctors = add_ctor bare_type_qctor type_ci acc.ctors } in
                     (* Seed the BARE constructor key with the same [ci_type =
                        name.txt] the top-level path (:8929) and check_decl use, so
                        a cross-module bare reference (e.g. `StorageError` from a
                        sibling of the defining `Conduit` module) resolves
                        regardless of check order.  add_ctor dedups by ci_type, so
                        this is a no-op once the definer's Pass-2 check registers
                        the same bare key — it does not manufacture a spurious
                        "defined by multiple types" ambiguity. *)
                     { acc with ctors = add_ctor v.var_name.txt type_ci acc.ctors }
               ) e1 variants
           | Ast.TDRecord fields ->
             (* Register both local name and fully-qualified name in env.records
                so cross-module type annotations like "Conduit.JobRow" resolve
                to a structural TRecord, not an opaque TCon. *)
             let param_names = List.map (fun (p : Ast.name) -> p.txt) params in
             let field_pairs = List.map (fun (f : Ast.field) -> (f.fld_name.txt, f.fld_ty)) fields in
             register_record_name ~name:name.txt field_pairs;
             register_record_name ~name:qname field_pairs;
             let e2 = { e1 with records = StrMap.add name.txt (param_names, field_pairs) e1.records } in
             { e2 with records = StrMap.add qname (param_names, field_pairs) e2.records }
           | Ast.TDAlias (rhs, _) ->
             (* Seed the alias for a SIBLING that mentions it: the declaring
                module's own [check_decl] runs later, so a referrer checked
                before it would otherwise see `Mod.Entry` as an unknown type.
                Qualified key only — see [ty_aliases]'s comment. *)
             let param_names = List.map (fun (p : Ast.name) -> p.txt) params in
             { e1 with ty_aliases = StrMap.add qname (param_names, rhs) e1.ty_aliases })
        | Ast.DInterface (idef, _) -> prebind_interface_decl ~prefix idef e
        | Ast.DMod (mname, Ast.Public, inner_decls, _) ->
          let child_opaque = Option.value ~default:StringSet.empty
              (StrMap.find_opt mname.Ast.txt sub_opaque) in
          prebind_mod_members ~opaque:child_opaque (prefix ^ "." ^ mname.txt) e inner_decls
        | _ -> e
      ) env decls
  in
  (* The types the entry module itself declares (its declarations sit at the
     top level of [m], unwrapped): its impls of them belong to its module. *)
  let entry_own_types =
    List.filter_map (function
        | Ast.DType (_, name, _, _, _)
        | Ast.DAlwaysLinearType (_, _, name, _, _, _) -> Some name.Ast.txt
        | _ -> None) m.Ast.mod_decls in
  (* Pass 1: forward-reference placeholders for functions and type/ctor names *)
  (* Opaque type names per top-level module, from sibling `sig <Mod>` decls: the
     entry module is unwrapped so its `sig`/`mod` pairs are siblings here, not
     inside [prebind_mod_members] (see the same map built there). *)
  let top_sub_opaque =
    List.fold_left (fun m d -> match d with
      | Ast.DSig (sname, sdef, _) ->
        let ts = List.fold_left (fun s ((tn : Ast.name), _) -> StringSet.add tn.Ast.txt s)
                   StringSet.empty sdef.Ast.sig_types in
        StrMap.add sname.Ast.txt ts m
      | _ -> m) StrMap.empty m.Ast.mod_decls in
  let prebind = prebind_own_fn () in
  let prebound_ids : (string, int * int) Hashtbl.t = Hashtbl.create 64 in
  let pass1_fold init decls = List.fold_left (fun env d ->
      let before = !Typecheck_types._counter in
      (fun env -> (match d with
           | Ast.DMod (n, _, _, _) ->
             Hashtbl.replace prebound_ids n.Ast.txt (before, !Typecheck_types._counter)
           | _ -> ());
         env) @@
      match d with
      | Ast.DFn (def, _) ->
        (* Record the name as locally defined so bulk imports cannot clobber
           its binding (local definitions shadow imports — see env.local_fns). *)
        let arity = match def.fn_clauses with
          | c :: _ -> List.length c.Ast.fc_params | [] -> 0 in
        (* bind_var FIRST (it clears any shadowed fn_arities entry), then register
           this fn's own arity so the entry survives — see bind_var's comment. *)
        let env = prebind ~path:m.Ast.mod_name.txt def env in
        { env with local_fns = StrMap.add def.fn_name.txt () env.local_fns;
                   fn_arities = StrMap.add def.fn_name.txt (arity, def.fn_name.span) env.fn_arities }
      | Ast.DMod (mname, Ast.Public, inner_decls, _) ->
        (* Pre-bind all public qualified names "ModName.fn" so that sibling
           modules that reference each other don't fail during pass 2. *)
        let child_opaque = Option.value ~default:StringSet.empty
            (StrMap.find_opt mname.Ast.txt top_sub_opaque) in
        let env = prebind_mod_members ~opaque:child_opaque mname.txt env inner_decls in
        register_module_impls ~path:mname.Ast.txt env inner_decls
      | Ast.DType (_, name, params, typedef, _)
      | Ast.DAlwaysLinearType (_, _, name, params, typedef, _) ->
        let env1 = { env with types = add_decl_type name (List.length params) env.types } in
        (match typedef with
         | Ast.TDVariant variants ->
           let param_names = List.map (fun (p : Ast.name) -> p.txt) params in
           List.fold_left (fun e (v : Ast.variant) ->
               let ci = { ci_type    = Typecheck_nominal.decl_identity name
                        ; ci_params  = param_names
                        ; ci_arg_tys = v.var_args
                        ; ci_module  = m.Ast.mod_name.txt
                        ; ci_vis     = v.var_vis
                        ; ci_is_actor_msg = false; ci_reply = None } in
               (* Register the type-qualified key ("TypeName.CtorName") in this
                  forward-reference pass, not just in check_decl: sibling DMods
                  are typechecked before the entry module's own DTypes are
                  reached, so a sibling that imports the entry and
                  disambiguates with `Expr.Col` would otherwise fail to
                  resolve the constructor. *)
               let qual_key = name.txt ^ "." ^ v.var_name.txt in
               { e with ctors = add_ctor qual_key ci (add_ctor v.var_name.txt ci e.ctors) }
             ) env1 variants
         | Ast.TDRecord fields ->
           let param_names = List.map (fun (p : Ast.name) -> p.txt) params in
           let field_pairs = List.map (fun (f : Ast.field) -> (f.fld_name.txt, f.fld_ty)) fields in
           register_record_name ~name:name.txt field_pairs;
           { env1 with records = StrMap.add name.txt (param_names, field_pairs) env1.records }
         | _ -> env1)
      | Ast.DActor (_, name, actor, _) ->
        register_actor_ctors ~ci_module:m.Ast.mod_name.txt env name actor
      | Ast.DSig (name, sdef, _) ->
        { env with sigs = (name.txt, sdef) :: env.sigs }
      | Ast.DInterface (idef, _) ->
        { env with interfaces = StrMap.add idef.iface_name.txt idef env.interfaces }
      | Ast.DImpl (idef, _) ->
        register_impl_shape env idef ~decl_module:m.Ast.mod_name.txt
          ~own_types:entry_own_types
      | Ast.DMod (mname, _, inner_decls, _) ->
        (* Interface implementations declared in sibling modules must be
           visible unit-wide regardless of the order modules are checked in:
           CInterface constraints discharge at declaration boundaries, so an
           impl that is only registered when its defining module is reached
           cannot satisfy constraints from modules checked earlier. *)
        register_module_impls ~path:mname.Ast.txt env inner_decls
      | _ -> env
    ) init decls in
  let ctx_env pre_env =
    { pre_env with
      current_module = m.Ast.mod_name.txt;
      own_records = own_records_in ~outer:[] m.Ast.mod_decls;
      always_linear_types =
        always_linear_names ~modname:m.Ast.mod_name.txt m.Ast.mod_decls
        @ pre_env.always_linear_types;
      enclosing_package =
        (if pre_env.enclosing_package = "" then m.Ast.mod_name.txt
         else pre_env.enclosing_package) } in
  (* The dependency layer ([Typecheck_layer], specs/features/typecheck-layer.md).
     [Some (r, r_plan, blob, _)]: the dependency modules were checked on their
     own, on the seed, by a builder process (now or by an earlier build), and
     [blob] is the state that check ended in.  This check installs it and
     goes on with [r], the project's own declarations.  [None]: one
     whole-program check, exactly as without [?layer]. *)
  let staged =
    match layer, seed with
    | _ when entry_references <> [] -> None
    | Some (lh : Typecheck_layer.hooks), Some (seed_summary, _) ->
      let is_l d = match d with
        | Ast.DMod (_, Ast.Public, _, _) -> lh.Typecheck_layer.lh_is_layer d
        | _ -> false in
      let l, r = List.partition is_l m.Ast.mod_decls in
      if l = [] then None
      else
        (* The modules are checked in the order a whole-program check puts
           them in, the dependencies' ahead of the rest: each side keeps its
           own relative order and its own groups. *)
        let ordered = reorder_decls m.Ast.mod_decls in
        let groups = !last_dep_groups in
        let l_ord, r_ord = List.partition is_l ordered in
        let name_of = function Ast.DMod (n, _, _, _) -> n.Ast.txt | _ -> "" in
        let l_names =
          List.fold_left (fun s d -> StringSet.add (name_of d) s) StringSet.empty l in
        let in_l (n, _, _, _) = StringSet.mem n l_names in
        let l_plan = (l_ord, List.filter in_l groups, l_names) in
        let r_plan =
          (r_ord, List.filter (fun g -> not (in_l g)) groups,
           List.fold_left (fun s (n, _, _, _) -> StringSet.add n s) StringSet.empty groups) in
        Tc_prof.stamp "layer-order";
        (match layer_ineligible ~entry:m.Ast.mod_name.txt ~groups l r with
         | Some why -> lh.Typecheck_layer.lh_note ("off: " ^ why); None
         | None ->
           let build () =
             let diags0 = errors.Err.diagnostics in
             let init = Lazy.force pass1_init in
             let e = pass1_fold init l in
             let e = ctx_env e in
             let e = check_decls_with_callarity ~plan:l_plan e l in
             let rec added acc ds =
               if ds == diags0 then acc
               else match ds with [] -> acc | d :: rest -> added (d :: acc) rest in
             match List.find_opt (fun (d : Err.diagnostic) -> d.Err.severity = Err.Error)
                     (added [] errors.Err.diagnostics) with
             | Some d ->
               Error (Printf.sprintf "a dependency module has a type error on its own (%s:%d: %s)"
                        d.Err.span.Ast.file d.Err.span.Ast.start_line
                        (match String.index_opt d.Err.message '\n' with
                         | Some i -> String.sub d.Err.message 0 i | None -> d.Err.message))
             | None ->
               (try Ok (Marshal.to_string (layer_capture ~seed_vars:init.vars e)
                          [ Marshal.Closures ])
                with Failure msg | Invalid_argument msg ->
                  Error ("the layer's state could not be stored: " ^ msg)) in
           Tc_prof.stamp "layer-eligible";
           (match layer_key ~m ~l ~l_order:(List.map name_of l_ord) ~r ~seed:seed_summary with
            | exception (Failure why | Invalid_argument why) ->
              lh.Typecheck_layer.lh_note ("off: the layer key could not be computed: " ^ why);
              None
            | key ->
              Tc_prof.stamp "layer-key";
              (match lh.Typecheck_layer.lh_obtain ~key ~build with
               | Ok blob -> Some (r, r_plan, blob, seed_summary)
               | Error why -> lh.Typecheck_layer.lh_note ("off: " ^ why); None)))
    | _ -> None in
  let layer_errors_base = ref None in
  let layer_last_id = ref 0 and layer_vars = ref StrMap.empty in
  (* The seed's own bindings, for [Ghost.check] below. *)
  let seed_vars = ref (lazy (match seed with
      | Some (_, se) -> Some (Lazy.force se).vars
      | None -> None)) in
  let pre_env = match staged with
    | None -> pass1_fold (Lazy.force pass1_init) m.Ast.mod_decls
    | Some (r, _, blob, _) ->
      Tc_prof.stamp "layer-read";
      let (e, layer_ctx, vars) = layer_install ~errors blob in
      layer_errors_base := Some (layer_ctx, layer_ctx.Err.diagnostics);
      layer_last_id := !Typecheck_types._counter;
      layer_vars := e.vars;
      seed_vars := Lazy.from_val (Some vars);
      Tc_prof.stamp "layer-install";
      (* Pass 1 of the project's declarations sees the context fields a
         whole-program pass 1 has (the seed's), not the ones pass 2 runs
         with. *)
      let e = match staged with
        | Some (_, _, _, ss) ->
          { e with current_module = ss.ss_current_module;
                   own_records = ss.ss_own_records;
                   enclosing_package = ss.ss_enclosing_package }
        | None -> e in
      pass1_fold { e with json_derive_sites } r
  in
  (* With a layer installed, the table every environment of the layer
     writes to is the layer's own: it is this check's type map from here. *)
  let type_map = pre_env.type_map in
  (* Pass 1b: the entry module's own declarations live at the TOP LEVEL of the
     combined module (only the imported sibling modules are wrapped in [DMod]).
     They were registered under their BARE names above, but sibling modules
     refer to the entry's types with the entry module's QUALIFIED prefix
     (`Config.Site`).  Without a qualified binding those references fall through
     to the module registry, which has no record-field information and so
     resolves a record type to a NOMINAL `TCon` that will not unify with the
     entry module's own structural use of it.  Pre-bind the entry's top-level
     declarations under its module name exactly as a wrapped sibling would be,
     so qualified and unqualified references resolve to the same type.  Skip
     [DMod]s so imported modules are not double-prefixed. *)
  let pre_env =
    let top_level = List.filter
      (function Ast.DMod _ -> false | _ -> true) m.Ast.mod_decls in
    prebind_mod_members m.Ast.mod_name.txt pre_env top_level
  in
  Tc_prof.stamp "pass1";
  (* Pass 2: full checking *)
  let pre_env = match staged with
    | None -> ctx_env pre_env
    | Some _ ->
      (* [always_linear_types] already holds the whole program's names: the
         layer was checked with them. *)
      { pre_env with
        current_module = m.Ast.mod_name.txt;
        own_records = own_records_in ~outer:[] m.Ast.mod_decls;
        enclosing_package =
          (if pre_env.enclosing_package = "" then m.Ast.mod_name.txt
           else pre_env.enclosing_package) } in
  let final_env =
    Fun.protect ~finally:(fun () -> early := outer_early) @@ fun () ->
    match staged with
    | None -> check_decls_with_callarity pre_env m.Ast.mod_decls
    | Some (r, r_plan, _, _) ->
      (match Option.bind layer (fun lh -> lh.Typecheck_layer.lh_modules) with
       | Some store when !early.et_covered = [] ->
         check_decls_stored ~store ~base_id:!layer_last_id ~base_vars:!layer_vars
           ~prebound:prebound_ids pre_env r_plan r
       | Some store ->
         store.Typecheck_layer.ms_note
           "off: the program declares a function named like a library's";
         check_decls_with_callarity ~plan:r_plan pre_env r
       | None -> check_decls_with_callarity ~plan:r_plan pre_env r) in
  Tc_prof.stamp "pass2";
  (* MARCH_TC_ORDER_TRACE: the scheme every pre-bound public fn ended with, one
     line each, variables lettered afresh per line so two runs compare. *)
  if order_trace_file () <> None then begin
    List.iter (fun qname ->
        match StrMap.find_opt qname final_env.vars with
        | None -> ()
        | Some sch ->
          reset_tvar_display_names ();
          let text = match sch with
            | Mono t -> pp_ty (repr t)
            | Poly (ids, cs, t) ->
              Printf.sprintf "forall %d%s. %s" (List.length ids)
                (if cs = [] then "" else Printf.sprintf " (%d constraints)" (List.length cs))
                (pp_ty (repr t)) in
          order_trace [ "scheme"; qname; text ])
      (List.rev !order_prebound);
    reset_tvar_display_names ()
  end;
  (* Enforce the mint_cap gate on every recorded site (result now pinned;
     enclosing fn/module context captured at record time). Shared ref → one sweep
     at the entry module covers every nested module's sites. *)
  check_mint_cap_sites final_env;
  check_linear_instantiations final_env;
  untyped_reply_handlers := [];
  check_untyped_call_form final_env;
  untyped_form_actors := outer_form_actors;
  untyped_form_calls := outer_form_calls;
  check_cap_dict_decls final_env;
  check_cap_impl_sites final_env;
  check_json_cap_sites final_env;
  check_node_send_sites ~entry:m.Ast.mod_name.txt final_env;
  (* Logical races: Vault check-then-act, and parallel lambdas that write a
     shared key or print (specs/progress/2026-11-16-race-warnings.md). *)
  Typecheck_races.check_module ~iter_expr
    ~own_exprs:Typecheck_caps.module_own_exprs final_env.errors m.Ast.mod_decls;
  (* Ocap phase 7b: `Cap(IO.X)` values and `cap_narrow` are retired, and
     `main` takes no `Cap` parameters (lib/typecheck/typecheck_retire.ml). *)
  (* `march check` wraps its files in a synthetic [LibCheck] module, one
     [DMod] per file, so a file's `main` is one level down there. *)
  Typecheck_retire.check_module ~wrapped:(m.Ast.mod_name.Ast.txt = "LibCheck") ~iter_expr final_env.errors
    m.Ast.mod_decls;
  (* A Listener whose last use is Socket.local_port (decision D-a). *)
  Listener_lint.check_module ~iter_expr
    ~own_exprs:Typecheck_caps.module_own_exprs final_env.errors m.Ast.mod_decls;
  (* Validate capability declarations for the top-level module *)
  (* The entry module's own name is NOT a prefix segment for cap-closure keys:
     TIR unwraps the entry module (see [lib/tir/lower.ml]'s [mod_prefix]
     accumulation, which starts empty at the entry level), so top-level
     functions are keyed by their bare name and nested DMod functions are
     keyed starting from that nested module's own name (e.g. "Lib.Sub.f"),
     never "EntryName.Lib.Sub.f". *)
  Tc_prof.stamp "sites-races-retire";
  (* Again: loading the stdlib seed above may have been a check of its own. *)
  March_ast.Entry_module.name := m.Ast.mod_name.Ast.txt;
  check_module_needs final_env m.Ast.mod_name m.Ast.mod_decls
    ~cap_qname_prefix:"";
  Tc_prof.stamp "module-needs";
  check_deferred_imports final_env;
  report_cap_result_discards ();
  (* R1: hold the program's capability closure under main's grant. *)
  (* [check_main_grant] deliberately does not consult [deps]/[unknown] (see
     its own comment on the [unknown]-ignoring arm), and after stage C's
     removal nothing else reads them from THIS table either — [dump_cap_rows]
     solves its own copy independently, gated behind [MARCH_DUMP_CAP_ROWS], so
     it does not benefit from (or need) this one being solved with rows.
     [~with_rows:false] keeps this call at the caps-only fixpoint, which is
     what [check_main_grant] actually reads — this was the pre-stage-C cost
     and stays that with stage C gone. *)
  (* Caps only: [check_fn_bounds] computes its bound points' [unknown] flags
     itself, from what each one reaches, and nothing reads [deps]. *)
  let cap_rows = fn_capability_rows_tbl ~with_rows:false final_env in
  dump_cap_rows final_env;
  check_main_grant ~rows:cap_rows ~mod_name:m.Ast.mod_name final_env m.Ast.mod_decls;
  check_fn_bounds ~rows:cap_rows final_env;
  check_restrict_reach ~rows:cap_rows final_env;
  (* Dependency grants: the reached code of each granted package, held
     under its grant.  No-op without a grants file. *)
  if !March_caps.Dep_grants.reach_only then add_test_keys final_env m.Ast.mod_decls;
  check_dep_grants ~rows:cap_rows ~entry_mod:m.Ast.mod_name final_env;
  (* Per-role grants: the same walk from each runner-entry callback, bounded
     by `role R needs ...` (distributed-deploys step 4).  No-op for a
     program with no grant line. *)
  check_role_grants final_env m.Ast.mod_decls;
  (* The `--check`-side capability ceiling (opt-in via [cap_strict_ceiling],
     set by the driver on the `--check`/`--check-json` path). Build a
     module -> diagnostic-span map: each module's first [DNeeds] span, or its
     header span if it declares none, so a violation and its `needs` fix land
     where a user would add the line. The entry module is keyed by its own
     name to match [owner_of]'s resolution of bare (entry-unwrapped) names. *)
  Tc_prof.stamp "cap-rows-grants";
  if !cap_strict_ceiling then begin
    let module_spans = ref [] in
    let first_needs_span decls hdr =
      let rec go = function
        | Ast.DNeeds (_, sp) :: _ -> sp
        | _ :: rest -> go rest
        | [] -> hdr
      in
      go decls
    in
    let rec collect prefix decls hdr =
      let name = if prefix = "" then m.Ast.mod_name.Ast.txt else prefix in
      module_spans := (name, first_needs_span decls hdr) :: !module_spans;
      List.iter
        (function
          | Ast.DMod (n, _, inner, msp) ->
            let p = if prefix = "" then n.Ast.txt else prefix ^ "." ^ n.Ast.txt in
            collect p inner msp
          | _ -> ())
        decls
    in
    collect "" m.Ast.mod_decls m.Ast.mod_name.Ast.span;
    check_stdlib_mediated_ceiling final_env errors
      ~entry_name:m.Ast.mod_name.Ast.txt
      ~entry_needs:final_env.mod_needs
      ~module_spans:!module_spans
  end;
  (* Validate cap no_panic invariant if declared *)
  if final_env.no_panic_mod then
    check_no_panic_module errors final_env m.Ast.mod_decls;
  (* Validate cap pure invariant if declared *)
  if final_env.pure_mod then
    check_pure_module errors final_env m.Ast.mod_decls;
  (* Validate cap no_extern invariant if declared *)
  if final_env.no_extern_mod then
    check_no_extern_module errors final_env m.Ast.mod_decls;
  (* Validate cap deterministic invariant if declared *)
  if final_env.deterministic_mod then
    check_deterministic_module errors final_env m.Ast.mod_decls;
  (* A function stored in a record field with a different parameter count
     than the field's call sites apply it with. *)
  check_field_call_arities errors;
  (* Warn about any unused imports or aliases *)
  warn_unused_imports final_env;
  (* Two-state specs (lib/desugar/two_state.ml): `old(e)` only in a
     handler's `ensures`. *)
  March_desugar.Two_state.check errors m.Ast.mod_decls;
  (* Ghost code (lib/desugar/ghost.ml): a ghost value reaches only ghost
     positions, and no linear value is observed by ghost code. *)
  March_desugar.Ghost.check errors m.Ast.mod_decls ~top:m.Ast.mod_name.Ast.txt
    (* A check seeded with the stdlib's environment has no stdlib
       declarations to scan: its globals are the seed's names. *)
    ~globals:(fun n -> match Lazy.force !seed_vars with Some vars -> StrMap.mem n vars | None -> false)
    ~exports:(fun path ->
        Option.map
          (fun (me : March_modules.Module_registry.module_exports) ->
            List.filter_map
              (fun (e : March_modules.Module_registry.export_entry) ->
                if e.ex_public then Some e.ex_name else None)
              me.me_entries)
          (March_modules.Module_registry.ensure_loaded path))
    ~reserved:(March_desugar.Lemma_erase.reserved_by
                 (List.map fst Typecheck_builtins.builtin_bindings
                  @ List.map fst Typecheck_builtins.builtin_interface_bindings))
    ~is_linear:(fun sp ->
        match Hashtbl.find_opt type_map sp with
        | Some t ->
          holds_linear final_env t
          || (match repr t with TLin ((Ast.Linear | Ast.Affine), _) -> true | _ -> false)
        | None -> false);
  Tc_prof.stamp "ceiling-ghost-misc";
  (* Pass 3: tail-call enforcement *)
  check_nonregular_types errors m.Ast.mod_decls;
  enforce_tail_calls_in_decls ~entry_file:m.Ast.mod_name.span.Ast.file ~file_mod:m.Ast.mod_name.txt errors m.Ast.mod_decls;
  last_nonexhaustive_match_spans := !(final_env.nonexhaustive_match_spans);
  Tc_prof.stamp "tailcalls";
  !capture_escape_hook ~raise_on_failure:true final_env errors m.Ast.mod_decls;
  (* A type-only entry may never call [infer_expr] after loading a cached
     stdlib environment. Lowering still needs the stdlib's solved Vault calls. *)
  Tc_prof.stamp "capture-escape";
  set_vault_type_map final_env;
  Tc_prof.stamp "vault"; Tc_prof.report ();
  (* An environment inside the layer (a record's home environment, a
     recorded discard site) reports into the layer's own diagnostic list,
     not [errors].  Move what the rest of the check put there. *)
  (match !layer_errors_base with
   | None -> ()
   | Some (ctx, base) ->
     let rec added acc ds =
       if ds == base then acc
       else match ds with [] -> acc | d :: rest -> added (d :: acc) rest in
     List.iter (Err.report errors) (added [] ctx.Err.diagnostics));
  Typecheck_entry.report errors entry_references;
  (errors, type_map, { final_env with record_names_snapshot = record_names_dump ();
                                      json_derive_sites })

(* ── Scoped handles (ocap phase 8b) ──────────────────────────────────────
   A handle that a function with a `scoped` callback parameter hands out may
   not leave the callback (specs/2026-11-11-ocap-capture-checking-design.md
   §7).  The capture pass finds it; this turns each finding into the
   `capture_escape` error.  The pass runs only for a program whose own code
   names such a function, and only when the program typechecked: its input
   is the solved type of every expression. *)

let capture_escape_message (e : Capture.escape) : string * string list =
  let subject = if e.Capture.e_label = "" then "The handle" else Printf.sprintf "`%s`" e.Capture.e_label in
  let it = if e.Capture.e_label = "" then "the handle" else Printf.sprintf "`%s`" e.Capture.e_label in
  let value =
    match e.Capture.e_shape with
    | Capture.Itself -> "it"
    | Capture.Function -> "this function captures it and"
    | Capture.Holder "" -> "a value that holds it"
    | Capture.Holder n when String.length n > 4 && String.sub n (String.length n - 4) 4 = "_Msg" ->
      "the message that holds it"
    | Capture.Holder n when String.contains n '$' -> "a value that holds it"
    | Capture.Holder n -> Printf.sprintf "the `%s` that holds it" n
  in
  let route =
    match e.Capture.e_route with
    | Capture.Returned -> "is returned"
    | Capture.Table -> "is stored in a table"
    | Capture.Message -> "is sent to an actor"
    | Capture.Actor -> "is given to a spawned actor"
    | Capture.Registry -> Printf.sprintf "is kept by `%s`" e.Capture.e_what
    | Capture.Untracked -> "is passed to code the compiler cannot follow"
  in
  (* An impl method is known to the pass as `Iface$Type.method`: the program
     wrote `method`. *)
  let written (why : string) : string =
    String.concat "`"
      (List.map
         (fun part ->
            if String.contains part '$' && not (String.contains part ' ') then
              match String.rindex_opt part '.' with
              | Some i -> String.sub part (i + 1) (String.length part - i - 1)
              | None -> part
            else part)
         (String.split_on_char '`' why))
  in
  let steps =
    List.filter_map
      (fun (why, (sp : Ast.span)) ->
         let why = written why in
         if sp = Ast.dummy_span || Typecheck_builtins.span_is_stdlib sp then None
         else if String.length why > 13 && String.sub why 0 13 = "is the handle" then None
         else if sp = e.Capture.e_open_at then None
         else Some (Printf.sprintf "line %d: %s" sp.Ast.start_line why))
      e.Capture.e_why
  in
  ( Printf.sprintf "%s cannot leave the `%s` callback, but %s %s." subject e.Capture.e_open value route,
    [ Printf.sprintf "%s is a scoped handle: it is only good until the `%s` callback returns (line %d)."
        subject e.Capture.e_open e.Capture.e_open_at.Ast.start_line ]
    @ (match steps with
       | [] -> []
       | _ -> [ Printf.sprintf "How %s gets there: %s." it (String.concat "; " steps) ])
    @ [ "Read what you need inside the callback and return the data instead." ] )

let capture_fault_for_test = Sys.getenv_opt "MARCH_CAPTURE_FAULT" <> None

let check_capture_escapes ~(raise_on_failure : bool) (env : env) (errors : Err.ctx) (decls : Ast.decl list)
    : unit =
  (* `scoped` in a declared type's field or constructor: the type conversion for a type
     declaration drops the marker without a word, so it is reported here. *)
  let rec scoped_span (t : Ast.ty) : Ast.span option =
    let first (t : Ast.ty) =
      let rec go (t : Ast.ty) =
        match t with
        | Ast.TyCon (n, _) | Ast.TyVar n -> Some n.Ast.span
        | Ast.TyArrow (a, b) -> (match go a with Some s -> Some s | None -> go b)
        | Ast.TyTuple ts -> List.find_map go ts
        | Ast.TyRecord fs -> List.find_map (fun (_, t) -> go t) fs
        | Ast.TyLinear (_, t) | Ast.TyScoped t | Ast.TyNeeds (t, _) | Ast.TyRefine (t, _, _) -> go t
        | Ast.TyNatOp (_, a, _) -> go a
        | Ast.TyNat _ | Ast.TyChan _ -> None
      in
      go t
    in
    match t with
    | Ast.TyScoped t -> Some (Option.value ~default:Ast.dummy_span (first t))
    | Ast.TyNeeds (t, _) -> scoped_span t
    | Ast.TyCon (_, args) -> List.find_map scoped_span args
    | Ast.TyArrow (a, b) -> (match scoped_span a with Some s -> Some s | None -> scoped_span b)
    | Ast.TyTuple ts -> List.find_map scoped_span ts
    | Ast.TyRecord fs -> List.find_map (fun (_, t) -> scoped_span t) fs
    | Ast.TyLinear (_, t) | Ast.TyRefine (t, _, _) -> scoped_span t
    | Ast.TyVar _ | Ast.TyNat _ | Ast.TyNatOp _ | Ast.TyChan _ -> None
  in
  let rec scoped_fields (ds : Ast.decl list) : unit =
    List.iter
      (fun (d : Ast.decl) ->
         match d with
         | Ast.DMod (_, _, inner, _) -> scoped_fields inner
         | Ast.DType (_, _, _, def, _) ->
           let tys =
             match def with
             | Ast.TDRecord fields -> List.map (fun (f : Ast.field) -> f.Ast.fld_ty) fields
             | Ast.TDVariant vs -> List.concat_map (fun (v : Ast.variant) -> v.Ast.var_args) vs
             | Ast.TDAlias _ -> []
           in
           List.iter
             (fun (ty : Ast.ty) ->
                match scoped_span ty with
                | Some span ->
                  Err.error ~code:Err.Code.scoped_misplaced errors ~span
                    "`scoped` marks the handle a callback receives, so it is written only before the \
                     parameter type of a function type that is itself a function's parameter, as in \
                     `fn with_open(path : String, body : scoped File.Handle -> r)`."
                | None -> ())
             tys
         | _ -> ())
      ds
  in
  scoped_fields decls;
  let rec declares_scoped (ds : Ast.decl list) : string list =
    List.concat_map
      (function
        | Ast.DMod (_, _, inner, _) -> declares_scoped inner
        | Ast.DFn (def, _) when Ast.scoped_params_of_attrs def.Ast.fn_attrs <> [] -> [ def.Ast.fn_name.Ast.txt ]
        | _ -> [])
      ds
  in
  let bare n = match String.rindex_opt n '.' with Some i -> String.sub n (i + 1) (String.length n - i - 1) | None -> n in
  let scoped_names =
    List.sort_uniq compare
      (Hashtbl.fold (fun k _ acc -> bare k :: acc) env.scoped_params (List.map bare (declares_scoped decls)))
  in
  (* Does the program's own code name one of them?  Every body, by its free
     names (a local of the same name only runs the pass for nothing). *)
  let names_one (e : Ast.expr) : bool = List.exists (fun n -> List.mem (bare n) scoped_names) (free_vars_expr [] e) in
  let fn_names_one (def : Ast.fn_def) : bool =
    List.exists
      (fun (c : Ast.fn_clause) -> names_one c.Ast.fc_body || Option.fold ~none:false ~some:names_one c.Ast.fc_guard)
      def.Ast.fn_clauses
  in
  let rec refers (ds : Ast.decl list) : bool =
    List.exists
      (fun (d : Ast.decl) ->
         match d with
         | Ast.DMod (_, _, inner, _) | Ast.DDescribe (_, inner, _) -> refers inner
         | Ast.DFn (def, sp) -> (not (Typecheck_builtins.span_is_stdlib sp)) && fn_names_one def
         | Ast.DLet (_, b, sp) -> (not (Typecheck_builtins.span_is_stdlib sp)) && names_one b.Ast.bind_expr
         | Ast.DTest (t, sp) -> (not (Typecheck_builtins.span_is_stdlib sp)) && names_one t.Ast.test_body
         | Ast.DSetup (e, sp) | Ast.DSetupAll (e, sp) -> (not (Typecheck_builtins.span_is_stdlib sp)) && names_one e
         | Ast.DActor (_, _, a, sp) ->
           (not (Typecheck_builtins.span_is_stdlib sp))
           && (names_one a.Ast.actor_init
               || List.exists
                    (fun (h : Ast.actor_handler) -> names_one h.Ast.ah_body)
                    (a.Ast.actor_handlers @ Option.to_list a.Ast.actor_on_stop))
         | Ast.DImpl (impl, sp) ->
           (not (Typecheck_builtins.span_is_stdlib sp))
           && List.exists (fun (_, def) -> fn_names_one def) impl.Ast.impl_methods
         | Ast.DInterface (iface, sp) ->
           (not (Typecheck_builtins.span_is_stdlib sp))
           && List.exists
                (fun (md : Ast.method_decl) -> Option.fold ~none:false ~some:names_one md.Ast.md_default)
                iface.Ast.iface_methods
         | _ -> false)
      ds
  in
  (* ocap phase 8c: a capture set written where nothing reads it (a private
     function, a let, a lambda's parameter, a type alias) is an error, not a
     silent no-op: only a public signature and a declared type's field say
     what a value may capture. *)
  let rec has_needs (t : Ast.ty) : bool =
    match t with
    | Ast.TyNeeds _ -> true
    | Ast.TyCon (_, ts) | Ast.TyTuple ts -> List.exists has_needs ts
    | Ast.TyArrow (a, b) -> has_needs a || has_needs b
    | Ast.TyRecord fs -> List.exists (fun (_, t) -> has_needs t) fs
    | Ast.TyLinear (_, t) | Ast.TyScoped t | Ast.TyRefine (t, _, _) -> has_needs t
    | Ast.TyVar _ | Ast.TyNat _ | Ast.TyNatOp _ | Ast.TyChan _ -> false
  in
  let rec needs_span (t : Ast.ty) : Ast.span =
    match t with
    | Ast.TyNeeds (t, _) | Ast.TyLinear (_, t) | Ast.TyScoped t | Ast.TyRefine (t, _, _) -> needs_span t
    | Ast.TyCon (n, ts) -> (match List.find_opt has_needs ts with Some t -> needs_span t | None -> n.Ast.span)
    | Ast.TyVar n -> n.Ast.span
    | Ast.TyArrow (a, b) -> if has_needs a then needs_span a else needs_span b
    | Ast.TyTuple ts -> (match List.find_opt has_needs ts with Some t -> needs_span t | None -> Ast.dummy_span)
    | Ast.TyRecord fs -> (match List.find_opt (fun (_, t) -> has_needs t) fs with Some (_, t) -> needs_span t | None -> Ast.dummy_span)
    | Ast.TyNat _ | Ast.TyNatOp _ | Ast.TyChan _ -> Ast.dummy_span
  in
  let misplaced (where : string) (t : Ast.ty) =
    if has_needs t then
      Err.error ~code:Err.Code.capture_set_misplaced errors ~span:(needs_span t)
        (Printf.sprintf
           "A capture set written in %s means nothing there: only a public function's signature and a \
            declared type's field say what a value may capture. Elsewhere it is inferred; remove the `needs`."
           where)
  in
  let in_body (e : Ast.expr) =
    iter_expr
      (function
        | Ast.ELet (b, _) -> Option.iter (misplaced "a `let` annotation") b.Ast.bind_ty
        | Ast.ELam (ps, _, _) -> List.iter (fun (p : Ast.param) -> Option.iter (misplaced "a lambda's parameter") p.Ast.param_ty) ps
        | _ -> ())
      e
  in
  let rec written_vars_in (t : Ast.ty) : string list =
    match t with
    | Ast.TyNeeds (t, es) ->
      List.filter_map (function Ast.NeedsVar n -> Some n.Ast.txt | Ast.NeedsScope _ -> None) es @ written_vars_in t
    | Ast.TyCon (_, ts) | Ast.TyTuple ts -> List.concat_map written_vars_in ts
    | Ast.TyArrow (a, b) -> written_vars_in a @ written_vars_in b
    | Ast.TyRecord fs -> List.concat_map (fun (_, t) -> written_vars_in t) fs
    | Ast.TyLinear (_, t) | Ast.TyScoped t | Ast.TyRefine (t, _, _) -> written_vars_in t
    | Ast.TyVar _ | Ast.TyNat _ | Ast.TyNatOp _ | Ast.TyChan _ -> []
  in
  let fn_param_tys (def : Ast.fn_def) : (string * Ast.ty option) list =
    List.concat_map
      (fun (cl : Ast.fn_clause) ->
         List.filter_map
           (function
             | Ast.FPNamed p | Ast.FPDefault (p, _) -> Some (p.Ast.param_name.Ast.txt, p.Ast.param_ty)
             | Ast.FPPat _ -> None)
           cl.Ast.fc_params)
      def.Ast.fn_clauses
  in
  (* A capture variable in a function's clause names what a parameter
     carries: one that no parameter's type writes is most likely a
     capability misspelt in lower case, and as a variable it would quietly
     drop the clause's run-time limit. *)
  let clause_vars (def : Ast.fn_def) ~(private_ : bool) =
    match Ast.needs_vars_of_attrs def.Ast.fn_attrs with
    | [] -> ()
    | vs ->
      let ps = fn_param_tys def in
      let known =
        List.map fst ps @ List.concat_map (fun (_, t) -> Option.fold ~none:[] ~some:written_vars_in t) ps
      in
      List.iter
        (fun v ->
           if private_ then
             Err.error ~code:Err.Code.capture_set_misplaced errors ~span:def.Ast.fn_name.Ast.span
               (Printf.sprintf
                  "`%s` in the clause of `%s` is a capture variable, which only a public function's clause \
                   lists: a private function's are inferred. Remove it."
                  v def.Ast.fn_name.Ast.txt)
           else if not (List.mem v known) then
             Err.error ~code:Err.Code.capture_set_misplaced errors ~span:def.Ast.fn_name.Ast.span
               (Printf.sprintf
                  "`%s` in the clause of `%s` is a capture variable, but no parameter of `%s` carries it. \
                   A capability is written with capitals (`IO.Console`); a capture variable must also be \
                   written on a parameter's type (`f : a -> b needs %s`)."
                  v def.Ast.fn_name.Ast.txt def.Ast.fn_name.Ast.txt v))
        vs
  in
  let rec scan_written (ds : Ast.decl list) =
    List.iter
      (fun (d : Ast.decl) ->
         match d with
         | Ast.DMod (_, _, inner, _) | Ast.DDescribe (_, inner, _) -> scan_written inner
         | Ast.DFn (def, sp) when not (Typecheck_builtins.span_is_stdlib sp) ->
           clause_vars def ~private_:(def.Ast.fn_vis = Ast.Private);
           if def.Ast.fn_vis = Ast.Private then begin
             List.iter
               (fun (cl : Ast.fn_clause) ->
                  List.iter
                    (function
                      | Ast.FPNamed p | Ast.FPDefault (p, _) -> Option.iter (misplaced "a private function's signature") p.Ast.param_ty
                      | Ast.FPPat _ -> ())
                    cl.Ast.fc_params)
               def.Ast.fn_clauses;
             Option.iter (misplaced "a private function's signature") def.Ast.fn_ret_ty
           end;
           List.iter (fun (cl : Ast.fn_clause) -> in_body cl.Ast.fc_body) def.Ast.fn_clauses
         | Ast.DLet (_, b, sp) when not (Typecheck_builtins.span_is_stdlib sp) ->
           Option.iter (misplaced "a `let` annotation") b.Ast.bind_ty;
           in_body b.Ast.bind_expr
         | Ast.DType (_, _, _, Ast.TDAlias (t, _), sp) when not (Typecheck_builtins.span_is_stdlib sp) ->
           ignore sp; misplaced "a type alias" t
         | Ast.DImpl (impl, sp) when not (Typecheck_builtins.span_is_stdlib sp) ->
           List.iter
             (fun (_, (def : Ast.fn_def)) ->
                List.iter (fun (_, t) -> Option.iter (misplaced "an impl method's signature") t) (fn_param_tys def);
                Option.iter (misplaced "an impl method's signature") def.Ast.fn_ret_ty;
                clause_vars def ~private_:true;
                List.iter (fun (cl : Ast.fn_clause) -> in_body cl.Ast.fc_body) def.Ast.fn_clauses)
             impl.Ast.impl_methods
         | Ast.DInterface (iface, sp) when not (Typecheck_builtins.span_is_stdlib sp) ->
           List.iter
             (fun (md : Ast.method_decl) ->
                misplaced "an interface method's type (not yet checked there)" md.Ast.md_ty;
                Option.iter in_body md.Ast.md_default)
             iface.Ast.iface_methods
         | Ast.DActor (_, _, a, sp) when not (Typecheck_builtins.span_is_stdlib sp) ->
           List.iter (fun (p : Ast.param) -> Option.iter (misplaced "an actor's parameter") p.Ast.param_ty) a.Ast.actor_init_params;
           in_body a.Ast.actor_init;
           List.iter
             (fun (h : Ast.actor_handler) ->
                List.iter (fun (p : Ast.param) -> Option.iter (misplaced "a message handler's parameter") p.Ast.param_ty) h.Ast.ah_params;
                in_body h.Ast.ah_body)
             (a.Ast.actor_handlers @ Option.to_list a.Ast.actor_on_stop)
         | _ -> ())
      ds
  in
  scan_written decls;
  (* The written-signature rules (ocap phase 8c) need the pass when the
     program writes a set in a public signature or a field, or has a public
     function that takes a handle (the borrow rule), or (8c-2) writes in a
     public signature a type that may hold a function value: a bare one there
     captures nothing.  A type of builtin scalars alone cannot. *)
  let handle_ty (t : Ast.ty) =
    match t with
    | Ast.TyCon (n, []) -> List.mem n.Ast.txt Capture_ty.handle_builtins
    | _ -> false
  in
  let rec may_hold_fn (t : Ast.ty) =
    match t with
    | Ast.TyArrow _ | Ast.TyNeeds _ -> true
    | Ast.TyCon (n, args) ->
      not (List.mem n.Ast.txt [ "Int"; "Float"; "String"; "Bool"; "Char"; "Byte"; "Bytes"; "Unit"; "List"; "Option"; "Result"; "Map"; "Set"; "Array" ])
      || List.exists may_hold_fn args
    | Ast.TyTuple ts -> List.exists may_hold_fn ts
    | Ast.TyRecord fs -> List.exists (fun (_, t) -> may_hold_fn t) fs
    | Ast.TyLinear (_, t) | Ast.TyScoped t | Ast.TyRefine (t, _, _) -> may_hold_fn t
    | _ -> false
  in
  let has_needs t = has_needs t || may_hold_fn t in
  let rec wants_signatures (ds : Ast.decl list) : bool =
    List.exists
      (fun (d : Ast.decl) ->
         match d with
         | Ast.DMod (_, _, inner, _) -> wants_signatures inner
         | Ast.DFn (def, sp) when def.Ast.fn_vis = Ast.Public && not (Typecheck_builtins.span_is_stdlib sp) ->
           Option.fold ~none:false ~some:has_needs def.Ast.fn_ret_ty
           || List.exists
                (fun (cl : Ast.fn_clause) ->
                   List.exists
                     (function
                       | Ast.FPNamed p | Ast.FPDefault (p, _) ->
                         Option.fold ~none:false ~some:(fun t -> has_needs t || handle_ty t) p.Ast.param_ty
                       | Ast.FPPat _ -> false)
                     cl.Ast.fc_params)
                def.Ast.fn_clauses
         | Ast.DType (_, _, _, (Ast.TDRecord _ | Ast.TDVariant _ as td), sp) when not (Typecheck_builtins.span_is_stdlib sp) ->
           let tys =
             match td with
             | Ast.TDRecord fs -> List.map (fun (f : Ast.field) -> f.Ast.fld_ty) fs
             | Ast.TDVariant vs -> List.concat_map (fun (v : Ast.variant) -> v.Ast.var_args) vs
             | Ast.TDAlias _ -> []
           in
           List.exists has_needs tys
         | _ -> false)
      ds
  in
  if (not (Err.has_errors errors))
     && ((scoped_names <> [] && refers decls) || wants_signatures decls)
     && Sys.getenv_opt "MARCH_CAPTURE_ESCAPE" <> Some "off"
  then begin
    match
      if capture_fault_for_test then failwith "MARCH_CAPTURE_FAULT";
      Capture.analyse env decls
    with
    | r ->
      List.iter
        (fun (e : Capture.escape) ->
           let message, notes = capture_escape_message e in
           Err.report errors
             { Err.severity = Err.Error; span = e.Capture.e_at; message; labels = []; notes;
               code = Err.Code.capture_escape; fix = None })
        r.Capture.escapes;
      List.iter
        (fun (f : Capture.sig_finding) ->
           Err.report errors
             { Err.severity = (if f.Capture.f_warning then Err.Warning else Err.Error); span = f.Capture.f_at;
               message = f.Capture.f_message; labels = []; notes = f.Capture.f_notes; code = f.Capture.f_code;
               fix = f.Capture.f_fix })
        r.Capture.signature_findings
    | exception exn ->
      let msg = Printf.sprintf "internal compiler error in the scoped-handle check: %s" (Printexc.to_string exn) in
      (* Never a silent accept.  The editor and the REPL get a diagnostic, not
         a dead server; a build stops. *)
      if raise_on_failure then failwith msg
      else Err.error ~code:Err.Code.internal_error errors ~span:Ast.dummy_span msg
  end

let () = capture_escape_hook := check_capture_escapes

let check_module ?errors (m : Ast.module_) : Err.ctx * (Ast.span, ty) Hashtbl.t =
  let (errs, type_map, _env) = check_module_core ?errors m in
  (errs, type_map)

(** Like [check_module], but also returns every resolved call/ctor/type
    reference recorded during checking — used by [forge search --callers].
    Order is call-order, most-recent-first is reversed back to source order. *)
let check_module_with_refs ?errors (m : Ast.module_)
    : Err.ctx * (Ast.span, ty) Hashtbl.t * ref_record list =
  let (errs, type_map, final_env) = check_module_core ?errors m in
  (errs, type_map, List.rev !(final_env.refs))

(** Like [check_module] but starts from a pre-built environment.
    Used by the REPL JIT to typecheck user expressions incrementally
    without re-typechecking stdlib on every input.

    [env] should be the environment produced by loading stdlib
    (via [base_env] + repeated [check_decl] calls).  The [type_map]
    inside [env] is mutated in place with new span→type entries. *)

(* Side channel for [check_module_with_env_full]: the last final env produced
   by [check_module_with_env].  Set at the end of pass 2; read immediately by
   the [_full] wrapper.  Single-threaded use only (LSP analyse / REPL JIT). *)
let last_with_env_final : env ref = ref (make_env (Err.create ()) (Hashtbl.create 0))

let check_module_with_env (env : env) (m : Ast.module_) : Err.ctx * (Ast.span, ty) Hashtbl.t =
  record_names_load env.record_names_snapshot;   (* per-check, see [record_names_dump] *)
  (* The REPL-JIT path does not go through [check_module_core]: reset the
     callee -> call span map behind the [stdlib_internal] fix here too, so a
     span from an earlier fragment cannot feed this one's replacement.
     [Json_dispatch] is deliberately NOT reset: it is read at run time
     (eval's `from_json` dispatch), and a function an earlier fragment
     defined can still run now. *)
  Hashtbl.reset stdlib_only_call_spans;
  let errors = env.errors in
  let type_map = env.type_map in
  (* A fresh placeholder registry, as [check_module_core] does: the sibling
     modules of this check are closed group by group too ([close_dep_group]),
     and must reconcile this check's placeholders, not an earlier one's. *)
  reset_order_audit ~unit_name:m.Ast.mod_name.Ast.txt;
  March_ast.Entry_module.name := m.Ast.mod_name.Ast.txt;
  let outer_early = !early in
  early := new_early_table ();
  let rec prebind_mod_members_inc ?(opaque = StringSet.empty) prefix e decls =
    (* See [prebind_mod_members]: suppress bare-constructor seeding for types a
       sibling `sig` exports opaquely. *)
    let sub_opaque =
      List.fold_left (fun m d -> match d with
        | Ast.DSig (sname, sdef, _) ->
          let ts = List.fold_left (fun s ((tn : Ast.name), _) -> StringSet.add tn.Ast.txt s)
                     StringSet.empty sdef.Ast.sig_types in
          StrMap.add sname.Ast.txt ts m
        | _ -> m) StrMap.empty decls in
    List.fold_left (fun e d ->
        match d with
        | Ast.DFn (def, _) when def.fn_vis = Ast.Public ->
          let qname = prefix ^ "." ^ def.fn_name.txt in
          if StrMap.mem qname e.vars then e
          else begin
            let tv = (early_fn ~path:prefix ~name:def.fn_name.txt
                        ~span:def.fn_name.span (Some def)).ef_ph in
            if prebind_fn_scheme def = None then
              register_order_placeholder ~qname ~owner:prefix tv;
            bind_var qname (Mono tv) e
          end
        | Ast.DType (vis, name, params, typedef, _)
        | Ast.DAlwaysLinearType (_, vis, name, params, typedef, _) when vis = Ast.Public ->
          let qname = prefix ^ "." ^ name.txt in
          let e1 =
            let e = if StrMap.mem qname e.types then e
              else { e with types = StrMap.add qname (List.length params) e.types } in
            (* Register the BARE type name too, not just the module-qualified
               one.  A submodule of a cyclically-dependent module set (e.g.
               `Conduit.WorkflowContext` referencing `WorkflowError`, defined in
               parent `Conduit`) has no `use`/`import` and resolves the parent's
               types by bare name.  With only the qualified key seeded in Pass 1,
               the bare form was registered lazily during the definer's Pass-2
               check — so a referrer checked BEFORE the definer failed, making
               resolution depend on check order (which a cyclic module graph
               cannot make deterministic).  Top-level types (:8929) and records
               (below) already seed the bare name here; this closes the gap for
               nested-module types.  Don't clobber a bare name already bound by a
               top-level/entry definition. *)
            if StrMap.mem name.txt e.types then e
            else { e with types = StrMap.add name.txt (List.length params) e.types } in
          (match typedef with
           | Ast.TDVariant variants ->
             let param_names = List.map (fun (p : Ast.name) -> p.txt) params in
             List.fold_left (fun acc (v : Ast.variant) ->
                 let qctor = prefix ^ "." ^ v.var_name.txt in
                 (* [ci_type] is the BARE type name, matching check_decl (:7217)
                    and the top-level Pass-1 path (:8929).  Using the qualified
                    [qname] here was the sole site producing a qualified nominal
                    type for a constructor: a cross-module fully-qualified
                    reference (`Conduit.Telemetry.JobEnqueued`) resolved through
                    this prebind entry BEFORE the definer's Pass-2 check yielded
                    `TCon("Conduit.Telemetry.ConduitTelemetryEvent")`, which does
                    not unify with the bare `ConduitTelemetryEvent` that every
                    signature uses ("expected X but got Mod.X").  The type side
                    already canonicalizes qualified->bare (see [canon_name]); the
                    constructor side must agree by carrying the bare type. *)
                 let ci = { ci_type = Typecheck_nominal.decl_identity name; ci_params = param_names;
                            ci_arg_tys = v.var_args; ci_module = prefix; ci_vis = v.var_vis;
                            ci_is_actor_msg = false; ci_reply = None } in
                 (* Only seed the bare module-qualified ctor key (`Mod.Ctor`)
                    for PUBLIC constructors.  A private constructor — notably an
                    `opaque type`'s, whose variants the parser marks Private
                    while keeping the type Public — must stay unreferenceable
                    from a sibling module, or `Mod.Ctor(...)` from outside would
                    typecheck clean and bypass the opacity boundary.  The
                    disambiguated `Mod.Type.Ctor` key below is already gated the
                    same way; the Pass-2 DMod export step also keeps only public
                    ctors, but it StrMap.unions over this Pass-1 entry, so an
                    ungated bare key here would survive and defeat that filter. *)
                 let acc =
                   if v.var_vis = Ast.Public
                   then { acc with ctors = add_ctor qctor ci acc.ctors }
                   else acc in
                 (* Also register the disambiguated module.type.ctor form
                    ("Md.Inline.Text").  A wrapped sibling gets this key from the
                    DMod export step, but the ENTRY module is unwrapped (top
                    level) so Pass 1b is the only place it is registered — a
                    sibling that writes `Md.Inline.Text` to disambiguate a shared
                    constructor name would otherwise fail to resolve it.  The
                    ci_type is the BARE type name, matching the constructor's
                    lowering key, so it cannot perturb codegen. *)
                 if v.var_vis <> Ast.Public then acc
                 else
                   let type_qctor = qname ^ "." ^ v.var_name.txt in
                   let type_ci = { ci_type = Typecheck_nominal.decl_identity name; ci_params = param_names;
                                   ci_arg_tys = v.var_args; ci_module = prefix; ci_vis = v.var_vis;
                                   ci_is_actor_msg = false; ci_reply = None } in
                   let acc = { acc with ctors = add_ctor type_qctor type_ci acc.ctors } in
                   (* A type exported opaquely by a sibling `sig` keeps its
                      constructors hidden: don't seed the short (bare / bare-type)
                      forms that would let a cross-module reference reach them. *)
                   if StringSet.mem name.txt opaque then acc
                   else
                     (* The disambiguation form written in code uses the BARE type
                        name (`WorkflowError.Failed`), not the module-qualified
                        type (`Conduit.WorkflowError.Failed`).  The top-level path
                        (:8929 `qual_key`) seeds this bare-type key; nested-module
                        types need it too, else a cross-module `Type.Ctor`
                        reference stays order-dependent even after the bare-ctor
                        key is seeded. *)
                     let bare_type_qctor = name.txt ^ "." ^ v.var_name.txt in
                     let acc = { acc with ctors = add_ctor bare_type_qctor type_ci acc.ctors } in
                     (* Seed the BARE constructor key with the same [ci_type =
                        name.txt] the top-level path (:8929) and check_decl use, so
                        a cross-module bare reference (e.g. `StorageError` from a
                        sibling of the defining `Conduit` module) resolves
                        regardless of check order.  add_ctor dedups by ci_type, so
                        this is a no-op once the definer's Pass-2 check registers
                        the same bare key — it does not manufacture a spurious
                        "defined by multiple types" ambiguity. *)
                     { acc with ctors = add_ctor v.var_name.txt type_ci acc.ctors }
               ) e1 variants
           | Ast.TDRecord fields ->
             let param_names = List.map (fun (p : Ast.name) -> p.txt) params in
             let field_pairs = List.map (fun (f : Ast.field) -> (f.fld_name.txt, f.fld_ty)) fields in
             register_record_name ~name:name.txt field_pairs;
             register_record_name ~name:qname field_pairs;
             let e2 = { e1 with records = StrMap.add name.txt (param_names, field_pairs) e1.records } in
             { e2 with records = StrMap.add qname (param_names, field_pairs) e2.records }
           | Ast.TDAlias (rhs, _) ->
             (* Seed the alias for a SIBLING that mentions it: the declaring
                module's own [check_decl] runs later, so a referrer checked
                before it would otherwise see `Mod.Entry` as an unknown type.
                Qualified key only — see [ty_aliases]'s comment. *)
             let param_names = List.map (fun (p : Ast.name) -> p.txt) params in
             { e1 with ty_aliases = StrMap.add qname (param_names, rhs) e1.ty_aliases })
        | Ast.DInterface (idef, _) -> prebind_interface_decl ~prefix idef e
        | Ast.DMod (mname, Ast.Public, inner_decls, _) ->
          let child_opaque = Option.value ~default:StringSet.empty
              (StrMap.find_opt mname.Ast.txt sub_opaque) in
          prebind_mod_members_inc ~opaque:child_opaque (prefix ^ "." ^ mname.txt) e inner_decls
        | _ -> e
      ) e decls
  in
  (* Pass 1: forward-reference placeholders for new declarations *)
  let prebind = prebind_own_fn () in
  let top_sub_opaque =
    List.fold_left (fun m d -> match d with
      | Ast.DSig (sname, sdef, _) ->
        let ts = List.fold_left (fun s ((tn : Ast.name), _) -> StringSet.add tn.Ast.txt s)
                   StringSet.empty sdef.Ast.sig_types in
        StrMap.add sname.Ast.txt ts m
      | _ -> m) StrMap.empty m.Ast.mod_decls in
  let pre_env = List.fold_left (fun env d ->
      match d with
      | Ast.DFn (def, _) ->
        prebind ~path:(own_path env) def env
      | Ast.DMod (mname, Ast.Public, inner_decls, _) ->
        (* Register the sibling module's members, then its interface impls — an
           impl declared in a sibling must satisfy constraints unit-wide
           regardless of check order (mirrors check_module_core's pass 1). *)
        let child_opaque = Option.value ~default:StringSet.empty
            (StrMap.find_opt mname.Ast.txt top_sub_opaque) in
        let env = prebind_mod_members_inc ~opaque:child_opaque mname.txt env inner_decls in
        register_module_impls ~path:mname.Ast.txt env inner_decls
      | Ast.DType (_, name, params, typedef, _)
      | Ast.DAlwaysLinearType (_, _, name, params, typedef, _) ->
        let env1 = { env with types = add_decl_type name (List.length params) env.types } in
        (match typedef with
         | Ast.TDVariant variants ->
           let param_names = List.map (fun (p : Ast.name) -> p.txt) params in
           List.fold_left (fun e (v : Ast.variant) ->
               let ci = { ci_type    = Typecheck_nominal.decl_identity name
                        ; ci_params  = param_names
                        ; ci_arg_tys = v.var_args
                        ; ci_module  = m.Ast.mod_name.txt
                        ; ci_vis     = v.var_vis
                        ; ci_is_actor_msg = false; ci_reply = None } in
               (* Register the type-qualified key ("TypeName.CtorName") in this
                  forward-reference pass, not just in check_decl: sibling DMods
                  are typechecked before the entry module's own DTypes are
                  reached, so a sibling that imports the entry and
                  disambiguates with `Expr.Col` would otherwise fail to
                  resolve the constructor. *)
               let qual_key = name.txt ^ "." ^ v.var_name.txt in
               { e with ctors = add_ctor qual_key ci (add_ctor v.var_name.txt ci e.ctors) }
             ) env1 variants
         | Ast.TDRecord fields ->
           let param_names = List.map (fun (p : Ast.name) -> p.txt) params in
           let field_pairs = List.map (fun (f : Ast.field) -> (f.fld_name.txt, f.fld_ty)) fields in
           register_record_name ~name:name.txt field_pairs;
           { env1 with records = StrMap.add name.txt (param_names, field_pairs) env1.records }
         | _ -> env1)
      | Ast.DActor (_, name, actor, _) ->
        register_actor_ctors ~ci_module:m.Ast.mod_name.txt env name actor
      | Ast.DSig (name, sdef, _) ->
        { env with sigs = (name.txt, sdef) :: env.sigs }
      | Ast.DInterface (idef, _) ->
        { env with interfaces = StrMap.add idef.iface_name.txt idef env.interfaces }
      | _ -> env
    ) env m.Ast.mod_decls
  in
  (* Pass 2: full checking of new declarations *)
  (* Same order-independence seeding as [check_module_core]'s pass 1; the two
     prebind paths must not diverge on this (see [always_linear_names]). *)
  let pre_env =
    { pre_env with
      always_linear_types =
        always_linear_names ~modname:m.Ast.mod_name.txt m.Ast.mod_decls
        @ pre_env.always_linear_types } in
  let final_env =
    Fun.protect ~finally:(fun () -> early := outer_early) @@ fun () ->
    check_decls_with_callarity pre_env m.Ast.mod_decls in
  last_with_env_final := { final_env with record_names_snapshot = record_names_dump () };
  (* Pass 3: tail-call enforcement *)
  check_nonregular_types errors m.Ast.mod_decls;
  enforce_tail_calls_in_decls ~entry_file:m.Ast.mod_name.span.Ast.file ~file_mod:m.Ast.mod_name.txt errors m.Ast.mod_decls;
  (* The retired capability forms (ocap phase 7b) are refused at the REPL, in
     `--shell` and in the editor's incremental check as by [check_module_core]. *)
  Typecheck_retire.check_module ~iter_expr errors m.Ast.mod_decls;
  check_capture_escapes ~raise_on_failure:false final_env errors m.Ast.mod_decls;
  set_vault_type_map final_env;
  (errors, type_map)

(** Like [check_module_with_env] but also returns the final typing env.
    The LSP needs the env (ctors/vars/types/interfaces/impls) for completion
    and constructor enumeration; the non-[_full] form discards it. *)
let check_module_with_env_full (env : env) (m : Ast.module_)
    : Err.ctx * (Ast.span, ty) Hashtbl.t * env =
  let (errs, tm) = check_module_with_env env m in
  (errs, tm, !last_with_env_final)

(** Like [check_module] but also returns the final typing environment.
    Used by the LSP for hover/completion.  Delegates to [check_module_core]
    so editor diagnostics run the EXACT same passes as `march --check` —
    a reduced duplicate here previously skipped the pass-1 type/ctor/record
    prebinding, so qualified type annotations (Bastion.Channel.ChannelConn)
    failed to resolve only in the LSP. *)
let check_module_full ?(errors = Err.create ()) ?seed_env ?seed ?layer (m : Ast.module_)
    : Err.ctx * (Ast.span, ty) Hashtbl.t * env =
  check_module_core ~errors ?seed_env ?seed ?layer m

let check_letq_repl (env : env) (p : Ast.pattern) (e : Ast.expr) : env =
  let env' = enter_level env in
  let result_ty = infer_expr env' e in
  let t_ok  = fresh_var env'.level in
  let t_err = fresh_var env'.level in
  let sp = span_of_expr e in
  unify env' ~span:sp ~provided:(provided_of_expr e result_ty)
    ~reason:(Some (RBuiltin "The right-hand side of `let?` must be a Result value."))
    result_ty (t_result t_ok t_err);
  let bindings, pat_ty = infer_pattern ~expected:t_ok env' p in
  unify env' ~span:sp ~reason:(Some (RLetBind sp)) t_ok pat_ty;
  ignore (leave_level env');
  bind_vars bindings env

(** REPL counterpart of [ELetStar]'s [infer_expr] arm: bind [p] to the payload
    of [e]'s monadic value so the binding persists across prompts.

    Shares [ELetStar]'s resolution EXACTLY -- current scope first, then the
    stdlib module loader -- so `let* x = e` at the prompt can never resolve a
    different `flat_map` than the same line inside a function would.  There is
    no continuation at a prompt, so unlike [ELetStar] this only needs the
    payload type [A] from `flat_map`'s `M(a) -> (a -> M(b)) -> M(b)` shape;
    the result type is discarded.  See [lib/repl/repl.ml]'s [ReplLetStar] arm
    for the matching runtime semantics (bind the FIRST value yielded). *)
let check_letstar_repl (env : env) (p : Ast.pattern) (e : Ast.expr) : env =
  let env' = enter_level env in
  let result_ty = infer_expr env' e in
  let sp = span_of_expr e in
  let bindings_opt =
    match repr result_ty with
    | TCon (head_name, _) ->
      let flat_map_name = head_name ^ ".flat_map" in
      let env'', scheme_opt =
        match lookup_var flat_map_name env' with
        | Some sc -> env', Some sc
        | None    -> resolve_qualified_var flat_map_name env'
      in
      (match scheme_opt with
       | None ->
         Err.error ~code:Err.Code.let_star_no_flat_map env''.errors ~span:sp
           (Printf.sprintf
              "`let*` needs `%s`, but it doesn't exist.\n\
               Define `flat_map(x : %s(a), f : a -> %s(b)) : %s(b)` in a \
               module named `%s` to make `let*` work with `%s`."
              flat_map_name head_name head_name head_name head_name head_name);
         None
       | Some scheme ->
         (match repr (instantiate env''.level env'' scheme) with
          | TArrow (m_arg, TArrow (TArrow (a_ty, _), _)) ->
            unify env'' ~span:sp
              ~reason:(Some (RBuiltin
                (Printf.sprintf
                   "The right-hand side of `let*` must match `%s`'s own type."
                   flat_map_name)))
              result_ty m_arg;
            let bindings, pat_ty = infer_pattern ~expected:a_ty env'' p in
            unify env'' ~span:sp ~reason:(Some (RLetBind sp)) a_ty pat_ty;
            Some bindings
          | _ ->
            Err.error ~code:Err.Code.let_star_bad_flat_map env''.errors ~span:sp
              (Printf.sprintf
                 "`%s` doesn't have the shape `let*` needs: \
                  `%s(a) -> (a -> %s(b)) -> %s(b)`."
                 flat_map_name head_name head_name head_name);
            None))
    | _ ->
      Err.error ~code:Err.Code.let_star_unknown_type env'.errors ~span:sp
        "`let*`'s right-hand side must have a concrete type (e.g. `Option(a)`, \
         `Result(a, e)`) so `let*` can find its `flat_map` — its type could \
         not be determined here.";
      None
  in
  ignore (leave_level env');
  match bindings_opt with
  | Some bindings -> bind_vars bindings env
  | None -> env

(** Check one declaration as a check of its own, and return the environment
    after it: what the REPL does with each stdlib module and each input.

    The inner [check_decl] is one step of a larger check, which ends by
    binding every name to its final type ([finish_early]).  A function whose
    type waited for another one is bound to a placeholder until then, and only
    this check's own table can resolve that.  So a caller that keeps the
    environment for later checks needs this one. *)
let check_decl env (d : Ast.decl) : env =
  let outer_early = !early in
  early := new_early_table ();
  Fun.protect ~finally:(fun () -> early := outer_early) @@ fun () ->
  let env = check_decl env d in
  let waited = !early.et_unsettled > 0 || !early.et_later <> [] in
  let env = finish_early env in
  if waited then discharge_constraints env Ast.dummy_span;
  env

(* Capture sets (ocap phase 8a): the pass lives in [Capture]; re-exported
   here because [env] is only nameable through this module's interface. *)
let capture_analyse = Capture.analyse
