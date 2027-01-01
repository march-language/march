(** Shared lowering state: the [env] record and the module-level mutable
    tables/refs that every other lower_*.ml split module (types excepted)
    needs to read or write (Wave 3 Task 9).

    This module exists because [env] (and several of the refs below, e.g.
    [_fn_param_types], the alias tables, the iface-method tables) are
    consumed by [lower_match.ml], [lower_decls.ml], [lower_actor.ml],
    [lower_tests.ml], AND [lower.ml] itself — no single one of those owns
    them, and OCaml's acyclic-module-dependency requirement means whichever
    module defines [env] must be buildable before all of its consumers.
    Rather than picking one arbitrary consumer to own it (which would make
    the others depend on a module named after an unrelated concern) this
    small foundational module holds exactly the cross-cutting state,
    verbatim from lower.ml. This is the "small lower_state.ml if the cut
    demands; justify" case anticipated by the Task 9 brief.

    Every ref here keeps its ORIGINAL "NOT converted to an env field"
    rationale comment from lower.ml's Wave 3 Task 8 pass — moving the
    module doesn't change any of those load-bearing staleness/accumulator
    semantics, just the file the ref's declaration lives in. *)

module Ast = March_ast.Ast
module Typecheck = March_typecheck.Typecheck

(* ── Fresh name generation ──────────────────────────────────────── *)

(** Fresh names for a body's temporaries ([$t7], [$f3], [$p1], [$guard2],
    [$jp_clo4], …): FUNCTION-LOCAL names, numbered per top-level function.

    [_fn_counter] restarts at 0 for each top-level fn's body
    ([enter_fn_body] below), so the names in a function depend on that
    function alone, not on how many functions were lowered before it or in
    which order (specs/progress/2026-11-26-function-local-fresh-counters.md;
    a module-wide counter renumbered every later function when one was
    added, and would renumber the whole program under on-demand lowering).

    Code lowered OUTSIDE any function body (the initialiser of an
    entry-module `let`) draws from [_module_counter] and spells its names
    [$top_t7]: [lower_module] folds such an initialiser into every function
    that uses the let, where a plain [$t7] could meet the function's own.
    Nothing else mints a [$top_] name, so the two sequences cannot collide.

    Both are reset per [lower_module] call ([reset_counter]); a REPL fragment
    is one such call.  Names that must be unique across the module (a lambda,
    a join point, a restrict layer: anything that becomes a symbol) do not
    come from here: [fresh_nested_name]. *)
let _fn_counter = ref 0
let _module_counter = ref 0
let _in_fn_body = ref false

(* Lower a whole `~H` template ([IOList.html_template] applied to the literal
   part list the desugar builds) to one [html_render] call, rendered by
   march_html_render into a single String per run of parts.  Only the native
   backend has that runtime function, so the native compile path turns this on
   (bin/main.ml) and every other consumer of the lowering -- the JS backend --
   keeps the plain call. *)
let html_render_native = ref false

let fresh_name (prefix : string) : string =
  if !_in_fn_body then begin
    incr _fn_counter;
    Printf.sprintf "$%s%d" prefix !_fn_counter
  end else begin
    incr _module_counter;
    Printf.sprintf "$top_%s%d" prefix !_module_counter
  end

let reset_counter () =
  _fn_counter := 0;
  _module_counter := 0;
  _in_fn_body := false

(* ── Structural names for nested functions (B1) ──────────────────────────
   Every function minted while lowering a body (a lambda, an `own(...)` drop
   callback, a match join point, a respawn thunk) is named after its HOST,
   the function whose body it appears in, plus a per-(host, kind) ordinal:
   [$lam0_Mod_outer], [$lam0__lam0_Mod_outer] (nested), [$jp2_Mod_outer].
   The ordinal counts occurrences inside that host in lowering order, so an
   edit to one function never renumbers another's helpers; a global counter
   did (specs/plans/incremental-codegen-cas-plan.md §14).  Defun, Fusion and
   Hof_spec derive their symbols from these, so the symbols a cached object
   binds to are stable across edits elsewhere in the module.

   The shape keeps everything a name used to say: it still starts with
   ['$'] (synthetic), and it contains no ['.'] ([Tir_names.structural_tag]),
   so [Hot_reload.module_of_name] still finds no module in it.  That rule
   ("everything before the last ['.']") decides capability attribution and
   which functions are hot-reload slots versus bare helpers; a first cut
   named lambdas [Mod.outer$lam0] and changed both.

   [_fragment_scope] is the REPL's per-fragment prefix (["$repl7."]): each
   fragment lowers its own [main], and without the scope two fragments'
   [main$lam0] would be one symbol in two shared objects. *)
let _fragment_scope = ref ""
let set_fragment_scope (s : string) = _fragment_scope := s
let _current_host : string option ref = ref None
let _nested_ordinals : (string * string, int) Hashtbl.t = Hashtbl.create 64

