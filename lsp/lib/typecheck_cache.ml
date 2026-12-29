(** Process-lifetime memo of the typed stdlib (and stdlib+deps) environment.

    Phase 1 memoized the *parse/desugar* of stdlib; this memoizes its
    *typecheck* — the dominant per-keystroke LSP cost. Previously [analyse]
    re-ran the whole-module typechecker over [stdlib @ deps @ user] on every
    edit. Here the invariant prefix is checked once into a base [env], and
    only the user file's decls are layered on top per edit (via
    [Tc.check_module_full ~seed_env], the seeded whole-module check
    `march --check` uses; resolved dependencies are layered with
    [Tc.check_module_with_env_full]). Keyed by the CAS compiler-identity discipline so a rebuilt compiler
    busts the cache. *)

module Tc = March_typecheck.Typecheck
module Err = March_errors.Errors
module Ast = March_ast.Ast

let dummy_name : Ast.name = { Ast.txt = ""; span = Ast.dummy_span }

let wrap_module (decls : Ast.decl list) : Ast.module_ =
  { Ast.mod_name = dummy_name; mod_decls = decls }

(* Compiler identity also covers stdlib content via Stdlib_cache's own key;
   stdlib decls are physically stable per process, so a single key suffices. *)
let key () = Lazy.force March_cas.Cas.compiler_identity

(* ── stdlib base env ─────────────────────────────────────────────────────── *)

let cache : (string, Tc.env) Hashtbl.t = Hashtbl.create 1

let base_env () : Tc.env =
  let k = key () in
  match Hashtbl.find_opt cache k with
  | Some env -> env
  | None ->
    let stdlib_decls = Stdlib_cache.load () in
    let (_errs, _tm, env) = Tc.check_module_full (wrap_module stdlib_decls) in
    Hashtbl.replace cache k env;
    env

(* Derive a per-analysis env: reuse the (immutable StrMap) stdlib bindings but
   give fresh mutable state so layering user decls cannot mutate the shared
   base. [type_map] is COPIED so stdlib span->type entries survive for
   cross-stdlib hover. The fields are declared in
   lib/typecheck/typecheck_env.ml ([type env]): every [Hashtbl.t] and [ref]
   there is reset or copied below.
   Every mutable [Tc.env] field MUST be listed here — this is a process-
   lifetime LSP server, so any field left off this list quietly accumulates
   forever across every keystroke's re-analysis instead of being scoped to
   one analysis (e.g. [refs] before this fix: nothing in the LSP ever reads
   it, so it just grew, unbounded, for the life of the server). *)
