(** AST → TIR lowering pass.

    Converts desugared [Ast.module_] to [Tir.tir_module] in A-normal form.
    Key transformations:
    - All intermediate results named via [Tir.ELet] using CPS-style let-insertion
    - Blocks → right-nested [ELet] chains
    - Nested patterns → nested [ECase]
    - [EIf] → [ECase] on bool

    ANF conversion uses continuation-passing: [lower_to_atom_k e k] lowers [e]
    and calls [k atom] with the resulting atom. If [e] is not already atomic,
    a fresh [ELet] binding wraps the continuation. This ensures all call
    arguments are atoms without dangling variable references.

    Wave 3 Task 9 (chunk 2) split this file into an orchestrator (this file:
    [lower_module] + the module-decl walkers that assemble a [Tir.tir_module],
    plus [lower_expr]/[lower_to_atom_k]/[lower_atoms_k] — the giant
    mutual-recursive core every other split module calls into) and five
    focused modules:
      - [Lower_state]: the [env] record + the module-level mutable
        tables/refs shared across every split (alias resolution,
        interface-method dispatch, [_fn_param_types], fresh-name counter,
        [nonexhaustive_panic]).
      - [Lower_types]: both AST-ty and typechecker-ty → TIR-ty converters
        ([lower_ty], [convert_ty]) — kept side by side verbatim; see that
        file's module doc for the filed arrow/Nat encoding disagreement.
      - [Lower_match]: the decision-tree matrix compiler, guards, join
        points, and pattern-tag encoding ([compile_matrix], [lower_match],
        [pat_tag_and_subs], …). Mutually recursive with THIS file's
        [lower_expr] (2 call directions, 5 total edges) — broken via a
        forward-ref ([Lower_match.install_lower_expr], wired below) using
        the same idiom this file already used for [_ensure_module_lowered].
      - [Lower_decls]: [lower_fn_def], [lower_type_def], [rename_tir_vars],
        the lazy stdlib-module loader, and the deduped extern-lowering
        helper.
      - [Lower_actor]: [lower_actor] and its glue.
      - [Lower_tests]: DTest/DSetup/DSetupAll/DDescribe collection.
    See each module's doc comment for the detailed moved-verbatim contents
    and (for [Lower_match]) the cycle-breaking rationale. *)

module Ast = March_ast.Ast
module Typecheck = March_typecheck.Typecheck