(* Ocap phase 4 ([Auth_rt.captures]): what module-initialiser code makes.
   A function value made there captures no authority (it runs under its
   caller's), so the capture pass must tell it apart, and by TIR time an
   entry-module let is folded into the fns that use it.  Recorded here as
   lowering meets them; reset with the hosts, per [lower_module].
   - [_module_init_lambdas]: the TIR names of lambdas lowered outside any
     function (a module-level let's initialiser);
   - [_module_init_binders]: the entry module's top-level let binders, the
     very [Tir.var] records [lower_module] folds into fn bodies (matched
     physically, so a local of the same name is never mistaken for one);
   - [_module_init_fns]: the zero-arg fns other modules' lets lower to. *)
let _module_init_lambdas : (string, unit) Hashtbl.t = Hashtbl.create 8
let _module_init_binders : Tir.var list ref = ref []
let _module_init_fns : (string, unit) Hashtbl.t = Hashtbl.create 8

let reset_hosts () =
  _current_host := None;
  Hashtbl.reset _nested_ordinals;
  Hashtbl.reset _module_init_lambdas;
  _module_init_binders := [];
  Hashtbl.reset _module_init_fns

(** Whether lowering is outside any function body (module-initialiser code). *)
let at_module_level () = !_current_host = None

let note_module_init_lambda (name : string) = Hashtbl.replace _module_init_lambdas name ()
let note_module_init_binder (v : Tir.var) = _module_init_binders := v :: !_module_init_binders
let is_module_init_lambda (name : string) = Hashtbl.mem _module_init_lambdas name
let is_module_init_binder (v : Tir.var) = List.memq v !_module_init_binders
let is_module_init_fn (name : string) = Hashtbl.mem _module_init_fns name

(** The host name for a top-level fn [fn] of the module with [mod_prefix]
    (["Mod."] or [""]). *)
let host_name ~(mod_prefix : string) (fn : string) : string =
  !_fragment_scope ^ mod_prefix ^ fn

let with_host (h : string) (f : unit -> 'a) : 'a =
  let saved = !_current_host in
  _current_host := Some h;
  Fun.protect ~finally:(fun () -> _current_host := saved) f

(** The current host, or a module-level stand-in for the few bodies lowered
    outside any function (module-level lets). *)
let current_host ~(mod_prefix : string) () : string =
  match !_current_host with
  | Some h -> h
  | None -> !_fragment_scope ^ mod_prefix ^ "$top"

(** [fresh_nested_name ~host "lam"] = ["<host>$lam<k>"], [k] the number of
    ["lam"]s already minted in [host]. *)
let fresh_nested_name ~(host : string) (prefix : string) : string =
  let k = Option.value ~default:0 (Hashtbl.find_opt _nested_ordinals (host, prefix)) in
  Hashtbl.replace _nested_ordinals (host, prefix) (k + 1);
  Printf.sprintf "$%s%d_%s" prefix k (Tir_names.structural_tag host)

let fresh_var ?(lin = Tir.Unr) (ty : Tir.ty) : Tir.var =
  { v_name = fresh_name "t"; v_ty = ty; v_lin = lin }

(* ── One top-level function's body ───────────────────────────────────────
   Whatever lowers the body of ONE top-level fn (a parsed fn, a module-level
   let's zero-arg fn, an actor handler or spawn glue, a test) brackets it
   with [enter_fn_body] / [leave_fn_body], or [with_fn_body].  The scope
   - numbers the body's temporaries from 1 ([_fn_counter]), and
   - collects the local named fns met inside it; the caller attaches them to
     the fn ([Provenance.attach_locals]) under the name it has then.
   Scopes nest (a module lowered lazily in the middle of a body lowers its
   own functions): each saves and restores the enclosing one, so the outer
   body's numbering is the same whether or not that happened inside it. *)
type fn_body_scope = {
  fb_locals : Provenance.locals;
  fb_counter : int;
  fb_in_fn : bool;
}

let enter_fn_body () : fn_body_scope =
  let s = { fb_locals = Provenance.enter_locals ();
            fb_counter = !_fn_counter; fb_in_fn = !_in_fn_body } in
  _fn_counter := 0;
  _in_fn_body := true;
  s

let leave_fn_body (s : fn_body_scope) : Provenance.locals =
  _fn_counter := s.fb_counter;
  _in_fn_body := s.fb_in_fn;
  Provenance.leave_locals s.fb_locals

let with_fn_body (f : unit -> 'a) : 'a * Provenance.locals =
  let s = enter_fn_body () in
  match f () with
  | r -> (r, leave_fn_body s)
  | exception e -> ignore (leave_fn_body s); raise e

(** Function-typed module-level lets outside the entry module: qualified TIR
    fn name -> the let's value type (a [TFn]).  Such a let is lowered to a
    zero-parameter fn RETURNING the closure, so a reference to it must call
    it first; [Lower_decls.call_fn_typed_module_lets] rewrites the references
    at the end of [lower_module].  Reset per [lower_module].
    specs/progress/2026-11-07-function-typed-module-let-outside-entry.md *)
let _fn_typed_module_lets : (string, Tir.ty) Hashtbl.t = Hashtbl.create 8

(** The module-level lets of the user's modules other than the entry, by TIR
    fn name, for [Module_lets].  Reset per [lower_module]. *)
let _user_module_lets : (string, unit) Hashtbl.t = Hashtbl.create 8

(** The lowered bodies that run once: tests and setup blocks ([Module_lets]). *)
let _run_once_fns : (string, unit) Hashtbl.t = Hashtbl.create 8

let is_user_module_let (name : string) = Hashtbl.mem _user_module_lets name
let is_run_once_fn (name : string) = Hashtbl.mem _run_once_fns name

(** The name of the [k]th module `let` that [Module_lets] binds in a fn. *)
let module_let_binder (k : int) : string = Printf.sprintf "$modlet%d" k
let is_module_let_binder (name : string) : bool = String.starts_with ~prefix:"$modlet" name

(** The module path a dotted name is declared in ("Outer.Inner" for
    [Outer.Inner.x]). *)
let name_module (name : string) : string option =
  Option.map (String.sub name 0) (String.rindex_opt name '.')

(** The module the fn [name] is written in, or [None] for the entry's top
    level: [Handler_owner] for a name that does not spell it. *)
let fn_module (name : string) : string option =
  match Handler_owner.owner_of name with
  | Some _ as owner -> owner
  | None -> name_module name

(** Record a module-level let lowered to the zero-arg fn [fn]. *)
let note_module_let ?(user = false) (fn : Tir.fn_def) : unit =
  if user then Hashtbl.replace _user_module_lets fn.fn_name ();
  Hashtbl.replace _module_init_fns fn.fn_name ();
  match fn.fn_ret_ty with
  | Tir.TFn _ -> Hashtbl.replace _fn_typed_module_lets fn.fn_name fn.fn_ret_ty
  | _ -> ()

(** A function's `needs` clause, for the run-time frames of ocap phase 4
    ([Auth_rt]): the name the frame reports (the fn's source name qualified
    by its module path, as the interpreter spells it: [f] in the entry
    module, [Inner.f] in a nested one, [Mod.f] in a library), the clause as
    canonical scope text ([March_ast.Cap_request.request_of_entries], the
    printer the launch request uses) and whether it carries a scope. *)
type fn_needs = {
  fnn_name : string;
  fnn_text : string;
  fnn_scoped : bool;
}

(** Lowered (final TIR) fn name -> its `needs` clause, for every fn that has
    one.  Filled where each fn gets its final name; reset per
    [lower_module]. *)
let fn_needs_tbl : (string, fn_needs) Hashtbl.t = Hashtbl.create 8

(** Record [def]'s `needs` clause (if any) under the TIR name [final]; the
    frame reports [display]. *)
let note_fn_needs ~(final : string) ~(display : string) (def : Ast.fn_def) : unit =
  match def.Ast.fn_needs with
  | None -> ()
  | Some (entries, _) ->
    let text, scoped = March_ast.Cap_request.request_of_entries entries in
    Hashtbl.replace fn_needs_tbl final
      { fnn_name = display; fnn_text = text; fnn_scoped = scoped }

(** A function of a granted dependency package (ocap phase 6), for
    [Auth_rt.grants]: the package, its grant's canonical scope text, whether
    that text carries a scope, and whether the type checker proved the fn's
    transitive row within the grant ([March_caps.Dep_grants.proven]). *)
type fn_grant = {
  fg_pkg : string;
  fg_text : string;
  fg_scoped : bool;
  fg_proven : bool;
}

(** Lowered (final TIR) fn name -> its package's grant, for every fn
    defined in a granted package: its named fns, impl methods, module-level
    lets (zero-arg init fns) and actor handlers and spawn glue.  Empty
    without a grants file.  Reset per [lower_module], with [fn_needs_tbl]. *)
let fn_grant_tbl : (string, fn_grant) Hashtbl.t = Hashtbl.create 8

(** Final TIR fn name -> (library root of the package it is written in,
    the type checker's capability key), for [Auth_rt.edges] (nested
    grants): every fn [note_fn_grant] sees whose file lies in a package a
    grant or a nested grant names.  Empty without nested grants.  Reset per
    [lower_module], with [fn_grant_tbl]. *)
let fn_owner_tbl : (string, string * string option) Hashtbl.t = Hashtbl.create 8

(** The grants digest [fn_owner_tbl] was filled under ([Lower] resets the
    table when it changes, not on every lowering). *)
let fn_owner_digest : string option ref = ref None

let note_fn_owner ~(final : string) ~(key : string option) ~(file : string) : unit =
  match March_caps.Dep_grants.edges () with
  | [] -> ()
  | _ -> (
    match March_caps.Dep_grants.owner_of_file file with
    | None -> ()
    | Some root -> Hashtbl.replace fn_owner_tbl final (root, key))

(** Record the TIR fn [final], defined in [file], under its package's grant
    when [file] lies in a granted package.  [key] is the type checker's
    capability key for it (the module path and the source name joined by
    ["."], as [March_caps.Dep_grants.proven] is keyed); [None] for a fn the
    checker keys no row for (actor glue), which is then never proven.
    Without a grants file this reads nothing. *)
let note_fn_grant ~(final : string) ~(key : string option) ~(file : string) : unit =
  note_fn_owner ~final ~key ~file;
  match March_caps.Dep_grants.active () with
  | [] -> ()
  | _ -> (
    match March_caps.Dep_grants.package_of_file file with
    | None -> ()
    | Some g ->
      Hashtbl.replace fn_grant_tbl final
        { fg_pkg = g.March_caps.Dep_grants.g_pkg;
          fg_text = g.March_caps.Dep_grants.g_text;
          fg_scoped = g.March_caps.Dep_grants.g_scoped;
          fg_proven =
            (match key with
             | Some k -> Hashtbl.mem March_caps.Dep_grants.proven k
             | None -> false) })

(** Whether code written in [file] is a granted package's, or a package's that
    a nested grant names: the functions [Auth_rt.grants] and [Auth_rt.edges]
    look at. *)
let in_granted_package (file : string) : bool =
  (March_caps.Dep_grants.active () <> []
   && March_caps.Dep_grants.package_of_file file <> None)
  || (March_caps.Dep_grants.edges () <> []
      && March_caps.Dep_grants.owner_of_file file <> None)

(** [Auth_rt.grants] moved a module-initialiser fn's body to [body]: the
    body is module-initialiser code too ([is_module_init_fn]). *)
let note_module_init_body (body : string) : unit =
  Hashtbl.replace _module_init_fns body ()

(** A [restrict] block (ocap phase 5), for [Auth_rt.restricts]: where it is
    ([<source basename>:<line>] of the [restrict] keyword, the text its
    refusals report as [ByRestrict(where)]), its canonical scope text when
    every entry is literal ([None] for a computed restrict, whose text is
    built at run time) and whether that text carries a scope. *)
type restrict_site = {
  rs_where : string;
  rs_text : string option;
  rs_scoped : bool;
}

(** Layer fn name ([<encl>$restrict<N>$auth_layer]) -> its [restrict] block,
    for every [restrict] lowered.  A computed restrict has no layer fn; its
    key is the name one would have.  Reset per [lower_module], with
    [fn_needs_tbl]. *)
let restrict_sites : (string, restrict_site) Hashtbl.t = Hashtbl.create 8

(** The layer fns of the literal [restrict] blocks lowered so far (newest
    first): [Lower.lower_module] appends them to the module's fns.  Reset
    with [restrict_sites]. *)
let restrict_layer_fns : Tir.fn_def list ref = ref []

(** The layer fn name for the next [restrict] in [host]:
    [<host>$restrict<N>$auth_layer], [N] counting the restricts already
    lowered in [host].  Shares [_nested_ordinals] (reset per
    [lower_module]) but not the temp counter, so it renames nothing else. *)
let fresh_restrict_layer_name ~(host : string) : string =
  let k = Option.value ~default:0 (Hashtbl.find_opt _nested_ordinals (host, "$restrict")) in
  Hashtbl.replace _nested_ordinals (host, "$restrict") (k + 1);
  Printf.sprintf "%s$restrict%d%s" host k Tir_names.auth_layer_suffix

(** The [mock] blocks lowered (ocap phase 7): any at all means closures must
    capture the authority ([Auth_rt.captures]' [has_frames]), so a closure
    made inside a mock keeps it.  Reset with [restrict_sites]. *)
let mock_sites : int ref = ref 0

let reset_restricts () =
  Hashtbl.reset restrict_sites;
  restrict_layer_fns := [];
  mock_sites := 0

(** Emit a runtime panic for a non-exhaustive match that the typechecker
    missed.  Returning [LitInt 0] here would silently reinterpret a value of
    the match's real (possibly non-Int) type as a tagged int — e.g. treated
    as a heap pointer for a [String] result — which crashes or corrupts
    memory rather than failing loudly.  Shared by every match-compilation
    fallback site (see [compile_matrix_impl] and the guarded-match fallthrough
    in [lower_match]) so all of them fail the same way the interpreter does. *)
let nonexhaustive_panic () =
  let panic_var : Tir.var = {
    Tir.v_name = "panic"; Tir.v_ty = Tir.TCon ("Never", []); Tir.v_lin = Tir.Unr } in
  Tir.EApp (panic_var, [Tir.ALit (Ast.LitString "non-exhaustive pattern match")])

(* ── Parameter type scope (set by lower_fn_def, used by lower_to_atom_k) ── *)

(** Maps current function's (or lambda's) parameter names → their TIR types.
    Used to give body variable references the correct type when [ty_of_span]
    returns a wrong or stale type for a parameter at its use-site (e.g. due
    to shared mutable type_map entries).  Managed by [lower_fn_def] and the
    [ELam] case in [lower_expr]:
    - [lower_fn_def] saves/restores across nested calls so function scopes
      don't interfere.
    - [ELam] temporarily installs the lambda's own parameter types so the
      lambda body can't accidentally inherit an enclosing function parameter
      of the same name but different type.

    NOT converted to an [env] field (Wave 3 Task 8): all 6 save/restore sites
    (this file's [EBlock]/[ELetFn]-as-block-statement, [ELam], [ELetFn],
    [lower_branch_body_with_pat], the guarded-match arm in [lower_match], and
    [lower_fn_def]'s full-scope save/clear/restore) bracket a call to
    [lower_expr] — which can [failwith] (EPipe/EResultRef/ESigil bail-outs,
    the non-exhaustive-pattern-kind panic in the match compiler, the
    fn-arity-mismatch check in [lower_fn_def]) — WITHOUT [Fun.protect]. A
    thrown exception during any of these six windows leaves the table
    populated with the inner scope's entries (or, for [lower_fn_def],
    cleared entirely) instead of restored. This is a genuine restore-gap:
    an [env]-record version using [{ env with fn_param_types = saved }]
    would NOT reproduce this on the throw path (the caller's [env] binding
    is untouched by a callee's exception, so the "leak" would silently
    disappear) — a real behavior change on the error path, forbidden by the
    plan's transformation law. Preserved bit-for-bit as a global, dirty-on-
    throw semantics included. Filed: specs/todos.md (Wave 3 Task 8 entry,
    citing analysis doc lower.ml High #2's neighborhood). *)
let _fn_param_types : (string, Tir.ty) Hashtbl.t = Hashtbl.create 8

(** Use-site types of an unannotated, let-bound name whose binder type still
    holds a type variable (issue #1173).

    March generalizes every let (no value restriction), so [let x = None]
    binds [x : forall a. Option(a)] and its RHS lowers with the residual
    variable: [alloc Option.None('a)()].  Codegen encodes an [Option(TVar)]
    value under the erased niche convention (None = raw null), while a use at
    [Option(Float)] decodes Boxed (tag at ptr+8): SIGSEGV at 0x8.  The fix is
    to give the binding the type it is USED at, and to know that, the block
    lowering ([Lower_expr], [EBlock (ELet …)]) registers the name here as
    [(installed, uses)] for the duration of the rest of the block, and EVar
    lowering appends each use's span type to [uses].

    [installed] is the very [Tir.ty] value put in [_fn_param_types] for the
    name; a use is recorded only while that entry is still PHYSICALLY that
    value, so a lambda parameter or nested fn parameter that shadows the name
    (each installs its own type value) is never mistaken for a use. Saved and
    restored around the block like [_fn_param_types]. *)
let _poly_let_uses : (string, Tir.ty * Tir.ty list ref) Hashtbl.t = Hashtbl.create 8

(** Record [use_ty] as a use-site type of the poly let-bound [name], if [name]
    currently resolves to such a binding (see [_poly_let_uses]). *)
let note_poly_let_use (name : string) (use_ty : Tir.ty) : unit =
  match Hashtbl.find_opt _poly_let_uses name with
  | Some (installed, uses) ->
    (match Hashtbl.find_opt _fn_param_types name with
     | Some t when t == installed -> uses := use_ty :: !uses
     | _ -> ())
  | None -> ()

(* ── Env — module-scoped state threaded through the lowering functions
   (Wave 3 Task 8) ──────────────────────────────────────────────────────

   Only fields whose old ref was BOTH (a) genuinely save-and-restored
   (never left dirty on a lexical exit) AND (b) safe to reset per
   [lower_module] call (not part of the documented cross-call-staleness
   trio below) are carried here. Everything else stays a module-level
   ref/Hashtbl, each with a comment at its declaration explaining why
   (accumulator, restore-gap, or intentional cross-call staleness) —
   see the "NOT converted" comments throughout this file for the full
   per-ref rationale demanded by the plan's transformation law. *)
type env = {
  type_map : (Ast.span, Typecheck.ty) Hashtbl.t option;
      (** The typechecker's span → type table. Set once at [lower_module]
          entry, read-only for the entire lowering run (never mutated
          mid-traversal — only ever replaced wholesale at the next
          [lower_module] call), reset to [None] at exit. A pure
          module-scoped constant, the same shape as perceus's
          [borrow_map]/[type_defs] fields. Was [_type_map_ref]. *)
  current_module_aliases : (string, string) Hashtbl.t;
      (** Per-module import aliases (the aliases from the module CURRENTLY
          being lowered, inheriting the enclosing module's). Consulted
          BEFORE the program-global [_use_aliases] so a module's own
          [import X] wins over an alias another module registered globally
          for the same short name. Was [_current_module_aliases], which had
          TWO save/restore dances:
          - [lower_mod_decls] (inherit-on-enter / restore-on-exit): the old
            code protected this one with [Fun.protect], so the env version
            (a callee's exception cannot touch the caller's own [env]
            binding) is exactly as safe — no throw-path change.
          - [collect_tests]' [DMod] case (snapshot re-load for test
            bodies): the old code did a BARE save/mutate/recurse/restore
            with NO [Fun.protect] around throw-capable recursion — on the
            throw path the ref stayed dirty (pointing at the snapshot).
            The env version erases that dirty-on-throw state. This is a
            behavior change, but a provably UNOBSERVABLE one: every read
            site of the old ref ([resolve_use_alias], the [DUse]
            registration, the snapshot save, both dance saves) executes
            only within [lower_module]'s dynamic extent; a throw escaping
            [collect_tests] propagates out of [lower_module] (whose exit
            cleanup was not exception-protected, so the dirt survived the
            frame), and the NEXT [lower_module] call reset the ref to a
            fresh table in its entry preamble BEFORE any read could occur
            — while in batch mode the process exits on the diagnostic.
            Filed in specs/todos.md (Wave 3 Task 8 amendment) with the
            full trace. *)
  mod_prefix : string;
      (** The LEXICAL enclosing module's qualification prefix (e.g. "" at
          top level, "DcA." inside [mod DcA do ... end], "A.B." for a
          doubly-nested module) — mirrors [current_module_aliases]'
          inherit-on-enter / restore-on-exit scoping exactly (set by
          [lower_mod_decls]'s [mod_env] at each [DMod] descent to the
          SAME [prefix] value that function already threads as a bare
          parameter for [rename_tir_vars]/fn-name qualification). Added
          for Task 3 of docs/superpowers/plans/2026-07-21-ctor-module-identity.md
          ("native construction — qualify ECon lowering for colliding
          types"): [collect_iface_impls] (Pass 1, impl-symbol
          qualification) already tracked an analogous [mod_prefix] as a
          bare recursion parameter, but that parameter is LOCAL to Pass 1
          and never reaches [lower_expr]/[lower_to_atom_k] (defined
          top-level in lower.ml, taking only [env]) where [ECon] is
          lowered to [EAlloc]. Threading it through [env] instead is what
          makes it visible at that deeper call site — the same reasoning
          that put [current_module_aliases] in [env] rather than leaving
          it a bare recursion parameter. *)
  collision_set : (string, string list) Hashtbl.t;
      (** [Collision_set.compute]'s result: short type name -> declaring
          qualified names, for short names declared by >= 2 modules.
          Computed ONCE per [lower_module] call (from the SAME early
          AST walk — [collect_type_names] — that already fed Pass 1's
          impl-symbol qualification), then read-only for the entire
          lowering run — the same "module-scoped constant" shape as
          [type_map]. Reused (not recomputed) by the [ECon] arm so both
          consumers agree on exactly which short names collide. *)
}

(** The env used at the top of [lower_module], before [type_map] is known
    and before any module scope has been entered — mirrors the old refs'
    initial values ([None], a fresh empty [Hashtbl]). *)
let empty_env : env = {
  type_map = None;
  current_module_aliases = Hashtbl.create 0;
  mod_prefix = "";
  collision_set = Hashtbl.create 0;
}

(* ── Task 5.5 (docs/superpowers/plans/2026-07-21-ctor-module-identity.md,
   inserted fix): narrow shared-ctor collision table for native ctor-key
   qualification ────────────────────────────────────────────────────────────

   Tasks 3/4 of this plan qualified ctor identity ([Lower.lower_expr]'s [ECon]
   → [EAlloc] key, [Lower_match.pat_tag_and_subs]'s pattern [br_tag]) for ANY
   two same-short-name TIR types — gated only on [Collision_set.is_colliding],
   with NO filter for visibility ([type] vs [ptype]) or for whether either
   candidate is ever the subject of an [impl]. That broke a real, deliberate
   stdlib structural-interop pattern: [stdlib/seq.march] and [stdlib/file.march]
   EACH independently declare [ptype Seq(a) = Seq(a)] — same short name, same
   sole ctor — on purpose (history: file.march now builds [Seq.Seq] instead; the
   rule still covers the pattern in user code). [File.with_lines]'s callback constructed a [File.Seq]
   value the CALLER then feeds through [Seq.map]/[Seq.to_list] (a DIFFERENT
   module's functions), relying on STRUCTURAL shape, not nominal identity.
   Tasks 3/4's lexical qualification split the hand-off: construction qualified
   to "File.Seq.Seq", the consuming pattern (inside seq.march's own functions)
   to "Seq.Seq.Seq" — a genuine tag mismatch → "panic: non-exhaustive pattern
   match" when compiled.

   This is the native mirror of the interpreter's own Task 5 fix
   ([lib/eval/eval.ml]'s [compute_type_collision_set] /
   [colliding_ctor_type_by_module] / [colliding_shared_ctor_type]): a NEW,
   narrower table gated on two filters — PUBLIC candidates only (a [ptype] is
   module-internal by construction, only ever used via its shape, never
   nominally identified from outside its own module), AND the short name must
   have at least one [impl] block anywhere in the program (the shape that
   creates observable dispatch ambiguity; excludes plain marker/sentinel types
   like MPST role tokens that merely share a name with an unrelated stdlib
   type). Only [ECon]/[br_tag] qualification consults this table.
   [Collision_set.compute] itself, and every OTHER consumer of [env.collision_set]
   (Task 1's global runtime tags, Task 2's forced-Boxed repr, the earlier
   FQN-impl plan's impl-symbol qualification in [collect_iface_impls]) see ZERO
   behavior change — they still key on the broader [collision_set]. *)

(** [(module_prefix, ctor_name)] → declaring type's short name, for SHARED
    constructors of PUBLIC, impl-bearing same-short-name collisions ONLY.
    Module-level (like [_iface_methods]/[_use_aliases]): reset + repopulated
    once per [lower_module] call by [compute_shared_ctor_collisions] from the
    SAME AST decls that feed [Collision_set.compute], never touched by the lazy
    stdlib loader (which reuses the top-level [env]). *)
let shared_ctor_collision_tbl : (string * string, string) Hashtbl.t =
  Hashtbl.create 16

(** [Some short_type_name] iff [ctor_name] constructed / matched BARE from
    module [module_prefix] should be collision-qualified — see
    [shared_ctor_collision_tbl]. *)
let shared_ctor_collision_type (module_prefix : string) (ctor_name : string)
  : string option =
  Hashtbl.find_opt shared_ctor_collision_tbl (module_prefix, ctor_name)

(** [(module_prefix, ctor_name)] → [Some short_type_name] when module
    [module_prefix] (trailing-dot form, e.g. "Json.") declares EXACTLY ONE
    variant type carrying [ctor_name], [None] when it declares two or more
    (ambiguous — no rewrite is safe). Unlike [shared_ctor_collision_tbl] above
    this covers EVERY declared variant type, not just the narrow public +
    impl-bearing same-short-name collision set: its job is not collision
    disambiguation but translating the documented MODULE-qualified pattern
    syntax into the TYPE-qualified key that codegen's [ctor_info] is keyed by.
    Populated alongside it, from the same walk over the same decls. *)
let module_ctor_type_tbl : (string * string, string option) Hashtbl.t =
  Hashtbl.create 64

(** [(short_type_name, ctor_name)] of every declared variant — lets a qualifier
    that is really a TYPE name (`List.Cons`) be told apart from one that is a
    MODULE name (`Json.Array`), so only the latter gets rewritten. *)
let type_ctor_tbl : (string * string, unit) Hashtbl.t = Hashtbl.create 64

(** Short type name declaring [ctor_name] in module [module_prefix]
    (trailing-dot form), or [None] when the module declares no such ctor or
    declares it on more than one type. See [module_ctor_type_tbl]. *)
let module_ctor_type (module_prefix : string) (ctor_name : string)
  : string option =
  match Hashtbl.find_opt module_ctor_type_tbl (module_prefix, ctor_name) with
  | Some (Some t) -> Some t
  | _ -> None

(** True when a declared variant TYPE named [type_name] (short name) carries
    [ctor_name]. See [type_ctor_tbl]. *)
let type_declares_ctor (type_name : string) (ctor_name : string) : bool =
  Hashtbl.mem type_ctor_tbl (type_name, ctor_name)

(** [(module_prefix, ctor_name)] → the short name of the type module
    [module_prefix] declares [ctor_name] on, when another declaration of that
    SAME short type name gives [ctor_name] different fields (another arity or
    other field types).  Two such declarations cannot be handed across modules
    by shape the way [File.Seq]/[Seq.Seq] are, so each declaring module's own
    constructions and matches can be keyed by that module.  Left bare, the key
    reaches [Llvm_data.ctor_entry]'s suffix resolver, which picks ONE
    candidate for every module: the other module's fields were then stored
    and loaded at the wrong types.  Populated by
    [compute_shared_ctor_collisions]. *)
let ctor_shape_conflict_tbl : (string * string, string) Hashtbl.t =
  Hashtbl.create 16

let ctor_shape_conflict_type (module_prefix : string) (ctor_name : string)
  : string option =
  Hashtbl.find_opt ctor_shape_conflict_tbl (module_prefix, ctor_name)

(** The module-qualified ctor key ("OrderedMap.Tree.Node") for [ctor_name] of
    type [type_name] when it is constructed or matched BARE inside module
    [env.mod_prefix], that module declares the type itself, AND a BARE-named
    type of the same short name also exists (the entry module's own types, and
    the builtin Option/Result/List, are registered unqualified).  [None]
    otherwise: the bare "Type.Ctor" key is kept.

    The static [Tir.ty] stays the bare [TCon "Tree"] for both declarations
    ([Collision_set]'s "TCon stays bare" invariant), so the bare key
    "Tree.Node" a stdlib module builds for its OWN type is an EXACT
    [ctor_info] hit on the entry module's same-named type: a user
    `type Tree = Leaf | Node(Tree, Int, Tree)` hijacked every construction and
    match of stdlib OrderedMap.Tree (wrong tag, wrong field count: an ICE
    "constructor Tree.Node has 3 field(s) but field index 3 was requested").
    Without a bare-named twin the bare key has no exact hit and
    [Llvm_data.ctor_entry]'s suffix resolver finds the module's own
    qualified entry; that path (and the cross-module [ptype] hand-offs that
    rely on it, see [shared_ctor_collision_tbl]) is left alone. *)
let own_module_ctor_key ?prefix (env : env) (type_name : string)
    (ctor_name : string) : string option =
  (* [prefix]: a written module qualifier ("OrderedMap." of
     `OrderedMap.Node(..)`), in place of the lexical [env.mod_prefix]. *)
  let prefix = Option.value prefix ~default:env.mod_prefix in
  if prefix = "" || String.contains type_name '.' then None
  else
    let own = prefix ^ type_name in
    match Hashtbl.find_opt env.collision_set type_name with
    | Some names
      when List.mem type_name names && List.mem own names
           && module_ctor_type prefix ctor_name = Some type_name ->
      Some (own ^ "." ^ ctor_name)
    (* No bare twin, but another declaration of this short name gives the
       constructor different fields: see [ctor_shape_conflict_tbl]. *)
    | Some names
      when List.mem own names
           && ctor_shape_conflict_type prefix ctor_name = Some type_name ->
      Some (own ^ "." ^ ctor_name)
    | _ -> None

(** The constructor name [name], written inside [env.mod_prefix], from the
    program's top level: the tables above file a module by its full path.
    `C.Box` inside [Lib] is [Lib.C.Box], when the innermost module around the
    reference that has a [C] with such a constructor is [Lib].  A bare `Box`
    is left alone, unless it is one of [type_name] and only a module further
    out declares that: then it is [Lib.Box] seen from [Lib.C], and only if
    several types have the name [type_name], so any other program's keys stay
    as they were.  Without this, code in a library was keyed as another
    module's same-named type, or by no type at all, while the same code in the
    entry file found the right one.

    [span] is where the constructor is written.  A bare `Red` that an import
    brought in is [Own.Red] when the typechecker recorded the type of a module
    [Own] there ([Typecheck_nominal]'s identity, which the [Tir.ty] has lost).
    Keyed bare, it was the entry's `Red` if the entry has a type of that name. *)
let absolute_ctor_name (env : env) ~(type_name : string option) ~(span : Ast.span)
    (name : string) : string =
  let home =
    if String.contains name '.' then None
    else match Option.bind env.type_map (fun tbl -> Hashtbl.find_opt tbl span) with
      | None -> None
      | Some t ->
        match Typecheck.repr t with
        | Typecheck.TCon (id, _) ->
          (match String.rindex_opt id '.' with
           | Some i ->
             let p = String.sub id 0 (i + 1) in
             if String.equal p env.mod_prefix || module_ctor_type p name = None then None
             else Some p
           | None -> None)
        | _ -> None in
  match home with
  | Some p -> p ^ name
  | None ->
  if env.mod_prefix = "" then name
  else
    let rec around p =
      if p = "" then []
      else
        let outer = String.sub p 0 (String.length p - 1) in
        p :: around (match String.rindex_opt outer '.' with
            | Some i -> String.sub outer 0 (i + 1) | None -> "") in
    match String.rindex_opt name '.' with
    | Some i ->
      let qual = String.sub name 0 (i + 1)
      and short = String.sub name (i + 1) (String.length name - i - 1) in
      (match List.find_opt (fun p -> Hashtbl.mem module_ctor_type_tbl (p ^ qual, short))
               (around env.mod_prefix) with
       | Some p -> p ^ name
       | None -> name)
    | None ->
      match type_name with
      | Some t when Hashtbl.mem env.collision_set t ->
        (match List.find_opt (fun p -> Hashtbl.mem module_ctor_type_tbl (p, name))
                 (around env.mod_prefix) with
         | Some p when p <> env.mod_prefix && module_ctor_type p name = Some t -> p ^ name
         | _ -> name)
      | _ -> name

(** Resolve constructor identity for the runtime-reserved local-monitor type
    short names without letting a module-qualified user declaration collapse
    onto canonical [Down.*]/[DownReason.*] metadata.

    The typechecker intentionally permits names such as [DistLink.DownReason]
    and [Inner.Down].  Their TIR type definitions are module-qualified, but the
    inferred [TCon] stays short and ordinary constructor lowering normally
    builds [ShortType.Ctor].  For these two names that ordinary key is the
    runtime ABI key, so preserve a declaring module whenever the AST-derived
    module/constructor table can identify one.  Canonical declaration-free
    monitor constructors have no declaring source module and keep their bare
    reserved keys. *)
let reserved_monitor_ctor_key ~(module_prefix : string)
    ~(source_tag : string) ~(type_name : string option)
    ~(ctor_name : string) : string option =
  let last_segment s =
    match String.rindex_opt s '.' with
    | Some i -> String.sub s (i + 1) (String.length s - i - 1)
    | None -> s
  in
  let is_reserved_short = function
    | "Down" | "DownReason" -> true
    | _ -> false
  in
  let is_exact_canonical_source_tag =
    match source_tag with
    | "Down.Down"
    | "DownReason.Normal" | "DownReason.Killed" | "DownReason.Crash" -> true
    | _ -> false
  in
  let local_key short =
    if module_prefix = "" then None
    else
      match module_ctor_type module_prefix ctor_name with
      | Some declared when String.equal (last_segment declared) short ->
        Some (module_prefix ^ declared ^ "." ^ ctor_name)
      | _ -> None
  in
  if is_exact_canonical_source_tag then Some source_tag
  else match String.rindex_opt source_tag '.' with
  | Some i ->
    let qual = String.sub source_tag 0 (i + 1) in
    let qual_without_dot = String.sub source_tag 0 i in
    (match module_ctor_type qual ctor_name with
     | Some declared when is_reserved_short (last_segment declared) ->
       Some (qual ^ declared ^ "." ^ ctor_name)
     | _ ->
       (match type_name with
        | Some inferred when is_reserved_short (last_segment inferred) ->
          let short = last_segment inferred in
          if String.equal qual_without_dot short then
            (match local_key short with Some key -> Some key | None -> Some source_tag)
          else if String.equal (last_segment qual_without_dot) short then
            Some source_tag
          else None
        | _ -> None))
  | None ->
    (match type_name with
     | Some inferred when is_reserved_short (last_segment inferred) ->
       let short = last_segment inferred in
       (match local_key short with
        | Some key -> Some key
        | None -> Some (short ^ "." ^ ctor_name))
     | _ -> None)

(** Populate [shared_ctor_collision_tbl] from [decls], mirroring
    [lib/eval/eval.ml]'s [compute_type_collision_set] exactly (descend into
    [DMod], accumulating a "Sub.Sub2." prefix; collect each
    [DType]/[DAlwaysLinearType]'s declaring-module-qualified name, visibility,
    and (for [TDVariant]s) its ctor names; collect the short names that are the
    target of any [DImpl]). For each short name with >= 2 distinct declarations:
    if it has NO impl anywhere, skip; else keep only PUBLIC candidates, count
    how many DISTINCT public candidates declare each ctor name, and register
    [(module_prefix, ctor_name) -> short] for every ctor shared by >= 2 public
    candidates. Deliberately does NOT walk [DActor] (mirroring the interpreter,
    which does not either): actor-generated message types never participate in
    the public+impl shared-ctor pattern. NOTE: like the interpreter, a
    module-qualified impl target ([impl Foo(DcA.Thing)]) is keyed by its written
    name ("DcA.Thing"), not stripped to "Thing" — a disclosed shared limitation;
    the in-scope [impl Speak(Thing)] shape (bare target) is handled. *)
let compute_shared_ctor_collisions (decls : Ast.decl list) : unit =
  Hashtbl.reset shared_ctor_collision_tbl;
  (* short type name -> (module_prefix, qualified_name, visibility, ctor_names)
     list, one entry per distinct qualified declaration seen. *)
  let by_short : (string, (string * string * Ast.visibility * string list) list) Hashtbl.t =
    Hashtbl.create 16 in
  (* Short type names with at least one `impl` block anywhere in the program. *)
  let types_with_any_impl : (string, unit) Hashtbl.t = Hashtbl.create 16 in
  (* The compiler's own always-injected prelude ADTs (Option/Result/List,
     [Lower.builtin_type_defs]) are seeded as a bare-prefix ("") PUBLIC
     candidate up front, and unconditionally marked impl-bearing. Unlike the
     Seq/Server false positives this impl-presence filter exists to exclude
     (a deliberate SAME-SHAPE structural handoff, or a raw-string-key marker
     type), a user type that reuses one of these three exact bare names is
     NEVER a legitimate alias of the compiler's own prelude type — the
     builtin is pervasive throughout every compiled module regardless of
     what the user imports, so shadowing it is always a genuine nominal
     collision that must be qualified, not a coincidental name clash. Without
     this seed, a user `type Result = Ok(...) | Err(...)` with no `impl`
     block collided with the builtin's bare-keyed "Result.Ok"/"Result.Err"
     ctor_info entries (both real, both globally-tagged as of the collision
     set every OTHER consumer already sees — see [Lower.builtin_type_defs]'s
     inclusion in the early [Collision_set.compute] call) with NO qualification
     ever applied, so an unqualified `Ok(s)` construction landed on the
     builtin's ctor tag while a qualified match arm resolved a different,
     arbitrarily-tie-broken candidate — deterministic wrong-tag miscompile
     (P0: builtin-ctor-collision-gap, 2026-07-22). *)
  List.iter (fun (name, ctors) ->
      Hashtbl.replace by_short name [("", name, Ast.Public, ctors)];
      Hashtbl.replace types_with_any_impl name ()
    ) ["Option", ["None"; "Some"]; "Result", ["Ok"; "Err"]; "List", ["Nil"; "Cons"]];
  let add_qualified prefix qualified vis ctor_names =
    let short = match String.rindex_opt qualified '.' with
      | None   -> qualified
      | Some i -> String.sub qualified (i + 1) (String.length qualified - i - 1)
    in
    let existing = match Hashtbl.find_opt by_short short with Some l -> l | None -> [] in
    if not (List.exists (fun (_, q, _, _) -> q = qualified) existing) then
      Hashtbl.replace by_short short ((prefix, qualified, vis, ctor_names) :: existing)
  in
  (* (short type name, ctor name) -> (module_prefix, qualified type name,
     field shape) per declaration, for [ctor_shape_conflict_tbl]. *)
  let ctor_shapes : (string * string, (string * string * string) list) Hashtbl.t =
    Hashtbl.create 64 in
  let rec walk prefix ds =
    List.iter (function
        | Ast.DType (vis, name, _, type_def, _)
        | Ast.DAlwaysLinearType (_, vis, name, _, type_def, _) ->
          let ctor_names = match type_def with
            | Ast.TDVariant variants ->
              List.map (fun (v : Ast.variant) -> v.Ast.var_name.txt) variants
            | _ -> []
          in
          let qualified = match Lower_types.shadowing_tir_name name with
            | Some id -> id | None -> prefix ^ name.txt in
          (match type_def with
           | Ast.TDVariant variants ->
             List.iter (fun (v : Ast.variant) ->
                 let key = (name.txt, v.Ast.var_name.txt) in
                 let shape =
                   String.concat "," (List.map Ast.show_ty v.Ast.var_args) in
                 let seen = Option.value ~default:[]
                     (Hashtbl.find_opt ctor_shapes key) in
                 if not (List.exists (fun (_, q, _) -> q = qualified) seen) then
                   Hashtbl.replace ctor_shapes key
                     ((prefix, qualified, shape) :: seen)
               ) variants
           | _ -> ());
          add_qualified prefix qualified vis ctor_names
        | Ast.DImpl (idef, _) ->
          let impl_short = match idef.Ast.impl_ty with
            | Ast.TyCon (n, _) -> n.txt
            | Ast.TyVar n      -> n.txt
            | _                -> ""
          in
          if impl_short <> "" then Hashtbl.replace types_with_any_impl impl_short ()
        | Ast.DMod (sub, _, inner, _) -> walk (prefix ^ sub.txt ^ ".") inner
        | _ -> ()
      ) ds
  in
  walk "" decls;
  Hashtbl.reset ctor_shape_conflict_tbl;
  Hashtbl.iter (fun (short, ctor) decls ->
      match decls with
      | (_, _, shape0) :: _ :: _
        when List.exists (fun (_, _, sh) -> not (String.equal sh shape0)) decls ->
        List.iter (fun (prefix, _, _) ->
            if prefix <> "" then
              Hashtbl.replace ctor_shape_conflict_tbl (prefix, ctor) short
          ) decls
      | _ -> ()
    ) ctor_shapes;
  (* Same [by_short] data, indexed the two other ways codegen needs it (see
     [module_ctor_type_tbl] / [type_ctor_tbl]). Every candidate in one
     [by_short] bucket is a DISTINCT qualified declaration ([add_qualified]
     dedups on the qualified name), so seeing the same (prefix, ctor) key twice
     with different short names genuinely means that module declares the ctor on
     two different types — recorded as [None] so no rewrite is attempted. *)
  Hashtbl.reset module_ctor_type_tbl;
  Hashtbl.reset type_ctor_tbl;
  Hashtbl.iter (fun short candidates ->
      List.iter (fun (prefix, _, _, ctors) ->
          List.iter (fun c ->
              Hashtbl.replace type_ctor_tbl (short, c) ();
              match Hashtbl.find_opt module_ctor_type_tbl (prefix, c) with
              | None -> Hashtbl.replace module_ctor_type_tbl (prefix, c) (Some short)
              | Some (Some s) when String.equal s short -> ()
              | Some _ -> Hashtbl.replace module_ctor_type_tbl (prefix, c) None
            ) ctors
        ) candidates
    ) by_short;
  Hashtbl.iter (fun short candidates ->
      if List.length candidates >= 2 then begin
        let public_candidates =
          if not (Hashtbl.mem types_with_any_impl short) then []
          else List.filter (fun (_, _, vis, _) -> vis = Ast.Public) candidates
        in
        (* How many DISTINCT public candidates declare each ctor name (dedup
           within one candidate's own list first). *)
        let ctor_counts : (string, int) Hashtbl.t = Hashtbl.create 8 in
        List.iter (fun (_, _, _, ctors) ->
            List.iter (fun c ->
                let n = match Hashtbl.find_opt ctor_counts c with Some n -> n | None -> 0 in
                Hashtbl.replace ctor_counts c (n + 1)
              ) (List.sort_uniq String.compare ctors)
          ) public_candidates;
        List.iter (fun (prefix, _, _, ctors) ->
            List.iter (fun c ->
                match Hashtbl.find_opt ctor_counts c with
                | Some n when n >= 2 ->
                  Hashtbl.replace shared_ctor_collision_tbl (prefix, c) short
                | _ -> ()
              ) ctors
          ) public_candidates
      end
    ) by_short

(** Look up the TIR type for an expression from the env's type_map.
    Falls back to [unknown_ty] when no type_map is set or the span
    is not present (e.g. spans introduced by desugaring). *)
let ty_of_span (env : env) (sp : Ast.span) : Tir.ty =
  match env.type_map with
  | None -> Lower_types.unknown_ty
  | Some tbl ->
    (match Hashtbl.find_opt tbl sp with
     | Some t ->
       Lower_types.convert_ty t
     | None   -> Lower_types.unknown_ty)

(** True when the expression at [sp] has type [Actor.Request(m, a)]: a call
    constructor, whose cell has a leading field for the reply channel. *)
let is_call_request (env : env) (sp : Ast.span) : bool =
  match env.type_map with
  | None -> false
  | Some tbl ->
    (match Hashtbl.find_opt tbl sp with
     | Some t ->
       (match Typecheck.repr t with
        | Typecheck.TCon ("Actor.Request", _) -> true
        | _ -> false)
     | None -> false)

let ty_of_expr (env : env) (e : Ast.expr) : Tir.ty =
  let ty = ty_of_span env (Typecheck.span_of_expr e) in
  (* A builtin whose signature names a type QUALIFIED (csv_next_row :
     Int -> Csv.CsvRow; see [Typecheck_builtins.qualified_type_builtins]).
     The typechecker canonicalizes that to the bare `CsvRow` so it unifies
     with the module's own constructors, but the TIR registers stdlib types
     under their qualified name, and the C runtime hands back a NICHE-encoded
     value (raw NULL for CsvEof).  Only the qualified name finds the
     niche-shaped typedef; under the bare one [Kind.repr_of] says Boxed and
     the compiled match reads a tag byte out of NULL.  So the call's result
     keeps the builtin table's qualified spelling here.  Guarded on the
     type_map agreeing up to qualification, so a user fn that shadows the
     builtin (a different return type) is left alone. *)
  let module TB = March_typecheck.Typecheck_builtins in
  let module TT = March_typecheck.Typecheck_types in
  match e, ty with
  | Ast.EApp (Ast.EVar { txt; _ }, _, _), Tir.TCon (bare, args)
    when TT.StringSet.mem txt TB.qualified_type_builtins ->
    (match List.assoc_opt txt TB.builtin_bindings with
     | Some (TT.Mono t | TT.Poly (_, _, t)) ->
       let rec ret = function TT.TArrow (_, b) -> ret b | t -> t in
       (match ret t with
        | TT.TCon (q, qargs)
          when q <> bare && List.length qargs = List.length args
               && (match String.rindex_opt q '.' with
                   | Some i -> String.sub q (i + 1) (String.length q - i - 1) = bare
                   | None -> false) ->
          Tir.TCon (q, args)
        | _ -> ty)
     | None -> ty)
  | _ -> ty

(* ── Use import resolution ───────────────────────────────────────── *)

(** Maps unqualified names to their qualified module-prefixed names.
    Built from [DUse] declarations. E.g. [map] → [List.map].

    NOT converted to an env field: this is an accumulator, not a
    save-and-restore scope. It is reset to a fresh (empty) table once at
    [lower_module] entry, then progressively WRITTEN TO throughout Pass 2
    as each [DUse]/[DMod] declaration is processed, with later declarations'
    lowering reading entries earlier declarations in the SAME pass wrote —
    so, unlike [type_map] above, its value is not fixed for the whole run.
    Cleared (to size 0, not reset) at [lower_module] exit. Stays a ref,
    documented per the plan's "accumulator/table-build semantics" rule. *)
let _use_aliases : (string, string) Hashtbl.t ref = ref (Hashtbl.create 0)

(** Imports that outlive one [lower_module] call: a `use` typed at the REPL
    prompt applies to every later fragment, each lowered on its own, so the
    REPL JIT puts the session's imports here for the duration of a fragment's
    lowering ([Repl_jit.lower_module]) and [lower_module] starts
    [_use_aliases] from a copy.  Empty everywhere else. *)
let repl_use_seed : (string, string) Hashtbl.t ref = ref (Hashtbl.create 0)

(** Protocol name → sorted, deduplicated role-name list.  Populated from
    [DProtocol] declarations during lowering (mirrors [protocol_roles_tbl] in
    the interpreter).  Consulted by the [MPST.new] lowering to pass the roles
    in tuple-position (role-name-sorted) order to the runtime, so name-based
    routing in send/recv lines up with the endpoint tuple positions. *)
let _protocol_roles : (string, string list) Hashtbl.t = Hashtbl.create 8

(** Actor name -> (limit, policy) from a declaration-site `mailbox N policy`
    clause, filled by [Lower.collect_actor_mailboxes] before any function is
    lowered so a spawn site can wrap itself in actor_set_mailbox_limit. Bare
    actor names, like the actor type names (see [collect_type_names]). *)
let _actor_mailboxes : (string, int * int) Hashtbl.t = Hashtbl.create 8

(** `JsonFrom$T.from_json` -> the symbol lowering actually gave that decoder,
    for a `derive Json` type whose short name T another declaration shares
    ([Collision_set]): `JsonFrom$Counter.State.from_json`.  A `from_json` call
    site is resolved by the typechecker to the short name, so its rewrite in
    [Lower_expr] must be redirected.  Filled by
    [Lower.collect_json_decoder_aliases] before any function is lowered,
    because a derived decoder body calls other decoders. *)
let _json_decoder_aliases : (string, string) Hashtbl.t = Hashtbl.create 8

(** Module-alias prefix table: maps a `alias Long.Path as Short` declaration's
    short name to its full module path (e.g. "PubSub" -> "Bastion.PubSub").
    Consulted as an ORDER-INDEPENDENT fallback in [resolve_use_alias]: a
    reference `Short.member` is rewritten to `Long.Path.member` by prefix
    substitution, WITHOUT requiring the target function to have been lowered
    yet.  This is what the exact-name entries the DAlias handlers build by
    scanning [!fns] cannot guarantee — those only cover aliases whose target
    module happened to be lowered first, which holds for the entry file's
    top-level aliases (processed after every other module) but NOT for an
    `alias` declared inside a non-entry (auto-discovered / stdlib) module
    body, whose target sibling may be lowered afterward. The lexical table
    takes precedence over this program-wide fallback. *)
let _module_aliases : (string, string) Hashtbl.t ref = ref (Hashtbl.create 0)

(** Snapshot of each module's [current_module_aliases] env field (keyed by its qualified
    prefix, e.g. "TestLivePostgres."), saved at the end of [lower_mod_decls].
    Test/setup bodies are lowered in a SEPARATE later pass ([collect_tests]) after
    the per-module scope has been restored, so they re-load their enclosing
    module's aliases from here — otherwise a test's `close(conn)` would fall back
    to the global table and hijack Connection.close → Db.close.

    NOT converted to an env field: an accumulator written throughout Pass 2
    (one entry per module lowered) and read later by the wholly separate
    [collect_tests] pass, which runs AFTER [env.current_module_aliases] has
    already been unwound back to its outermost (entry-module) value by
    [lower_mod_decls]'s save/restore — i.e. this snapshot table is exactly
    the mechanism that lets test bodies see a per-module [env] value the
    live [env] no longer holds by the time they run. Reset fresh at
    [lower_module] entry. *)
let _module_alias_snapshots : (string, (string, string) Hashtbl.t) Hashtbl.t ref
  = ref (Hashtbl.create 0)

(* ── Alias-ambiguity audit (MARCH_ALIAS_AUDIT=1) ─────────────────────────
   The name-hijack bug class (to_string → Bytes.to_string, close → Db.close,
   march#8) is a bare name resolving through the PROGRAM-GLOBAL first-wins
   alias table while several distinct qualified candidates exist.  The
   per-module table fixes precedence for the importing module itself, but a
   bare name that still falls through to the global table with ≥2 candidates
   is resolving by registration order — a hijack waiting to happen.  Track
   every qualified target ever offered for each short name; when the global
   fallback fires for an ambiguous one, report it once.  Diagnostic only.

   NOT converted to env fields: pure diagnostic accumulators (never
   consulted for a lowering DECISION, only for an optional stderr report),
   reset via [Hashtbl.reset] at [lower_module] entry. *)
(* ── Alias tables as of a point in Pass 2 (lazy lowering) ────────────────
   [Lower.lower_module ~lazy_bodies] lowers most stdlib fn bodies after Pass 2,
   but each must resolve names exactly as it would have at its declaration.
   Three tables grow during Pass 2: the program-global [_use_aliases] and
   [_module_aliases], and each module's [current_module_aliases]; the entry
   file's imports, processed after every stdlib module, would otherwise be
   visible to a stdlib body lowered late (a user `import U` defining
   [unwrap_or] changed the code of a stdlib fn that calls the prelude's).

   So while [alias_history] is on, every write is logged with a clock value
   ([alias_clock]), and a lookup made while [alias_view] is set answers as
   the table stood at that clock value.  With the history off (every caller
   but the main compile) a write is a plain [Hashtbl.replace] and a lookup a
   plain [Hashtbl.find_opt]. *)
let alias_history = ref false
let alias_clock = ref 0
let alias_view = ref max_int   (* [max_int]: the live tables *)

(* Program-global tables: key -> (clock, value before the write), newest
   first ([Hashtbl.add]). *)
let use_alias_log : (string, int * string option) Hashtbl.t = Hashtbl.create 0
let module_alias_log : (string, int * string option) Hashtbl.t = Hashtbl.create 0
(* Per-module tables: key -> (the table, clock, value before the write).
   A module alias can replace a binding inherited from its parent. *)
let module_import_log : (string, (string, string) Hashtbl.t * int * string option) Hashtbl.t =
  Hashtbl.create 0

let reset_alias_history ~(on : bool) =
  alias_history := on;
  alias_clock := 0;
  alias_view := max_int;
  Hashtbl.reset use_alias_log;
  Hashtbl.reset module_alias_log;
  Hashtbl.reset module_import_log

let log_global_write log (tbl : (string, string) Hashtbl.t) (k : string) (v : string) =
  if !alias_history then begin
    incr alias_clock;
    Hashtbl.add log k (!alias_clock, Hashtbl.find_opt tbl k)
  end;
  Hashtbl.replace tbl k v

let find_global_as_of log (tbl : (string, string) Hashtbl.t) (k : string) : string option =
  let cur = Hashtbl.find_opt tbl k in
  if !alias_view = max_int then cur
  else
    (* Newest first: the last write after the view to fold in is the oldest
       such, and the value it replaced is the table's value at the view. *)
    List.fold_left (fun acc (t, prev) -> if t > !alias_view then prev else acc)
      cur (Hashtbl.find_all log k)

(** Write [k -> v] into [_use_aliases]. *)
let set_use_alias (k : string) (v : string) = log_global_write use_alias_log !_use_aliases k v

(** Write [k -> v] into [_module_aliases]. *)
let set_module_alias (k : string) (v : string) =
  log_global_write module_alias_log !_module_aliases k v

(** Write [k -> v] into a module's own import table ([current_module_aliases]). *)
let set_module_import (tbl : (string, string) Hashtbl.t) (k : string) (v : string) =
  if !alias_history then begin
    incr alias_clock;
    Hashtbl.add module_import_log k (tbl, !alias_clock, Hashtbl.find_opt tbl k)
  end;
  Hashtbl.replace tbl k v

(** Remove [k] from a module's own import table, as a logged write. *)
let drop_module_import (tbl : (string, string) Hashtbl.t) (k : string) =
  if !alias_history then begin
    incr alias_clock;
    Hashtbl.add module_import_log k (tbl, !alias_clock, Hashtbl.find_opt tbl k)
  end;
  Hashtbl.remove tbl k

let find_module_import (tbl : (string, string) Hashtbl.t) (k : string) : string option =
  let cur = Hashtbl.find_opt tbl k in
  if !alias_view = max_int then cur
  else List.fold_left (fun acc (tb, t, prev) ->
      if tb == tbl && t > !alias_view then prev else acc)
      cur (Hashtbl.find_all module_import_log k)

(* The trailing dot distinguishes a module prefix from an exact member name. *)
let set_lexical_module_alias env short path =
  set_module_import env.current_module_aliases (short ^ ".") path

let _alias_candidates : (string, string list) Hashtbl.t = Hashtbl.create 64
let _alias_reported   : (string, unit) Hashtbl.t = Hashtbl.create 16
let alias_audit_on = lazy (Sys.getenv_opt "MARCH_ALIAS_AUDIT" <> None)
let note_alias_candidate (short : string) (target : string) : unit =
  let cur = match Hashtbl.find_opt _alias_candidates short with
    | Some l -> l | None -> [] in
  if not (List.mem target cur) then
    Hashtbl.replace _alias_candidates short (target :: cur)

(* Resolve a variable name through use-import aliases.
   A name that is currently bound as a local (function parameter or
   let-binding tracked in [_fn_param_types]) is NOT resolved through
   aliases — local bindings shadow imports.  Without this guard, a
   parameter named e.g. [status] would be rewritten to [HttpServer.status]
   whenever [import HttpServer] is in scope, replacing every use of the
   local parameter with a global function reference. *)
(** A bare function in the current scope is either defined by this module or
    available from the unwrapped prelude in a combined program. *)
type module_fn_origin = Defined_here | Ambient

(** Bare function names in the module currently being lowered. A same-module
    fn shadows any import alias. An ambient fn can be shadowed by an import
    in this module, but still outranks the program-global alias fallback.
    Without this, e.g. CounterIsland.ssr's bare `render(state)` was rewritten
    to `Controller.render` (added by some other module's `import Controller`),
    silently calling the wrong function.

    NOT converted to an env field, despite [with_current_module_fns] below
    being a textbook exception-safe save/restore dance ([Fun.protect]): this
    ref is a member of the documented NOT-reset trio (analysis doc lower.ml
    High #2, alongside [_default_dispatch] and [_fn_param_types]). Its value
    is deliberately NOT reset at [lower_module] entry — [lower_module]'s Pass
    2 preamble sets it directly to the ENTRY module's own fn names, and that
    assignment happens AFTER Pass 1 ([collect_iface_impls ~lower_bodies:true],
    which lowers impl method bodies) has already run and read whatever this
    table held at the END OF THE PREVIOUS [lower_module] CALL (or its initial
    empty value, on the first call in the process). The REPL JIT
    (lib/jit/repl_jit.ml) calls [lower_module] once per fragment, so this
    staleness is live, load-bearing, current behavior — turning it into an
    env field reset fresh at the top of every [lower_module] call (the
    natural env-record idiom) would silently FIX (i.e. change) this.
    Preserved as a ref exactly. Filed: specs/todos.md. *)
let _current_module_fns : (string, module_fn_origin) Hashtbl.t ref = ref (Hashtbl.create 0)

let module_fn_scope ?(ambient = []) names =
  let tbl = Hashtbl.create (List.length names + List.length ambient) in
  List.iter (fun n -> Hashtbl.replace tbl n Ambient) ambient;
  List.iter (fun n -> Hashtbl.replace tbl n Defined_here) names;
  tbl

(** Run [f] with [_current_module_fns] set to [scope], restoring the previous
    table afterwards (so nested module lowering composes correctly). *)
let with_module_fn_scope scope f =
  let saved = !_current_module_fns in
  _current_module_fns := scope;
  Fun.protect ~finally:(fun () -> _current_module_fns := saved) f

(** The program's top-level bare names: the entry module's own fns and the
    prelude's.  A nested module sees them unless something nearer (its own fn,
    its import, an enclosing module's) has the name, so they outrank the
    program-global [_use_aliases]: a nested module calling the prelude's
    [identity], or an entry fn, must not get whatever some other module
    imported under that name.  Only code in the entry file sees the entry's
    names.  Set once per [Lower.lower_module]. *)
let _top_level_fns : (string, module_fn_origin) Hashtbl.t ref = ref (Hashtbl.create 0)

(** The declaration being lowered is written in the entry file. *)
let _in_entry_file : bool ref = ref false

let is_top_level_fn name =
  match Hashtbl.find_opt !_top_level_fns name with
  | Some Ambient -> true
  | Some Defined_here -> !_in_entry_file
  | None -> false

let with_current_module_fns names f =
  with_module_fn_scope (module_fn_scope names) f

(** Bare function names defined by the modules LEXICALLY ENCLOSING the one
    currently being lowered (every level out to, but not including, the
    entry module's unprefixed top level).  A nested module may call an
    enclosing module's fn (or pfn) by its bare name — the typechecker and the
    interpreter resolve it lexically — and the lowering must too: without this
    table the bare name fell through to the program-global [_use_aliases]
    (hijackable by any other module's import of the same short name), and
    without the matching [Lower_decls.rename_scoped_vars] it was emitted
    unqualified, so a compiled program failed to LINK (`_helper` undefined).
    Consulted by [resolve_use_alias] AFTER the current module's own import
    aliases (an import in the inner module is the innermost binding) and
    before the global table.  specs/progress/2026-09-25-nested-module-parent-call.md *)
let _enclosing_module_fns : (string, unit) Hashtbl.t ref = ref (Hashtbl.create 0)

(** Run [f] with [_enclosing_module_fns] set to [names], restoring the
    previous table afterwards. *)
let with_enclosing_module_fns (names : string list) (f : unit -> 'a) : 'a =
  let saved = !_enclosing_module_fns in
  let tbl = Hashtbl.create (List.length names) in
  List.iter (fun n -> Hashtbl.replace tbl n ()) names;
  _enclosing_module_fns := tbl;
  Fun.protect ~finally:(fun () -> _enclosing_module_fns := saved) f

(** Entry-module top-level fns whose name is also a builtin with its own C
    symbol, mapped to the distinct TIR name the fn is lowered under
    ([Tir_names.builtin_shadow_name]: `file_read` -> `file_read$u`).

    The entry module's fns keep BARE TIR names, and so do the builtins, so
    `file_read` in TIR could mean either.  Codegen turns a bare name into a
    symbol with [Llvm_builtins.mangle_extern], which consults the builtin
    table first, so a user `fn file_read` that survived to emission was
    defined as `@march_file_read` and clang rejected the redefinition of the
    runtime's function.  The name cannot be disambiguated after lowering: the
    stdlib (lowered in the same module) calls the builtin by the same bare
    name.  Lowering knows the scope, so it renames the definition and every
    reference that resolves to it here, and the builtin keeps its name.

    [_entry_builtin_shadows] is the full table for the program being lowered
    (set once per [Lower.lower_module]).  [_builtin_shadows] is the table in
    effect for the code being lowered right now: the full table inside the
    entry file's own declarations, minus the names a nested module defines
    itself (its own fn shadows the entry's), and EMPTY in the stdlib, the
    prelude and modules from other files, where the bare name is the
    builtin.  That is exactly the interpreter's scoping: an entry-file fn
    named like a builtin wins everywhere in the entry file, including nested
    modules and impl bodies, and nowhere else.
    specs/progress/2026-09-25-user-fn-named-like-builtin-symbol.md

    [_library_shadows] is the part that belongs to modules from other files
    that are not the stdlib (MARCH_LIB_PATH): their fns named like an
    interface method, by QUALIFIED name (`Util.compare` ->
    `Util.compare$u`).  It holds no bare names, so a bare builtin name in a
    library file still means the builtin.  It is the table in effect inside
    those files, and the entry's table includes it, because the entry file
    calls them too. *)
let _library_shadows : (string, string) Hashtbl.t ref = ref (Hashtbl.create 0)
let _entry_builtin_shadows : (string, string) Hashtbl.t ref = ref (Hashtbl.create 0)
let _builtin_shadows : (string, string) Hashtbl.t ref = ref (Hashtbl.create 0)

(** The entry module's fns by qualified name (`Entry.f`): the TIR name each is
    defined under, and whether another module that shares the entry's name
    (the stdlib's `List` under a user `mod List`) has a member of that name.

    A reference keeps the qualified spelling in a module from another file,
    and in the entry file where the bare name means something else
    ([Desugar.strip_entry_self_qual]).  TIR defines the entry's fns bare, so
    [resolve_use_alias] maps the reference to the definition.  The bare name
    could be captured there (by a local, or by the module's own fn of that
    name), so a fn referenced this way is defined under its own name
    (`f$u`), through [_entry_builtin_shadows]. *)
let _entry_members : (string, string * bool) Hashtbl.t = Hashtbl.create 16

(** The entry module's name ([Lower.lower_module]'s [m]). *)
let _entry_module : string ref = ref ""

(** The source file of the entry module ([Lower.lower_module]'s [m]), which
    decides whether a top-level declaration sees [_entry_builtin_shadows]. *)
let _entry_file : string ref = ref ""

(** Run [f] with [_builtin_shadows] set to [tbl], restoring it afterwards. *)
let with_builtin_shadows (tbl : (string, string) Hashtbl.t) (f : unit -> 'a) : 'a =
  let saved = !_builtin_shadows in
  _builtin_shadows := tbl;
  Fun.protect ~finally:(fun () -> _builtin_shadows := saved) f

(** Whether top-level declaration [d] comes from a library file: neither the
    entry's nor the stdlib's.  The loaders wrap a whole file, stdlib or not,
    in a [DMod] with no span, so this asks for the file found inside it; by
    the wrapper's own span every stdlib module would count as a library. *)
let decl_is_library (d : Ast.decl) : bool =
  let file = March_typecheck.Typecheck_layer.decl_file d in
  file <> "" && file <> !_entry_file
  && not (March_typecheck.Typecheck_builtins.file_is_stdlib file)

(** The module being lowered is from another file and has a nested module with
    the entry's name, which is what that name means in it. *)
let _nests_entry_name : bool ref = ref false

let rec nests_module (name : string) (d : Ast.decl) : bool = match d with
  | Ast.DMod (_, _, inner, _) ->
    List.exists (function Ast.DMod (n, _, _, _) -> String.equal n.txt name | _ -> false) inner
    || List.exists (nests_module name) inner
  | _ -> false

(** Run [f], which lowers the top-level declaration [d], whose span is [sp], with
    the builtin-shadow table that declaration's scope sees: the entry's when
    it is written in the entry file, the libraries' in a module loaded from
    another file, none in the stdlib and the prelude. *)
let with_decl_builtin_shadows (d : Ast.decl) (sp : Ast.span) (f : unit -> 'a) : 'a =
  let entry = !_entry_file in
  let saved = !_in_entry_file and saved_nests = !_nests_entry_name in
  _in_entry_file := entry = "" || entry = Ast.dummy_span.file || sp.Ast.file = entry;
  _nests_entry_name :=
    Hashtbl.length _entry_members > 0 && not !_in_entry_file
    && nests_module (List.hd (String.split_on_char '.' !_entry_module)) d;
  Fun.protect ~finally:(fun () -> _in_entry_file := saved; _nests_entry_name := saved_nests) (fun () ->
  if entry <> "" && sp.Ast.file = entry
  then with_builtin_shadows !_entry_builtin_shadows f
  else if Hashtbl.length !_library_shadows > 0
       && decl_is_library d
  then with_builtin_shadows !_library_shadows f
  else with_builtin_shadows (Hashtbl.create 0) f)

(** Run [f], which lowers the body of a nested module defining [names], with
    those names removed from the builtin-shadow table: the module's own fn
    shadows the entry's for bare references inside it. *)
let hiding_builtin_shadows (names : string list) (f : unit -> 'a) : 'a =
  if Hashtbl.length !_builtin_shadows = 0
     || not (List.exists (Hashtbl.mem !_builtin_shadows) names)
  then f ()
  else begin
    let tbl = Hashtbl.copy !_builtin_shadows in
    List.iter (Hashtbl.remove tbl) names;
    with_builtin_shadows tbl f
  end

(** Names bound by an enclosing LAMBDA or local named fn ([Ast.ELam] /
    [Ast.ELetFn]) while its body is being lowered.  A binder shadows any
    import alias, exactly as it shadows one in the interpreter.

    Separate from [_fn_param_types] because that table carries a TYPE, and the
    two lambda paths cannot always supply one: [ELam] deliberately REMOVES an
    unknown-typed ([TVar "_"]) param so the body falls back to [ty_of_span]
    instead of inheriting a stale outer type, and [ELetFn] never registered its
    params at all.  Either way the name stopped counting as a local, so
    [resolve_use_alias] rewrote it to whatever qualified fn some module's bulk
    import had registered under that short name.  Concretely: depot's

      fn read_cstring(b, pos) do
        fn go(i, acc) do let byte = Bytes.get(b, i) ... end
        go(pos, Nil)
      end

    compiled `i` to stdlib's [Logger.i] (registered by `import Logger`), so
    [Bytes.get] got a function address as its index and every Postgres connect
    died with "Bytes.get: index out of bounds".  Native only — the interpreter
    resolves against the runtime env and was always correct.

    Used as a scoped multiset: [Hashtbl.add] on entry, [Hashtbl.remove] on
    exit, so nesting the same name restores the outer binding. *)
let _scope_locals : (string, unit) Hashtbl.t = Hashtbl.create 32

(** Lower [f] with [names] shadowing any import alias.  Exception-safe so a
    lowering failure cannot leak binders into a sibling's scope. *)
let with_scope_locals (names : string list) (f : unit -> 'a) : 'a =
  List.iter (fun n -> Hashtbl.add _scope_locals n ()) names;
  Fun.protect
    ~finally:(fun () -> List.iter (fun n -> Hashtbl.remove _scope_locals n) names)
    f

(** [name] is currently bound by a LOCAL binder in the code being lowered: a
    parameter, a [let], a pattern variable, a lambda parameter, or a nested
    named fn.  Such a binding shadows every same-named global -- an import
    alias, a builtin, an interface method -- exactly as in the interpreter.
    Checked before a call is resolved as interface-method dispatch: without
    it, `pfn via(eq : Int -> Int -> Bool, a : Int, b : Int) = eq(a, b)` was
    lowered to `Eq$Int.eq(a, b)` and the caller's closure never ran. *)
let is_local_binding (name : string) : bool =
  Hashtbl.mem _fn_param_types name || Hashtbl.mem _scope_locals name

(** Whether the program declares a fn or a module-level `let` of this full
    name ([List.length]), the stdlib included.  Set by [Lower.lower_module]. *)
let _declares : (string -> bool) ref = ref (fun _ -> false)

(** [name], a dotted name written in [env]'s module, is a declared member of a
    module as that module sees it: [M.f], or [Outer.M.f] inside [Outer]. *)
let names_declared_member (env : env) (name : string) : bool =
  let rec from p =
    !_declares (p ^ name)
    || (p <> ""
        && (let outer = String.sub p 0 (String.length p - 1) in
            from (match String.rindex_opt outer '.' with
                | Some i -> String.sub outer 0 (i + 1) | None -> ""))) in
  from env.mod_prefix

let resolve_alias (env : env) (name : string) : string =
  (* Generated code's spelling of a builtin ([Ast.unshadowable_builtins]):
     the builtin itself, whatever the program declares under the bare name. *)
  match List.assoc_opt name March_ast.Ast.unshadowable_builtins with
  | Some builtin -> builtin
  | None ->
  if Hashtbl.mem _fn_param_types name then name
  else if Hashtbl.mem _scope_locals name then name
  (* An entry-file fn named like a C-symbol builtin: the reference means the
     user's fn, lowered under its own name (see [_builtin_shadows]). *)
  else match Hashtbl.find_opt !_builtin_shadows name with
  | Some renamed -> renamed
  | None ->
  let fn_origin = Hashtbl.find_opt !_current_module_fns name in
  if fn_origin = Some Defined_here then name
  (* A builtin's name ([to_string]) resolves through THIS module's own
     imports only: [use Json.*] here binds it to [Json.to_string], as the
     typechecker does, but another module's [import Bytes] in the
     program-global table must not hijack it (the [Bytes.to_string] crash).
     The lowering registers a name in the module's table only when
     the import really binds it ([Lower_imports.bind_use]).  When a
     name also has an ambient definition ([head], for example), it takes the
     general path below, where its lexical import also takes precedence. *)
  else if fn_origin = None && Defun.StringSet.mem name Defun.builtin_names then
    (match find_module_import env.current_module_aliases name with
     | Some qualified -> qualified
     | None -> name)
  (* The current module's OWN imports take precedence over the program-global
     table, so [import Connection] in this module resolves [close] to
     Connection.close even if another module globally registered Db.close. *)
  else match find_module_import env.current_module_aliases name with
  | Some qualified -> qualified
  | None ->
  (* A bare call to a fn of a lexically enclosing module: keep it bare here;
     [Lower_decls.rename_scoped_vars] qualifies it with that module's prefix. *)
  if Hashtbl.mem !_enclosing_module_fns name then name else
  (* Ambient top-level functions are visible unless this module imported a
     same-named function itself. Imports elsewhere do not hide them. *)
  if fn_origin = Some Ambient || is_top_level_fn name then name else
  (* The GLOBAL [_use_aliases] table is populated program-wide by EVERY module's
     bulk imports (e.g. a `import Bastion` in one module registers the dotted
     short name `Logger.debug` -> `Bastion.Logger.debug`).  Consulting it for a
     MODULE-QUALIFIED (dotted) reference lets one module's import hijack an
     unrelated module's qualified call: a `Logger.debug(msg)` written in a
     module that never imported Bastion (and which the typechecker bound to the
     stdlib `Logger.debug/1`) would be rewritten at lowering to the arity-2
     `Bastion.Logger.debug`, emitting a call with an uninitialised second
     argument (RC underflow at runtime).  The importing module itself always
     also registers the alias into its OWN [current_module_aliases] (checked
     above), so restricting the global fallback to UNQUALIFIED (dot-free) names
     keeps intra-module resolution intact while matching the typechecker's
     per-module import scoping.  Dotted names fall through to the explicit
     module-alias prefix rewrite below. *)
  match (if String.contains name '.' then None
         else find_global_as_of use_alias_log !_use_aliases name) with
  | Some qualified ->
    (* GLOBAL-fallback resolution: the current module did not import this name
       itself.  If several distinct qualified candidates exist program-wide,
       this resolution is registration-order-dependent — the hijack class.
       Report once per name under MARCH_ALIAS_AUDIT. *)
    (if Lazy.force alias_audit_on && not (Hashtbl.mem _alias_reported name) then
       match Hashtbl.find_opt _alias_candidates name with
       | Some (_ :: _ :: _ as cands) ->
         Hashtbl.replace _alias_reported name ();
         Printf.eprintf
           "[alias-audit] bare `%s` resolved via GLOBAL table to %s (ambiguous: %s)\n%!"
           name qualified (String.concat ", " cands)
       | _ -> ());
    qualified
  | None ->
    (* Module-alias prefix rewrite (order-independent) — see [_module_aliases].
       Only consulted after every exact-name lookup above has missed, so an
       imported/sibling exact fn-alias always wins.  A dotted `Short.member`
       whose leading segment is a registered module alias is rewritten to
       `Long.Path.member`; this resolves an `alias` declared inside a
       non-entry module body, which builds no exact [!fns]-scanned entry when
       its target sibling is lowered after it (the undefined-symbol bug). *)
    (match String.index_opt name '.' with
     | None -> name
     | Some i ->
       let head = String.sub name 0 i in
       let path = match find_module_import env.current_module_aliases (head ^ ".") with
         | Some _ as lexical -> lexical
         (* Another module's `alias Own as List` says nothing about this
            module's [List.length], which has a declaration of its own. *)
         | None when names_declared_member env name -> None
         | None -> find_global_as_of module_alias_log !_module_aliases head in
       match path with
       | Some real_path ->
         let q = real_path ^ String.sub name i (String.length name - i) in
         (* The fn may be defined under its own name (see [_builtin_shadows]). *)
         Option.value ~default:q (Hashtbl.find_opt !_builtin_shadows q)
       | None -> name)

(** The TIR name of the entry-module fn that the qualified [name] means in
    the code being lowered, if it means one.  Outside the entry file, a
    module that shares the entry's name keeps its own members, and so does a
    module nested in the one being lowered. *)
let entry_member (name : string) : string option =
  match Hashtbl.find_opt _entry_members name with
  | Some (target, shared) when !_in_entry_file || not (shared || !_nests_entry_name) -> Some target
  | _ -> None

(** The TIR name that the source name [name] refers to in [env]'s module. *)
let resolve_use_alias (env : env) (name : string) : string =
  let resolved = resolve_alias env name in
  Option.value ~default:resolved (entry_member resolved)

(* ── Qualified module lowering (refs) ──────────────────────────── *)

(** Module-level refs for function and type accumulators, set by [lower_module].
    Needed so [ensure_module_lowered] can append stdlib module definitions.

    NOT converted to env fields: [_fns_ref]/[_types_ref] are accumulators
    (each [lower_module] call points them at that call's own [fns]/[types]
    list-refs; [_ensure_module_lowered]'s closure and [lower_stdlib_mod_decls]
    append to them as a side effect throughout the whole run — there is no
    "restore" step, only reset-then-grow). They are ALSO poked directly by
    test/test_eval.ml's [test_tir_lower_qualified_auto_load] to exercise
    [_ensure_module_lowered] in isolation from a full [lower_module] call —
    a real (if unusual) external dependency on these being globally
    reachable refs, not env-record fields a caller would have to construct
    a full [env] to obtain. *)
let _fns_ref : Tir.fn_def list ref ref = ref (ref [])
let _types_ref : Tir.type_def list ref ref = ref (ref [])

(** Tracks which modules have already been lowered to avoid duplicates.
    NOT converted to an env field: same accumulator/test-coupling rationale
    as [_fns_ref] above ([test_tir_lower_qualified_auto_load] resets and
    reads this directly). Reset fresh at [lower_module] entry (part of the
    "reset-at-entry set", together with [_type_map_ref] (now [env.type_map]),
    [_iface_methods], [_use_aliases]). *)
let _lowered_modules : (string, unit) Hashtbl.t ref = ref (Hashtbl.create 8)

(** Forward ref — filled after [lower_fn_def] / [lower_type_def] are defined
    (now in [Lower_decls]). NOT convertible to an env field: this is a
    process-lifetime function pointer (the standard OCaml forward-reference
    idiom for breaking the ordering constraint that [lower_to_atom_k]/
    [lower_expr] — defined before [lower_stdlib_mod_decls] — need to call
    it). It is set exactly ONCE via [let () = _ensure_module_lowered := ...]
    at module-load time, never per-[lower_module]-call; the closure it holds
    reads [_fns_ref]/[_types_ref]/[_lowered_modules] (all refs) at call time,
    so it always sees whichever module's accumulators are currently
    installed. Also poked directly by [test_tir_lower_qualified_auto_load].
    Takes an [env] (threaded through to [lower_stdlib_mod_decls]/
    [lower_fn_def] for the lazily-loaded module's own body) as its first
    argument. *)
let _ensure_module_lowered : (env -> string -> unit) ref = ref (fun _ _ -> ())

(** The fn whose deferred body lazy lowering ([Lower.lower_module
    ~lazy_bodies]) is lowering, if any. *)
let lazy_forcing : string option ref = ref None

(** Called by [_ensure_module_lowered] with a module's name just before it
    loads that module from disk and appends its fns.  A load happens where
    the body that names the module is lowered, so lazy lowering, which
    lowers some bodies late, installs a check here that refuses a load that
    could land elsewhere than eager lowering puts it (see
    [Lower.lower_module]).  A no-op otherwise. *)
let lazy_module_load_hook : (string -> unit) ref = ref (fun _ -> ())

(* ── Interface method resolution ────────────────────────────────── *)

(** Maps interface method names to a list of (concrete_type_name, mangled_fn_name).
    Used during lowering to rewrite calls like [show(42)] → [Show$Int.show(42)].
    Keys include BOTH base names (e.g. "checkpoint_get") AND fully-qualified
    names (e.g. "Conduit.Storage.checkpoint_get") so that polymorphic call sites
    that use qualified names can be resolved post-monomorphization.

    NOT converted to an env field: reset to a fresh table at [lower_module]
    entry (like [type_map]), but — unlike [type_map] — it is then WRITTEN TO
    throughout Pass 1 ([collect_iface_impls]) and Pass 2, with
    [resolve_iface_method] reading it INTERLEAVED with those writes (an impl
    registered while lowering module A's body must be visible when lowering
    module B's body later in the same pass). An accumulator, not a
    fixed-for-the-run constant — stays a ref, mirroring [_use_aliases]. *)
let _iface_methods : (string, (string * string) list) Hashtbl.t ref
  = ref (Hashtbl.create 0)

(** Saved copy of [_iface_methods] after the most recent [lower_module] call.
    Retained so that [Mono.monomorphize] can resolve interface calls in
    functions that were polymorphic during lowering but become concrete after
    type-variable substitution.

    NOT converted to an env field: deliberately a CROSS-CALL cache — written
    only at [lower_module] EXIT (never reset at entry) and read by
    [get_iface_methods] strictly AFTER [lower_module] has already returned
    its [Tir.tir_module] result (by [Mono.monomorphize], via the public
    [get_iface_methods ()] API). An [env] field cannot outlive the [env]
    value the function that produced it was holding — this ref's entire
    reason to exist is to outlive the call. *)
let _saved_iface_methods : (string, (string * string) list) Hashtbl.t ref
  = ref (Hashtbl.create 0)

(** Return the interface-method dispatch table built during the last call to
    [lower_module].  Used by the monomorphization pass. *)
let get_iface_methods () : (string, (string * string) list) Hashtbl.t =
  !_saved_iface_methods

(** Maps base function names to [(arity, mangled_name)] for default-arg functions.
    Built from [DFn] declarations whose names end with [$N] (N = arity number).
    Used to rewrite calls like [greet(x)] → [greet$1(x)] in the TIR pipeline.

    Rebuilt by every [lower_module] call ([build_default_dispatch]), before
    any body is lowered. *)
let _default_dispatch : (string, (int * string) list) Hashtbl.t ref
  = ref (Hashtbl.create 0)

(** Every fn and `let` the program's modules declare, by qualified name.  Set
    with [_default_dispatch]. *)
let _declared_names : (string, unit) Hashtbl.t ref = ref (Hashtbl.create 0)

(** The `foo$n` that a call of [name] with [n] arguments means in [env]'s
    module, if [name] is a fn with default arguments there.  The name is
    looked up as any other: a local, this module's own, what it imports, then
    each enclosing module outwards, and the nearest declaration wins, default
    arguments or not. *)
let default_arg_variant (env : env) (name : string) (n : int) : string option =
  if Hashtbl.length !_default_dispatch = 0 || is_local_binding name then None
  else begin
    let at q = Option.map (List.assoc_opt n) (Hashtbl.find_opt !_default_dispatch q) in
    (* [Some None]: declared here, without that variant. *)
    let declared prefix =
      (* The entry's bare names are not visible in another file's module. *)
      if prefix = "" && not (env.mod_prefix = "" || !_in_entry_file || String.contains name '.')
      then None
      else match at (prefix ^ name) with
      | Some _ as r -> r
      | None -> if Hashtbl.mem !_declared_names (prefix ^ name) then Some None else None in
    let imported () =
      let mangled = Tir_names.default_arg_mangle name n in
      match find_module_import env.current_module_aliases mangled with
      | Some q -> Some (Some q)
      | None ->
        (match find_module_import env.current_module_aliases name with
         | Some q -> Some (Option.join (at q))
         | None -> None) in
    let rec outwards prefix =
      if prefix = "" then None
      else
        let up = match name_module (String.sub prefix 0 (String.length prefix - 1)) with
          | Some m -> m ^ "." | None -> "" in
        match declared up with Some r -> Some r | None -> outwards up in
    let program_wide () =
      let mangled = Tir_names.default_arg_mangle name n in
      let q = resolve_use_alias env name and m = resolve_use_alias env mangled in
      match if q = name then None else at q with
      | Some r -> r
      | None -> if m <> mangled && Hashtbl.mem !_declared_names m then Some m else None in
    let first f g = match f with Some _ as r -> r | None -> g () in
    match first (declared env.mod_prefix) (fun () ->
        first (imported ()) (fun () -> outwards env.mod_prefix)) with
    | Some r -> r
    | None -> program_wide ()
  end

(** [name], as written at a call in [env]'s module, is a user's fn and not
    an interface method, although its last segment may be a method's name:

    - its qualified name, or that name below this module or a lexically
      enclosing one, has a row in the shadow table (`Util.eq`; `Sub.eq`
      inside [Util]; `show` inside [Util.Sub] when [Util] defines it);
    - or this module's own `import` / `alias` binds it (`import Util` then
      `eq(..)`, `alias Util as U` then `U.eq(..)`).

    The program-global alias tables are left out on purpose: an import in
    some other module must not take a method call away from its interface. *)
let names_user_fn (env : env) (name : string) : bool =
  let rec below prefix =
    Hashtbl.mem !_builtin_shadows (prefix ^ name)
    || (prefix <> ""
        && below
             (match String.rindex_from_opt prefix (String.length prefix - 2) '.' with
              | Some i -> String.sub prefix 0 (i + 1)
              | None -> ""))
  in
  let through_alias () =
    match String.index_opt name '.' with
    | None -> false
    | Some i ->
      match find_module_import env.current_module_aliases (String.sub name 0 (i + 1)) with
      | None -> false
      | Some path ->
        Hashtbl.mem !_builtin_shadows
          (path ^ String.sub name i (String.length name - i))
  in
  (Hashtbl.length !_builtin_shadows > 0
   && (below env.mod_prefix || through_alias ()))
  || entry_member (resolve_alias env name) <> None
  || find_module_import env.current_module_aliases name <> None

(** Resolve an interface method call if possible.
    Given a method name and the inferred type of the first argument,
    returns the mangled impl function name, or None.
    Tries the name as-is first, then progressively strips module prefixes to
    handle calls like "Conduit.Storage.enqueue" when the impl was registered
    under "Storage.enqueue" (user wrote `impl Storage(T)` after `import Conduit`). *)
let resolve_iface_method (env : env) (method_name : string) (arg_span : Ast.span) : string option =
  let rec find_impls name =
    match Hashtbl.find_opt !_iface_methods name with
    | Some impls -> Some impls
    | None ->
      (match String.index_opt name '.' with
       | None -> None
       | Some i ->
         find_impls (String.sub name (i + 1) (String.length name - i - 1)))
  in
  match find_impls method_name with
  | None -> None
  | Some impls ->
    match env.type_map with
    | None -> None
    | Some tbl ->
      match Hashtbl.find_opt tbl arg_span with
      | None -> None
      | Some tc_ty ->
        let tc_ty = Typecheck.repr tc_ty in
        (* Extract the concrete type name from the typechecker type *)
        let type_name = match tc_ty with
          | Typecheck.TCon (name, _) -> Some name
          (* Tuples resolve by ARITY so a 2-tuple finds `Show$Tuple2` and a
             3-tuple finds `Show$Tuple3` (registration side: [Lower.type_name]
             for `Ast.TyTuple`). Arity-agnostic "$Tuple" collapsed all arities. *)
          | Typecheck.TTuple ts      -> Some (Printf.sprintf "$Tuple%d" (List.length ts))
          | Typecheck.TRecord _      -> Some "$Record"
          | _ -> None
        in
        match type_name with
        | None -> None
        | Some tname ->
          (* Collision-aware: [tname] is the BARE type name — [env.type_map]
             (the typechecker's own type representation) does not carry the
             module-qualified identity that distinguishes e.g. [NA.Thing]
             from [NB.Thing] (that qualification is attached later, in the
             TIR/Mono layer). So if >=2 DISTINCT impl symbols are registered
             under [tname] (two modules declaring same-short-name types),
             this layer has no sound way to pick a winner — defer (return
             [None]) to [Mono.try_collision_dispatch], which runs after
             monomorphization has attached the qualified type and generates a
             correct runtime tag-switch dispatch. Mirrors the [uniq >= 2]
             gate in [Mono.try_collision_dispatch]. Picking the first match
             here (the pre-fix behavior) silently routed EVERY ambiguous call
             site to whichever impl happened to be registered first. *)
          let uniq =
            List.fold_left (fun acc (t, m) ->
                if t <> tname then acc
                else if List.exists (fun (_, m') -> m' = m) acc then acc
                else (t, m) :: acc)
              [] impls
            |> List.rev
          in
          (match uniq with
           | [(_, m)] -> Some m
           | _ -> None)