let derive (base : Tc.env) : Tc.env =
  { base with
    Tc.errors           = Err.create ();
    type_map            = Hashtbl.copy base.Tc.type_map;
    (* Appended to per function, so a shared table would collect every
       keystroke's bodies and the capture pass would walk them all. *)
    fn_row_bodies       = Hashtbl.copy base.Tc.fn_row_bodies;
    pending_constraints = ref [];
    pending_fields      = ref [];
    decl_sites    = Hashtbl.create 16;
    import_tracker      = ref [];
    refs                = ref [];
    current_decl        = ref "";
    (* Every other table and ref, copied with the base's contents.  The
       capability tables among them ([cap_closures], [fn_refs],
       [fn_bound_points], [fn_grant_points], ...) are keyed by function
       name and read by the module-end capability checks: shared with the
       cached base, one analysis's `main` (its closure, its grant) was
       still there for the next file's, which then reported
       [cap_grant] on a program with no IO at all. *)
    vault_calls = Hashtbl.copy base.Tc.vault_calls;
    scheme_witnesses = Hashtbl.copy base.Tc.scheme_witnesses;
    inst_witnesses = Hashtbl.copy base.Tc.inst_witnesses;
    pat_spans = Hashtbl.copy base.Tc.pat_spans;
    linear_ok_ids = Hashtbl.copy base.Tc.linear_ok_ids;
    linear_generic_uses = Hashtbl.copy base.Tc.linear_generic_uses;
    actor_init_sigs = Hashtbl.copy base.Tc.actor_init_sigs;
    actor_names = Hashtbl.copy base.Tc.actor_names;
    cap_closures = Hashtbl.copy base.Tc.cap_closures;
    own_cap_closures = Hashtbl.copy base.Tc.own_cap_closures;
    body_cap_closures = Hashtbl.copy base.Tc.body_cap_closures;
    stdlib_fns = Hashtbl.copy base.Tc.stdlib_fns;
    stdlib_internal_actors = Hashtbl.copy base.Tc.stdlib_internal_actors;
    stdlib_internal_fns = Hashtbl.copy base.Tc.stdlib_internal_fns;
    ceiling_extra_roots = Hashtbl.copy base.Tc.ceiling_extra_roots;
    fn_scopes = Hashtbl.copy base.Tc.fn_scopes;
    fn_refs = Hashtbl.copy base.Tc.fn_refs;
    role_grants = Hashtbl.copy base.Tc.role_grants;
    fn_grant_points = Hashtbl.copy base.Tc.fn_grant_points;
    scoped_params = Hashtbl.copy base.Tc.scoped_params;
    fn_bound_points = Hashtbl.copy base.Tc.fn_bound_points;
    restrict_owners = Hashtbl.copy base.Tc.restrict_owners;
    grant_owners = Hashtbl.copy base.Tc.grant_owners;
    grant_module_pkgs = Hashtbl.copy base.Tc.grant_module_pkgs;
    module_scopes = Hashtbl.copy base.Tc.module_scopes;
    edge_module_roots = Hashtbl.copy base.Tc.edge_module_roots;
    deferred_unused_needs = ref !(base.Tc.deferred_unused_needs);
    nonexhaustive_match_spans = ref !(base.Tc.nonexhaustive_match_spans);
    cap_dict_decl_sites = ref !(base.Tc.cap_dict_decl_sites);
    cap_impl_sites = ref !(base.Tc.cap_impl_sites);
    cap_dict_sites = ref !(base.Tc.cap_dict_sites);
    mint_cap_sites = ref !(base.Tc.mint_cap_sites);
    node_send_sites = ref !(base.Tc.node_send_sites);
    json_codecs = ref !(base.Tc.json_codecs);
    json_cap_sites = ref !(base.Tc.json_cap_sites);
    deprecated_fns = ref !(base.Tc.deprecated_fns);
    offer_conts = ref !(base.Tc.offer_conts) }

(* ── stdlib + deps env ───────────────────────────────────────────────────── *)

let deps_cache : (string, Tc.env) Hashtbl.t = Hashtbl.create 8

(* Content key for a set of resolved dependency decls. Decls contain no
   closures, so structural marshalling is a sound content fingerprint. *)
let deps_key (deps : Ast.decl list) : string =
  let payload = try Marshal.to_string deps [Marshal.No_sharing] with _ -> "" in
  March_cas.Blake3.hash_string (key () ^ "\x00" ^ payload)

(* stdlib + deps env, memoized by dep content. Returns [base] unchanged when
   there are no deps. The cached env still has shared mutable state — callers
   must [derive] it before layering the user file. *)
let deps_env ?key (base : Tc.env) ~(deps : Ast.decl list) : Tc.env =
  if deps = [] then base
  else
    (* [key], when given, is [deps_key deps] already computed by the caller. *)
    let k = match key with Some k -> k | None -> deps_key deps in
    match Hashtbl.find_opt deps_cache k with
    | Some env -> env
    | None ->
      let scratch = derive base in
      (* A dependency's module that takes a stdlib module's place: the stdlib
         one leaves the env, as a build drops it. *)
      let scratch =
        List.fold_left (fun env d ->
            match d with
            | Ast.DMod (n, _, _, _)
              when March_modules.Module_registry.find_stdlib_file n.Ast.txt <> None ->
              Tc.forget_module n.Ast.txt env
            | _ -> env) scratch deps in
      let (_e, _tm, env) = Tc.check_module_with_env_full scratch (wrap_module deps) in
      Hashtbl.replace deps_cache k env;
      env

(* Drop the deps layer (e.g. a dependency changed on disk). The stdlib base
   env is unaffected. *)
let clear_deps () = Hashtbl.clear deps_cache