(* ── Re-exports: env, fresh-name generation, shared lowering state ──────
   (Wave 3 Task 9 — now defined in [Lower_state]/[Lower_types], re-exported
   here bare so every external caller (bin/main.ml, lib/jit/repl_jit.ml,
   test/, lsp/) keeps referencing [Lower.env] / [Lower.lower_ty] / etc.
   unchanged — same convention Task 7's [Llvm_emit] re-exports used.) *)
type env = Lower_state.env = {
  type_map : (Ast.span, Typecheck.ty) Hashtbl.t option;
  current_module_aliases : (string, string) Hashtbl.t;
  mod_prefix : string;
  collision_set : (string, string list) Hashtbl.t;
}

let empty_env = Lower_state.empty_env
let ty_of_expr = Lower_state.ty_of_expr
let unknown_ty = Lower_types.unknown_ty
let lower_ty = Lower_types.lower_ty
let lower_linearity = Lower_types.lower_linearity
let convert_ty = Lower_types.convert_ty
let reset_counter = Lower_state.reset_counter
let nonexhaustive_panic = Lower_state.nonexhaustive_panic
let _fn_param_types = Lower_state._fn_param_types
let _use_aliases = Lower_state._use_aliases
let _protocol_roles = Lower_state._protocol_roles
let _module_aliases = Lower_state._module_aliases
let _module_alias_snapshots = Lower_state._module_alias_snapshots
let _current_module_fns = Lower_state._current_module_fns
let with_current_module_fns = Lower_state.with_current_module_fns
let resolve_use_alias = Lower_state.resolve_use_alias
let _fns_ref = Lower_state._fns_ref
let _types_ref = Lower_state._types_ref
let _lowered_modules = Lower_state._lowered_modules
let _ensure_module_lowered = Lower_state._ensure_module_lowered
let _iface_methods = Lower_state._iface_methods
let _saved_iface_methods = Lower_state._saved_iface_methods
let get_iface_methods = Lower_state.get_iface_methods

type fn_needs = Lower_state.fn_needs = {
  fnn_name : string;
  fnn_text : string;
  fnn_scoped : bool;
}

let fn_needs_tbl = Lower_state.fn_needs_tbl
let restrict_sites = Lower_state.restrict_sites
let mock_sites = Lower_state.mock_sites
let fn_grant_tbl = Lower_state.fn_grant_tbl
let _default_dispatch = Lower_state._default_dispatch
let _alias_candidates = Lower_state._alias_candidates
let _alias_reported = Lower_state._alias_reported
let note_alias_candidate = Lower_state.note_alias_candidate
let lower_type_def = Lower_decls.lower_type_def
let lower_fn_def = Lower_decls.lower_fn_def
let rename_tir_vars = Lower_decls.rename_tir_vars
let uniquify_fn = Lower_decls.uniquify_fn

(* ── CPS-based ANF lowering (moved to [Lower_expr]) ───────────────────────
   The mutual-recursive core [lower_to_atom_k]/[lower_expr]/[lower_atoms_k]
   moved VERBATIM into [Lower_expr], together with the
   [Lower_match.install_lower_expr] forward-ref hook that breaks the
   Lower_expr <-> Lower_match cycle (the hook must run after lower_expr is
   defined, so it belongs with the band, not here).  Re-exported so every
   caller — this file's [lower_module], the other Lower_* modules, and
   lower.mli — is unchanged. *)
let lower_expr = Lower_expr.lower_expr

(** Built-in type definitions that must always be present in TIR so that
    their constructors have stable tag assignments in the LLVM emitter.
    These mirror the built-in constructor table in the typechecker. *)
let builtin_type_defs : Tir.type_def list = [
  (* Option a = None | Some(a) — None=tag0, Some=tag1 *)
  Tir.TDVariant ("Option", [("None", []); ("Some", [Tir.TVar "a"])]);
  (* Result a b = Ok(a) | Err(b) — Ok=tag0, Err=tag1 *)
  Tir.TDVariant ("Result", [("Ok", [Tir.TVar "a"]); ("Err", [Tir.TVar "b"])]);
  (* List a = Nil | Cons(a, List(a)) — Nil=tag0, Cons=tag1 *)
  Tir.TDVariant ("List", [("Nil", []); ("Cons", [Tir.TVar "a"; Tir.TCon ("List", [Tir.TVar "a"])])]);
]

(** Record whether the actor declared at [span] is the standard library's
    (loader provenance, see [Hot_reload.is_stdlib_actor_fn]): a stdlib
    actor's dispatch fn gets no hot-reload slot.  The control plane's wiring,
    spliced into a topology app's entry module, counts as the stdlib's
    ([Hot_reload.control_wiring_file]). *)
let note_actor_provenance (span : Ast.span) (fns : Tir.fn_def list) : unit =
  Hot_reload.note_actor_fns
    ~stdlib:(March_typecheck.Typecheck_builtins.span_is_stdlib span
             || String.equal span.Ast.file Hot_reload.control_wiring_file)
    (List.map (fun (fd : Tir.fn_def) -> fd.Tir.fn_name) fns)

(** Declaration-site mailbox bounds, keyed by bare actor name (the spawn
    site names the actor bare too). Reset per module. *)
let rec collect_actor_mailboxes decls =
  List.iter (fun d -> match d with
      | Ast.DActor (_, name, actor_def, _) ->
        (match actor_def.Ast.actor_mailbox with
         | Some mb -> Hashtbl.replace Lower_state._actor_mailboxes name.txt mb
         | None -> Hashtbl.remove Lower_state._actor_mailboxes name.txt)
      | Ast.DMod (_, _, inner_decls, _) -> collect_actor_mailboxes inner_decls
      | _ -> ()
    ) decls

(** The type name an impl is dispatched under: the head of its `impl I(T)`. *)
let impl_head_type_name (ty : Ast.ty) : string =
  match ty with
  | Ast.TyCon (n, _) when Lower_types.shadowing_tir_name n <> None ->
    Option.get (Lower_types.shadowing_tir_name n)
  | Ast.TyCon ({ txt = name; _ }, _) -> name
  (* Tuples dispatch by ARITY ("$Tuple2", "$Tuple3", …) so a distinct
     `impl Show((a,b))` vs `impl Show((a,b,c))` each resolve to their
     own method — arity-agnostic "$Tuple" collapsed them onto one slot.
     Mirrors the arity-keyed tuple pattern tags (`Tir_names.tuple_tag`)
     and the matching lookup in [Lower_state.resolve_iface_method]. *)
  | Ast.TyTuple tys -> Printf.sprintf "$Tuple%d" (List.length tys)
  | Ast.TyRecord _ -> "$Record"
  | _ -> "$Unknown"

(** The type part of an impl method's mangled symbol.  A colliding short type
    name gets a symbol qualified by THIS impl's declaring module ([mod_prefix],
    already threaded for rename_tir_vars, ending in ".") so two same-short-name
    impls of a GENERAL interface no longer mangle onto one symbol
    (last-write-wins miscompile — see accept/t89's doc comment).
    Single-declaration types are untouched: mangled/qualified_key/dispatch-table
    entries stay byte-identical.  Not gated on interface name: Eq/Ord/Show/Hash
    impls for colliding types (accept/t88) are unaffected either way because
    those dispatch natively through ctor-qualified structural functions
    (ensure_adt_eq_fn &c.), never consulting this mangled symbol table —
    qualifying their entries too is harmless. *)
let impl_symbol_type_name collision_set ~mod_prefix (type_name : string) : string =
  if Lower_types.shadows_builtin_adt type_name then type_name
  else if mod_prefix <> "" && Collision_set.is_colliding collision_set type_name then
    mod_prefix ^ type_name
  else type_name

(** Fill [Lower_state._json_decoder_aliases].  A bare symbol is redirected only
    when it names no impl of its own and exactly one qualified impl stands
    behind it.  Two modules that both derive Json for same-named variant types
    are left alone: the typechecker gives those distinct identities and records
    the qualified name itself. *)
let collect_json_decoder_aliases collision_set decls : unit =
  let symbol iface ty meth = iface ^ "$" ^ ty ^ "." ^ meth in
  let rec walk mod_prefix acc decls =
    List.fold_left (fun acc d ->
        match d with
        | Ast.DImpl (idef, _)
          when idef.impl_iface.txt = "JsonFrom"
            || idef.impl_iface.txt = "JsonFromEvents" ->
          let ty = impl_head_type_name idef.impl_ty in
          let owner = impl_symbol_type_name collision_set ~mod_prefix ty in
          List.fold_left (fun acc ((m : Ast.name), _) ->
              (symbol idef.impl_iface.txt ty m.txt,
               symbol idef.impl_iface.txt owner m.txt) :: acc
            ) acc idef.impl_methods
        | Ast.DMod (sub_name, _, inner, _) ->
          walk (mod_prefix ^ sub_name.txt ^ ".") acc inner
        | _ -> acc
      ) acc decls
  in
  let impls = List.sort_uniq compare (walk "" [] decls) in
  Hashtbl.reset Lower_state._json_decoder_aliases;
  List.iter (fun (bare, actual) ->
      match List.filter (fun (b, _) -> b = bare) impls with
      | [ _ ] when actual <> bare ->
        Hashtbl.replace Lower_state._json_decoder_aliases bare actual
      | _ -> ()
    ) impls

(** Pre-Pass-1 AST walker that reproduces the SET of TIR type NAMES Pass 2
    will eventually populate into [tm_types], computed BEFORE
    [collect_iface_impls] (Pass 1) runs — the [types] ref Pass 2 fills is
    still empty at that point.  Feeding these names to [Collision_set.compute]
    up front lets [collect_iface_impls] qualify a colliding-type impl's mangled
    symbol; the whole point is that this EARLY set agrees with the LATER
    [Collision_set.compute tm_types] (Task 1/2's driver), so a type is never
    globally-tagged/forced-Boxed by the late set while its impl symbols stay
    un-qualified by the early set (a first-wins collapse → silent miscompile).

    Only the type NAME matters to [Collision_set] (it ignores ctors and the
    variant/record distinction), so an empty-ctor placeholder stands in for
    each declared type.

    [~prefix] mirrors Pass 2's nested-module qualification (prefix ^ tname.txt,
    with "sub_name.txt ^ \".\"" appended at each [DMod] level — see the [DType]
    arms under [DMod] in [lower_module]).  Actor-generated types are the
    EXCEPTION: Pass 2 emits <Name>_Msg/_Actor/_State BARE — neither the
    top-level nor the nested [DActor] arm applies the module prefix to
    [Lower_actor.lower_actor]'s returned [types] (only to its [fns]).  So the
    [DActor] arm here inserts BARE names regardless of [~prefix], matching the
    real emission; without it the early set could miss an
    actor-type-name/user-type-name collision (e.g. bare [Foo_Msg] from
    [actor Foo] vs a user type [A.Foo_Msg]) that the late [tm_types] set
    catches. *)
let rec collect_type_names ~prefix acc decls =
  List.fold_left (fun acc d -> match d with
      | Ast.DType (_, name, _, _, _)
      | Ast.DAlwaysLinearType (_, _, name, _, _, _) ->
        let tname = match Lower_types.shadowing_tir_name name with
          | Some id -> id | None -> prefix ^ name.txt in
        Tir.TDVariant (tname, []) :: acc
      | Ast.DActor (_, name, _, _) ->
        (* BARE, ignoring ~prefix — see doc comment above. *)
        Tir.TDVariant (name.txt ^ Tir_names.actor_msg_suffix, [])
        :: Tir.TDVariant (name.txt ^ Tir_names.actor_struct_suffix, [])
        :: Tir.TDVariant (name.txt ^ Tir_names.actor_state_suffix, [])
        :: acc
      | Ast.DMod (sub_name, _, inner_decls, _) ->
        collect_type_names ~prefix:(prefix ^ sub_name.txt ^ ".") acc inner_decls
      | _ -> acc
    ) acc decls

(** Record a hot-reload `<actor>_migrate_msg` for [Migrate_msg_pins]: the old
    message type as the source spells it (the lowered parameter type is the
    bare canonical name) and the actor message type its declared
    `Option(<Actor>.Msg)` return lowered to. Anything else is left to the
    typechecker's migrate-function shape check. *)
let note_migrate_msg ~prefix (def : Ast.fn_def) (fn : Tir.fn_def) =
  let sfx = Tir_names.migrate_msg_suffix in
  let n = def.Ast.fn_name.txt in
  let nl = String.length n and sl = String.length sfx in
  if nl > sl && String.sub n (nl - sl) sl = sfx then
    match def.Ast.fn_clauses, fn.Tir.fn_ret_ty with
    | [ { Ast.fc_params = [ Ast.FPNamed { param_ty = Some (Ast.TyCon (written, _)); _ } ]; _ } ],
      Tir.TCon ("Option", [ Tir.TCon (actor_msg, _) ])
      when Tir_names.is_actor_msg_name actor_msg ->
      Migrate_msg_pins.register ~fn_name:fn.Tir.fn_name ~prefix
        ~written:written.txt ~actor_msg
    | _ -> ()

(** Set by [lower_module ~resumable:true]: lowers more top-level [fn]s as if
    they had been declared at the end of that module.  See [lower_more]. *)
let _resume : (Ast.decl list -> Tir.fn_def list * Tir.type_def list) option ref = ref None

(* ── Lazy lowering of stdlib fn bodies ──────────────────────────────────
   A program reaches a few dozen of the ~4,000 stdlib module functions, and
   [Dce_pre_mono.prune] dropped the rest right after lowering them.  With
   [~lazy_bodies], [lower_module] puts a stub in [!fns] for such a fn at the
   position its lowered body would take (the import/alias handlers scan
   [!fns] by name, so the name must be there) and, after Pass 2, lowers only
   the bodies [Dce_pre_mono.walk] can reach from the prune's roots, with the
   prune's own edge rule.  A body lowered late is lowered as of its
   declaration: the alias tables answer as they stood then
   ([Lower_state.alias_view]) and the dynamic scopes it was declared in are
   reinstated.  Unreached stubs are left in [tm_fns]; the prune removes them,
   and refuses to reach one.  The emitted program is the same as with eager
   lowering: scripts/lazy-lower-gate.sh compares the two over the IR corpus.
   specs/progress/2026-11-26-lazy-stdlib-lowering.md *)

type lazy_bodies = {
  lz_extra_roots : unit -> string list;
}

type pending = {
  p_stub : Tir.fn_def;
  p_def : Ast.fn_def;
  p_force : unit -> Tir.fn_def;
  mutable p_done : Tir.fn_def option;
}

let unlowered_body : Tir.expr =
  Tir.EApp ({ Tir.v_name = Tir_names.unlowered_marker;
              v_ty = Tir.TFn ([], Tir.TUnit); v_lin = Tir.Unr }, [])

let is_stub (fd : Tir.fn_def) = fd.Tir.fn_body == unlowered_body

(** Lower a module. *)
let lower_module ?type_map ?(stdlib_context : Ast.decl list = []) ?(test_mode=false) ?(hot_reload=false) ?(shadow_builtins=true) ?(resumable=false) ?(launch=false) ?lazy_bodies ?(library_root = fun _ -> false) (m : Ast.module_) : Tir.tir_module =
  _resume := None;
  reset_counter ();
  (* Lazy lowering only for a whole program lowered in one go: never for a
     test build, hot reload, a resumable module or a REPL fragment. *)
  let lazy_cfg = match lazy_bodies with
    | Some c when not test_mode && not hot_reload && not resumable
                  && stdlib_context = [] -> Some c
    | _ -> None in
  let lazy_on = lazy_cfg <> None in
  Lower_state.reset_alias_history ~on:lazy_on;
  Lower_state.lazy_forcing := None;
  Lower_state.lazy_module_load_hook := (fun _ -> ());
  (* Every fn lowered eagerly that is live whatever calls it: user code
     (anything not written in the stdlib) and stdlib fns that are prune
     roots.  The demand loop starts from these. *)
  let lazy_seeds : (string, unit) Hashtbl.t = Hashtbl.create 64 in
  let seed_if b (n : string) = if lazy_on && b then Hashtbl.replace lazy_seeds n () in
  let lazy_pending : (string, pending list ref) Hashtbl.t = Hashtbl.create 4096 in
  (* Alloc-contract fns are prune roots (Contract_pipeline's [extra_roots]). *)
  let lazy_contract_roots : (string, unit) Hashtbl.t = Hashtbl.create 16 in
  (* Qualified names declared more than once (a fn and its duplicate share a
     provenance key, so the last-lowered must be the last-declared): such a
     stdlib fn is lowered eagerly. *)
  let lazy_name_counts : (string, int) Hashtbl.t = Hashtbl.create 8192 in
  if lazy_on then begin
    List.iter (fun (d : Alloc_contract.decl_info) ->
        if d.Alloc_contract.d_form <> None then begin
          Hashtbl.replace lazy_contract_roots d.Alloc_contract.d_name ();
          Option.iter (fun n -> Hashtbl.replace lazy_contract_roots n ())
            d.Alloc_contract.d_alt_name
        end)
      (Alloc_contract.collect m);
    let bump n =
      Hashtbl.replace lazy_name_counts n
        (1 + Option.value ~default:0 (Hashtbl.find_opt lazy_name_counts n)) in
    let rec count prefix decls =
      List.iter (function
          | Ast.DFn (def, _) -> bump (prefix ^ def.Ast.fn_name.txt)
          | Ast.DLet (_, { Ast.bind_pat = Ast.PatVar n; _ }, _) -> bump (prefix ^ n.txt)
          | Ast.DMod (n, _, inner, _) -> count (prefix ^ n.txt ^ ".") inner
          | _ -> ()) decls in
    count "" m.mod_decls;
    (* A stdlib module missing from the program is loaded from disk by the
       first body that names it ([_ensure_module_lowered]), its fns appended
       there.  Lazy lowering must not move that point: a load from a deferred
       body is refused, and so is a load from an eagerly lowered body when a
       body deferred before it names the module (eager lowering would have
       loaded it there). *)
    let names_module mod_name (def : Ast.fn_def) =
      let pre = mod_name ^ "." and mid = "." ^ mod_name ^ "." in
      let alias_of head =
        match Hashtbl.find_opt !_module_aliases head with
        | Some path -> path = mod_name || String.ends_with ~suffix:("." ^ mod_name) path
        | None -> false in
      let mentions (s : string) =
        s = mod_name || String.starts_with ~prefix:pre s
        || String.ends_with ~suffix:("." ^ mod_name) s
        || (let n = String.length s and k = String.length mid in
            let rec go i = i + k <= n && (String.sub s i k = mid || go (i + 1)) in go 0)
        || (match String.index_opt s '.' with
            | Some i -> alias_of (String.sub s 0 i)
            | None -> false) in
      List.exists (fun (c : Ast.fn_clause) ->
          List.exists (March_ast.Calls.exists_subexpr (function
              | Ast.EVar n | Ast.ECon (n, _, _) -> mentions n.Ast.txt
              | _ -> false))
            (c.Ast.fc_body :: Option.to_list c.Ast.fc_guard))
        def.fn_clauses
    in
    Lower_state.lazy_module_load_hook := (fun mod_name ->
        let refuse why =
          failwith (Printf.sprintf
            "lazy lowering: %s loads the standard-library module %s from disk, \
             which eager lowering would do elsewhere; rerun with --disable-pass \
             lazy-lower and report it" why mod_name) in
        match !Lower_state.lazy_forcing with
        | Some n -> refuse ("the body of " ^ n)
        | None ->
          Hashtbl.iter (fun _ ps ->
              List.iter (fun p ->
                  if p.p_done = None && names_module mod_name p.p_def then
                    refuse ("a body lowered after the deferred " ^ p.p_stub.Tir.fn_name))
                !ps)
            lazy_pending)
  end;
  Lower_state.reset_hosts ();
  Provenance.reset ();
  (* Collision-conditional qualification (Task 3 of specs/plans/2026-07-20-
     fqn-impl-dispatch-identity.md, impl symbols; extended by Task 3 of
     docs/superpowers/plans/2026-07-21-ctor-module-identity.md to ECon
     construction below) needs the collision set BEFORE [collect_iface_impls]
     (Pass 1) and BEFORE any function body is lowered (Pass 1's stdlib_context
     bodies, Pass 2's user bodies) — but the [types] ref Pass 2 fills is still
     empty at this point. [collect_type_names] (top-level, above) walks the
     AST directly, producing the SAME set of qualified/bare TIR type names
     Pass 2 will eventually put into [tm_types] (including actor-generated
     types) — see its doc comment. Computed here (before [env] itself, so it
     can be folded directly into [env.collision_set] below) rather than at its
     old post-[env] location, so [ECon] lowering deep inside [lower_expr]
     (which only ever sees [env], not [lower_module]'s local lets) can reach
     it too. *)
  (* [builtin_type_defs] is prepended so this EARLY set actually agrees with
     the LATER [Collision_set.compute tm_types] as the comment above claims:
     [tm_types] is [builtin_type_defs @ ...] (below), but [collect_type_names]
     only walks parsed AST decls — Option/Result/List are never AST nodes (no
     [stdlib/option.march]-style [DType] backs them), so without this they were
     invisible here while still being real, globally-tagged collision members
     at the late/tag-assignment site. A user type bare-named "Result" (etc.)
     then silently aliased the builtin's OWN ctor_info entry at construction
     (P0: builtin-ctor-collision-gap, 2026-07-22). *)
  Hashtbl.reset Lower_state._actor_mailboxes;
  collect_actor_mailboxes stdlib_context;
  collect_actor_mailboxes m.mod_decls;
  let collision_set =
    Collision_set.compute
      (builtin_type_defs @
       collect_type_names ~prefix:"" (collect_type_names ~prefix:"" [] stdlib_context) m.mod_decls)
  in
  (* Task 5.5 (docs/superpowers/plans/2026-07-21-ctor-module-identity.md,
     inserted fix): the NARROWER shared-ctor table that gates ONLY Tasks 3/4's
     [ECon]/[br_tag] qualification (public + impl-bearing collisions), leaving
     the broad [collision_set] above untouched for Task 1/2 and the earlier
     plan's impl-symbol qualification. Computed from the SAME raw AST decls that
     feed [collect_type_names]/[collision_set] (stdlib_context then m.mod_decls,
     both at the top-level prefix), so the two stay in agreement about which
     modules are in scope. See [Lower_state.compute_shared_ctor_collisions]. *)
  Lower_state.compute_shared_ctor_collisions (stdlib_context @ m.mod_decls);
  collect_json_decoder_aliases collision_set (stdlib_context @ m.mod_decls);
  (* env is constructed fresh here (module-scoped fields only — the
     reset-at-entry set, per the plan's landmine classification): [type_map]
     is set once from the caller's argument and never mutated again this
     call; [current_module_aliases] starts as a fresh empty table exactly
     like the old [_current_module_aliases := Hashtbl.create 16] did;
     [mod_prefix] starts bare ("" — no module scope entered yet, updated by
     [lower_mod_decls]'s [mod_env] at each [DMod] descent); [collision_set]
     is the module-scoped constant computed just above. *)
  let env = { type_map; current_module_aliases = Hashtbl.create 16;
              mod_prefix = ""; collision_set } in
  _iface_methods := Hashtbl.create 16;
  Hashtbl.reset Mono.stdlib_impl_syms;
  Hashtbl.reset Mono.derived_impl_syms;
  _use_aliases := Hashtbl.copy !Lower_state.repl_use_seed;
  (* An import typed at the REPL prompt is lexical for every later fragment:
     a builtin's name it binds ([to_string] from `use Json.*`) resolves
     through the module's own table only (see [Lower_state.resolve_use_alias]). *)
  Hashtbl.iter (fun short q ->
      if Defun.StringSet.mem short Defun.builtin_names then
        Hashtbl.replace env.current_module_aliases short q)
    !Lower_state.repl_use_seed;
  _module_aliases := Hashtbl.create 16;
  _module_alias_snapshots := Hashtbl.create 16;
  Hashtbl.reset _alias_candidates;
  Hashtbl.reset _alias_reported;
  Handler_owner.reset ();
  Hot_reload.reset_actor_provenance ();
  Hot_reload.reset_entry_file_fns ();
  Hot_reload.reset_work_entries ();
  Migrate_msg_pins.reset ();
  _lowered_modules := Hashtbl.create 8;
  Hashtbl.reset Lower_state._fn_typed_module_lets;
  Hashtbl.reset Lower_state.fn_needs_tbl;
  Hashtbl.reset Lower_state.fn_grant_tbl;
  (* Kept across lowerings under the same grants: a REPL fragment calls fns
     an earlier fragment lowered, whose owners it must still know. *)
  if !Lower_state.fn_owner_digest <> March_caps.Dep_grants.digest () then begin
    Hashtbl.reset Lower_state.fn_owner_tbl;
    Lower_state.fn_owner_digest := March_caps.Dep_grants.digest ()
  end;
  Lower_state.reset_restricts ();
  (* Entry-file top-level fns named like a builtin that has its own C symbol
     get a distinct TIR name (see [Lower_state._builtin_shadows]).  Only
     decls WRITTEN in the entry file count: [m.mod_decls] also carries the
     prelude (unwrapped, bare names) and every stdlib module, whose bare
     references to the name mean the builtin.  `main` maps to `march_main`
     by design and is not a shadow.  A fn with default args is lowered as
     `name$N` only (its bare dispatcher is never emitted), so it cannot
     collide and is left alone. *)
  Lower_state._entry_file := m.mod_name.span.file;
  Lower_state._builtin_shadows := Hashtbl.create 0;
  Lower_state._entry_builtin_shadows :=
    (let tbl = Hashtbl.create 8 in
     if shadow_builtins then begin
       let entry_fns = List.filter_map (function
           | Ast.DFn (def, sp) when sp.Ast.file = !Lower_state._entry_file ->
             Some def.fn_name.txt
           | _ -> None) m.mod_decls in
       let has_defaults n =
         List.exists (fun other -> match Tir_names.parse_default_arg other with
             | Some (base, _) -> base = n
             | None -> false) entry_fns in
       (* Every interface method name the program can dispatch on: the
          built-in four plus every method an interface (stdlib or user)
          declares.  A user fn of one of these names shared the method's
          bare TIR name, and mono chose between the two by comparing the
          user fn's first-parameter type with the argument's, which is wrong
          in both directions: a generic user `fn show(r)` lost the user's own
          call to `Show$Result.show`, and a user `fn show(r : T)` captured the
          prelude's `println` -> `show(x)` call on a `T`.
          specs/progress/2026-11-10-user-stdlib-name-collisions.md *)
       let iface_methods = Hashtbl.create 32 in
       List.iter (fun n -> Hashtbl.replace iface_methods n ())
         [ "eq"; "compare"; "show"; "hash" ];
       let rec collect_iface_methods decls =
         List.iter (function
             | Ast.DInterface (idef, _) ->
               List.iter (fun (md : Ast.method_decl) ->
                   Hashtbl.replace iface_methods md.md_name.txt ())
                 idef.iface_methods
             | Ast.DMod (_, _, inner, _) -> collect_iface_methods inner
             | _ -> ()) decls
       in
       collect_iface_methods stdlib_context;
       collect_iface_methods m.mod_decls;
       (* Every bare name the typechecker treats as a builtin.  The backends
          and the TIR folds dispatch a builtin call on its callee's BARE name
          (`not`, `negate`, `string_length`, `int_xor`, ...), with no C
          symbol to collide on, so a user fn of such a name kept its bare TIR
          name and became indistinguishable from the builtin: the stdlib's
          own `not(...)` calls (Authority, Topology, VectorClock, ...) then
          ran the entry module's `fn not` natively and on --target js, while
          the interpreter (which scopes by file) ran the builtin.  Renaming
          the definition here, where the scope is known, is the only place
          the two can be told apart. *)
       let builtin_names = Hashtbl.create 512 in
       List.iter (fun n -> Hashtbl.replace builtin_names n ())
         Typecheck.prelude_collision_builtin_names;
       List.iter (fun n ->
           if n <> "main"
              && (Llvm_builtins.has_c_mapping n || Hashtbl.mem iface_methods n
                  || Hashtbl.mem builtin_names n)
              && not (has_defaults n)
           then Hashtbl.replace tbl n (Tir_names.builtin_shadow_name n))
         entry_fns;
       (* Modules written in the entry file.  Their fns are lowered under
          qualified names ([List.sum_int]), the same names a stdlib (or
          MARCH_LIB_PATH) module of that name lowers to, so an entry-level
          `mod List` and the stdlib's `List` were one symbol each and the
          linker kept one.  The interpreter and the typechecker resolve
          `List.sum_int` to the user's fn when the user's module defines it
          and to the stdlib's otherwise, so give every fn of an entry module
          whose top-level name another module also has its own name, and
          every entry-module fn named like an interface method (mono strips
          the module prefix to find interface methods).  The key is the
          qualified name a reference resolves to; [Lower_state.resolve_use_alias]
          (references written qualified), [Lower_decls.rename_tir_vars]
          (bare calls qualified by the enclosing module) and [lower_mod_decls]
          (the definition) all map it through the table. *)
       let foreign_mods = Hashtbl.create 64 in
       List.iter (function
           | Ast.DMod (nm, _, _, sp) when sp.Ast.file <> !Lower_state._entry_file ->
             Hashtbl.replace foreign_mods nm.txt ()
           | _ -> ()) (stdlib_context @ m.mod_decls);
       let shared_name mod_name =
         Hashtbl.mem foreign_mods mod_name
         || March_modules.Module_registry.find_stdlib_file mod_name <> None
       in
       let rec walk_mod prefix shared decls =
         let names = Lower_decls.direct_def_names decls in
         let defaults n =
           List.exists (fun other -> match Tir_names.parse_default_arg other with
               | Some (base, _) -> base = n
               | None -> false) names in
         List.iter (function
             | Ast.DFn (def, _) ->
               let n = def.fn_name.txt in
               if (shared || Hashtbl.mem iface_methods n) && not (defaults n)
                  && Tir_names.parse_default_arg n = None
               then Hashtbl.replace tbl (prefix ^ n)
                   (Tir_names.builtin_shadow_name (prefix ^ n))
             | Ast.DMod (sub, _, inner, _) ->
               walk_mod (prefix ^ sub.txt ^ ".") shared inner
             | _ -> ()) decls
       in
       List.iter (function
           | Ast.DMod (nm, _, inner, sp) when sp.Ast.file = !Lower_state._entry_file ->
             walk_mod (nm.txt ^ ".") (shared_name nm.txt) inner
           | _ -> ()) m.mod_decls
     end;
     tbl);
  (* Pre-register every top-level DMod name from the combined module.
     This prevents _ensure_module_lowered from re-parsing a stdlib file with a
     relative path (e.g. "stdlib/yaml.march") when the type_map was built from
     the absolute path.  The file-path mismatch causes ty_of_span to return
     TVar "_" for all expressions, producing incorrect code.
     Pre-registering here is safe: every DMod in m.mod_decls will be visited in
     Pass 2, which lowers the functions with the correct type_map. *)
  let rec preregister_mods = function
    | Ast.DMod (nm, _, inner, _) :: rest ->
      Hashtbl.replace !_lowered_modules nm.txt ();
      preregister_mods inner;
      preregister_mods rest
    | _ :: rest -> preregister_mods rest
    | [] -> ()
  in
  preregister_mods m.mod_decls;
  (* Collect protocol → sorted-role-list mappings (mirrors the interpreter's
     [protocol_roles_tbl]) so the [MPST.new] lowering can pass role names to
     the runtime in tuple-position (role-name-sorted) order. *)
  Hashtbl.reset _protocol_roles;
  let rec collect_roles acc = function
    | [] -> acc
    | Ast.ProtoMsg (s, r, _, _) :: rest -> collect_roles (s.txt :: r.txt :: acc) rest
    | Ast.ProtoLoop (steps, _) :: rest -> collect_roles (collect_roles acc steps) rest
    | Ast.ProtoChoice (ch, branches) :: rest ->
      let branch_roles =
        List.concat_map (fun (_, steps) -> collect_roles [] steps) branches in
      collect_roles (ch.txt :: branch_roles @ acc) rest
    | Ast.ProtoStop _ :: rest -> collect_roles acc rest
    | Ast.ProtoMayCrash _ :: rest | Ast.ProtoRoleNeeds _ :: rest -> collect_roles acc rest
    | Ast.ProtoCrashOr (inner, crash, _) :: rest -> collect_roles acc (inner :: crash @ rest)
  in
  let rec register_protocols decls =
    List.iter (fun d -> match d with
      | Ast.DProtocol (name, pdef, _) ->
        let roles = List.sort_uniq String.compare
            (collect_roles [] pdef.Ast.proto_steps) in
        Hashtbl.replace _protocol_roles name.Ast.txt roles
      | Ast.DMod (_, _, inner, _) -> register_protocols inner
      | _ -> ()) decls
  in
  register_protocols m.mod_decls;
  let fns = ref [] in
  let types = ref [] in
  _fns_ref := fns;
  _types_ref := types;
  let top_lets = ref [] in
  let externs = ref [] in
  (* Pre-populate _iface_methods with standard interface builtins:
     Eq, Ord, Show, Hash for Int/Float/String/Bool/Unit.
     These mirror the builtin_impls registered in the typechecker.
     Synthetic TIR functions delegate to the corresponding built-in ops.
     Only injected when a type_map is available (full pipeline mode). *)
  if env.type_map <> None then begin
  let mk_var name ty = { Tir.v_name = name; v_ty = ty; v_lin = Tir.Unr } in
  let call2 op_name x_ty y_ty ret_ty =
    (* fn(x, y) -> op(x, y) *)
    let x = mk_var "x" x_ty and y = mk_var "y" y_ty in
    { Tir.fn_name   = op_name;
      fn_params     = [x; y];
      fn_ret_ty     = ret_ty;
      fn_body       = Tir.EApp (mk_var op_name unknown_ty, [Tir.AVar x; Tir.AVar y]);
      fn_kind       = Tir.FnNormal }
  in
  let call1 op_name x_ty ret_ty =
    (* fn(x) -> op(x) *)
    let x = mk_var "x" x_ty in
    { Tir.fn_name   = op_name;
      fn_params     = [x];
      fn_ret_ty     = ret_ty;
      fn_body       = Tir.EApp (mk_var op_name unknown_ty, [Tir.AVar x]);
      fn_kind       = Tir.FnNormal }
  in
  let reg_method meth_name ty_name mangled_name =
    let reg key =
      let existing = match Hashtbl.find_opt !_iface_methods key with
        | Some l -> l | None -> [] in
      Hashtbl.replace !_iface_methods key ((ty_name, mangled_name) :: existing)
    in
    reg meth_name;
    (* Also under the qualified key (`Show.show`, from `Show$Int.show`), as
       [collect_iface_impls] does for every written impl.  The qualified
       spelling cannot be captured by a user fn named like the method, so
       derived impl bodies call their fields' methods that way
       (Desugar_derive); without these rows `Ord.compare` on an Int field
       found only the program's own impls and no primitive one.
       specs/progress/2026-11-10-derived-impl-calls-user-fn-named-like-method.md *)
    match String.index_opt mangled_name '$' with
    | Some i -> reg (String.sub mangled_name 0 i ^ "." ^ meth_name)
    | None -> ()
  in
  let emit_builtin_fn name params ret_ty body_fn_name body_params =
    let fn : Tir.fn_def = {
      fn_name   = name;
      fn_params = params;
      fn_ret_ty = ret_ty;
      fn_body   = Tir.EApp (mk_var body_fn_name
                               (Tir.TFn (List.map (fun v -> v.Tir.v_ty) body_params, ret_ty)),
                             List.map (fun v -> Tir.AVar v) body_params);
      fn_kind   = Tir.FnNormal;
    } in
    fns := fn :: !fns
  in
  ignore (call2 "" Tir.TInt Tir.TInt Tir.TInt);  (* suppress unused warnings *)
  ignore (call1 "" Tir.TInt Tir.TInt);
  (* Eq implementations: eq(x, y) -> x == y *)
  let eq_types = [("Int", Tir.TInt); ("Float", Tir.TFloat);
                  ("String", Tir.TString); ("Bool", Tir.TBool)] in
  List.iter (fun (ty_name, tir_ty) ->
      let mangled = Printf.sprintf "Eq$%s.eq" ty_name in
      let x = mk_var "x" tir_ty and y = mk_var "y" tir_ty in
      let fn : Tir.fn_def = {
        fn_name = mangled; fn_params = [x; y]; fn_ret_ty = Tir.TBool;
        fn_body = Tir.EApp (mk_var "==" (Tir.TFn ([tir_ty; tir_ty], Tir.TBool)), [Tir.AVar x; Tir.AVar y]);
        fn_kind = Tir.FnNormal;
      } in
      fns := fn :: !fns;
      reg_method "eq" ty_name mangled
    ) eq_types;
  (* Ord implementations: compare(x, y) — delegate to typed C runtime builtins *)
  let ord_specs = [
    ("Int",    Tir.TInt,    "march_compare_int");
    ("Float",  Tir.TFloat,  "march_compare_float");
    ("String", Tir.TString, "march_compare_string");
  ] in
  List.iter (fun (ty_name, tir_ty, c_fn) ->
      let mangled = Printf.sprintf "Ord$%s.compare" ty_name in
      let x = mk_var "x" tir_ty and y = mk_var "y" tir_ty in
      let fn : Tir.fn_def = {
        fn_name = mangled; fn_params = [x; y]; fn_ret_ty = Tir.TInt;
        fn_body = Tir.EApp (mk_var c_fn (Tir.TFn ([tir_ty; tir_ty], Tir.TInt)), [Tir.AVar x; Tir.AVar y]);
        fn_kind = Tir.FnNormal;
      } in
      fns := fn :: !fns;
      reg_method "compare" ty_name mangled
    ) ord_specs;
  (* Show implementations: show(x) -> type_specific_to_string(x) *)
  let show_specs = [
    ("Int",    Tir.TInt,    "int_to_string");
    ("Float",  Tir.TFloat,  "float_to_string");
    ("Bool",   Tir.TBool,   "bool_to_string");
    (* Atoms compile to nameless FNV-1a i64 hashes; `atom_to_string` is
       backed by a compile-time-generated hash->name switch that llvm_emit
       emits at end-of-module (see ctx.atom_names / @march_atom_to_string). *)
    ("Atom",   Tir.TCon ("Atom", []), "atom_to_string");
  ] in
  List.iter (fun (ty_name, tir_ty, to_str_fn) ->
      let mangled = Printf.sprintf "Show$%s.show" ty_name in
      emit_builtin_fn mangled [mk_var "x" tir_ty] Tir.TString to_str_fn
        [mk_var "x" tir_ty];
      reg_method "show" ty_name mangled
    ) show_specs;
  (* Show$String.show: a DYNAMIC identity.  A string is already its own
     representation, so on a genuine String [march_value_to_string] returns it
     verbatim (+1) — observationally the same as the `fn x -> x` this used to be.
     The reason it can no longer be a static identity is that [Tir.TString] is
     also what [Mono.default_residual_tvars] assigns to a DANGLING type variable,
     and that assumption ("no concrete value ever flows through it") is false at
     an erased runtime boundary: `record_get(r, "y")` has type Option('a) with
     nothing to pin 'a, so `println` specializes to Show$Option.show$Option_String
     and the static identity handed a tagged Int / boxed Float straight to
     march_string_concat3 as a march_string* — SIGSEGV, and the residual left
     open by PR #315 (specs/progress/2026-08-20-record-put-get-float-niche-
     segfault.md).  march_value_to_string classifies the uniform representation
     at runtime, which is the only thing that CAN be right here: the compiler
     provably does not know the type.

     Cost: the common `"${s}"` interpolation never reaches this body — lower.ml
     elides `Show$String.show` at the source when the argument is concretely a
     String (see the elision a few hundred lines below, and its note on the
     Perceus inc/dec pair that motivated it).  What reaches here is the
     mono-resolved generic-container path (Show$List/Show$Option/string_join
     elements), which already pays a call and an allocation per element. *)
  let str_x = mk_var "x" Tir.TString in
  let show_str_fn : Tir.fn_def = {
    fn_name = "Show$String.show"; fn_params = [str_x];
    fn_ret_ty = Tir.TString;
    fn_body = Tir.EApp (mk_var "march_value_to_string"
                          (Tir.TFn ([Tir.TString], Tir.TString)),
                        [Tir.AVar str_x]);
    fn_kind = Tir.FnNormal;
  } in
  fns := show_str_fn :: !fns;
  reg_method "show" "String" "Show$String.show";
  (* Show$Unit.show: always returns "()" *)
  let unit_x = mk_var "x" Tir.TUnit in
  let show_unit_fn : Tir.fn_def = {
    fn_name = "Show$Unit.show"; fn_params = [unit_x];
    fn_ret_ty = Tir.TString;
    fn_body = Tir.EAtom (Tir.ALit (March_ast.Ast.LitString "()"));
    fn_kind = Tir.FnNormal;
  } in
  fns := show_unit_fn :: !fns;
  reg_method "show" "Unit" "Show$Unit.show";
  (* Hash implementations: hash(x) — delegate to typed C runtime builtins *)
  let hash_specs = [
    ("Int",    Tir.TInt,    "march_hash_int");
    ("Float",  Tir.TFloat,  "march_hash_float");
    ("String", Tir.TString, "march_hash_string");
    ("Bool",   Tir.TBool,   "march_hash_bool");
  ] in
  List.iter (fun (ty_name, tir_ty, c_fn) ->
      let mangled = Printf.sprintf "Hash$%s.hash" ty_name in
      let x = mk_var "x" tir_ty in
      let fn : Tir.fn_def = {
        fn_name = mangled; fn_params = [x]; fn_ret_ty = Tir.TInt;
        fn_body = Tir.EApp (mk_var c_fn (Tir.TFn ([tir_ty], Tir.TInt)), [Tir.AVar x]);
        fn_kind = Tir.FnNormal;
      } in
      fns := fn :: !fns;
      reg_method "hash" ty_name mangled
    ) hash_specs;
  (* Hash$Unit.hash: always 0 (the interpreter's `hash` agrees). *)
  let hash_unit_fn : Tir.fn_def = {
    fn_name = "Hash$Unit.hash"; fn_params = [mk_var "x" Tir.TUnit];
    fn_ret_ty = Tir.TInt;
    fn_body = Tir.EAtom (Tir.ALit (March_ast.Ast.LitInt 0));
    fn_kind = Tir.FnNormal;
  } in
  fns := hash_unit_fn :: !fns;
  reg_method "hash" "Unit" "Hash$Unit.hash";
  (* Hash$Atom.hash: march_hash_atom (runtime/march_extras.c), which mixes a
     nullary atom's interned value (Llvm_ctx.atom_hash: the FNV-1a 64 of its
     name, bit 0 forced on, bit 63 := bit 62) like an Int, allocating nothing,
     so the body has no RC op.  The interpreter (hash_value,
     lib/eval/eval_builtins.ml) and march_runtime.mjs compute the same value
     from the name. *)
  let atom_x = mk_var "x" (Tir.TCon ("Atom", [])) in
  let hash_atom_fn : Tir.fn_def = {
    fn_name = "Hash$Atom.hash"; fn_params = [atom_x];
    fn_ret_ty = Tir.TInt;
    fn_body = Tir.EApp (mk_var "march_hash_atom"
                          (Tir.TFn ([Tir.TCon ("Atom", [])], Tir.TInt)),
                        [Tir.AVar atom_x]);
    fn_kind = Tir.FnNormal;
  } in
  fns := hash_atom_fn :: !fns;
  reg_method "hash" "Atom" "Hash$Atom.hash";
  end; (* end of builtin iface injection *)
  (* Collision-conditional impl-symbol qualification (Task 3 of
     specs/plans/2026-07-20-fqn-impl-dispatch-identity.md) needs the collision
     set BEFORE [collect_iface_impls] (Pass 1, directly below) runs, but the
     [types] ref above is populated only by Pass 2 — so we can't reuse it.
     Now computed up front (before [env] itself) and folded into
     [env.collision_set] so [ECon] lowering (in [lower_expr], which only
     sees [env]) can reach the SAME set too — see [env.collision_set]'s
     field doc in [Lower_state] for the full rationale. Re-bound to a bare
     local here purely so the rest of this Pass-1 closure (written before
     that move) keeps referencing the short name [collision_set] unchanged. *)
  let collision_set = env.collision_set in
  (* Pass 1: Collect interface/impl declarations first so that interface
     method resolution is available when lowering function bodies.
     Recursively processes DMod contents so that impls declared inside
     imported modules (which are wrapped in DMod by resolve_imports) are
     also registered. *)
  let rec collect_iface_impls ~lower_bodies ?(lower_generic = false) ?(in_stdlib = false)
      ?(mod_prefix = "") decls =
    (* Collect direct function/let names at this module level so that
       rename_tir_vars can qualify references inside impl method bodies.
       For example, inside `mod BigInt do impl Eq(BigInt) do fn eq(a,b) do
       bigint_eq_impl(a,b) end end end`, the impl method body calls
       `bigint_eq_impl` (unqualified), but Pass 2 emits the function as
       `BigInt.bigint_eq_impl`.  Applying rename_tir_vars here fixes the
       mismatch so mono can find the callee in fn_table. *)
    let direct_fn_names =
      if (lower_bodies || lower_generic) && mod_prefix <> "" then
        List.filter_map (function
          | Ast.DFn (def, _)     -> Some def.fn_name.txt
          | Ast.DLet (_, b, _) ->
            (match b.bind_pat with Ast.PatVar n -> Some n.txt | _ -> None)
          | _ -> None) decls
      else []
    in
    List.iter (fun d ->
        match d with
        | Ast.DInterface (idef, _) ->
          List.iter (fun (m : Ast.method_decl) ->
              if not (Hashtbl.mem !_iface_methods m.md_name.txt) then
                Hashtbl.replace !_iface_methods m.md_name.txt []
            ) idef.iface_methods
        | Ast.DImpl (idef, impl_sp) ->
          let type_name = impl_head_type_name idef.impl_ty in
          let declaring_qualified_type_name =
            impl_symbol_type_name collision_set ~mod_prefix type_name in
          (* [_iface_methods] keys plain method-dispatch rows (below) by the
             BARE method name only (never by interface), so two UNRELATED
             interfaces that happen to declare a same-named method (e.g. a
             user `interface MyEq do fn eq: a -> a -> Bool end` alongside the
             builtin `Eq`, both with a method literally named "eq") share one
             dispatch bucket. A compositional impl body (`impl MyEq(Wrap(a))
             when MyEq(a)`'s `eq` calling `eq(x, y)` on the unwrapped element)
             then resolves against BOTH interfaces' "Int" rows and mono's
             collision-dispatch machinery — built for the unrelated case of
             one interface's impl colliding across two same-short-name types —
             mistakes the two DIFFERENT interfaces' impls for competing rows
             of ONE ambiguous type, and either binds the wrong body (silently
             re-entering this impl's own `eq`, an infinite/wrong-answer
             mis-dispatch) or, when a row has no ADT constructor tags to
             switch on (a bare `Int`), fails outright with "has no
             runtime-tag rows". Below, self-referencing bare calls inside a
             GENERAL (non-builtin-named) interface's own impl bodies are
             qualified to "Iface.method" — the qualified key [collect_iface_impls]
             already registers per impl (see [qualified_key] below) — so the
             call resolves only against THIS interface's own rows. Builtin
             Show/Eq/Ord/Hash impls are excluded: their primitive-type rows
             (Eq$Int.eq &c., a few lines above) are registered under the bare
             name only, so qualifying would leave e.g. `Eq(List(a))`'s
             recursive `eq` on an Int element unresolved. *)
          let is_builtin_dispatched_iface =
            match idef.impl_iface.txt with
            | "Show" | "Eq" | "Ord" | "Hash" -> true
            | _ -> false
          in
          (* A stdlib-context impl (the REPL / --jit prelude, [lower_bodies]
             false) is normally registration-only: its body is already in the
             precompiled prelude .so.  That holds only for a MONOMORPHIC impl.
             A generic one — the prelude's `impl Show(List(a)) when Show(a)`,
             Option/Result, the tuple arities — has no definition in the .so
             at all: Mono emits only specialisations, and the prelude has no
             caller to specialise it for.  Lowering its body here lets Mono
             specialise it at THIS fragment's call site (`Show$List.show$…`),
             exactly as the whole-program --compile pipeline does; without it
             the call reached LLVM emit as a bare `Show$List.show` and died
             as an "ambiguous interface-method call" (todo
             2026-09-24-jit-file-to-string-list-ambiguous-iface).
             A generic impl nested in a stdlib module (`Eq(List(a))` in
             `mod List`, Option's and Result's) is lowered too: without its
             body Mono could not route `[x] == [y]` through it, and `==` on a
             list of a hand-written-Eq type compared structurally under --jit
             (specs/progress/2026-12-18-jit-eq-dispatch-structural-for-containers.md).
             Its calls to module-local helpers are qualified by
             [direct_fn_names]/[rename_tir_vars] below and bind to the
             prelude's compiled copies; a generic helper would have no
             specialisation there, and none of these impls calls one. *)
          let is_generic_impl =
            match idef.impl_ty with
            | Ast.TyTuple _ | Ast.TyCon (_, _ :: _) -> true
            | _ -> false
          in
          let lower_bodies =
            lower_bodies
            || (lower_generic
                && (is_generic_impl
                    (* An impl from a file the REPL loaded is in the context
                       but in no prelude.  A method whose parameters are not
                       annotated is polymorphic here, so the fragment that
                       registered its module compiled it only if the module
                       itself calls it: lower the body for this fragment's
                       call site too.  A module-nested one calls its module's
                       fns, qualified below like a stdlib impl's and compiled
                       with the module. *)
                    || not (March_typecheck.Typecheck_builtins.span_is_stdlib impl_sp)))
          in
          let iface_self_call_names =
            if is_builtin_dispatched_iface then []
            else List.map (fun ((m : Ast.name), _) -> m.txt) idef.impl_methods
          in
          List.iter (fun ((mname : Ast.name), (mdef : Ast.fn_def)) ->
              let mangled = Printf.sprintf "%s$%s.%s"
                idef.impl_iface.txt declaring_qualified_type_name mname.txt in
              let qualified_key = idef.impl_iface.txt ^ "." ^ mname.txt in
              (* Only lower the function body once per mangled name
                 (avoids double-lowering when DMod recursion re-encounters a
                 top-level impl that was already processed).  Keyed on the
                 (possibly module-qualified) MANGLED name rather than the bare
                 type_name: a colliding bare type_name now legitimately maps to
                 MULTIPLE (type_name, mangled) pairs (one per declaring
                 module's impl) under the same qualified_key, so guarding on
                 type_name alone would wrongly treat the second impl as
                 already-registered (the exact first-wins bug this task
                 fixes). For a non-colliding type, declaring_qualified_type_name
                 = type_name always, so mangled is identical across
                 re-encounters and this check behaves exactly as before. *)
              let already = match Hashtbl.find_opt !_iface_methods qualified_key with
                | Some l -> List.mem_assoc mangled (List.map (fun (a, b) -> (b, a)) l)
                | None   -> false
              in
              if not already then begin
                (* When lower_bodies is true, lower the impl method and emit
                   a TIR function.  When false (stdlib_context), only register
                   the dispatch entry — the function is already precompiled. *)
                ignore mdef;
                if lower_bodies then begin
                  (* [env] is closed over from [lower_module]'s top level and
                     never carries THIS impl's declaring-module prefix on its
                     own — [mod_prefix] above (the recursion parameter) was,
                     pre-fix, only used for the mangled SYMBOL name and
                     [rename_tir_vars] a few lines below, never folded into
                     the [env] that [lower_fn_def] threads down into
                     [lower_expr]'s [ECon] gate. Without [mod_env], a bare
                     colliding-type constructor written directly inside an
                     impl method's OWN body (e.g. `fn again(_self) do Shared
                     end`) would lower with [env.mod_prefix = ""], so the
                     collision-conditional qualification in [lower_expr]
                     never fires and the ctor key stays bare — reproducing
                     the same double-collision bug this task exists to fix,
                     just for THIS construction site instead of a
                     module-level `fn mk()`. [mod_env] mirrors
                     [lower_mod_decls]'s own [mod_env] (Pass 2, below) using
                     the SAME [mod_prefix] value already used for [mangled]
                     a few lines above — no new prefix computation. *)
                  let mod_env = { env with mod_prefix } in
                  let fn = Lower_decls.lower_fn_def mod_env mdef in
                  (* If this impl is inside a module, qualify any references to
                     module-local functions (e.g. bigint_eq_impl → BigInt.bigint_eq_impl)
                     so that mono can find them in fn_table (which uses the
                     prefixed names from lower_stdlib_mod_decls). *)
                  let fn = if mod_prefix <> "" && direct_fn_names <> [] then
                    Lower_decls.rename_tir_vars mod_prefix direct_fn_names fn
                  else fn in
                  let fn = if iface_self_call_names <> [] then
                    Lower_decls.rename_tir_vars (idef.impl_iface.txt ^ ".")
                      iface_self_call_names fn
                  else fn in
                  Provenance.rename ~old:fn.fn_name ~new_:mangled;
                  (* Keyed as the checker keys an impl method:
                     [<Mod>.<Iface>$<Ty>.<method>].  Its package is where its
                     code is written: an interface default body the impl
                     inherits is the interface's package's code. *)
                  Lower_state.note_fn_grant ~final:mangled
                    ~key:(Some (Printf.sprintf "%s%s$%s.%s" mod_prefix idef.impl_iface.txt
                                  type_name mname.txt))
                    ~file:(March_caps.Dep_grants.impl_method_file
                             ~impl_file:impl_sp.Ast.file mname.Ast.span);
                  let impl_is_stdlib =
                    in_stdlib
                    || March_typecheck.Typecheck_builtins.span_is_stdlib impl_sp in
                  seed_if (not impl_is_stdlib) mangled;
                  (* The mangled name says nothing about the module the impl is
                     written in, so name-derived ownership charged a nested
                     module's impl method to the ENTRY module (under `march
                     check`, the synthetic `LibCheck`).  Record it, as for an
                     actor's handlers.  [mod_prefix] carries a trailing dot. *)
                  if mod_prefix <> "" && not impl_is_stdlib then
                    Handler_owner.register ~fn_name:mangled
                      ~owner:(String.sub mod_prefix 0 (String.length mod_prefix - 1));
                  fns := { fn with fn_name = mangled } :: !fns
                end;
                (* Provenance for mono's return-position fallback
                   ([Mono.stdlib_impl_syms]).  By the enclosing module as well
                   as the impl's own span: a derived `Json` impl carries a
                   dummy span, but every stdlib module's name carries its
                   file. *)
                if in_stdlib || March_typecheck.Typecheck_builtins.span_is_stdlib impl_sp then
                  Hashtbl.replace Mono.stdlib_impl_syms mangled ();
                (* For [Mono.needs_eq_dispatch], which looks through a derived
                   `Eq`.  A derived impl keeps the derive site as its own span,
                   but every name inside it is synthetic, file "<none>"
                   (Desugar_derive.respan_derived_decl). *)
                if idef.impl_iface.Ast.span.Ast.file = "<none>" then
                  Hashtbl.replace Mono.derived_impl_syms mangled ();
                let existing = match Hashtbl.find_opt !_iface_methods mname.txt with
                  | Some l -> l | None -> [] in
                Hashtbl.replace !_iface_methods mname.txt
                  ((type_name, mangled) :: existing);
                (* Also register under fully-qualified key "Interface.method" so that
                   polymorphic call sites using qualified names can be resolved
                   post-monomorphization. *)
                let existing2 = match Hashtbl.find_opt !_iface_methods qualified_key with
                  | Some l -> l | None -> [] in
                Hashtbl.replace !_iface_methods qualified_key
                  ((type_name, mangled) :: existing2)
              end
            ) idef.impl_methods
        | Ast.DMod (sub_name, _, inner_decls, _) ->
          (* Recurse, tracking the module prefix so that impl method bodies
             that call module-private functions are renamed correctly. *)
          Lower_state.hiding_builtin_shadows (Lower_decls.direct_def_names inner_decls)
            (fun () ->
               collect_iface_impls ~lower_bodies ~lower_generic
                 ~in_stdlib:(in_stdlib
                             || March_typecheck.Typecheck_builtins.span_is_stdlib sub_name.span)
                 ~mod_prefix:(mod_prefix ^ sub_name.txt ^ ".")
                 inner_decls)
        | _ -> ()
      ) decls
  in
  (* Stdlib context: only register dispatch table entries, don't lower bodies
     (they're already in the precompiled .so) *)
  if stdlib_context <> [] then
    collect_iface_impls ~lower_bodies:false ~lower_generic:true ~in_stdlib:true stdlib_context;
  (* One top-level decl at a time, so each is lowered in its own file's
     builtin-shadow scope (the entry file's impls see the entry's fns named
     like builtins; the stdlib's do not).  Equivalent to one call over the
     whole list: at the top level ([mod_prefix = ""]) collect_iface_impls
     keeps no state across decls. *)
  List.iter (fun d ->
      Lower_state.with_decl_builtin_shadows (Lower_decls.decl_span d) (fun () ->
          collect_iface_impls ~lower_bodies:true [d]))
    m.mod_decls;
  let all_context_decls = stdlib_context @ m.mod_decls in
  (* Build default-arg dispatch table from mangled DFn names (foo$N pattern).
     These are generated by desugar's expand_defaults_decl.
     Maps base_name -> [(arity, mangled_name)] so that call sites can be
     rewritten: EApp(EVar "greet", [x]) → EApp(EVar "greet$1", [x]). *)
  let default_dispatch = Hashtbl.create 8 in
  (* Walk into DMods and register module-QUALIFIED keys so that any
     arity-mangled foo$N declarations nested inside modules dispatch
     correctly at qualified call sites (Mod.foo → Mod.foo$N).  NOTE: as of
     today desugar only expands default-args to $N decls for top-level fns;
     module-nested default-arg fns go through a separate tuple-switch
     dispatcher in native codegen which MISCOMPILES non-pointer args (see
     test/native/default_args_nested repro: an explicitly passed Bool true
     arrives as false).  That bug is in the dispatcher lowering, not here. *)
  let rec build_default_dispatch prefix decls =
    List.iter (fun d ->
        match d with
        | Ast.DFn (def, _) ->
          let name = def.fn_name.txt in
          (match Tir_names.parse_default_arg name with
           | Some (base, _arity) ->
                let n_params = match def.fn_clauses with
                  | [] -> 0
                  | c :: _ -> List.length c.fc_params
                in
                let key = prefix ^ base in
                let mangled = prefix ^ name in
                let existing = try Hashtbl.find default_dispatch key with Not_found -> [] in
                Hashtbl.replace default_dispatch key ((n_params, mangled) :: existing)
           | None -> ())
        | Ast.DMod (mname, _, inner_decls, _) ->
          build_default_dispatch (prefix ^ mname.Ast.txt ^ ".") inner_decls
        | _ -> ()
      ) decls
  in
  build_default_dispatch "" all_context_decls;
  _default_dispatch := default_dispatch;
  (* Pre-pass: Lower top-level DFn declarations from stdlib_context so that
     monomorphization can specialize them at user call sites.  These are
     prelude functions (e.g. println, map) that live at global scope — they
     have no module prefix and are therefore not discoverable by the lazy
     _ensure_module_lowered mechanism, which only fires for qualified names.
     DMod / DImpl entries from stdlib_context are handled lazily (DMod) or
     via collect_iface_impls (DImpl) and must NOT be re-lowered here. *)
  if stdlib_context <> [] then
    List.iter (fun d ->
      match d with
      | Ast.DFn (def, _) ->
        if not (Hashtbl.mem !_default_dispatch def.fn_name.txt) then begin
          let fn = Lower_decls.lower_fn_def env def in   (* evaluate before reading !fns *)
          Lower_state.note_fn_needs ~final:fn.fn_name ~display:def.fn_name.txt def;
          Lower_state.note_fn_grant ~final:fn.fn_name ~key:(Some def.fn_name.txt)
            ~file:def.fn_name.span.file;
          fns := fn :: !fns
        end
      | _ -> ()
    ) stdlib_context;
  (* The combined AST also holds the prelude's bare functions. Keep them in
     scope but let the entry's own imports shadow them. A synthetic module
     without a source file keeps all its top-level declarations together. *)
  let entry_file = !Lower_state._entry_file in
  let entry_decls, ambient_decls =
    List.partition (fun d ->
        entry_file = "" || entry_file = Ast.dummy_span.file
        || (Lower_decls.decl_span d).Ast.file = entry_file)
      m.mod_decls
  in
  let fn_names =
    List.filter_map (function
      | Ast.DFn (def, _) -> Some def.fn_name.txt
      | _ -> None)
  in
  let top_level_fns =
    Lower_state.module_fn_scope ~ambient:(fn_names ambient_decls) (fn_names entry_decls) in
  _current_module_fns := top_level_fns;
  let import_visibility = Hashtbl.create 16 in
  let note_import_visibility short qualified visibility =
    if Hashtbl.find_opt top_level_fns short = Some Lower_state.Ambient
       || Defun.StringSet.mem short Defun.builtin_names then
      Hashtbl.replace import_visibility qualified visibility
  in
  (* Whether an import written at [sp] can see [qualified]: a private member
     never, a [stdlib_internal] one only from the stdlib. *)
  let import_can_see qualified (sp : Ast.span) =
    match Hashtbl.find_opt import_visibility qualified with
    | Some `Private -> false
    | Some `Stdlib_only -> March_typecheck.Typecheck_builtins.span_may_name_internal sp
    | Some `Public | None -> true
  in
  (* A glob or selective import that binds a builtin's name ([to_string] from
     [use Json.*]) shadows the builtin in the importing module, as the
     typechecker binds it.  [Lower_state.resolve_use_alias] consults only the
     module's OWN import table for such a name, so the entry goes there, and
     only when the import really binds the name: its selector names it and it
     is visible.  A later import wins, as in the typechecker.
     specs/progress/2026-12-20-glob-imported-to-string-bare-call-compiled-builtin.md *)
  let import_binds (sel : Ast.use_selector) short =
    match sel with
    | Ast.UseAll -> true
    | Ast.UseNames ns -> List.exists (fun (n : Ast.name) -> n.txt = short) ns
    | Ast.UseExcept ns -> not (List.exists (fun (n : Ast.name) -> n.txt = short) ns)
    | Ast.UseSingle -> false
  in
  let register_builtin_import tbl sel sp short qualified =
    if import_binds sel short && import_can_see qualified sp then
      Lower_state.set_module_import tbl short qualified
  in
  (* Pass 2: Lower all other declarations, each in its own file's
     builtin-shadow scope (see [Lower_state.with_decl_builtin_shadows]). *)
  List.iter (fun d ->
      Lower_state.with_decl_builtin_shadows (Lower_decls.decl_span d) (fun () ->
      match d with
      | Ast.DFn (def, sp) ->
        (* Skip dispatcher DFns (original-named wrappers for default-arg functions).
           The mangled versions (foo$N) are the real implementations used by TIR.
           Dispatchers are only needed by the interpreter for VMultiarity dispatch. *)
        if not (Hashtbl.mem !_default_dispatch def.fn_name.txt) then begin
          let fn = Lower_decls.lower_fn_def env def in   (* evaluate before reading !fns *)
          (* An entry fn named like a C-symbol builtin is defined under its
             distinct name, the one its references were resolved to. *)
          let fn = match Hashtbl.find_opt !Lower_state._builtin_shadows fn.fn_name with
            | Some renamed ->
              Provenance.rename ~old:fn.fn_name ~new_:renamed;
              { fn with fn_name = renamed }
            | None -> fn
          in
          note_migrate_msg ~prefix:"" def fn;
          Lower_state.note_fn_needs ~final:fn.fn_name ~display:def.fn_name.txt def;
          Lower_state.note_fn_grant ~final:fn.fn_name ~key:(Some def.fn_name.txt)
            ~file:def.fn_name.span.file;
          if Hot_reload.work_entry_source def.fn_name.txt def.fn_name.span.file then
            Hot_reload.note_work_entry fn.fn_name;
          (* The entry file's own top-level fns, by provenance: they may be
             hot-reload slots (see [Hot_reload.is_entry_file_slot]). *)
          if String.equal sp.Ast.file !Lower_state._entry_file
             && not (String.equal def.fn_name.txt "main")
             && not (String.length def.fn_name.txt >= 2
                     && String.sub def.fn_name.txt 0 2 = "__")
          then Hot_reload.note_entry_file_fn fn.fn_name;
          seed_if (not (March_typecheck.Typecheck_builtins.span_is_stdlib sp)) fn.fn_name;
          fns := fn :: !fns
        end
      | Ast.DType (_, name, params, td, _)
      | Ast.DAlwaysLinearType (_, _, name, params, td, _) ->
        let name = match Lower_types.shadowing_tir_name name with
          | Some id -> { name with txt = id } | None -> name in
        (match Lower_decls.lower_type_def name params td with
         | Some td' -> types := td' :: !types
         | None -> ())
      | Ast.DLet (_, b, _) ->
        let rhs = lower_expr env b.bind_expr in
        (match b.bind_pat with
         | Ast.PatVar n ->
           let v : Tir.var = {
             v_name = n.txt;
             v_ty = (match b.bind_ty with Some t -> lower_ty t
                     | None -> ty_of_expr env b.bind_expr);
             v_lin = lower_linearity b.bind_lin;
           } in
           top_lets := (v, rhs) :: !top_lets;
           Lower_state._module_init_binders := v :: !Lower_state._module_init_binders
         | _ -> ())
      | Ast.DActor (_, name, actor_def, span) ->
        let (new_types, new_fns) = Lower_actor.lower_actor env ~hot_reload name.txt actor_def in
        note_actor_provenance span new_fns;
        List.iter (fun (fd : Tir.fn_def) ->
            seed_if (not (March_typecheck.Typecheck_builtins.span_is_stdlib span)) fd.Tir.fn_name)
          new_fns;
        types := List.rev_append new_types !types;
        fns   := List.rev_append new_fns   !fns
      | Ast.DMod (mod_name, _, inner_decls, _) ->
        (* Register this module as already lowered BEFORE processing its declarations.
           Without this, _ensure_module_lowered fires later when a function body
           references e.g. "Map.insert" — it re-parses the stdlib file from disk
           WITHOUT the type_map, producing all-TVar-"_" signatures that overwrite
           the correctly-typed versions (added here) in fn_table via Hashtbl.replace
           last-write-wins.  Mono then sees only unknown types and cannot specialize
           iface dispatch (e.g. hash → march_hash_string/int/…), leaving a bare
           @hash extern that the linker cannot resolve. *)
        Hashtbl.replace !_lowered_modules mod_name.txt ();
        let mod_is_stdlib =
          March_typecheck.Typecheck_builtins.span_is_stdlib mod_name.span in
        let rec lower_mod_decls ?(enclosing = []) (env : env) prefix decls =
          let direct_fn_names = List.filter_map (function
              | Ast.DFn (def, _) -> Some def.fn_name.txt
              | Ast.DLet (_, b, _) ->
                (match b.bind_pat with Ast.PatVar n -> Some n.txt | _ -> None)
              | _ -> None) decls in
          (* Scope the per-module import-alias table: inherit the enclosing
             module's aliases (via a fresh copy in [mod_env]) so this
             module's own imports (registered into [mod_env.current_module_aliases]
             below) do not leak into the CALLER's [env] value once this
             function returns — [env] itself is never mutated, so "restore"
             is automatic (the caller's own binding is untouched), the exact
             behavior the old code's [Fun.protect]-guarded [:=]/restore dance
             produced.

             [mod_prefix] is set to THIS module's own accumulated [prefix]
             (e.g. "DcA." at the first level, "A.B." if doubly-nested) —
             the same value [prefix] already carries for the
             [rename_tir_vars]/qualified-fn-name uses below, now also
             reachable from [ECon] lowering deep inside [lower_fn_def]'s
             call into [lower_expr] (Task 3 of
             docs/superpowers/plans/2026-07-21-ctor-module-identity.md). *)
          let mod_env = { env with
            current_module_aliases = Hashtbl.copy env.current_module_aliases;
            mod_prefix = prefix } in
          (* [enclosing]: the lexically enclosing modules' levels,
             innermost-first.  A bare call to an enclosing module's fn resolves
             to it (via [with_enclosing_module_fns]) and is qualified with that
             module's prefix ([rename_scoped_vars]) — before, only this level
             was qualified, so the call stayed bare and failed to link.
             specs/progress/2026-09-25-nested-module-parent-call.md *)
          let scopes =
            (prefix, direct_fn_names @ Lower_decls.nested_qualified_fn_names decls) :: enclosing in
          with_current_module_fns direct_fn_names (fun () ->
          Lower_state.with_enclosing_module_fns (Lower_decls.scoped_names enclosing) (fun () ->
          (* This module's own fns shadow an entry fn of the same name. *)
          Lower_state.hiding_builtin_shadows direct_fn_names (fun () ->
          List.iter (fun d ->
              match d with
              | Ast.DFn (def, _) ->
                (* An entry-module fn whose qualified name a stdlib / interface
                   name also has is defined under its own name (see
                   [Lower_state._entry_builtin_shadows]). *)
                let qname_of n =
                  let q = prefix ^ n in
                  match Hashtbl.find_opt !Lower_state._builtin_shadows q with
                  | Some renamed -> renamed
                  | None -> q
                in
                let lower_named () =
                  let fn = Lower_decls.lower_fn_def mod_env def in
                  let fn = Lower_decls.rename_scoped_vars scopes fn in
                  let qname = qname_of fn.fn_name in
                  Provenance.rename ~old:fn.fn_name ~new_:qname;
                  { fn with fn_name = qname }
                in
                let fn =
                  if not (lazy_on && mod_is_stdlib
                          && March_typecheck.Typecheck_builtins.span_is_stdlib
                               def.fn_name.span)
                  then lower_named ()
                  else begin
                    let bare = def.fn_name.txt in
                    let qname = qname_of bare in
                    let ends_with sfx = String.ends_with ~suffix:sfx bare in
                    (* Live whatever calls it (a prune root, or read by a pass
                       between lowering and the prune), or it shares its name. *)
                    let root_now =
                      bare = "main"
                      || Tir_names.is_migrate_fn_name qname
                      || ends_with Tir_names.migrate_msg_suffix
                      || Dce_pre_mono.is_rpc_stub qname
                      || def.fn_needs <> None
                      || Hashtbl.mem lazy_contract_roots qname
                      || Hashtbl.mem lazy_contract_roots (prefix ^ bare)
                      || Option.value ~default:0 (Hashtbl.find_opt lazy_name_counts qname) > 1
                      (* Whole-program facts read off every body, reached or
                         not: a [restrict] or [mock] (frames for every
                         closure), a [remote_ref_hashes] target (pinned). *)
                      || List.exists (fun (c : Ast.fn_clause) ->
                          List.exists
                            (March_ast.Calls.exists_subexpr (function
                                 | Ast.ERestrict _ | Ast.EMock _ -> true
                                 | Ast.EVar n -> n.Ast.txt = "remote_ref_hashes"
                                 | _ -> false))
                            (c.Ast.fc_body :: Option.to_list c.Ast.fc_guard))
                        def.fn_clauses
                    in
                    if root_now then begin
                      Hashtbl.replace lazy_seeds qname ();
                      lower_named ()
                    end else begin
                      let stub : Tir.fn_def =
                        { fn_name = qname; fn_params = Lower_decls.fn_params mod_env def;
                          fn_ret_ty = Tir.TUnit; fn_body = unlowered_body;
                          fn_kind = Tir.FnNormal } in
                      (* A fn the prune pins (policy-tagged: nothing calls it)
                         is a root: lowered now. *)
                      if Dce_pre_mono.is_pinned stub then begin
                        Hashtbl.replace lazy_seeds qname ();
                        lower_named ()
                      end else begin
                        let c_cur = !_current_module_fns
                        and c_enc = !Lower_state._enclosing_module_fns
                        and c_sh = !Lower_state._builtin_shadows
                        and c_clock = !Lower_state.alias_clock in
                        let force () =
                          let s_cur = !_current_module_fns
                          and s_enc = !Lower_state._enclosing_module_fns
                          and s_sh = !Lower_state._builtin_shadows
                          and s_view = !Lower_state.alias_view
                          and s_forcing = !Lower_state.lazy_forcing in
                          _current_module_fns := c_cur;
                          Lower_state._enclosing_module_fns := c_enc;
                          Lower_state._builtin_shadows := c_sh;
                          Lower_state.alias_view := c_clock;
                          Lower_state.lazy_forcing := Some qname;
                          Fun.protect lower_named ~finally:(fun () ->
                              _current_module_fns := s_cur;
                              Lower_state._enclosing_module_fns := s_enc;
                              Lower_state._builtin_shadows := s_sh;
                              Lower_state.alias_view := s_view;
                              Lower_state.lazy_forcing := s_forcing)
                        in
                        let p = { p_stub = stub; p_def = def; p_force = force; p_done = None } in
                        (match Hashtbl.find_opt lazy_pending qname with
                         | Some l -> l := !l @ [ p ]
                         | None -> Hashtbl.replace lazy_pending qname (ref [ p ]));
                        stub
                      end
                    end
                  end
                in
                let qname = fn.fn_name in
                let visibility =
                  if def.fn_vis = Ast.Private then `Private
                  else if List.mem "stdlib_internal" def.fn_attrs
                          && March_typecheck.Typecheck_builtins.span_is_stdlib def.fn_name.span
                  then `Stdlib_only
                  else `Public
                in
                note_import_visibility def.fn_name.txt qname visibility;
                note_migrate_msg ~prefix def fn;
                Lower_state.note_fn_needs ~final:qname ~display:(prefix ^ def.fn_name.txt) def;
                Lower_state.note_fn_grant ~final:qname ~key:(Some (prefix ^ def.fn_name.txt))
                  ~file:def.fn_name.span.file;
                if Hot_reload.work_entry_source def.fn_name.txt def.fn_name.span.file then
                  Hot_reload.note_work_entry fn.fn_name;
                seed_if (not mod_is_stdlib) fn.fn_name;
                fns := fn :: !fns
              | Ast.DType (_, tname, params, td, _)
              | Ast.DAlwaysLinearType (_, _, tname, params, td, _) ->
                let qtname = match Lower_types.shadowing_tir_name tname with
                  | Some id -> { tname with txt = id }
                  | None -> { tname with txt = prefix ^ tname.txt } in
                (match Lower_decls.lower_type_def qtname params td with
                 | Some td' -> types := td' :: !types
                 | None -> ())
              | Ast.DMod (sub_name, _, sub_decls, _) ->
                lower_mod_decls ~enclosing:scopes mod_env (prefix ^ sub_name.txt ^ ".") sub_decls
              | Ast.DLet (vis, b, let_sp) ->
                (* Module-level let bindings are compiled as zero-arg functions
                   so they can be referenced by qualified name after
                   rename_tir_vars renames the short name to prefix^name. *)
                let rhs, locals =
                  Lower_state.with_fn_body (fun () -> lower_expr mod_env b.bind_expr) in
                (match b.bind_pat with
                 | Ast.PatVar n ->
                   Provenance.attach_locals (prefix ^ n.txt) locals;
                   let fn : Tir.fn_def = {
                     fn_name   = prefix ^ n.txt;
                     fn_params = [];
                     fn_ret_ty = (match b.bind_ty with Some t -> lower_ty t
                                  | None -> ty_of_expr mod_env b.bind_expr);
                     fn_body   = rhs;
                     fn_kind   = Tir.FnNormal;  (* module-level `let` as zero-arg fn *)
                   } in
                   (* As a DFn's: qualify bare references to the module's fns. *)
                   let fn = Lower_decls.rename_scoped_vars scopes fn in
                   note_import_visibility n.txt fn.fn_name
                     (if vis = Ast.Private then `Private else `Public);
                   Lower_state.note_module_let fn;
                   Lower_state.note_fn_grant ~final:fn.fn_name ~key:(Some fn.fn_name)
                     ~file:let_sp.Ast.file;
                   seed_if (not mod_is_stdlib) fn.fn_name;
                   fns := fn :: !fns
                 | _ -> ())
              | Ast.DUse (ud, use_sp) ->
                (* Handle [import X] inside a module body.  Functions from
                   imported modules are stored under the current context prefix
                   (e.g. "import Query" inside "mod Migration do" → fns are
                   named "Migration.Query.*").  Build aliases mapping the short
                   name (e.g. "simple_query") to the context-qualified name
                   (e.g. "Migration.Query.simple_query") so that calls to the
                   unqualified name are resolved correctly.

                   IMPORTANT: a sibling fn in the current module shadows an
                   imported name of the same kind.  Without this guard, a
                   module like [Controller] with [import ErrorView] followed
                   by [fn render] would have its own [render] calls rewritten
                   to [Controller.ErrorView.render].  [direct_fn_names] is
                   the list of sibling fn short-names collected upfront. *)
                let import_prefix =
                  String.concat "." (List.map (fun n -> n.Ast.txt) ud.use_path) ^ "."
                in
                let ctx_prefix = prefix ^ import_prefix in
                let all_fn_names =
                  List.map (fun (fn : Tir.fn_def) -> fn.fn_name) !fns
                in
                let builtin_bound = Hashtbl.create 4 in
                let register_aliases p =
                  List.iter (fun fn_name ->
                    let plen = String.length p in
                    if String.length fn_name > plen
                       && String.sub fn_name 0 plen = p
                    then begin
                      let short = String.sub fn_name plen
                                    (String.length fn_name - plen) in
                      (* Skip if a sibling fn in the current module has the
                         same short name — sibling fns shadow imports. *)
                      if not (List.mem short direct_fn_names) then begin
                        note_alias_candidate short fn_name;
                        if not (Hashtbl.mem !_use_aliases short) then
                          Lower_state.set_use_alias short fn_name;
                        (* Also record in the CURRENT module's own alias table so
                           this import wins over a global alias another module
                           registered for the same short name.  First local
                           registration wins (mirrors the global first-wins).
                           A builtin's name goes there only if this import
                           binds it ([register_builtin_import]); the context-
                           qualified pass, which runs first, wins. *)
                        if Defun.StringSet.mem short Defun.builtin_names then begin
                          if not (Hashtbl.mem builtin_bound short) then begin
                            Hashtbl.replace builtin_bound short ();
                            register_builtin_import mod_env.current_module_aliases
                              ud.use_sel use_sp short fn_name
                          end
                        end
                        else if not (Hashtbl.mem mod_env.current_module_aliases short) then
                          Lower_state.set_module_import mod_env.current_module_aliases short fn_name
                      end
                    end
                  ) all_fn_names
                in
                (* Prefer context-qualified name (e.g. "Migration.Query.f");
                   fall back to bare module name (e.g. "Query.f") for
                   imports of top-level non-prefixed modules. *)
                register_aliases ctx_prefix;
                register_aliases import_prefix;
                (* A dotted `use A.B` also makes `B.member` mean `A.B.member`,
                   as the typechecker binds it (its [UseSingle] re-export):
                   the same lexical prefix mapping `alias A.B as B` gets. *)
                (match ud.use_sel, List.rev ud.use_path with
                 | Ast.UseSingle, last :: _ :: _ ->
                   let full_path =
                     String.concat "." (List.map (fun n -> n.Ast.txt) ud.use_path) in
                   Lower_state.set_lexical_module_alias mod_env last.Ast.txt full_path;
                   if not (Hashtbl.mem !_module_aliases last.Ast.txt) then
                     Lower_state.set_module_alias last.Ast.txt full_path
                 | _ -> ())
              | Ast.DAlias (ad, _) ->
                (* The lexical prefix maps [Short.member] to [Long.Path.member]
                   even if the target module is lowered later. *)
                let full_path =
                  String.concat "." (List.map (fun n -> n.Ast.txt) ad.alias_path) in
                let short = ad.alias_name.Ast.txt in
                Lower_state.set_lexical_module_alias mod_env short full_path;
                if not (Hashtbl.mem !_module_aliases short) then
                  Lower_state.set_module_alias short full_path
              | Ast.DActor (_, name, actor_def, span) ->
                (* Actors defined inside a module block need the same spawn/handler
                   glue as top-level actors.  The spawn symbol uses the actor's
                   short name (e.g. "Pool_spawn"), not the module-qualified name,
                   because spawn(Pool) at the call site emits _Pool_spawn.
                   Handler bodies reference the module's private helpers by short
                   name; rename_tir_vars rewrites them to their qualified names so
                   the linker can resolve them (e.g. close_all → Pool.close_all). *)
                let (new_types, new_fns) = Lower_actor.lower_actor mod_env ~hot_reload name.txt actor_def in
                let renamed_fns = List.map (Lower_decls.rename_scoped_vars scopes) new_fns in
                note_actor_provenance span renamed_fns;
                (* The synthesized fn names above are BARE by contract (the
                   spawn symbol and the HCR manifest both assert the short
                   spelling), so the name cannot say which module declared the
                   actor.  Record ownership out-of-band for capability
                   attribution — without this, a handler's IO was charged to
                   the ENTRY module and this module's own `needs` could not
                   satisfy the ceiling.  [prefix] carries a trailing dot. *)
                let owner = String.sub prefix 0 (max 0 (String.length prefix - 1)) in
                List.iter
                  (fun (fd : Tir.fn_def) ->
                     Handler_owner.register ~fn_name:fd.Tir.fn_name ~owner;
                     seed_if (not mod_is_stdlib) fd.Tir.fn_name)
                  renamed_fns;
                (* A granted package's actor runs its handlers, on_stop and
                   init under the grant (ocap phase 6): they are the
                   package's code whoever spawns the actor.  Not the glue the
                   runtime holds and that runs no package code (dispatch,
                   inspect). *)
                List.iter
                  (fun (fd : Tir.fn_def) ->
                     let n = fd.Tir.fn_name in
                     if not (String.ends_with ~suffix:Tir_names.actor_dispatch_suffix n
                             || String.ends_with ~suffix:Tir_names.actor_inspect_suffix n)
                     then Lower_state.note_fn_grant ~final:n ~key:None ~file:span.Ast.file)
                  renamed_fns;
                types := List.rev_append new_types !types;
                fns   := List.rev_append renamed_fns !fns
              | Ast.DExtern (edef, _) ->
                (* Verified byte-identical (module leading whitespace) to the
                   top-level DExtern arm below — both now share
                   [Lower_decls.lower_extern_fns] rather than duplicating the
                   extern-lowering logic. *)
                externs := List.rev_append (Lower_decls.lower_extern_fns edef edef.ext_fns) !externs
              | _ -> ()
            ) decls)));
          (* Save this module's aliases so the later test/setup lowering pass
             (collect_tests) can re-load them for DTest bodies. *)
          Hashtbl.replace !_module_alias_snapshots prefix
            (Hashtbl.copy mod_env.current_module_aliases)
        in
        lower_mod_decls env (mod_name.txt ^ ".") inner_decls
      | Ast.DExtern (edef, _) ->
        (* Verified byte-identical to the nested [lower_mod_decls] DExtern
           arm above (module leading whitespace) — dedup per Task 9's
           boundary. *)
        externs := List.rev_append (Lower_decls.lower_extern_fns edef edef.ext_fns) !externs
      | Ast.DInterface _ | Ast.DImpl _ -> ()  (* handled in pass 1 *)
      | Ast.DProtocol _ | Ast.DSig _
      | Ast.DNeeds _ | Ast.DProofCap _ | Ast.DApp _ | Ast.DDeriving _ | Ast.DSatisfy _
      | Ast.DTest _ | Ast.DSetup _ | Ast.DSetupAll _ -> ()
      | Ast.DTransitions _ -> ()
      | Ast.DUse (ud, sp) ->
        (* Build use-import aliases: map unqualified names to qualified names.
           The qualified fn_defs are already in [fns] from DMod processing above.

           Each alias is registered into BOTH the program-global [_use_aliases]
           table AND this (entry) module's own [env.current_module_aliases] —
           mirroring the nested-module DUse handler (register_aliases above).
           The per-module table is what [resolve_use_alias] consults for
           MODULE-QUALIFIED (dotted) references: after the global fallback was
           restricted to unqualified names (to stop one module's bulk import
           hijacking another's qualified call), a bulk `import Foo` at the entry
           file's top level followed by the partial-qualified `Sub.fn(...)` form
           must still resolve to `Foo.Sub.fn` via THIS module's own table, or it
           would emit an undefined `_Sub.fn` symbol. *)
        let prefix = String.concat "." (List.map (fun n -> n.Ast.txt) ud.use_path) ^ "." in
        let all_fn_names = List.map (fun (fn : Tir.fn_def) -> fn.fn_name) !fns in
        let register short fn_name =
          note_alias_candidate short fn_name;
          Lower_state.set_use_alias short fn_name;
          (* The legacy aliases are built from lowered symbols, including
             private members. An alias can shadow a prelude binding only
             when the import can see it. Later visible imports take priority
             here, matching the typechecker's lexical bindings. *)
          let lexical =
            match Hashtbl.find_opt top_level_fns short with
            | Some Lower_state.Ambient -> import_can_see fn_name sp
            (* A builtin's name, like an ambient one: see [register_builtin_import]. *)
            | _ when Defun.StringSet.mem short Defun.builtin_names ->
              import_can_see fn_name sp
            | _ -> not (Hashtbl.mem env.current_module_aliases short)
          in
          if lexical then
            Lower_state.set_module_import env.current_module_aliases short fn_name
        in
        (match ud.use_sel with
         | Ast.UseSingle ->
           (* A dotted `use A.B` makes `B.member` mean `A.B.member`, as the
              typechecker binds it (its [UseSingle] re-export): the lexical
              prefix mapping `alias A.B as B` registers below.  Without it a
              compiled `B.f()` was "not a function in scope" while the
              interpreter ran it.  A single-segment `use A` needs nothing. *)
           (match List.rev ud.use_path with
            | last :: _ :: _ ->
              let full_path =
                String.concat "." (List.map (fun n -> n.Ast.txt) ud.use_path) in
              Lower_state.set_lexical_module_alias env last.Ast.txt full_path;
              if not (Hashtbl.mem !_module_aliases last.Ast.txt) then
                Lower_state.set_module_alias last.Ast.txt full_path
            | _ -> ())
         | Ast.UseAll ->
           (* Find all functions with the matching prefix *)
           List.iter (fun fn_name ->
               let plen = String.length prefix in
               if String.length fn_name > plen
                  && String.sub fn_name 0 plen = prefix
               then begin
                 let short = String.sub fn_name plen (String.length fn_name - plen) in
                 register short fn_name
               end
             ) all_fn_names
         | Ast.UseNames names ->
           List.iter (fun (n : Ast.name) ->
               let qualified = prefix ^ n.txt in
               if List.mem qualified all_fn_names then
                 register n.txt qualified
             ) names
         | Ast.UseExcept excluded ->
           let excl_set = List.map (fun (n : Ast.name) -> n.txt) excluded in
           List.iter (fun fn_name ->
               let plen = String.length prefix in
               if String.length fn_name > plen
                  && String.sub fn_name 0 plen = prefix
               then begin
                 let short = String.sub fn_name plen (String.length fn_name - plen) in
                 if not (List.mem short excl_set) then
                   register short fn_name
               end
             ) all_fn_names)
      | Ast.DAlias (ad, _) ->
        (* alias Long.Name, as: Short — map Short.f → Long.Name.f *)
        let orig_prefix = String.concat "." (List.map (fun n -> n.Ast.txt) ad.alias_path) ^ "." in
        let short_name = ad.alias_name.Ast.txt in
        let short_prefix = short_name ^ "." in
        let all_fn_names = List.map (fun (fn : Tir.fn_def) -> fn.fn_name) !fns in
        List.iter (fun fn_name ->
            let plen = String.length orig_prefix in
            if String.length fn_name > plen
               && String.sub fn_name 0 plen = orig_prefix
            then begin
              let rest = String.sub fn_name plen (String.length fn_name - plen) in
              Lower_state.set_use_alias (short_prefix ^ rest) fn_name
            end
          ) all_fn_names;
        (* Also register the order-independent prefix mapping so a reference
           whose target fn was not yet in [!fns] when this ran still resolves
           (see [resolve_use_alias]'s [_module_aliases] fallback).  The exact
           entries above still win when present; this only backstops. *)
        (let full_path =
           String.concat "." (List.map (fun n -> n.Ast.txt) ad.alias_path) in
         Lower_state.set_lexical_module_alias env short_name full_path;
         if not (Hashtbl.mem !_module_aliases short_name) then
           Lower_state.set_module_alias short_name full_path)
      | Ast.DDescribe _ | Ast.DOpts _ -> ())
    ) m.mod_decls;
  (* --- Test mode: collect DTest/DSetup/DSetupAll/DDescribe blocks and lower
     them to TIR functions so they can be compiled into a test-runner binary.
     [Lower_tests.run] appends to [fns]/[test_pairs] exactly as the inline
     closures used to (see that module's doc for the closure→parameter
     extraction rationale). *)
  let test_pairs = ref [] in   (* (fn_name, display_name) in declaration order *)
  if test_mode then begin
    let test_scope = Lower_state.module_fn_scope
        ~ambient:(Lower_decls.direct_def_names ambient_decls)
        (Lower_decls.direct_def_names entry_decls) in
    (* [Lower_tests] narrows both scopes per module it descends into. *)
    Lower_state.with_builtin_shadows !Lower_state._entry_builtin_shadows (fun () ->
        Lower_state.with_module_fn_scope test_scope (fun () ->
            Lower_tests.run env fns test_pairs m.mod_decls))
  end;
  (* Lazy lowering's demand loop: lower the deferred bodies the prune's walk
     reaches from its roots.  Nothing above this point lowers another body. *)
  Option.iter (fun (cfg : lazy_bodies) ->
      let n_fns = List.length !fns and n_types = List.length !types
      and n_layers = List.length !Lower_state.restrict_layer_fns in
      (* Every body lowered so far, the restrict layer fns, and the module's
         top-level let initialisers (folded into the fns that use them below,
         so their names are edges of those fns; rooted as a pseudo-fn). *)
      let eager : (string, Tir.fn_def) Hashtbl.t = Hashtbl.create 1024 in
      List.iter (fun (fd : Tir.fn_def) ->
          if not (is_stub fd) then Hashtbl.add eager fd.Tir.fn_name fd)
        (!fns @ !Lower_state.restrict_layer_fns);
      let top_lets_root = "$lazy_lower_top_lets" in
      List.iter (fun ((v : Tir.var), rhs) ->
          Hashtbl.add eager top_lets_root
            { Tir.fn_name = top_lets_root; fn_params = []; fn_ret_ty = v.Tir.v_ty;
              fn_body = rhs; fn_kind = Tir.FnNormal })
        !top_lets;
      let force (p : pending) : Tir.fn_def =
        match p.p_done with
        | Some fd -> fd
        | None -> let fd = p.p_force () in p.p_done <- Some fd; fd in
      let pending_of n =
        match Hashtbl.find_opt lazy_pending n with Some l -> !l | None -> [] in
      let defs n = Hashtbl.find_all eager n @ List.map force (pending_of n) in
      let known n = Hashtbl.mem eager n || Hashtbl.mem lazy_pending n in
      let module_of fns =
        { Tir.tm_name = m.mod_name.txt; tm_fns = fns; tm_types = []; tm_externs = [];
          tm_exports = []; tm_tests = List.rev !test_pairs; tm_io_fns = [] } in
      let roots = Dce.root_names ~extra_root:library_root ~fail_open:false
          (module_of !fns) in
      if roots = [] then
        (* With no roots the prune can fail open. Lower every body in
           declaration order. *)
        List.iter (fun (fd : Tir.fn_def) ->
            if is_stub fd then
              List.iter (fun p -> if p.p_stub == fd then ignore (force p))
                (pending_of fd.Tir.fn_name))
          (List.rev !fns)
      else begin
        let roots =
          roots
          @ Hashtbl.fold (fun n () acc -> n :: acc) lazy_seeds []
          @ (top_lets_root :: Tir_names.launch_init_fn :: cfg.lz_extra_roots ())
          (* The prune pins the remote-ref targets of every body it is given,
             reached or not. *)
          @ Dce.remote_ref_targets_of_fns (Hashtbl.fold (fun _ fd acc -> fd :: acc) eager [])
          (* ... and every RPC stub or policy-tagged fn, wherever it lives.  The
             seeds above cover user code and pinned stubs; an eagerly lowered
             fn in a stdlib-span file (the entry file under --stdlib-source,
             demo/load_server.march's [report_load__rpc_stub]) is neither. *)
          @ Hashtbl.fold (fun n fd acc ->
              if Dce_pre_mono.is_pinned fd then n :: acc else acc) eager []
        in
        ignore (Dce_pre_mono.walk ~iface_methods:!_iface_methods ~known ~defs
                  ~extra:(fun fd -> Dce.remote_ref_targets_of_fns [ fd ]) roots)
      end;
      if List.length !fns <> n_fns || List.length !types <> n_types
         || List.length !Lower_state.restrict_layer_fns <> n_layers then
        failwith "lazy lowering: a deferred body added top-level functions or \
                  types, which eager lowering would have placed elsewhere; rerun \
                  with --disable-pass lazy-lower and report it";
      fns := List.map (fun (fd : Tir.fn_def) ->
          if not (is_stub fd) then fd
          else
            match List.find_opt (fun p -> p.p_stub == fd) (pending_of fd.Tir.fn_name) with
            | Some { p_done = Some lowered; _ } -> lowered
            | _ -> fd)
          !fns)
    lazy_cfg;
  Lower_state.lazy_module_load_hook := (fun _ -> ());
  Lower_state.alias_history := false;
  (* Inject top-level let bindings into function bodies that reference them.
     We scan each fn_body for direct variable references to decide which
     top_lets to inject.  This avoids duplicate alloca names in mutco
     combined functions (which merge multiple fn_defs into one LLVM function). *)
  let rec fn_body_uses name (e : Tir.expr) =
    match e with
    | Tir.EAtom a -> atom_uses name a
    | Tir.EApp (f, args) ->
      f.Tir.v_name = name || List.exists (atom_uses name) args
    | Tir.ECallPtr (a, args) ->
      atom_uses name a || List.exists (atom_uses name) args
    | Tir.ELet (v, rhs, body) ->
      fn_body_uses name rhs ||
      (if v.Tir.v_name = name then false else fn_body_uses name body)
    | Tir.ELetRec (fns, body) ->
      List.exists (fun fn -> fn_body_uses name fn.Tir.fn_body) fns ||
      fn_body_uses name body
    | Tir.ECase (scrut, arms, def) ->
      atom_uses name scrut ||
      List.exists (fun br -> fn_body_uses name br.Tir.br_body) arms ||
      (match def with Some e -> fn_body_uses name e | None -> false)
    | Tir.ETuple atoms -> List.exists (atom_uses name) atoms
    | Tir.ERecord fields -> List.exists (fun (_, a) -> atom_uses name a) fields
    | Tir.EField (a, _) -> atom_uses name a
    | Tir.EUpdate (a, fields) ->
      atom_uses name a || List.exists (fun (_, a) -> atom_uses name a) fields
    | Tir.EAlloc (_, atoms) | Tir.EStackAlloc (_, atoms) ->
      List.exists (atom_uses name) atoms
    | Tir.EFree a | Tir.EIncRC a | Tir.EDecRC a
    | Tir.EAtomicIncRC a | Tir.EAtomicDecRC a -> atom_uses name a
    | Tir.EReuse (a, _, atoms) ->
      atom_uses name a || List.exists (atom_uses name) atoms
    | Tir.EAllocHole (tok, _, atoms, _) ->
      (match tok with Some a -> atom_uses name a | None -> false)
      || List.exists (atom_uses name) atoms
    | Tir.ESetField (o, _, v) -> atom_uses name o || atom_uses name v
    | Tir.ESeq (e1, e2) -> fn_body_uses name e1 || fn_body_uses name e2
  and atom_uses name a =
    match a with Tir.AVar v -> v.Tir.v_name = name | _ -> false
  in
  let all_fns = List.rev !fns in
  let all_fns =
    match List.rev !top_lets with
    | [] -> all_fns
    | lets ->
      List.map (fun (fn : Tir.fn_def) ->
          let is_main = fn.fn_name = "main" ||
            (String.length fn.fn_name > 5 &&
             String.sub fn.fn_name (String.length fn.fn_name - 5) 5 = ".main") in
          (* Closed over the initialisers: a let the body names pulls in
             every earlier let its initialiser names, transitively.  Walked
             from the last let back, so each initialiser is seen before the
             lets it may mention; declaration order is kept.  Before
             (2026-12-13), `let label = String.join(names, ",")` was folded
             into a function using only `label` without `names`. *)
          let needed =
            List.fold_left (fun acc ((v, _) as l) ->
                if is_main
                   || fn_body_uses v.Tir.v_name fn.fn_body
                   || List.exists (fun (_, rhs) -> fn_body_uses v.Tir.v_name rhs) acc
                then l :: acc else acc)
              [] (List.rev lets) in
          match needed with
          | [] -> fn
          | _ ->
            let body = List.fold_right (fun (v, rhs) body ->
                Tir.ELet (v, rhs, body)) needed fn.fn_body in
            { fn with fn_body = body }
        ) all_fns
  in
  (* Ocap phase 4: the program entry sets the launch authority before any
     user code runs, module-level lets included (they are folded into
     [main]'s body just above, so the call goes in front of them).  A
     program's entry is [main]; a test binary's is its setup_all block, which
     every test runner (native and JS) calls once before the first test, so a
     test file gets one when it has none.  The request is `main`'s
     (decision 3), or the module's `needs` line for a test file.
     [Authority.launch_init] returns at once for an unscoped request with
     MARCH_GRANT unset, so an ordinary program pays one call.  Only with
     [~launch:true], which the program pipelines pass (the native/JS build
     and `--jit`); a REPL fragment, whose wrapper is also called `main`, the
     static capability analyses and unit tests do not. *)
  let all_fns =
    if not launch then all_fns
    else if not (List.exists (fun (fn : Tir.fn_def) -> fn.fn_name = Tir_names.launch_init_fn)
                   all_fns)
    then begin
      (* Fail closed: a program that links the stdlib must launch.  The one
         genuine no-stdlib case is a module lowered without the stdlib at all
         (no [Authority] module anywhere), which has nothing to call. *)
      let rec has_authority = function
        | [] -> false
        | Ast.DMod (n, _, _, _) :: _ when n.txt = "Authority" -> true
        | _ :: rest -> has_authority rest in
      if has_authority m.mod_decls || has_authority stdlib_context then
        failwith "internal compiler error: the stdlib is linked but \
                  Authority.launch_init was not lowered, so the program \
                  entry cannot set its launch authority"
      else all_fns
    end
    else begin
      let launch_call (text, scoped) =
        Tir.EApp
          ({ Tir.v_name = Tir_names.launch_init_fn;
             v_ty = Tir.TFn ([ Tir.TString; Tir.TBool ], Tir.TUnit);
             v_lin = Tir.Unr },
           [ Tir.ALit (Ast.LitString text); Tir.ALit (Ast.LitBool scoped) ])
      in
      if !test_pairs = [] then begin
        (* The entry is chosen by the rule every backend applies
           ([Tir_names.entry_main_of_names]): a bare [main], else the last
           [Mod.main]; its request comes from the same entry in the AST. *)
        let req = March_typecheck.Typecheck.launch_request m in
        match Tir_names.entry_main_of_names
                (List.map (fun (fn : Tir.fn_def) -> fn.fn_name) all_fns) with
        | None -> all_fns
        | Some entry ->
          List.map (fun (fn : Tir.fn_def) ->
              if fn.fn_name = entry
              then { fn with fn_body = Tir.ESeq (launch_call req, fn.fn_body) } else fn)
            all_fns
      end else begin
        let req = March_ast.Cap_request.test_request m in
        if List.exists (fun (fn : Tir.fn_def) -> fn.fn_name = Tir_names.setup_all_fn_name)
            all_fns
        then
          List.map (fun (fn : Tir.fn_def) ->
              if fn.fn_name = Tir_names.setup_all_fn_name
              then { fn with fn_body = Tir.ESeq (launch_call req, fn.fn_body) } else fn)
            all_fns
        else
          all_fns
          @ [ { Tir.fn_name = Tir_names.setup_all_fn_name;
                fn_params = [];
                fn_ret_ty = Tir.TCon ("Unit", []);
                fn_body = launch_call req;
                fn_kind = Tir.FnNormal } ]
      end
    end
  in
  (* The layer fns of the literal `restrict` blocks (ocap phase 5): none,
     and the list is untouched. *)
  let all_fns = match !Lower_state.restrict_layer_fns with
    | [] -> all_fns
    | fs -> all_fns @ List.rev fs
  in
  (* A reference to a function-typed module-level let calls it for the
     closure first (see [Lower_decls.call_fn_typed_module_lets]). *)
  let fn_lets = Hashtbl.copy Lower_state._fn_typed_module_lets in
  let all_fns = List.map (Lower_decls.call_fn_typed_module_lets fn_lets) all_fns in
  (* Alpha-rename any shadowed local binder to a fresh unique name so that
     every name-based downstream pass (cprop/fold/inline/dce and the JS
     [const] emitter) is immune to variable capture across shadowing.  A
     non-shadowing binder keeps its source name, so only genuinely-shadowing
     functions change shape.  See [Lower_decls.uniquify_fn]. *)
  let all_fns = List.map uniquify_fn all_fns in
  let result : Tir.tir_module = { tm_name = m.mod_name.txt;
    tm_fns = all_fns;
    tm_types = builtin_type_defs @ List.rev !types;
    tm_externs = List.rev !externs;
    tm_exports = [];
    tm_tests = List.rev !test_pairs;
    tm_io_fns = [] } in
  (* Provenance (specs/plans/incremental-codegen-cas-plan.md §7): seeded
     here, after every lowering-time rename, from the spans noted at each
     fn's creation. *)
  Provenance.seed_from_lowering ~file:m.mod_name.span.Ast.file result;
  (* Every type declaration is known now: bind each `*_migrate_msg`'s old
     message type to its declaration (see [Migrate_msg_pins]). *)
  Migrate_msg_pins.resolve result.Tir.tm_types;
  (* [env]'s [type_map] and [current_module_aliases] fields are local
     bindings, not refs — they are simply dropped when [lower_module]
     returns, with no explicit reset needed (was [_type_map_ref := None];
     [_current_module_aliases := Hashtbl.create 0]). *)
  if resumable then begin
    (* Keep what Pass 2 resolves names against; the tables below are about to
       be replaced, so these are the module's own and nothing else mutates
       them until a resume puts them back. *)
    let iface = !_iface_methods and use_aliases = !_use_aliases
    and module_aliases = !_module_aliases and dispatch = !_default_dispatch
    and lowered = !_lowered_modules and module_fns = !_current_module_fns
    and counter = ref !Lower_state._module_counter
    and lets = List.rev !top_lets in
    _resume := Some (fun decls ->
        _iface_methods := iface;
        _use_aliases := use_aliases;
        _module_aliases := module_aliases;
        _default_dispatch := dispatch;
        _lowered_modules := lowered;
        (* Module-initialiser names ([$top_t7]) continue after the module's:
           its lets are folded into the new fns below.  A fn's own
           temporaries are numbered per fn ([Lower_state.enter_fn_body]).
           A call that raised mid-body must not leave the next one inside a
           function scope. *)
        Lower_state._in_fn_body := false;
        Lower_state._module_counter := max !Lower_state._module_counter !counter;
        Lower_state.reset_restricts ();
        let fns = ref [] and types = ref [] in
        _fns_ref := fns;
        _types_ref := types;
        let scope = Hashtbl.copy module_fns in
        List.iter (function
            | Ast.DFn (def, _) ->
              Hashtbl.replace scope def.fn_name.txt Lower_state.Defined_here
            | _ -> ()) decls;
        _current_module_fns := scope;
        (* A failed call keeps none of the fns it lowered, so it must not
           leave the modules it lowered lazily marked as done either: a later
           call reaching them would find them neither lowered nor lowerable. *)
        let lowered_before = Hashtbl.copy lowered in
        try Fun.protect ~finally:(fun () ->
            counter := !Lower_state._module_counter;
            _saved_iface_methods := Hashtbl.copy !_iface_methods;
            _iface_methods := Hashtbl.create 0;
            _use_aliases := Hashtbl.create 0;
            _module_aliases := Hashtbl.create 0)
          (fun () ->
             List.iter (fun d ->
                 Lower_state.with_decl_builtin_shadows (Lower_decls.decl_span d) (fun () ->
                     match d with
                     | Ast.DFn (def, _) when not (Hashtbl.mem dispatch def.fn_name.txt) ->
                       let fn = Lower_decls.lower_fn_def env def in
                       fns := fn :: !fns
                     | _ -> ()))
               decls;
             let new_fns = List.rev !fns @ List.rev !Lower_state.restrict_layer_fns in
             let new_fns = match lets with
               | [] -> new_fns
               | _ ->
                 List.map (fun (fn : Tir.fn_def) ->
                     let needed = List.filter (fun (v, _) ->
                         fn.fn_name = "main" || fn_body_uses v.Tir.v_name fn.fn_body) lets in
                     { fn with fn_body = List.fold_right (fun (v, rhs) body ->
                           Tir.ELet (v, rhs, body)) needed fn.fn_body }) new_fns in
             (* Lets lowered lazily by these decls join the module's. *)
             Hashtbl.iter (Hashtbl.replace fn_lets) Lower_state._fn_typed_module_lets;
             let new_fns = List.map (Lower_decls.call_fn_typed_module_lets fn_lets) new_fns in
             (List.map uniquify_fn new_fns, List.rev !types))
        with e ->
          Hashtbl.filter_map_inplace (fun k v ->
              if Hashtbl.mem lowered_before k then Some v else None) lowered;
          raise e)
  end;
  (* Save a snapshot before clearing so the mono pass can use it. *)
  _saved_iface_methods := Hashtbl.copy !_iface_methods;
  _iface_methods := Hashtbl.create 0;
  _use_aliases := Hashtbl.create 0;
  _module_aliases := Hashtbl.create 0;
  result

(** Lower more top-level [fn] declarations against the module the last
    [lower_module ~resumable:true] lowered: the same names, imports, aliases,
    interface impls and top-level lets, as if they were declared at its end.
    Returns their TIR fns plus whatever stdlib/library fns lowering them first
    reached (lazily lowered modules), and any types those brought.  The
    [type_map] given to [lower_module] must hold the new decls' spans.  The
    remote shell lowers its program once and each input with this. *)
let lower_more (decls : Ast.decl list) : Tir.fn_def list * Tir.type_def list =
  match !_resume with
  | Some f -> f decls
  | None -> failwith "Lower.lower_more: no resumable lower_module"
